import Foundation

/// What kind of turn the user just took, for picking an acknowledgement (no model call; < 1 ms).
enum DialogueAct: String, CaseIterable {
    case lookup                 // needs the user's data, the machine, the web: work is coming
    case command                // do or change something
    case question               // general question, advice, explanation
    case goodNews = "good_news"
    case badNews = "bad_news"   // a problem, a complaint, frustration
    case thanks, greeting
    case correction             // "no, I meant ...", "actually make it ..."
    case chat                   // small talk, remarks

    /// Acts that get no acknowledgement: the reply is short and fast, an "okay" first would only slow it down.
    var silent: Bool { self == .thanks || self == .greeting || self == .chat }
}

/// Rule-based dialogue-act detector. The fast layer's draft (DeepSeek, written while the user talked) refines it when present.
enum DialogueActDetector {
    private static let complaint = ["broke", "broken", "failed", "fails", "failing", "crash", "crashed", "crashing", "error", "not working",
                                    "doesn't work", "isn't working", "won't", "stuck", "so slow", "too slow", "really slow", "keeps dropping",
                                    "keeps crashing", "annoying", "ugh", "damn", "hate", "frustrat", "lost my", "lost all", "died", "dead again",
                                    "driving me crazy", "terrible", "awful", "messed up", "screwed", "nightmare", "again?", "sucks"]
    private static let good = ["finally got", "finally works", "it worked", "it works", "works now", "working now", "all passing", "are passing",
                               "passed", "great news", "good news", "i did it", "we did it", "we won", "i won", "shipped", "nailed", "got the job",
                               "closed the", "it's live", "we launched", "launched", "landed", "got accepted", "i got in", "fixed it", "solved it"]
    private static let thanksWords = ["thank", "thanks", "cheers", "appreciate it", "that was helpful", "that helps", "perfect thanks"]
    private static let greetings = ["hi", "hello", "hey", "good morning", "good afternoon", "good evening", "morning", "yo", "what's up", "whats up",
                                    "how's it going", "hows it going", "how are you", "how are things", "how have you been", "how you doing"]
    private static let correctionLeads = ["no i meant", "no i mean", "i meant", "i mean the", "not that", "no not", "no the", "no, the", "actually make",
                                          "actually change", "actually use", "actually do", "actually i meant", "actually no", "no wait", "wait no",
                                          "sorry i meant", "make it", "change it to", "the other one", "no the other"]
    private static let commandVerbs: Set<String> = ["open", "close", "set", "start", "stop", "run", "create", "make", "add", "remove", "delete",
                                                   "send", "play", "pause", "turn", "switch", "show", "put", "move", "rename", "schedule", "remind",
                                                   "launch", "kill", "restart", "write", "draft", "build", "deploy", "fix", "commit", "push", "pull",
                                                   "clear", "save", "mute", "unmute", "enable", "disable", "install", "update", "notify", "book",
                                                   "cancel", "copy", "paste", "go", "take", "record", "email", "text", "call", "message", "summarize",
                                                   "read", "translate", "rewrite", "retest", "rerun", "merge", "kick", "spin", "bump", "increase", "decrease"]
    private static let politeLeads = ["can you", "could you", "would you", "will you", "please", "i need you to", "i want you to", "go ahead and",
                                      "i'd like you to", "can u", "pls", "tandem"]
    private static let lookupWords = ["calendar", "meeting", "schedule", "email", "inbox", "build", "tests", "test", "project", "repo", "branch",
                                      "commit", "pull request", "disk", "battery", "cpu", "memory", "ram", "wifi", "network", "screen", "notes",
                                      "note", "file", "files", "folder", "downloads", "weather", "forecast", "news", "latest", "price", "stock",
                                      "score", "game last night", "who won", "today's", "tonight", "this weekend", "tomorrow", "yesterday",
                                      "last week", "right now", "currently", "my ", "graph", "job", "jobs", "process", "processes", "usage",
                                      "release", "version", "github", "docs", "eating my", "running", "status"]
    private static let lookupVerbs = ["find", "search", "look up", "lookup", "check", "look for", "look at", "pull up", "show me", "tell me what",
                                      "what did i", "where did i", "where is", "where's", "did i", "have i", "do i have",
                                      "is there", "are there", "what's on", "whats on", "what changed", "who won", "when is", "when's"]
    private static let questionLeads: Set<String> = ["what", "what's", "whats", "why", "how", "how's", "when", "where", "who", "which", "is", "are",
                                                    "can", "could", "should", "would", "does", "do", "did", "will", "was", "were", "explain",
                                                    "tell", "describe", "compare", "whats"]

