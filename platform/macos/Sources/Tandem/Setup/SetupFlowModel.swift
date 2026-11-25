import AppKit
import Combine
import Foundation

// Setup flow, part 2: the step catalogue, persisted progress, and the observable model the window renders.

enum SetupStepKind: Equatable { case intro, apiKey, permissions, models, test }

struct SetupStep: Identifiable, Equatable {
    let id: String
    let title: String
    let symbol: String
    let blurb: String
    let enables: [String]
    let privacy: String?
    let kind: SetupStepKind
    let rows: [PermissionKind]
    let required: Bool
    /// Rough seconds the step takes, used only to show the budget in the docs and the selftest.
    let seconds: Int
}

enum SetupFlowCopy {
    static let agentName = "Boop"
    /// What the final test asks the user to say. Follows the detector's phrase (WakeEngine.defaultPhrase) so it stays truthful.
    static var wakePhrase: String { WakeEngine.defaultPhrase.capitalized }

    /// Order matters: the key and microphone come first (nothing works without them) while models download in the background;
    /// Screen Recording comes last of the permissions because granting it can force an app relaunch.
    static let steps: [SetupStep] = [
        SetupStep(id: "welcome", title: "Set up \(agentName)", symbol: "waveform",
                  blurb: "About a minute. Everything is optional except the key and the microphone, and you can change any of it later.",
                  enables: ["Speech models start downloading now, in the background"], privacy: nil, kind: .intro, rows: [], required: true, seconds: 3),
        SetupStep(id: "key", title: "DeepSeek key", symbol: "key.fill",
                  blurb: "\(agentName) thinks with DeepSeek. Paste your key once; it is stored in your Keychain.",
                  enables: ["Answers, planning and tool use"], privacy: "Stored only in the macOS Keychain. Never written to a file or logged.",
                  kind: .apiKey, rows: [.apiKey], required: true, seconds: 10),
        SetupStep(id: "mic", title: "Microphone", symbol: "mic.fill",
                  blurb: "So \(agentName) can hear its wake phrase and your commands.",
                  enables: ["Wake phrase", "Voice commands", "Interrupting a reply"], privacy: "Audio is processed on this Mac.",
                  kind: .permissions, rows: [.microphone], required: true, seconds: 5),
        SetupStep(id: "models", title: "Speech models", symbol: "cpu",
                  blurb: "Models that run on this Mac. Nothing downloads until you approve the size.",
                  enables: [], privacy: "Models come from Hugging Face over HTTPS and are checked against their published checksums.",
                  kind: .models, rows: [], required: true, seconds: 10),
        SetupStep(id: "ax", title: "Accessibility", symbol: "hand.raised.fill",
                  blurb: "Lets \(agentName) press keys, click and work inside other apps for you.",
                  enables: ["Global hotkeys", "App control (typing, clicking, menus)"], privacy: "Used only when you ask for an action.",
                  kind: .permissions, rows: [.accessibility], required: false, seconds: 12),
        SetupStep(id: "personal", title: "Your people and plans", symbol: "person.crop.circle",
                  blurb: "So \(agentName) can answer from your contacts, calendar and reminders.",
                  enables: ["Who is this, call or message them", "What is on today", "Add a reminder"], privacy: "Read on this Mac. Nothing is uploaded.",
                  kind: .permissions, rows: [.contacts, .calendar, .reminders], required: false, seconds: 12),
        SetupStep(id: "automation", title: "Apps it can drive", symbol: "square.stack.3d.up.fill",
                  blurb: "macOS asks once per app before \(agentName) can send messages or read mail and notes. Open the app first, or skip and macOS asks the first time you use it.",
                  enables: ["Send a message", "Read and draft mail", "Notes and calendar actions"], privacy: "One grant per app, revocable in System Settings.",
                  kind: .permissions, rows: AutomationTarget.allCases.map { .automation($0) }, required: false, seconds: 0),
        SetupStep(id: "files", title: "Your files", symbol: "folder.fill",
                  blurb: "Full Disk Access lets \(agentName) build a local index of your files, Messages and Safari data.",
                  enables: ["Find any file by what it says", "Search your messages locally"], privacy: "The index stays on this Mac. A narrower option: skip this and macOS asks per folder when first used.",
                  kind: .permissions, rows: [.fullDisk], required: false, seconds: 0),
        SetupStep(id: "finish", title: "Finishing touches", symbol: "bell.fill",
                  blurb: "Be there when you need \(agentName).",
                  enables: ["Alerts when a background task finishes", "Starts at login so the wake phrase always works"], privacy: nil,
                  kind: .permissions, rows: [.notifications, .loginItem], required: false, seconds: 8),
        SetupStep(id: "screen", title: "Screen Recording", symbol: "rectangle.dashed",
                  blurb: "So \(agentName) can read what is on your screen when you ask.",
                  enables: ["What is on my screen", "Reading text in any window"], privacy: "Captured only when you ask, from this app's own request. macOS may ask to reopen \(agentName) after you allow it.",
                  kind: .permissions, rows: [.screenRecording], required: false, seconds: 15),
        SetupStep(id: "test", title: "Say \u{201C}\(wakePhrase)\u{201D}", symbol: "ear.fill",
                  blurb: "A quick check that \(agentName) can hear you.",
                  enables: [], privacy: nil, kind: .test, rows: [], required: false, seconds: 8),
    ]

