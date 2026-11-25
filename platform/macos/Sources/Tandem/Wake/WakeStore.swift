import Foundation
import SpeechVAD
import SpeechWakeWord

/// Files that belong to the wake matcher, next to the profile. The original takes and profile.json are never modified here.
enum WakeStore {
    static var augmentedFile: URL { Paths.support.appendingPathComponent("wake-augmented.bin") }
    static var liveDir: URL {
        let d = Paths.support.appendingPathComponent("wake-live", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    static var liveIndex: URL { liveDir.appendingPathComponent("index.json") }
    static let maxLive = 40
    static let graceNewest = 10

    // MARK: framing helpers

    static func write(_ frames: [[Float]], to url: URL) {
        var d = Data()
        var n = Int32(frames.count); d.append(Data(bytes: &n, count: 4))
        var k = Int32(frames.first?.count ?? 0); d.append(Data(bytes: &k, count: 4))
        for f in frames { f.withUnsafeBufferPointer { d.append(Data(buffer: $0)) } }
        try? d.write(to: url, options: .atomic)
    }
    static func read(_ url: URL) -> [[Float]]? {
        guard let d = try? Data(contentsOf: url), d.count >= 8 else { return nil }
        let n = Int(d.withUnsafeBytes { $0.load(fromByteOffset: 0, as: Int32.self) })
        let k = Int(d.withUnsafeBytes { $0.load(fromByteOffset: 4, as: Int32.self) })
        guard n > 0, k > 0, d.count == 8 + n * k * 4 else { return nil }
        return d.withUnsafeBytes { raw in
            (0..<n).map { i in Array(UnsafeBufferPointer(start: raw.baseAddress!.advanced(by: 8 + i * k * 4).assumingMemoryBound(to: Float.self), count: k)) }
        }
    }

    // MARK: augmented copies of the takes (cached)

    static func signature(_ profile: VoiceProfile) -> String {
        "v\(WakeAugment.version)-\(Int(profile.enrolledAt.timeIntervalSince1970))-\(profile.takeCount)"
    }

    static func loadAugmented(signature sig: String) -> [(Int, String, [[Float]])]? {
        guard let d = try? Data(contentsOf: augmentedFile), let nl = d.firstIndex(of: 10) else { return nil }
        guard String(decoding: d[d.startIndex..<nl], as: UTF8.self) == sig else { return nil }
        var o = d.index(after: nl)
        func i32() -> Int { let v = d.subdata(in: o..<o + 4).withUnsafeBytes { $0.load(as: Int32.self) }; o += 4; return Int(v) }
        let count = i32()
        var out: [(Int, String, [[Float]])] = []
        for _ in 0..<count {
            let take = i32(), nameLen = i32()
            let name = String(decoding: d[o..<o + nameLen], as: UTF8.self); o += nameLen
            let n = i32(), k = i32()
            guard n > 0, k > 0, o + n * k * 4 <= d.count else { return nil }
            let floats: [Float] = d.subdata(in: o..<o + n * k * 4).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            o += n * k * 4
            out.append((take, name, (0..<n).map { Array(floats[$0 * k..<($0 + 1) * k]) }))
        }
        return out
    }

    static func saveAugmented(_ v: [(Int, String, [[Float]])], signature sig: String) {
        var d = Data((sig + "\n").utf8)
        func i32(_ x: Int) { var y = Int32(x); d.append(Data(bytes: &y, count: 4)) }
        i32(v.count)
        for (take, name, f) in v {
            i32(take); i32(name.utf8.count); d.append(Data(name.utf8)); i32(f.count); i32(f.first?.count ?? 0)
            for fr in f { fr.withUnsafeBufferPointer { d.append(Data(buffer: $0)) } }
        }
        try? d.write(to: augmentedFile, options: .atomic)
    }

    /// Cached when possible; otherwise built from the takes folder (a few seconds) and cached.
    static func augmented(profile: VoiceProfile, takesDir: URL, vad: SileroVADModel, detector: WakeWordDetector) -> [(Int, String, [[Float]])] {
        let sig = signature(profile)
        if let c = loadAugmented(signature: sig) { return c }
        let takes = (1...profile.takeCount).compactMap { i in
            SelfTest.load16k(takesDir.appendingPathComponent(String(format: "take-%02d.wav", i)).path)
        }
        guard takes.count == profile.takeCount else { return [] }
        let v = WakeAugment.variants(takes: takes, vad: vad, detector: detector)
        saveAugmented(v, signature: sig)
        return v
    }

    // MARK: live templates

    struct LiveEntry: Codable { var id: String; var kind: String; var date: Date; var distance: Float; var wins: Int; var embedding: [Float]? }

    static func loadLiveIndex() -> [LiveEntry] {
        guard let d = try? Data(contentsOf: liveIndex) else { return [] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([LiveEntry].self, from: d)) ?? []
    }
    static func saveLiveIndex(_ e: [LiveEntry]) {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        try? enc.encode(e).write(to: liveIndex, options: .atomic)
    }

    /// Adds a confirmed phrase (raw frames cut like a take, plus the audio for later re-calibration). Returns the id.
    @discardableResult
    static func addLive(frames: [[Float]], audio: [Float], kind: String, distance: Float, embedding: [Float]?) -> String {
        var idx = loadLiveIndex()
        let id = String(Int(Date().timeIntervalSince1970 * 1000), radix: 36)
        write(frames, to: liveDir.appendingPathComponent(id + ".f32"))
        WavFile.write(audio, to: liveDir.appendingPathComponent(id + ".wav"))
        idx.append(LiveEntry(id: id, kind: kind, date: Date(), distance: distance, wins: 0, embedding: embedding))
        while idx.count > maxLive {
            // drop the least useful among all but the newest few: fewest wins, then oldest
            let candidates = idx.indices.dropLast(graceNewest)
            guard let drop = candidates.min(by: { (idx[$0].wins, idx[$0].date) < (idx[$1].wins, idx[$1].date) }) else { break }
            for ext in ["f32", "wav"] { try? FileManager.default.removeItem(at: liveDir.appendingPathComponent(idx[drop].id + "." + ext)) }
            idx.remove(at: drop)
        }
        saveLiveIndex(idx)
        return id
    }

    /// Deletes every learned phrase (the original takes, profile.json and the augmented cache stay).
    static func clearLive() {
        try? FileManager.default.removeItem(at: liveDir)
        _ = liveDir     // recreate the empty folder
    }

    static func noteWin(id: String) {
        var idx = loadLiveIndex()
        if let i = idx.firstIndex(where: { $0.id == id }) { idx[i].wins += 1; saveLiveIndex(idx) }
    }
}
