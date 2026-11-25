import Foundation

/// What the mascot can read from the app on each frame.
struct MascotInput: Equatable {
    var phase: AppState.Phase = .hidden
    var transcriptEmpty = true
    var speaking = false
    var level: Float = 0          // mic 0..1
    var speakLevel: Float = 0     // Tandem's voice 0..1
    var activity = ""
    var interrupted = false       // unheardNote is set (the user spoke over Tandem)
}

/// The kind of work the agent's activity line describes (a cheap keyword heuristic).
enum MascotActivity: CaseIterable {
    case none, thinking, searching, reading, typing, working, failed

    static func classify(_ text: String) -> MascotActivity {
        let s = text.lowercased()
        if s.isEmpty { return .none }
        func has(_ words: [String]) -> Bool { words.contains { s.contains($0) } }
        if has(["fail", "error", "couldn", "can't", "cannot", "unable", "timed out", "timeout", "no answer", "went wrong"]) { return .failed }
        if has(["search", "looking", "look up", "find", "graph", "web", "browse", "google", "lookup", "query"]) { return .searching }
        if has(["read", "open", "screen", "ocr", "view", "file", "page", "screenshot", "notes", "history"]) { return .reading }
        if has(["writ", "edit", "typ", "code", "run", "build", "command", "terminal", "shell", "install", "creat", "sav"]) { return .typing }
        if has(["think", "asking", "deepseek", "consider", "plan"]) { return .thinking }
        return .working
    }
}

/// App moments that get an automatic reaction beat.
enum MascotBeat: String, CaseIterable {
    case wake, userFinished, replyStarted, replyFinished, failure, longWait, bargeIn, stopWord, toolSuccess, notHeard
}

/// The single, tunable place that maps app state to the mascot. Everything here is data or a pure function.
enum MascotChoreography {
    // MARK: tunables
    static let longWaitAfter: Double = 8          // seconds of thinking before the impatient shuffle
    static let determinedAfter: Double = 12       // then it settles into "still working"
    static let hearingLevel: Float = 0.10         // mic level that counts as the user speaking

    /// Reaction beats: which cue plays, for how long. nil = handled by the next mood's own entry motion.
    static let beats: [MascotBeat: (cue: MascotCue, seconds: Double)?] = [
        .wake: (.waking, 1.0),                 // ears snap up, a small hop
        .userFinished: (.nodding, 0.8),        // one small "got it" nod
        .replyStarted: nil,                    // the speaking pose opens with a mouth pop
        .replyFinished: (.proud, 1.3),         // settle into a content smile
        .failure: (.shrug, 1.5),               // shrug, then the sad base pose while the error stands
        .longWait: (.impatient, 2.0),          // shifting weight after 8 s
        .bargeIn: (.interrupted, 1.3),         // flinch, then lean back and listen
        .stopWord: (.hush, 0.9),               // quick still pose
        .toolSuccess: (.happy, 1.0),           // a hop when a tool finished and the answer starts
        .notHeard: (.shrug, 1.2),
    ]

    /// Base mood for every app state (total: every phase x activity x speaking x heard combination maps to a mood).
    static func base(phase: AppState.Phase, activity: MascotActivity, speaking: Bool, transcriptEmpty: Bool,
                     micLevel: Float, thinkingFor: Double) -> MascotMood {
        if speaking { return .speaking }
        switch phase {
        case .hidden: return .sleepy
        case .listening:
            return (micLevel > hearingLevel || !transcriptEmpty) ? .hearing : .listening
        case .thinking:
            switch activity {
            case .failed: return .sad
            case .searching: return .searching
            case .reading: return .reading
            case .typing: return .typing
            case .working: return .working
            case .none, .thinking: return thinkingFor > determinedAfter ? .working : .thinking
            }
        case .replying: return activity == .failed ? .sad : .awake
        case .notHeard: return .confused
        }
    }
}

/// Watches the app input frame by frame, fires reaction beats and resolves the final mood.
/// Priority: a cue the model asked for > an automatic beat > the base mood.
struct MascotDirector {
    private var prev: MascotInput?
    private var prevActivity: MascotActivity = .none
    private var sawTool = false
    private var thinkingSince: Double = 0
    private var longWaitFired = false
    private(set) var beats = MascotCueState()
    private(set) var lastBeat: MascotBeat?

    mutating func fire(_ beat: MascotBeat, now: Double) {
        guard let spec = MascotChoreography.beats[beat] ?? nil else { lastBeat = beat; return }
        if beats.push(spec.cue, now: now, seconds: spec.seconds, fromModel: false) { lastBeat = beat }
    }

    /// Returns the mood to show, the cue slot driving it (if any) and the serial used to restart entry motion.
    mutating func update(_ i: MascotInput, model: MascotCueState, now: Double) -> (mood: MascotMood, cue: MascotCueState.Slot?) {
        let act = MascotActivity.classify(i.activity)
        if let p = prev {
            if p.phase != i.phase {
                beats.phaseChanged(now: now, toListening: i.phase == .listening)
                if p.phase == .hidden && i.phase == .listening { fire(.wake, now: now) }
                if p.phase == .listening && i.phase == .thinking { fire(.userFinished, now: now) }
                if i.phase == .notHeard { fire(.notHeard, now: now) }
                if p.phase == .thinking && i.phase == .replying && sawTool && act != .failed { fire(.toolSuccess, now: now) }
            }
            if !p.speaking && i.speaking { fire(.replyStarted, now: now) }
            if p.speaking && !i.speaking {
                if i.phase == .replying { fire(.replyFinished, now: now) }
                else if i.phase == .hidden { fire(.stopWord, now: now) }
            }
            if !p.interrupted && i.interrupted { fire(.bargeIn, now: now) }
            if act == .failed && prevActivity != .failed { fire(.failure, now: now) }
            if i.phase == .thinking, [.searching, .reading, .typing, .working].contains(prevActivity),
               act == .none || act == .thinking { fire(.toolSuccess, now: now) }
        }
        if i.phase == .thinking {
            if prev?.phase != .thinking { thinkingSince = now; longWaitFired = false; sawTool = false }
            if [.searching, .reading, .typing, .working].contains(act) { sawTool = true }
            if !longWaitFired && now - thinkingSince > MascotChoreography.longWaitAfter {
                longWaitFired = true; fire(.longWait, now: now)
            }
        }
        prev = i
        prevActivity = act
        let thinkingFor = i.phase == .thinking ? now - thinkingSince : 0
        let base = MascotChoreography.base(phase: i.phase, activity: act, speaking: i.speaking, transcriptEmpty: i.transcriptEmpty,
                                           micLevel: i.level, thinkingFor: thinkingFor)
        if let m = model.active(now: now) { return (m.cue.mood, m) }
        if let b = beats.active(now: now) {
            // the user talking or Tandem speaking outranks a leftover automatic beat, except the ones made for those moments
            if base == .speaking { return (base, nil) }
            return (b.cue.mood, b)
        }
        return (base, nil)
    }
}

extension MascotCue {
    var mood: MascotMood { MascotMood(rawValue: rawValue) ?? .awake }
}
