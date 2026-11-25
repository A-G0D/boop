import Foundation

// Setup model chooser, part 2: the data-driven catalog (model_catalog.json), eligibility, the recommendation, and the plan.

struct HWRequirement: Codable, Equatable {
    var ramGb: Double?
    var appleSilicon: Bool?
    var gpuVramGb: Double?
    var backendAny: [String]?

    func satisfied(by p: HardwareProfile) -> Bool {
        if let r = ramGb, p.ramGB + 0.5 < r { return false }            // 24 GB Macs report ~24.0; allow rounding
        if appleSilicon == true, !p.appleSilicon { return false }
        if let v = gpuVramGb, (p.gpuVRAMGB ?? 0) < v { return false }
        if let b = backendAny, !b.isEmpty, Set(b).isDisjoint(with: p.backends.map(\.rawValue)) { return false }
        return true
    }
}

struct CatalogModel: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var role: String
    var repo: String?
    var revision: String?
    var license: String
    var sizeMb: Double?
    var sha256: String?
    var verify: String?
    var backend: [String]
    var platforms: [String]
    var min: HWRequirement
    var ramGb: Double?
    var dest: String
    var check: String?
    var voices: [String]
    var available: Bool
    var requires: [String]?
    var optional: Bool?

    /// Downloadable only with a known size and repo (planned entries have neither).
    var downloadable: Bool { available && (dest == "none" || (repo != nil && sizeMb != nil)) }
}

struct PackEffects: Codable, Equatable { var quality: String; var speed: String; var privacy: String }

struct ModelPack: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var tier: String
    var summary: String
    var models: [String]
    var requires: [HWRequirement]
    var changes: PackEffects
}

struct ModelCatalog: Codable, Equatable {
    var schema: Int
    var models: [CatalogModel]
    var packs: [ModelPack]

    func model(_ id: String) -> CatalogModel? { models.first { $0.id == id } }
    func pack(_ id: String) -> ModelPack? { packs.first { $0.id == id } }

    static func decode(_ data: Data) -> ModelCatalog? {
        let d = JSONDecoder(); d.keyDecodingStrategy = .convertFromSnakeCase
        return try? d.decode(ModelCatalog.self, from: data)
    }

    /// Bundle resource (installed app), `TANDEM_MODEL_CATALOG`, a user override in Application Support, then the source tree (dev builds).
    static func load() -> ModelCatalog? {
        var urls: [URL] = []
        if let u = Bundle.main.url(forResource: "model_catalog", withExtension: "json") { urls.append(u) }
        if let p = ProcessInfo.processInfo.environment["TANDEM_MODEL_CATALOG"] { urls.append(URL(fileURLWithPath: p)) }
        urls.append(Paths.support.appendingPathComponent("model_catalog.json"))
        urls.append(URL(fileURLWithPath: Repo.path("config/model_catalog.json")))
        for u in urls { if let d = try? Data(contentsOf: u), let c = decode(d) { return c } }
        return nil
    }
}

struct PackOption: Equatable {
    var pack: ModelPack
    var eligible: Bool              // hardware meets the pack's requirements and every model supports this platform
    var available: Bool             // every model is real (sized, sourced)
    var sizeMb: Double
    var unavailableModels: [String]
    var note: String?
}

struct Recommendation: Equatable {
    var options: [PackOption]
    var recommendedID: String
    var reason: String
    /// True when nothing fits comfortably and the lightest real pack was chosen anyway.
    var tight: Bool

    func option(_ id: String) -> PackOption? { options.first { $0.pack.id == id } }
}

enum ModelRecommender {
    static let tierOrder = ["cloud", "lite", "standard", "full"]

    static func options(_ c: ModelCatalog, _ hw: HardwareProfile) -> [PackOption] {
        c.packs.map { pack in
            let ms = pack.models.compactMap { c.model($0) }
            let platformOK = ms.allSatisfy { $0.platforms.contains(hw.platform) }
            let hwOK = pack.requires.contains { $0.satisfied(by: hw) } && ms.allSatisfy { $0.min.satisfied(by: hw) }
            let missing = pack.models.filter { id in !(c.model(id)?.downloadable ?? false) }
            var note: String?
            if !platformOK { note = "Not built for \(hw.platform) yet" }
            else if !hwOK { note = "Needs more memory or a faster chip than this machine has" }
            else if !missing.isEmpty { note = "Not available yet" }
            return PackOption(pack: pack, eligible: platformOK && hwOK, available: missing.isEmpty, sizeMb: ms.reduce(0) { $0 + ($1.sizeMb ?? 0) }, unavailableModels: missing, note: note)
        }.sorted { (tierOrder.firstIndex(of: $0.pack.tier) ?? 0) < (tierOrder.firstIndex(of: $1.pack.tier) ?? 0) }
    }

