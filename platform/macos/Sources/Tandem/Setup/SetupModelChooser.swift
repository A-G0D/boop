import Foundation

// Setup model chooser, part 4: the observable object the "Speech models" step renders. All side effects go through injected pieces
// (hardware detector, fetcher, store, benchmark), so the selftest drives it with fakes.

@MainActor
final class ModelChooser: ObservableObject {
    enum Phase: Equatable {
        case choosing
        case downloading(Double)
        case benchmarking
        case ready(String?)             // optional note (e.g. "speed check runs after the models load")
        case fellBack(String)           // benchmark missed real time; switched to a lighter pack
        case failed(String)
    }

    let catalog: ModelCatalog?
    private(set) var hw: HardwareProfile
    private let detector: HardwareDetector
    let store: ModelStore
    private let installer: ModelInstaller
    private let benchmark: ModelBenchmark
    private let kv: SetupKV
    private static let key = "tandem.setup.models"

    @Published private(set) var phase: Phase = .choosing
    @Published private(set) var recommendation: Recommendation?
    @Published private(set) var plan = ModelPlan(packID: "")
    @Published var advanced = false
    @Published private(set) var lastBench: BenchResult?
    private var task: Task<Void, Never>?

    init(catalog: ModelCatalog?, detector: HardwareDetector, store: ModelStore, fetcher: ModelFetcher, benchmark: ModelBenchmark, kv: SetupKV, freeDiskMB: (() -> Double)? = nil) {
        self.catalog = catalog; self.detector = detector; self.store = store; self.benchmark = benchmark; self.kv = kv
        hw = detector.detect()
        installer = ModelInstaller(fetcher: fetcher, store: store, freeDiskMB: freeDiskMB ?? { [detector] in detector.detect().freeDiskGB * 1024 })
        redetect()
        if isReady { phase = .ready(nil) }
    }

    static func live(kv: SetupKV) -> ModelChooser {
        ModelChooser(catalog: ModelCatalog.load(), detector: MacHardwareDetector(), store: .live, fetcher: HFFetcher(), benchmark: LiveBenchmark(), kv: kv)
    }

    /// Re-profile the machine and re-pick the default (also the "re-run from Settings" entry). Keeps a saved choice when it is still valid.
    func redetect() {
        hw = detector.detect()
        guard let c = catalog else { return }
        let rec = ModelRecommender.recommend(c, hw) { [store] pack in pack.models.compactMap { c.model($0) }.filter { store.isInstalled($0) }.reduce(0) { $0 + ($1.sizeMb ?? 0) } }
        recommendation = rec
        if let s = kv.string(Self.key), let d = s.data(using: .utf8), let saved = try? JSONDecoder().decode(Saved.self, from: d),
           c.pack(saved.pack) != nil, rec.option(saved.pack)?.available == true {
            plan = ModelPlan(packID: saved.pack, disabled: Set(saved.disabled))
        } else {
            plan = ModelPlan(packID: rec.recommendedID)
        }
    }

    private struct Saved: Codable { var pack: String; var disabled: [String] }
    private func persist() { if let d = try? JSONEncoder().encode(Saved(pack: plan.packID, disabled: plan.disabled.sorted())), let s = String(data: d, encoding: .utf8) { kv.set(s, Self.key) } }

    var planModels: [CatalogModel] { catalog.map { plan.models($0) } ?? [] }
    var pendingMB: Double { store.pendingMB(planModels) }
    var totalMB: Double { catalog.map { plan.sizeMb($0) } ?? 0 }
    var problems: [String] { catalog.map { plan.problems($0) } ?? ["The model catalog could not be loaded."] }
    /// With no catalog we do not block the app (the old behaviour: models load on their own).
    var isReady: Bool { catalog == nil || (problems.isEmpty && pendingMB == 0 && !planModels.isEmpty) }
    /// The step counts as done once the user has decided and nothing is waiting on them.
    var isSettled: Bool {
        switch phase {
        case .choosing, .failed: return isReady
        default: return true
        }
    }
    var canDownload: Bool { problems.isEmpty && (recommendation?.option(plan.packID)?.available ?? false) }

    func choose(_ packID: String) {
        guard recommendation?.option(packID)?.available == true else { return }
        plan = ModelPlan(packID: packID); phase = isReady ? .ready(nil) : .choosing; persist()
    }
    func toggle(_ modelID: String) {
        guard let c = catalog, let m = c.model(modelID), !["wake", "vad"].contains(m.role) else { return }
        if plan.disabled.contains(modelID) { plan.disabled.remove(modelID) } else { plan.disabled.insert(modelID) }
        phase = isReady ? .ready(nil) : .choosing; persist()
    }

    /// The only place a download starts. Called by the button that shows the size; it mints the consent for exactly this plan.
    func approveAndDownload() {
        guard let c = catalog, task == nil else { return }
        let models = planModels
        let pending = store.pendingMB(models)
        if pending == 0 { phase = .ready(nil); return }
        let token = ModelConsent.grant(plan: plan, catalog: c, pendingMB: pending)
        phase = .downloading(0)
        task = Task { @MainActor in
            defer { self.task = nil }
            do {
                try await self.installer.install(models, consent: token) { p in Task { @MainActor in self.phase = .downloading(p.fraction) } }
                self.phase = .ready("Models downloaded. A speed check runs once they are loaded.")
            } catch {
                self.phase = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
    }
    func cancel() { installer.cancel() }

    /// 5 to 10 seconds, once the models are loaded. Falls back to a lighter pack (or Cloud voice) when real time is missed.
    func runBenchmark() async {
        guard let c = catalog else { return }
        phase = .benchmarking
        let r = await benchmark.run(budgetSeconds: 8)
        lastBench = r
        switch BenchPolicy.decide(packID: plan.packID, result: r, catalog: c, hw: hw) {
        case .keep: phase = .ready(String(format: "Speed check passed (recognition %.2fx, voice %.2fx real time).", r.asrRTF ?? 0, r.ttsRTF ?? 0))
        case .notMeasured: phase = .ready("Speed was not measured on this run.")
        case .fallback(let to, let reason):
            plan = ModelPlan(packID: to); persist()
            phase = .fellBack(reason)
        }
    }

    /// Demo only.
    func previewPhase(_ p: Phase) { phase = p }

    /// Settings entry point: profile again and choose again.
    func rerun() { task?.cancel(); task = nil; redetect(); phase = isReady ? .ready(nil) : .choosing }
}
