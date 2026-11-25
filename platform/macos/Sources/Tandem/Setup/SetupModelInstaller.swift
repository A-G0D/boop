import CryptoKit
import Foundation

// Setup model chooser, part 3: consent, disk check, resumable download with checksum, and the post-install benchmark with fallback.
// Nothing here runs without a ConsentToken that was minted from a plan the user saw with its size.

struct RemoteFile: Equatable { var path: String; var size: Int64; var sha256: String? }

protocol ModelFetcher {
    func listFiles(repo: String, revision: String?) async throws -> [RemoteFile]
    /// Appends bytes from `offset` to `part`, reporting cumulative bytes of this file. Throws on a network or HTTP error.
    func fetch(repo: String, revision: String?, file: RemoteFile, to part: URL, offset: Int64, progress: @escaping (Int64) -> Void) async throws
}

enum InstallError: Error, Equatable, LocalizedError {
    case noConsent, notEnoughDisk(needMB: Int, freeMB: Int), checksum(String), size(String), notDownloadable(String), missing(String), network(String), cancelled
    var errorDescription: String? {
        switch self {
        case .noConsent: return "Download was not approved."
        case .notEnoughDisk(let n, let f): return "Not enough free disk space: needs \(n) MB, \(f) MB free."
        case .checksum(let f): return "Checksum mismatch for \(f). The partial file was removed."
        case .size(let f): return "Size mismatch for \(f)."
        case .notDownloadable(let m): return "\(m) is not downloadable yet."
        case .missing(let f): return "Expected file \(f) is missing after download."
        case .network(let m): return m
        case .cancelled: return "Cancelled."
        }
    }
}

/// Minted only by `ModelConsent.grant`, which the UI calls from the button that shows the size. The installer refuses without one that
/// covers what it is about to download.
struct ConsentToken: Equatable { fileprivate(set) var approvedMB: Double; fileprivate(set) var packID: String }
enum ModelConsent {
    static func grant(plan: ModelPlan, catalog: ModelCatalog, pendingMB: Double) -> ConsentToken { ConsentToken(approvedMB: pendingMB, packID: plan.packID) }
}

struct InstalledRecord: Codable, Equatable { var revision: String?; var sizeMb: Double; var at: Date }

/// Where models live and what is installed. `swift` models go where speech-swift's loader looks; the rest under Application Support.
struct ModelStore {
    var swiftRoot: URL
    var otherRoot: URL
    var manifest: URL

    static var live: ModelStore {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let base = ProcessInfo.processInfo.environment["QWEN3_CACHE_DIR"].map { URL(fileURLWithPath: $0) } ?? caches.appendingPathComponent("qwen3-speech")
        return ModelStore(swiftRoot: base.appendingPathComponent("models"), otherRoot: Paths.support.appendingPathComponent("models"),
                          manifest: Paths.support.appendingPathComponent("models_installed.json"))
    }
    func dir(_ m: CatalogModel) -> URL {
        (m.dest == "swift" ? swiftRoot : otherRoot).appendingPathComponent(m.repo ?? m.id, isDirectory: true)
    }
    func records() -> [String: InstalledRecord] {
        guard let d = try? Data(contentsOf: manifest) else { return [:] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([String: InstalledRecord].self, from: d)) ?? [:]
    }
    func record(_ id: String, _ r: InstalledRecord) {
        var all = records(); all[id] = r
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        try? FileManager.default.createDirectory(at: manifest.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? enc.encode(all) { try? d.write(to: manifest, options: .atomic) }
    }
    /// Installed = recorded by us, or already on disk with its marker file (models downloaded earlier by the app or `boop` scripts).
    func isInstalled(_ m: CatalogModel) -> Bool {
        if m.dest == "none" { return true }
        if records()[m.id] != nil { return true }
        if let check = m.check { return FileManager.default.fileExists(atPath: dir(m).appendingPathComponent(check).path) }
        return false
    }
    func pendingMB(_ models: [CatalogModel]) -> Double { models.filter { !isInstalled($0) }.reduce(0) { $0 + ($1.sizeMb ?? 0) } }
}

struct InstallProgress: Equatable { var model: String; var fraction: Double; var doneMB: Double; var totalMB: Double }

final class ModelInstaller {
    let fetcher: ModelFetcher
    let store: ModelStore
    let freeDiskMB: () -> Double
    private var cancelled = false
    init(fetcher: ModelFetcher, store: ModelStore, freeDiskMB: @escaping () -> Double) { self.fetcher = fetcher; self.store = store; self.freeDiskMB = freeDiskMB }
    func cancel() { cancelled = true }