    static func normalized(_ text: String) -> String {
        var t = " " + text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'") + " "
        for p in [",", ".", "!", ";", ":"] { t = t.replacingOccurrences(of: p, with: " ") }
        while t.contains("  ") { t = t.replacingOccurrences(of: "  ", with: " ") }
        // drop the wake phrase
        for lead in [" hey tandem ", " hi tandem ", " okay tandem ", " tandem "] where t.hasPrefix(lead) { t = " " + t.dropFirst(lead.count) }
        return t
    }

    static func detect(_ text: String, draft: PrefireDraft? = nil) -> DialogueAct {
        let t = normalized(text)
        let words = t.split(separator: " ").map(String.init)
        guard let first = words.first else { return .chat }
        func has(_ list: [String]) -> Bool { list.contains { t.contains(" " + $0) } }
        func starts(_ list: [String]) -> Bool { list.contains { t.hasPrefix(" " + $0 + " ") || t == " " + $0 + " " } }

        if starts(correctionLeads) || (first == "no" && words.count >= 3) { return .correction }
        if words.count <= 8, has(thanksWords), !has(["can you", "could you", "?"]) { return .thanks }
        if words.count <= 7, starts(greetings) {
            // "hey, what's on my calendar" is a lookup with a greeting in front, not a greeting
            let asksSomething = (words.count > 3 && (has(lookupVerbs) || has(lookupWords))) || commandVerbs.contains(words.count > 1 ? words[1] : "")
            if !asksSomething { return .greeting }
        }
        let isQuestionShape = questionLeads.contains(first) || text.hasSuffix("?")
        if has(complaint), !(commandVerbs.contains(first) && !has(["ugh", "again"])) { return .badNews }
        if has(good), !isQuestionShape, !has(complaint) { return .goodNews }

        // commands: an imperative verb first, or after a polite lead ("can you open ...")
        var w = words
        var polite = false
        for lead in politeLeads.sorted(by: { $0.count > $1.count }) {
            let lw = lead.split(separator: " ").map(String.init)
            if w.count > lw.count, Array(w.prefix(lw.count)) == lw { w.removeFirst(lw.count); polite = true; break }
        }
        if let v = w.first, commandVerbs.contains(v) {
            // "check / find / show me / look up" are lookups even in the imperative
            if ["show", "read", "summarize"].contains(v), has(lookupWords) { return .lookup }
            return .command
        }
        if has(lookupVerbs) { return .lookup }
        if let d = draft {      // the draft knows things word cues cannot ("who won last night"; "sqlite or postgres for a project")
            if let a = d.dialogueAct, let act = DialogueAct(rawValue: a) { return act }     // plan schema: the model's own dialogue act
            switch d.intent {
            case "lookup": return .lookup
            case "command": return .command
            case "factual": return .question
            default: break
            }
        }
        if isQuestionShape && has(lookupWords) { return .lookup }
        if isQuestionShape || polite { return .question }
        return .chat
    }
}

