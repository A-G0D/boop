import Foundation

/// A short emotional override for the mascot, layered on top of the mood the app derives from its phase.
/// The model (DeepSeek) names cues in its reply; `AppState.cue(named:seconds:)` parses and plays them.
/// Unknown names are ignored. A newer cue replaces an older one; sticky cues (sleepy, drowsy) hold until the phase changes.
enum MascotCue: String, CaseIterable, Sendable {
    case happy, proud, celebrating, laughing, excited, love
    case curious, surprised, startled, confused
    case sorry, sad, shy, bored, annoyed, focused
    case thinking, working, searching, reading, typing
    case nodding, shaking, shrug, wink, whisper
    case impatient, hush, drowsy, sleepy
    case waking, listening, interrupted

    static let all: [MascotCue] = allCases

    /// The cues offered to the model (the app-driven ones like waking/listening/interrupted are left out).
    static let promptable: [MascotCue] = allCases.filter { ![.waking, .listening, .interrupted].contains($0) }

    /// For the model's system prompt (<= 90 words).
    static let promptList: String =
        "Your mascot (a small white rabbit-like pebble) can react for about two seconds when you name a cue. Cues: "
        + promptable.map(\.rawValue).joined(separator: ", ")
        + ". Use one or two per reply where the feeling is real (happy when something worked, sorry for a mistake, curious at a question, nodding to agree); never every sentence."

    /// Default play time in seconds; sticky cues hold until the app's phase changes.
    var seconds: Double {
        switch self {
        case .wink, .startled, .hush: return 1.1
        case .nodding, .shaking, .surprised, .interrupted, .waking: return 1.4
        case .happy, .proud, .curious, .shrug, .annoyed, .whisper, .shy, .love: return 1.9
        case .celebrating, .laughing, .excited, .confused, .sorry: return 2.2
        case .sad, .bored, .focused, .impatient: return 2.4
        case .thinking, .working, .searching, .reading, .typing, .listening: return 2.6
        case .drowsy, .sleepy: return 3.0
        }
    }
    var sticky: Bool { self == .sleepy || self == .drowsy }

    /// Case-insensitive; accepts the names above plus aliases, plurals, -ing forms and punctuation ("cheer", "hmm", "oops", "thumbs-up").
    init?(name: String) {
        let key = String(name.lowercased().unicodeScalars.filter { CharacterSet.lowercaseLetters.contains($0) }.map(Character.init))
        guard !key.isEmpty else { return nil }
        if let c = Self.lookup(key) { self = c; return }
        // light stemming: plurals and verb forms
        for suffix in ["es", "s", "ing", "ed", "ly"] where key.hasSuffix(suffix) && key.count > suffix.count + 2 {
            let stem = String(key.dropLast(suffix.count))
            if let c = Self.lookup(stem) ?? Self.lookup(stem + "e") { self = c; return }
        }
        return nil
    }

    private static func lookup(_ key: String) -> MascotCue? { MascotCue(rawValue: key) ?? aliases[key] }