    /// The default is the smallest pack that gives the complete local experience for this machine class, never the biggest download:
    /// a machine that can run Full is offered Standard first, with Full shown as an upgrade and its extra size. Packs that do not fit the
    /// free disk are skipped. Weak or unsupported machines fall to the lightest real pack, or Cloud voice when it exists.
    static func recommend(_ c: ModelCatalog, _ hw: HardwareProfile, installedMB: (ModelPack) -> Double = { _ in 0 }) -> Recommendation {
        let opts = options(c, hw)
        func fitsDisk(_ o: PackOption) -> Bool { hw.freeDiskGB * 1024 >= max(0, o.sizeMb - installedMB(o.pack)) * 1.1 + 1024 }
        let local = opts.filter { $0.pack.tier != "cloud" && $0.eligible && $0.available && fitsDisk($0) }
        if let top = local.last {
            if top.pack.tier == "full", let std = local.first(where: { $0.pack.tier == "standard" }) {
                return Recommendation(options: opts, recommendedID: std.pack.id,
                                      reason: "This Mac can run Full. Standard is the smaller complete setup; Full adds the streaming voice (+\(String(format: "%.1f GB", (top.sizeMb - std.sizeMb) / 1024))).", tight: false)
            }
            return Recommendation(options: opts, recommendedID: top.pack.id, reason: "Best fit for \(Int(hw.ramGB)) GB of memory.", tight: false)
        }
        if let cloud = opts.first(where: { $0.pack.tier == "cloud" && $0.eligible && $0.available }) {
            return Recommendation(options: opts, recommendedID: cloud.pack.id, reason: "This machine is light on memory or disk; speech runs in the cloud.", tight: false)
        }
        // nothing comfortable and no cloud pack: the smallest real local pack, flagged
        let real = opts.filter { $0.pack.tier != "cloud" && $0.available && $0.pack.models.allSatisfy { c.model($0)?.platforms.contains(hw.platform) ?? false } }
        if let smallest = real.min(by: { $0.sizeMb < $1.sizeMb }) {
            return Recommendation(options: opts, recommendedID: smallest.pack.id, reason: "No pack is a comfortable fit here; this is the lightest one available and may run slowly.", tight: true)
        }
        return Recommendation(options: opts, recommendedID: opts.first?.pack.id ?? "", reason: "No model pack is available for this machine yet.", tight: true)
    }

    /// The next lighter pack for the fallback path (nil at the bottom).
    static func lighter(than id: String, in c: ModelCatalog, hw: HardwareProfile) -> ModelPack? {
        guard let cur = c.pack(id), let idx = tierOrder.firstIndex(of: cur.tier) else { return nil }
        let opts = options(c, hw)
        for t in tierOrder[..<idx].reversed() {
            if let o = opts.first(where: { $0.pack.tier == t && $0.available && ($0.eligible || t == "cloud") }) { return o.pack }
        }
        return nil
    }
}

/// A pack plus the user's advanced toggles. Dependencies follow (turning off a TTS model removes the voice files that need it).
struct ModelPlan: Equatable {
    var packID: String
    var disabled: Set<String> = []

    func models(_ c: ModelCatalog) -> [CatalogModel] {
        guard let p = c.pack(packID) else { return [] }
        let off = disabled.union(Set(c.models.filter { m in (m.requires ?? []).contains { disabled.contains($0) } }.map(\.id)))
        return p.models.compactMap { c.model($0) }.filter { !off.contains($0.id) }
    }
    func sizeMb(_ c: ModelCatalog) -> Double { models(c).reduce(0) { $0 + ($1.sizeMb ?? 0) } }
    /// Roles the voice loop cannot run without (cloud-voice stands in for asr and tts).
    func problems(_ c: ModelCatalog) -> [String] {
        let roles = Set(models(c).map(\.role))
        var out: [String] = []
        if !roles.contains("wake") { out.append("The wake phrase model is required.") }
        if !roles.contains("vad") { out.append("The voice activity model is required.") }
        if !roles.contains("cloud") {
            if !roles.contains("asr") { out.append("Pick a speech recognition model.") }
            if roles.isDisjoint(with: ["tts", "tts-streaming"]) { out.append("Pick a voice.") }
        }
        return out
    }
}