/// The pre-rendered acknowledgement bank. Short, varied, never an answer or a claimed result. Entries that match a phrase
/// the voice servers keep on disk (PHRASES in tts_server.py / tts_stream_server.py) use that key and need no render.
enum InterjectionBank {
    static let phrases: [DialogueAct: [String]] = [
        .lookup: ["Let me check.", "Let me look.", "One sec.", "Checking.", "Let me see.", "Let me pull that up.", "One second.",
                  "Looking now.", "Give me a sec.", "Let me find out.", "Okay, let me look.", "Hm, let me check."],
        .command: ["Okay.", "Sure.", "Got it.", "On it.", "Alright.", "Okay, one sec.", "Sure, one sec.", "Mm, okay.", "Right.", "Sure thing."],
        .question: ["Hm.", "Hm, good question.", "Let's see.", "Ooh, okay.", "Hm, let me think.", "Okay, so.", "Mm.", "Right, so."],
        .goodNews: ["Oh, nice.", "Nice!", "Oh, great.", "Oh, that's great.", "Ooh, nice.", "Oh, awesome.", "Love that."],
        .badNews: ["Oh no.", "Ah, that's annoying.", "Ugh, okay.", "Hm, not great.", "Oof.", "Ah, that's frustrating.", "Ah, okay."],
        .correction: ["Ah, got it.", "Oh, right.", "Got it.", "Ah, okay.", "Right, okay.", "Oh, I see."],
    ]
    /// Phrases the voice servers already cache on disk (key -> text).
    static let cachedKeys: [String: String] = ["Checking.": "checking", "Let me check.": "let_me_check", "Let me see.": "let_me_see",
                                                "One sec.": "one_sec", "Okay.": "okay", "Got it.": "got_it", "On it.": "on_it"]
    /// Used when the bank is not rendered yet and the voice cannot generate live (batch engine): the old fixed phrases.
    static let fallback: [DialogueAct: [String]] = [
        .lookup: ["let_me_check", "one_sec", "checking", "let_me_see"], .command: ["okay", "got_it", "on_it"],
        .question: ["let_me_see"], .goodNews: ["okay"], .badNews: ["got_it"], .correction: ["got_it", "okay"],
    ]
    static func key(_ text: String) -> String {
        if let k = cachedKeys[text] { return k }
        let slug = text.lowercased().filter { $0.isLetter || $0 == " " }.split(separator: " ").joined(separator: "_")
        return "ij_" + slug
    }
    static var all: [(act: DialogueAct, text: String)] {
        DialogueAct.allCases.flatMap { a in (phrases[a] ?? []).map { (a, $0) } }
    }
}

/// The voice side LiveInterjection needs (VoiceStream conforms).
protocol InterjectionVoice: AnyObject {
    var ready: Bool { get }
    var isStreamingEngine: Bool { get }
    var isSpeaking: Bool { get }
    func render(key: String, text: String)
    func isRendered(key: String) -> Bool?
    @discardableResult func playRendered(key: String) -> UInt32
    @discardableResult func speak(_ text: String) -> UInt32
    @discardableResult func phrase(_ key: String) -> UInt32
}
extension VoiceStream: InterjectionVoice {}

struct InterjectionPlan: Equatable {
    enum Source: Equatable { case draftAck(String), bank(String), cached(String), live }
    var act: DialogueAct
    var text: String
    var source: Source
}

/// Live, context-aware acknowledgements ("Okay.", "Let me check your calendar.", "Oh, nice.") said in the gap between the end
/// of the user's turn and the first words of the answer, instead of the old fixed "checking / one moment".
///
/// When: `plan` runs when the turn is handed to the agent (so the agent can be told what may be said); `arm` waits `gate`
/// seconds and plays it only if the answer has not started, no prefire sentence is playing and the user is not mid barge-in;
/// `fireNow` plays it at once when the agent starts a tool call (work is clearly coming). At most one per turn, never the
/// same text twice in a row, a probability and a cooldown keep it from becoming a tic. Chit-chat, thanks and greetings get none.
/// What: the dialogue act (rules + the fast layer's draft) picks a bank phrase, pre-rendered in the active voice while idle
/// (0 ms generation); when the draft (DeepSeek, written while the user talked) has a contextual acknowledgement for tool work
/// ("Let me check your calendar.") that was rendered during the user's speech, that is used instead.
@MainActor final class LiveInterjection {
    // tunables
    var enabled: Bool { (UserDefaults.standard.object(forKey: "interjections") as? Bool) ?? true }
    var gate: TimeInterval = 0.25          // the answer gets this long to start before an acknowledgement is said
    var probability: Double = 0.9          // chance an eligible gate-path acknowledgement is said
    var cooldown: TimeInterval = 6         // no gate-path acknowledgement within this long of the previous one
    var recentMemory = 3                   // never repeat one of the last N texts
    var random: () -> Double = { Double.random(in: 0..<1) }
    var now: () -> Date = { Date() }