    /// Synonyms the model (or a person) might use. Keys are lowercase letters only.
    static let aliases: [String: MascotCue] = {
        let table: [MascotCue: [String]] = [
            .happy: ["joy", "joyful", "glad", "pleased", "smile", "smiling", "success", "done", "yay", "good", "great", "cheerful", "content", "thumbsup", "nice"],
            .proud: ["pride", "accomplished", "smug", "naileit", "nailedit", "confident", "satisfied"],
            .celebrating: ["celebrate", "celebration", "cheer", "cheering", "party", "hooray", "hurray", "woohoo", "victory", "win", "tada", "congrats", "congratulations"],
            .laughing: ["laugh", "lol", "haha", "hahaha", "amused", "funny", "giggle", "chuckle", "hehe", "lmao"],
            .excited: ["excite", "eager", "thrilled", "hyped", "pumped", "stoked", "bouncy"],
            .love: ["thanks", "thank", "thankyou", "thankful", "grateful", "heart", "adore", "aww", "appreciate", "appreciative", "warm", "affection"],
            .curious: ["hmm", "hm", "hmmm", "intrigued", "interested", "wonder", "wondering", "inquisitive", "tilt"],
            .surprised: ["wow", "whoa", "woah", "omg", "shocked", "amazed", "gasp", "surprise", "astonished"],
            .startled: ["alert", "jump", "jumpy", "spooked", "eek", "yikes", "flinch"],
            .confused: ["huh", "puzzled", "unsure", "lost", "perplexed", "question", "baffled", "what"],
            .sorry: ["oops", "apologize", "apologise", "apology", "apologies", "apologetic", "mybad", "whoops", "regret", "sheepish", "uhoh"],
            .sad: ["unhappy", "disappointed", "disappointment", "down", "sigh", "bummed", "blue", "sorrow", "upset"],
            .shy: ["embarrassed", "bashful", "blush", "blushing", "flustered", "timid", "awkward"],
            .bored: ["meh", "boring", "uninterested", "dull"],
            .annoyed: ["irritated", "grumpy", "ugh", "hmph", "miffed", "frustrated", "exasperated"],
            .focused: ["focus", "concentrate", "concentrating", "intense", "serious", "locked", "lockedin"],
            .thinking: ["think", "ponder", "pondering", "consider", "considering", "thought", "thoughtful", "mull"],
            .working: ["busy", "determined", "effort", "grind", "hardwork", "crunching", "processing", "stillworking", "work", "toil"],
            .searching: ["search", "look", "looking", "lookup", "scan", "scanning", "find", "finding", "hunt", "browse", "explore", "seek"],
            .reading: ["read", "study", "skim", "review", "reviewing", "lookingover"],
            .typing: ["type", "code", "coding", "write", "writing", "program", "programming", "editing", "build", "building"],
            .nodding: ["nod", "yes", "agree", "agreed", "ok", "okay", "sure", "yep", "yeah", "affirmative", "uhhuh", "right", "gotit"],
            .shaking: ["shake", "shakehead", "headshake", "no", "nope", "disagree", "nah", "deny"],
            .shrug: ["shrugging", "dunno", "idk", "whatever", "unclear", "canttell", "maybe", "unknown"],
            .wink: ["winking", "kidding", "joking", "joke", "playful", "cheeky", "tease"],
            .whisper: ["quiet", "secret", "softly", "psst", "shh", "shhh", "murmur", "hushed"],
            .impatient: ["waiting", "wait", "restless", "fidget", "fidgety", "antsy", "tapping"],
            .hush: ["stop", "freeze", "still", "silence", "halt", "pause"],
            .drowsy: ["tired", "yawn", "yawning", "exhausted", "weary", "sleepyagain", "drained"],
            .sleepy: ["sleep", "sleeping", "asleep", "rest", "nap", "zz", "zzz", "doze", "dozing"],
            .waking: ["wake", "wakeup", "awake", "hello", "hi", "hey", "greet", "greeting", "morning"],
            .listening: ["listen", "attentive", "hearing", "ears", "allears"],
            .interrupted: ["interrupt", "cutoff", "bargein"],
        ]
        var out: [String: MascotCue] = [:]
        for (cue, words) in table { for w in words { out[w] = cue } }
        return out
    }()
}

/// The cues playing right now. Plain value type so the merge rules are testable without a UI.
struct MascotCueState: Equatable {
    struct Slot: Equatable {
        var cue: MascotCue
        var start: Double
        var until: Double
        var fromModel: Bool
    }
    private(set) var current: Slot?
    private(set) var sticky: Slot?
    /// Bumped on every accepted push; the rig restarts the cue's entry motion when it changes.
    private(set) var serial = 0

    /// Returns false when the cue was dropped (an automatic beat never interrupts a cue the model asked for).
    @discardableResult
    mutating func push(_ cue: MascotCue, now: Double, seconds: Double? = nil, fromModel: Bool = true) -> Bool {
        if cue.sticky && seconds == nil {
            if !fromModel, sticky != nil { return false }
            sticky = Slot(cue: cue, start: now, until: .infinity, fromModel: fromModel)
            current = nil
            serial += 1
            return true
        }
        let dur = min(30, max(0.3, seconds ?? cue.seconds))
        if let c = current, now < c.until {
            if c.cue == cue {                       // the same cue again: keep it going, no restart jitter
                current?.until = max(c.until, now + dur)
                current?.fromModel = c.fromModel || fromModel
                return true
            }
            if c.fromModel && !fromModel { return false }
        }
        current = Slot(cue: cue, start: now, until: now + dur, fromModel: fromModel)
        serial += 1
        return true
    }

    /// The app's phase changed: sticky cues end; when the user starts talking every cue yields to listening.
    mutating func phaseChanged(now: Double, toListening: Bool) {
        if sticky != nil { sticky = nil; serial += 1 }
        if toListening, let c = current, now - c.start > 0.25 { current = nil; serial += 1 }
    }

    mutating func clear() { current = nil; sticky = nil; serial += 1 }

    func active(now: Double) -> Slot? {
        if let c = current, now < c.until { return c }
        return sticky
    }
}