    /// Steps the typical person spends time on: required ones plus the first grants. The rest are one-tap skips (2 s).
    static func budgetSeconds(skipping skipped: Set<String> = []) -> Int {
        steps.reduce(0) { $0 + (skipped.contains($1.id) ? 2 : $1.seconds) }
    }
}

/// Persisted progress: resumes after a relaunch (Screen Recording, crashes, Finish later).
struct SetupProgress: Codable, Equatable {
    var stepID: String = "welcome"
    var skipped: Set<String> = []
    var completed = false
    var startedAt: Date?
    /// A step whose pane we opened; if the app comes back still not granted, offer a restart.
    var openedSettingsFor: String?

    static let key = "tandem.setup.progress"
    static func load(_ kv: SetupKV) -> SetupProgress {
        guard let s = kv.string(key), let d = s.data(using: .utf8), let p = try? JSONDecoder().decode(SetupProgress.self, from: d) else { return SetupProgress() }
        return p
    }
    func save(_ kv: SetupKV) {
        if let d = try? JSONEncoder().encode(self), let s = String(data: d, encoding: .utf8) { kv.set(s, Self.key) }
    }
}

/// Speech model download / load progress, fed by AppController's `wake.load` callback. Stage based: the library reports stage names,
/// not byte counts, so the bar moves in honest steps instead of faking a smooth percentage.
@MainActor
final class SetupModelStatus: ObservableObject {
    static let shared = SetupModelStatus()
    enum Phase: Equatable { case waiting, loading(String), ready, failed(String) }
    @Published private(set) var phase: Phase = .waiting
    @Published private(set) var fraction: Double = 0

    static func fraction(forStage msg: String) -> Double {
        let m = msg.lowercased()
        if m.contains("voice detector") { return 0.08 }
        if m.contains("wake model") { return 0.2 }
        if m.contains("speech recognition") { return 0.35 }
        if m.contains("voice check") { return 0.92 }
        return 0.05
    }
    func report(_ msg: String) { phase = .loading(msg); fraction = max(fraction, Self.fraction(forStage: msg)) }
    func finish() { phase = .ready; fraction = 1 }
    func fail(_ msg: String) { phase = .failed(msg) }
    var label: String {
        switch phase {
        case .waiting: return "Speech models: waiting for the microphone step"
        case .loading(let m): return m
        case .ready: return "Speech models ready"
        case .failed(let m): return "Models failed: \(m)"
        }
    }
}

@MainActor
final class SetupFlowModel: ObservableObject {
    let steps = SetupFlowCopy.steps
    let checker: PermissionsChecker
    let requester: PermissionRequester
    let secrets: SecretStore
    let kv: SetupKV
    let chooser: ModelChooser

    @Published private(set) var progress: SetupProgress
    @Published private(set) var states: [PermissionKind: PermState] = [:]
    @Published var keyDraft = ""
    @Published var keyMessage: String?
    @Published var keyBusy = false
    @Published private(set) var heardWake = false
    @Published private(set) var elapsed = 0
    @Published private(set) var restartHint = false
    var onClose: () -> Void = {}
    var onRestart: () -> Void = {}
    private var timer: Timer?
    private var activation: NSObjectProtocol?
    private var autoAdvance: DispatchWorkItem?
    var autoAdvanceEnabled = true
    var verifyKey: (String) async -> Bool? = { await SetupFlowModel.verify($0) }

    init(checker: PermissionsChecker, requester: PermissionRequester, secrets: SecretStore, kv: SetupKV, resume: Bool = true, chooser: ModelChooser? = nil) {
        self.chooser = chooser ?? ModelChooser.live(kv: kv)
        self.checker = checker; self.requester = requester; self.secrets = secrets; self.kv = kv
        var p = resume ? SetupProgress.load(kv) : SetupProgress()
        if p.completed { p = SetupProgress() }
        if p.startedAt == nil { p.startedAt = Date() }
        progress = p
        refresh()
    }

    var index: Int { steps.firstIndex { $0.id == progress.stepID } ?? 0 }
    var step: SetupStep { steps[index] }

    // MARK: live status

    func refresh() {
        checker.system.warm()
        // Cheap reads for every step (so the strip stays truthful); Apple Events and Full Disk probes only while their own step shows.
        var kinds = Set<PermissionKind>()
        for r in steps.flatMap(\.rows) {
            switch r {
            case .automation, .fullDisk: if step.rows.contains(r) { kinds.insert(r) }
            default: kinds.insert(r)
            }
        }
        var next = checker.snapshot(Array(kinds))
        for (k, v) in states where next[k] == nil { next[k] = v }
        if next != states { states = next }
        if let hint = progress.openedSettingsFor, hint == step.id, let r = step.rows.first, r == .screenRecording, states[r]?.isGranted == false {
            restartHint = true
        } else if states[.screenRecording]?.isGranted == true { restartHint = false }
        if let start = progress.startedAt { elapsed = Int(Date().timeIntervalSince(start)) }
        scheduleAutoAdvance()
    }