    private let voice: InterjectionVoice
    var onEvent: ((String) -> Void)?
    private(set) var spokenThisTurn: String?
    private(set) var spokenAt: Date?
    private var planned: InterjectionPlan?
    private var recent: [String] = []
    private var lastFiredAt = Date.distantPast
    private var gateWork: DispatchWorkItem?
    private var turn = 0

    init(voice: InterjectionVoice) { self.voice = voice }

    /// An acknowledgement from the draft is usable: 1-6 words, no question, no number or claimed result.
    nonisolated static func isAcceptableAck(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let w = t.split(separator: " ")
        guard !w.isEmpty, w.count <= 6, !t.contains("?"), !t.contains(where: { $0.isNumber }) else { return false }
        let l = " " + t.lowercased().filter { $0.isLetter || $0 == " " || $0 == "'" } + " "
        for bad in [" done ", " finished ", " found ", " passed ", " failed ", " fixed ", " sent ", " is ", " are ", " was ", " it's ",
                    " yes ", " no ", " correct ", " opened ", " created ", " deleted "] where l.contains(bad) { return false }
        return true
    }
    nonisolated static func normalizeAck(_ text: String) -> String {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let l = t.last, !".!,".contains(l) { t += "." }
        return t
    }

    // MARK: turn

    func resetTurn() {
        gateWork?.cancel(); gateWork = nil
        spokenThisTurn = nil; spokenAt = nil; turn += 1      // `planned` is replaced by the next plan() (the adopted speculation keeps its own)
    }

    /// Choose what may be said for this turn (no audio yet). nil = nothing fits (chit-chat, disabled, voice off).
    func plan(for text: String, draft: PrefireDraft?, ack: PrefireChoice?) -> InterjectionPlan? {
        guard enabled, voice.ready else { planned = nil; return nil }
        let act = DialogueActDetector.detect(text, draft: draft)
        guard !act.silent else { planned = nil; onEvent?("\(act.rawValue): no acknowledgement"); return nil }
        // the draft's own acknowledgement names the work ("Let me check your calendar."): best when tools are coming
        // (for commands only when it announces a look-up: "Opening the project." would pre-empt a confirmation question)
        let lookupish = isLookupish(ack?.text ?? "")
        if let a = ack, act == .lookup || (act == .command && lookupish) || (act != .command && !(draft?.needsTools.isEmpty ?? true)),
           !recent.contains(a.text) {
            planned = InterjectionPlan(act: act, text: a.text, source: .draftAck(a.key))
            return planned
        }
        var options = (InterjectionBank.phrases[act] ?? []).filter { !recent.contains($0) }
        // "Hm, good question." / "let me think" only for questions that sound like they need thought, not for quick trivia
        if act == .question, Turn.words(text).count < 8, draft?.intent != "unclear" {
            options = options.filter { !$0.contains("question") && !$0.contains("think") }
        }
        guard !options.isEmpty else { planned = nil; return nil }
        // prefer phrases already rendered (instant); among them pick at random
        let ready = options.filter { isPlayable(InterjectionBank.key($0)) }
        if let pick = (ready.isEmpty ? nil : ready[Int(random() * Double(ready.count)) % ready.count]) {
            let k = InterjectionBank.key(pick)
            planned = InterjectionPlan(act: act, text: pick, source: InterjectionBank.cachedKeys[pick] != nil ? .cached(k) : .bank(k))
        } else if voice.isStreamingEngine {
            let pick = options[Int(random() * Double(options.count)) % options.count]
            planned = InterjectionPlan(act: act, text: pick, source: .live)          // generated live by the streaming voice
        } else if let keys = InterjectionBank.fallback[act], !keys.isEmpty {
            let texts = Dictionary(uniqueKeysWithValues: InterjectionBank.cachedKeys.map { ($1, $0) })
            let k = keys.filter { !recent.contains(texts[$0] ?? $0) }.first ?? keys[0]
            planned = InterjectionPlan(act: act, text: texts[k] ?? k, source: .cached(k))
        } else { planned = nil }
        return planned
    }