    /// Downloads what is missing for `models`. Resumes `.part` files, verifies size and sha256 per file, then records the model.
    func install(_ models: [CatalogModel], consent: ConsentToken?, progress: @escaping (InstallProgress) -> Void) async throws {
        cancelled = false
        let todo = models.filter { !store.isInstalled($0) }
        let pending = todo.reduce(0.0) { $0 + ($1.sizeMb ?? 0) }
        guard !todo.isEmpty else { return }
        guard let consent, consent.approvedMB + 0.5 >= pending else { throw InstallError.noConsent }
        for m in todo where !m.downloadable || m.repo == nil { throw InstallError.notDownloadable(m.name) }
        let need = Int(pending * 1.1 + 512)
        let free = Int(freeDiskMB())
        guard free >= need else { throw InstallError.notEnoughDisk(needMB: need, freeMB: free) }

        var doneBefore = 0.0
        for m in todo {
            let dir = store.dir(m)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let files: [RemoteFile]
            do { files = try await fetcher.listFiles(repo: m.repo!, revision: m.revision) } catch { throw InstallError.network(error.localizedDescription) }
            let total = Double(files.reduce(Int64(0)) { $0 + $1.size }) / 1_048_576
            var doneInModel: Int64 = 0
            for f in files {
                if cancelled { throw InstallError.cancelled }
                let final = dir.appendingPathComponent(f.path)
                try FileManager.default.createDirectory(at: final.deletingLastPathComponent(), withIntermediateDirectories: true)
                if Self.size(final) == f.size, try Self.sha(final, f) { doneInModel += f.size; continue }
                let part = final.appendingPathExtension("part")
                for attempt in 0..<2 {
                    var offset = max(0, Self.size(part))
                    if offset > f.size { try? FileManager.default.removeItem(at: part); offset = 0 }
                    if offset < f.size {
                        let base = doneInModel
                        do {
                            try await fetcher.fetch(repo: m.repo!, revision: m.revision, file: f, to: part, offset: offset) { got in
                                let mb = Double(base + got) / 1_048_576
                                progress(InstallProgress(model: m.name, fraction: (doneBefore + mb) / max(pending, 1), doneMB: doneBefore + mb, totalMB: pending))
                            }
                        } catch { throw cancelled ? InstallError.cancelled : InstallError.network(error.localizedDescription) }
                    }
                    guard Self.size(part) == f.size else { try? FileManager.default.removeItem(at: part); if attempt == 1 { throw InstallError.size(f.path) }; continue }
                    if try Self.sha(part, f) { try? FileManager.default.removeItem(at: final); try FileManager.default.moveItem(at: part, to: final); break }
                    try? FileManager.default.removeItem(at: part)          // bad bytes: drop them and try once more from scratch
                    if attempt == 1 { throw InstallError.checksum(f.path) }
                }
                doneInModel += f.size
            }
            if let check = m.check, !FileManager.default.fileExists(atPath: dir.appendingPathComponent(check).path) { throw InstallError.missing(check) }
            store.record(m.id, InstalledRecord(revision: m.revision, sizeMb: total, at: Date()))
            doneBefore += m.sizeMb ?? total
            progress(InstallProgress(model: m.name, fraction: min(1, doneBefore / max(pending, 1)), doneMB: doneBefore, totalMB: pending))
        }
    }