    func startPolling() {
        stopPolling()
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        t.tolerance = 0.3
        RunLoop.main.add(t, forMode: .common)
        timer = t
        activation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }
    func stopPolling() {
        timer?.invalidate(); timer = nil
        if let a = activation { NotificationCenter.default.removeObserver(a); activation = nil }
    }

    func state(_ k: PermissionKind) -> PermState { states[k] ?? .notDetermined }
    func isSatisfied(_ s: SetupStep) -> Bool {
        switch s.kind {
        case .intro: return false
        case .test: return heardWake
        case .models: return chooser.isSettled
        default: return !s.rows.isEmpty && s.rows.allSatisfy { state($0).isGranted }
        }
    }
    /// Segment state for the progress strip.
    func marker(_ i: Int) -> Marker {
        let s = steps[i]
        if i == index { return .current }
        if progress.skipped.contains(s.id) { return .skipped }
        if i < index || isSatisfied(s) { return .done }
        return .todo
    }
    enum Marker { case done, skipped, current, todo }

    // MARK: navigation (progress is saved on every change, so a relaunch resumes here)

    func goto(_ i: Int) {
        autoAdvance?.cancel()
        let c = min(max(0, i), steps.count - 1)
        progress.stepID = steps[c].id
        progress.openedSettingsFor = nil
        restartHint = false
        progress.save(kv)
        refresh()
    }
    func next() { goto(index + 1) }
    func back() { goto(index - 1) }
    func skip() {
        guard !step.required else { return }
        progress.skipped.insert(step.id)
        next()
    }
    func finish() {
        progress.completed = true
        progress.save(kv)
        stopPolling()
        onClose()
    }
    func later() { progress.save(kv); stopPolling(); onClose() }

    /// A satisfied step moves on by itself after a beat, so a re-run with most things granted takes seconds.
    private func scheduleAutoAdvance() {
        autoAdvance?.cancel()
        let s = step
        guard autoAdvanceEnabled, s.kind == .permissions || s.kind == .apiKey, isSatisfied(s), index < steps.count - 1 else { return }
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { if let self, self.step.id == s.id, self.isSatisfied(s) { self.next() } } }
        autoAdvance = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: w)
    }

    // MARK: actions (explicit user presses only)

    func allow(_ kind: PermissionKind) {
        Task { @MainActor in
            await self.performAllow(kind)
            self.refresh()
        }
    }

    func performAllow(_ kind: PermissionKind) async {
        let st = state(kind)
        if st == .denied || st == .restricted || st == .stale { openPane(kind); return }
        switch kind {
        case .microphone: if await !requester.requestMicrophone() { openPane(kind) }
        case .accessibility:
            requester.promptAccessibility()
            openPane(kind)
        case .contacts: if await !requester.requestContacts() { openPane(kind) }
        case .calendar: if await !requester.requestCalendar() { openPane(kind) }
        case .reminders: if await !requester.requestReminders() { openPane(kind) }
        case .automation(let t):
            if await requester.requestAutomation(t) != .granted { openPane(kind) }
        case .notifications: if await !requester.requestNotifications() { openPane(kind) }
        case .loginItem:
            if let err = requester.setLoginItem(true) { keyMessage = err; openPane(kind) }
        case .fullDisk: openPane(kind)
        case .screenRecording:
            if st == .notDetermined { checker.notePromptedScreenRecording(); requester.promptScreenRecording() }
            openPane(kind)
        case .apiKey: break
        }
    }

    func openPane(_ kind: PermissionKind) {
        if let u = SetupPane.url(for: kind) { requester.open(u) }
        progress.openedSettingsFor = step.id
        progress.save(kv)
    }

    func toggleLoginItem(_ on: Bool) { _ = requester.setLoginItem(on); refresh() }

    func saveKey() {
        guard let key = DeepSeekKey.clean(keyDraft) else { keyMessage = "That does not look like a DeepSeek key (it starts with sk-)."; return }
        guard secrets.save(key) else { keyMessage = "Could not save to the Keychain."; return }
        keyDraft = ""; keyMessage = nil
        refresh()
        keyBusy = true
        Task { @MainActor in
            let ok = await self.verifyKey(key)
            self.keyBusy = false
            if ok == false { self.keyMessage = "Saved, but DeepSeek rejected it. Check the key." }
        }
    }

    /// nil = could not tell (offline). Only runs after the user presses Save.
    nonisolated static func verify(_ key: String) async -> Bool? {
        var req = URLRequest(url: URL(string: "https://api.deepseek.com/models")!, timeoutInterval: 6)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        guard let (_, resp) = try? await URLSession.shared.data(for: req), let http = resp as? HTTPURLResponse else { return nil }
        if http.statusCode == 401 || http.statusCode == 403 { return false }
        return http.statusCode == 200 ? true : nil
    }

    func heard() { if !heardWake { heardWake = true } }
    func restartApp() { progress.save(kv); onRestart() }
}