    private func isLookupish(_ t: String) -> Bool {
        let l = t.lowercased()
        return ["check", "look", "find", "search", "pull", "let me see", "one sec"].contains { l.contains($0) }
    }

    private func isPlayable(_ key: String) -> Bool {
        if InterjectionBank.cachedKeys.values.contains(key) { return true }
        return rendered.contains(key) && voice.isRendered(key: key) == true
    }

    var plannedText: String? { planned?.text }

    /// Say the planned acknowledgement after `gate` seconds unless the answer has started (or `blocked` says no).
    func arm(answerStarted: @escaping () -> Bool, blocked: @escaping () -> Bool, headStart: TimeInterval = 0) {
        gateWork?.cancel()
        guard let p = planned, spokenThisTurn == nil else { return }
        if now().timeIntervalSince(lastFiredAt) < cooldown { onEvent?("cooldown: skipped \"\(p.text)\""); return }
        if random() >= probability { onEvent?("dice: skipped \"\(p.text)\""); return }
        let t = turn
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.turn == t else { return }
            if answerStarted() { self.onEvent?("answer started within \(Int(self.gate * 1000)) ms: no acknowledgement"); return }
            if blocked() { self.onEvent?("blocked: no acknowledgement"); return }
            self.play(p, why: "gate")
        }
        gateWork = w
        // a speculative turn started at the pause has already had `headStart` seconds to produce its first words
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, gate - headStart), execute: w)
    }

    /// A tool call started: work is coming, say it now (once per turn). Prefers a lookup phrase if nothing was planned.
    func fireNow(label: String, blocked: Bool) {
        guard enabled, spokenThisTurn == nil, !blocked, voice.ready else { return }
        gateWork?.cancel()
        var p = planned
        if p == nil || p!.act.silent {
            let act: DialogueAct = .lookup
            let options = (InterjectionBank.phrases[act] ?? []).filter { !recent.contains($0) }
            let screen = label.lowercased().contains("screen")
            let pick = screen ? "Let me look." : (options.first { isPlayable(InterjectionBank.key($0)) } ?? "Let me check.")
            let k = InterjectionBank.key(pick)
            p = InterjectionPlan(act: act, text: pick, source: isPlayable(k) ? (InterjectionBank.cachedKeys[pick] != nil ? .cached(k) : .bank(k))
                                 : (voice.isStreamingEngine ? .live : .cached("let_me_check")))
            if case .cached("let_me_check") = p!.source { p!.text = "Let me check." }
        }
        play(p!, why: "tool \(label)")
    }

    private func play(_ p: InterjectionPlan, why: String) {
        guard spokenThisTurn == nil, voice.ready else { return }
        switch p.source {
        case .draftAck(let k), .bank(let k): voice.playRendered(key: k)
        case .cached(let k): voice.phrase(k)
        case .live: voice.speak(p.text)
        }
        spokenThisTurn = p.text; spokenAt = now(); lastFiredAt = now()
        recent.append(p.text); if recent.count > recentMemory { recent.removeFirst(recent.count - recentMemory) }
        onEvent?("said \"\(p.text)\" (\(p.act.rawValue), \(Self.describe(p.source)), \(why))")
    }

    nonisolated static func describe(_ s: InterjectionPlan.Source) -> String {
        switch s {
        case .draftAck: return "draft ack, pre-rendered"
        case .bank: return "bank, pre-rendered"
        case .cached(let k): return "cached phrase \(k)"
        case .live: return "live voice"
        }
    }

    func cancel() { gateWork?.cancel(); gateWork = nil }

    // MARK: bank pre-rendering (background, one phrase at a time, only while Tandem is idle)

    private(set) var rendered: Set<String> = []
    private var renderQueue: [(key: String, text: String)] = []
    private var renderInFlight: (key: String, since: Date)?
    private var renderTimer: Timer?
    private var wasReady = false

    /// Starts rendering the bank into the voice cache whenever `idle()` is true. Re-renders after a voice restart.
    func startPrerender(idle: @escaping () -> Bool) {
        renderTimer?.invalidate()
        renderTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.prerenderStep(idle: idle) }
        }
    }

    func prerenderStep(idle: () -> Bool) {
        let ready = voice.ready
        defer { wasReady = ready }
        guard enabled else { return }
        if ready, !wasReady {             // (re)started voice server: its in-memory cache is empty
            rendered = []; renderInFlight = nil
            renderQueue = InterjectionBank.all.map { (InterjectionBank.key($0.text), $0.text) }
                .filter { !InterjectionBank.cachedKeys.values.contains($0.0) }
            var seen = Set<String>(); renderQueue = renderQueue.filter { seen.insert($0.key).inserted }
        }
        guard ready else { return }
        if let f = renderInFlight {
            if voice.isRendered(key: f.key) == true { rendered.insert(f.key); renderInFlight = nil }
            else if Date().timeIntervalSince(f.since) > 8 { renderInFlight = nil; renderQueue.append((f.key, InterjectionBank.all.first { InterjectionBank.key($0.text) == f.key }?.text ?? "")) }
            else { return }
        }
        guard !renderQueue.isEmpty, idle(), !voice.isSpeaking else { return }
        let next = renderQueue.removeFirst()
        guard !next.text.isEmpty else { return }
        voice.render(key: next.key, text: next.text)
        renderInFlight = (next.key, Date())
        if renderQueue.isEmpty { onEvent?("bank: last phrase queued (\(rendered.count + 1) rendered)") }
    }
    var bankProgress: (rendered: Int, total: Int) {
        (rendered.count, Set(InterjectionBank.all.map { InterjectionBank.key($0.text) }).subtracting(InterjectionBank.cachedKeys.values).count)
    }
}

