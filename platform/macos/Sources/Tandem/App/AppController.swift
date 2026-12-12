import SwiftUI
import AppKit
import AVFoundation

/// Tiny lock-protected box so the audio thread can read the current mode.
final class Locked<T> {
    private var value: T
    private let lock = NSLock()
    init(_ v: T) { value = v }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
}

enum Mode { case loading, idle, listening, thinking, enrolling }

@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    let state = AppState()
    let mic = MicCapture()
    nonisolated let wake = WakeEngine()
    let enrollment = EnrollmentWindowController()
    lazy var overlay = OverlayController(state: state)

    var statusItem: NSStatusItem!
    var statusMenu: NSMenu!
    var summoned = false
    nonisolated let mode = Locked<Mode>(.loading)
    nonisolated let latestLevel = Locked<Float>(0)
    var tick: Timer?
    var wakeStartedAt = Date()
    var lastTextAt: Date?
    var smoothLevel: Float = 0
    var ignoredCount = 0
    var finishing = false
    let legacyAgent = AgentSession()
    /// The active chat's agent: with the voice router on every chat has its own warm session (AgentPool), otherwise the single legacy one.
    var agent: AgentSession {
        guard VoiceRouter.enabled else { return legacyAgent }
        let s = agentPool.session(for: state.chat.current.id, sessionID: state.chat.sessionID)
        activeAgent.set(ObjectIdentifier(s))
        return s
    }
    lazy var agentPool = AgentPool { [unowned self] id in self.makeAgent(chatID: id) }
    nonisolated let activeAgent = Locked<ObjectIdentifier?>(nil)   // events of a session that is no longer the active chat's are dropped
    var brain = RouterBrain()                  // voice router state (flag voiceRouter, default off): checks, click override, confirmations
    let routerHelper = RouterHelper()
    lazy var briefs = BriefStore()
    var routeBypass: String?                   // this text was already routed: finish() must not route it again
    var dismissWork: DispatchWorkItem?
    let voice = VoiceStream()
    var speakReplies = UserDefaults.standard.object(forKey: "speakReplies") as? Bool ?? true
    var spoken = SpokenStream()
    var replyText = ""
    var fillerSpoken = false
    var fillerWork: DispatchWorkItem?
    var quickFillerWork: DispatchWorkItem?
    var lastFiller = ""
    var followUpDeadline = Date.distantPast
    var judgeGeneration = 0
    var pendingUnheardNote = ""
    var bargedIn = false
    let bus = ControlBus()
    lazy var prefire: PrefireManager = { let m = PrefireManager(voice: voice); if PrivacyGate.enabled { m.privacyGuard = PrivacyGuard() }; return m }()
    var usedPrefire = false
    lazy var interject = LiveInterjection(voice: voice)     // live acknowledgements between the user's turn and the answer
    let backchannel = BackchannelDetector()                 // "mm-hm" at user pauses (prototype, UserDefaults `backchannels`, off)
    var specSnapshot: PrefireSnapshot?                      // what the fast layer had when the speculative turn started
    var followUpSnapshot: (phase: AppState.Phase, reply: String, query: String, activity: String)?
    var pendingVoiceSample = false
    var agentDone = true { didSet { state.turnRunning = !agentDone; state.workHeld = holdingAgent && !agentDone } }
    // follow-ups during active work (AppController+FollowUp.swift)
    var followUps = FollowUpQueue() { didSet { state.queued = followUps.items } }
    var turnLive = false                 // the turn's agent has not been cancelled or finished (agentDone alone cannot tell the two apart)
    var turnSeq = 0                      // bumped by every new or cancelled turn: async steps of an older one stop
    var turnStartedAt = Date.distantPast
    var replySaved = false               // `replyText` is already the last assistant message of the chat
    var ackPlaying = false               // the voice is only saying "Got it." for a queued follow-up, not the answer
    var userSaidAt: Date?                // when the message being sent was really said (a queued one: earlier than now)
    var agentFailed = false
    var listeningAfterWake = true
    var lastSpokeAt = Date.distantPast
    var lifecycle = ChatLifecycle()      // when a conversation starts a new chat
    let turnTrace = TraceBox()           // thinking, tool calls, screenshots of the turn in progress
    var turnChatID: UUID?                // the chat the running turn belongs to (for its agent session id)

    // turn-taking: speculative agent start, held output, interruptions
    enum AgentEvent { case activity(String), delta(String), reply(String, Bool) }
    nonisolated let agentToken = Locked<Int>(0)     // bumped on every ask/cancel: late callbacks of a dead turn are dropped
    var holdingAgent = false { didSet { state.workHeld = holdingAgent && !agentDone } }   // agent output is buffered, not shown or spoken (speculation, or the user is talking)
    var held: [AgentEvent] = []
    struct Spec { let text: String; let startedAt: Date }
    var spec: Spec?                                 // the speculative turn, if one is running
    var specTried = false                           // at most one per utterance
    var earlyJudge: (text: String, task: Task<Bool?, Never>)?   // the directedness judge, started at the pause
    var speculationEnabled = !CommandLine.arguments.contains("--no-spec")
    var resumeText = ""                             // what Tandem had not yet said when it was cut off
    var resumeAt = Date.distantPast
    var quietIgnores = 0                            // consecutive follow-up speech events that were not a message
    var speechEndAt: Date?                          // when the user stopped talking (timeline)
    var firstTokenLogged = false
    var firstSpeakLogged = false
    /// Timeline lines for `--sim`: milliseconds since the user stopped talking.
    var simClock: Date?
    var simSpeechStart: Date?


    // MARK: lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        LeadEngine.applyEnvironment()   // before any helper process starts
        bus.handler = { [weak self] cmd, args in
            guard let self else { return (false, "Tandem is shutting down.") }
            return await self.handleControl(cmd, args)
        }
        bus.start()
        SetupFlow.startIfEnabled()      // TANDEM_SETUP=1 only (default off)
        if !ScreenGrab.hasAccess(), !SetupFlow.isActive, !UserDefaults.standard.bool(forKey: "askedScreenAccess") {
            UserDefaults.standard.set(true, forKey: "askedScreenAccess")
            ScreenGrab.requestAccess()      // one prompt, so the screen tools can work
        }
        prefire.onEvent = { [weak self] e in
            EventLog.write("prefire: \(e)")
            if let t0 = self?.simSpeechStart, self?.simClock == nil {      // --sim timeline: the fast layer while the user talks
                print(String(format: "speech[%+5d ms]: prefire: %@", Int(Date().timeIntervalSince(t0) * 1000), e)); fflush(stdout)
            }
        }
        if let i = CommandLine.arguments.firstIndex(of: "--sim-draft"), i + 1 < CommandLine.arguments.count,
           let d = CommandLine.arguments[i + 1].data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            prefire.forcedDraft = PrefireDraft(o)       // test hook: a deliberately wrong draft
            EventLog.write("prefire: forced draft \(prefire.forcedDraft?.json ?? "INVALID")")
        }
        if !LeadEngine.isLocal { prefire.start() }      // drafts come from a cloud model
        interject.onEvent = { [weak self] in self?.tl("interjection: \($0)") }
        interject.startPrerender(idle: { [weak self] in
            guard let s = self else { return false }
            return !s.voice.isSpeaking && s.mode.get() != .listening && (s.state.phase == .hidden || s.agentDone)
        })
        backchannel.onBackchannel = { [weak self] p in
            guard let s = self, s.mode.get() == .listening, s.speakReplies, s.voice.ready else { return }
            s.tl("backchannel: \"\(p)\" (prototype)")
            s.voice.speak(p)
        }
        buildMenu()
        tick = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.onTick() }
        }
        wake.onWake = { [weak self] d in Task { @MainActor in self?.handleWake(d) } }
        wake.onBargeIn = { [weak self] hit in Task { @MainActor in self?.handleBargeIn(hit) } }
        wake.onUpdate = { [weak self] u in Task { @MainActor in self?.apply(update: u) } }
        wake.onListenTimeout = { [weak self] in Task { @MainActor in
            guard let self, self.mode.get() == .listening else { return }      // a session the app had already left
            self.giveUp()
        } }
        wake.recoverStranded = true
        wake.onPause = { [weak self] text, a in Task { @MainActor in self?.pauseHeard(text, a) } }
        wake.onResume = { [weak self] in Task { @MainActor in self?.userResumed() } }
        if CommandLine.arguments.contains("--fixed-end") { wake.adaptiveTurn = false }
        state.onSubmitTyped = { [weak self] t in self?.submitTyped(t) }
        state.onEscape = { [weak self] in
            guard let self else { return }
            // Esc on the pill: first stop what is going on, then (pressed again) close it
            let pillOnly = !self.state.chatOpen && !self.state.showChats && !ScreenshotPreview.shared.isOpen
            if pillOnly, self.stopWork() { return }
            self.overlay.escape()
        }
        state.onStopWork = { [weak self] in _ = self?.stopWork() }
        state.onRemoveQueued = { [weak self] id in self?.followUps.remove(id) }
        wire(legacyAgent, chat: nil)
        if VoiceRouter.enabled {
            routerHelper.onEvent = { EventLog.write("router: \($0)") }
            routerHelper.start()
        }
        overlay.onHidden = { [weak self] in self?.lifecycle.pillHidden() }
        overlay.onChatViewOpened = { [weak self] in self?.lifecycle.opened() }   // the open chat is the conversation: new turns append to it
        overlay.onChatViewClosed = { [weak self] in
            guard let self, self.state.phase != .hidden else { return }
            self.scheduleDismiss(after: 6)            // closed into the pill mid-conversation: the pill's normal timers apply again
        }
        state.onDismissPill = { [weak self] in
            guard let self else { return }
            if self.holdingAgent, !self.agentDone { self.ignoreFollowUp() } else { self.dismiss() }   // opened over running work: back to it
        }
        state.onExpand = { [weak self] in self?.overlay.openChat() }
        state.onOpenChat = { [weak self] id in
            guard let self else { return }
            if let id { _ = self.openChat(id) } else { self.startNewChat() }
        }
        voice.onSpeakingChanged = { [weak self] speaking in Task { @MainActor in self?.speakingChanged(speaking) } }
        voice.onLevel = { [weak self] level in Task { @MainActor in self?.state.speakLevel = level } }
        voice.onReady = { [weak self] in
            guard let self, self.pendingVoiceSample else { return }
            self.pendingVoiceSample = false
            self.voice.phrase("sample")
        }
        if !CommandLine.arguments.contains("--no-voice") { voice.start() }
        bg.canAnnounce = { [weak self] in
            guard let s = self else { return false }
            return s.state.phase == .hidden && s.mode.get() == .idle && !s.voice.isSpeaking
        }
        bg.onResult = { [weak self] title, answer in
            guard let s = self else { return }
            EventLog.write("background result: \(title)")
            s.beginConversationIfNeeded()
            s.beginTurn()
            s.state.query = ""; s.state.reply = ""; s.state.activity = "Thinking"
            s.state.phase = .thinking
            s.overlay.phaseChanged()
            s.askAgent("Background result for \"\(title)\": \(answer)\n\nTell the user the key fact in one or two sentences.")
        }
        bg.start()
        jobTimer = Timer.scheduledTimer(withTimeInterval: 6, repeats: true) { [weak self] _ in Task { @MainActor in self?.checkFinishedJobs() } }
        enrollment.model.engine = wake
        enrollment.model.setEnrolling = { [weak self] on in
            self?.mode.set(on ? .enrolling : .idle)
            self?.wake.setSuspended(on)
        }
        Task { await boot() }
    }

    func boot() async {
        if CommandLine.arguments.contains("--no-audio") { setStatus("Demo mode"); return }
        await SetupFlow.gateBoot()      // no-op unless TANDEM_SETUP=1; waits for the setup microphone step
        guard await MicCapture.requestAccess() else {
            setStatus("Microphone access is off")
            return
        }
        do {
            try await wake.load { [weak self] msg in Task { @MainActor in self?.setStatus(msg); SetupModelStatus.shared.report(msg) } }
            SetupModelStatus.shared.finish()
            SetupFlow.modelsLoaded()
        } catch {
            SetupModelStatus.shared.fail(error.localizedDescription)
            setStatus("Could not load models: \(error.localizedDescription)")
            return
        }
        mic.onAudio = { [weak self] samples, rms in self?.routeAudio(samples, rms) }
        if MicCapture.outputIsBuiltInSpeakers() { voice.attach(to: mic.engine) } else { voice.attachOwnEngine() }
        do { try mic.start() } catch { setStatus("Microphone error: \(error.localizedDescription)"); return }
        voice.engineDidStart()
        mode.set(.idle)
        setStatus(wake.hasProfile ? "Listening for \u{201C}hey tandem\u{201D}" : "Listening (not tuned to you yet)")
        if !wake.hasProfile { enrollment.show() }
    }

    // MARK: audio routing (audio thread)

    nonisolated func routeAudio(_ samples: [Float], _ rms: Float) {
        latestLevel.set(rms)
        switch mode.get() {
        case .idle:
            wake.feed(samples, continuing: true)
        case .listening:
            wake.feedListening(samples)
        case .enrolling:
            Task { @MainActor in self.enrollment.model.ingest(samples, level: self.smoothLevel) }
        default: break
        }
    }


    // stored properties declared in sections that moved to extension files (extensions cannot hold them)
    /// Mood cues play when the words before them have been heard (silent replies: at once).
    lazy var cueTimer: CueTimer = {
        let c = CueTimer()
        c.heard = { [weak self] in self?.heardSplit() ?? ("", "") }
        c.token = { [weak self] in self?.agentToken.get() ?? -1 }
        c.fire = { [weak self] name in self?.state.cue(named: name) }
        return c
    }()
    var statusMenuItem: NSMenuItem!
    var lockItem: NSMenuItem!
    var loginItem: NSMenuItem!
    var speakItem: NSMenuItem!
    var chatsMenu = NSMenu()
    var chatsParent: NSMenuItem!
    var jobTimer: Timer?
    let bg = BackgroundResults()
    var voiceItems: [NSMenuItem] = []
    var speedItems: [NSMenuItem] = []
    var leadItems: [NSMenuItem] = []
}

extension AppController: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        loginItem.state = LoginItem.isEnabled ? .on : .off
        refreshChatsMenu()
        lockItem.isEnabled = wake.hasProfile
        lockItem.state = (wake.speakerLock && wake.hasProfile) ? .on : .off
    }
}