    static func size(_ u: URL) -> Int64 { ((try? FileManager.default.attributesOfItem(atPath: u.path)[.size]) as? NSNumber)?.int64Value ?? -1 }
    /// true when the file has no published hash to check against, or matches it.
    static func sha(_ u: URL, _ f: RemoteFile) throws -> Bool {
        guard let want = f.sha256?.lowercased() else { return true }
        guard let h = try? FileHandle(forReadingFrom: u) else { return false }
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 4 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined() == want
    }
}

/// Hugging Face over URLSession. Unverified against the live service (no download was run while building this).
struct HFFetcher: ModelFetcher {
    func listFiles(repo: String, revision: String?) async throws -> [RemoteFile] {
        let url = URL(string: "https://huggingface.co/api/models/\(repo)/tree/\(revision ?? "main")?recursive=1")!
        let (data, resp) = try await URLSession.shared.data(from: url)
        guard (resp as? HTTPURLResponse)?.statusCode == 200, let arr = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw InstallError.network("Could not list \(repo)") }
        return arr.compactMap { e in
            guard e["type"] as? String == "file", let path = e["path"] as? String, !path.hasPrefix(".") else { return nil }
            let lfs = e["lfs"] as? [String: Any]
            let size = (lfs?["size"] as? NSNumber)?.int64Value ?? (e["size"] as? NSNumber)?.int64Value ?? 0
            return RemoteFile(path: path, size: size, sha256: lfs?["oid"] as? String)
        }
    }
    func fetch(repo: String, revision: String?, file: RemoteFile, to part: URL, offset: Int64, progress: @escaping (Int64) -> Void) async throws {
        let escaped = file.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file.path
        var req = URLRequest(url: URL(string: "https://huggingface.co/\(repo)/resolve/\(revision ?? "main")/\(escaped)")!)
        if offset > 0 { req.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        let (bytes, resp) = try await URLSession.shared.bytes(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 || http.statusCode == 206 else { throw InstallError.network("HTTP error for \(file.path)") }
        var start = offset
        if http.statusCode == 200 && offset > 0 { start = 0; try? FileManager.default.removeItem(at: part) }      // server ignored Range: start over
        if !FileManager.default.fileExists(atPath: part.path) { FileManager.default.createFile(atPath: part.path, contents: nil) }
        let h = try FileHandle(forWritingTo: part)
        defer { try? h.close() }
        try h.seekToEnd()
        var buf = Data(); buf.reserveCapacity(1 << 20)
        var got = start
        for try await b in bytes {
            buf.append(b)
            if buf.count >= 1 << 20 { try h.write(contentsOf: buf); got += Int64(buf.count); buf.removeAll(keepingCapacity: true); progress(got) }
        }
        if !buf.isEmpty { try h.write(contentsOf: buf); got += Int64(buf.count); progress(got) }
    }
}

// MARK: - Benchmark and fallback

struct BenchResult: Equatable {
    var asrRTF: Double?         // processing seconds per second of audio; below 1 keeps up with real time
    var ttsRTF: Double?
    var seconds: Double = 0
}

protocol ModelBenchmark { func run(budgetSeconds: Double) async -> BenchResult }

/// Hooks the app sets once the loaded engines can be timed (ASR on a short clip, TTS on a sentence). Each returns (media seconds, work seconds).
/// Left nil, the live benchmark reports "not measured" and no fallback happens.
enum SetupBenchHooks {
    nonisolated(unsafe) static var asr: (() async -> (media: Double, work: Double)?)?
    nonisolated(unsafe) static var tts: (() async -> (media: Double, work: Double)?)?
}

struct LiveBenchmark: ModelBenchmark {
    func run(budgetSeconds: Double) async -> BenchResult {
        let t0 = Date()
        var r = BenchResult()
        if let a = await SetupBenchHooks.asr?(), a.media > 0 { r.asrRTF = a.work / a.media }
        if Date().timeIntervalSince(t0) < budgetSeconds, let t = await SetupBenchHooks.tts?(), t.media > 0 { r.ttsRTF = t.work / t.media }
        r.seconds = Date().timeIntervalSince(t0)
        return r
    }
}

enum BenchDecision: Equatable {
    case keep
    case notMeasured
    case fallback(to: String, reason: String)
}

enum BenchPolicy {
    /// Real time means processing takes less audio time than the audio itself, with headroom for the machine doing other work.
    static let limit = 0.8

    static func decide(packID: String, result: BenchResult, catalog: ModelCatalog, hw: HardwareProfile) -> BenchDecision {
        guard result.asrRTF != nil || result.ttsRTF != nil else { return .notMeasured }
        var slow: [String] = []
        if let a = result.asrRTF, a > limit { slow.append(String(format: "recognition ran at %.2fx real time", a)) }
        if let t = result.ttsRTF, t > limit { slow.append(String(format: "the voice ran at %.2fx real time", t)) }
        if slow.isEmpty { return .keep }
        guard let lighter = ModelRecommender.lighter(than: packID, in: catalog, hw: hw) else { return .keep }
        return .fallback(to: lighter.id, reason: "On this machine " + slow.joined(separator: " and ") + ". Switching to \(lighter.name).")
    }
}