/// User-pause backchannels ("mm-hm" while the user is mid-thought). PROTOTYPE, default OFF (UserDefaults `backchannels`).
/// Fires once per pause when >= `minWords` words came in a continuous run, the transcript does not look finished, and no new
/// word arrived for `pause` seconds. Risks (why it is off): the mic hears it (echo cancellation must remove it or the recognizer
/// appends "mm hmm" to the user's words), the barge-in detector must not count it as Tandem being interrupted, and the end-of-turn
/// timer must not treat it as the user's turn ending.
@MainActor final class BackchannelDetector {
    var enabled: Bool { UserDefaults.standard.bool(forKey: "backchannels") }
    var pause: TimeInterval = 0.6
    var minWords = 6
    var minGap: TimeInterval = 4          // at most one every 4 s
    var onBackchannel: ((String) -> Void)?
    private var lastWords = 0
    private var lastFired = Date.distantPast
    private var work: DispatchWorkItem?
    private var firedForWords = -1
    private var bankIndex = 0
    static let phrases = ["Mm-hm.", "Right.", "Mm.", "Yeah."]

    func reset() { work?.cancel(); work = nil; lastWords = 0; firedForWords = -1 }

    /// Pure rule (testable): should a backchannel fire for this transcript after this much quiet?
    nonisolated static func shouldFire(transcript: String, quiet: TimeInterval, pause: TimeInterval = 0.6, minWords: Int = 6) -> Bool {
        let n = Turn.words(transcript).count
        guard n >= minWords, quiet >= pause else { return false }
        return Turn.assess(transcript).kind != .complete
    }

    /// Partial transcript update while the user is talking.
    func heard(_ transcript: String, now: Date = Date()) {
        guard enabled else { return }
        let n = Turn.words(transcript).count
        guard n != lastWords else { return }
        lastWords = n
        work?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.enabled, self.firedForWords != n, Date().timeIntervalSince(self.lastFired) >= self.minGap,
                  Self.shouldFire(transcript: transcript, quiet: self.pause, pause: self.pause, minWords: self.minWords) else { return }
            self.firedForWords = n; self.lastFired = Date()
            let p = Self.phrases[self.bankIndex % Self.phrases.count]; self.bankIndex += 1
            self.onBackchannel?(p)
        }
        work = w
        DispatchQueue.main.asyncAfter(deadline: .now() + pause, execute: w)
    }
}
