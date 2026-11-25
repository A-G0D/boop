import Foundation

/// Turn-taking logic that needs no audio: is what has been said so far a finished thought, and what does a short
/// utterance mean while Tandem is talking or thinking (stop, hold on, go on, a backchannel)?
enum Turn {
    enum Completeness: String { case complete, incomplete, ambivalent, bare }

    /// How much silence ends the turn, in 32 ms VAD chunks. The old fixed value was 24 (~0.77 s) for everything.
    static let silenceComplete = 13        // ~0.42 s: the sentence is over
    static let silenceAmbivalent = 22      // ~0.70 s: cannot tell
    static let silenceIncomplete = 36      // ~1.15 s: trails off ("and", "the", "um", a list)
    static let silenceBare = 40            // ~1.28 s: only "hey tandem" so far
    static let silenceFixedOld = 24
    static let chunkSeconds = 0.032
    /// Quiet after which the engine looks at the transcript (WakeProcessor.pauseChunks * 32 ms).
    static let pauseMs: UInt64 = 256

    struct Assessment {
        let kind: Completeness
        let reason: String
        var silenceChunks: Int {
            switch kind {
            case .complete: return Turn.silenceComplete
            case .ambivalent: return Turn.silenceAmbivalent
            case .incomplete: return Turn.silenceIncomplete
            case .bare: return Turn.silenceBare
            }
        }
        var silenceSeconds: Double { Double(silenceChunks) * Turn.chunkSeconds }
    }

    // MARK: words

    static func words(_ text: String) -> [String] {
        text.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'") })
            .map(String.init)
    }

    private static let numberWords: Set<String> = [
        "zero", "oh", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve",
        "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty", "thirty", "forty",
        "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand", "million",
    ]
    private static func isNumber(_ w: String) -> Bool { numberWords.contains(w) || (w.first?.isNumber ?? false) }
    private static let operators: Set<String> = ["plus", "minus", "times", "by", "over", "from", "than", "squared", "cubed", "to", "is", "equals", "and"]

    /// A sentence cannot end on these: conjunctions, articles, fillers, possessives, the infinitive "to", subject pronouns.
    private static let hardTail: Set<String> = [
        "and", "but", "or", "so", "because", "cause", "cuz", "if", "then", "than", "as", "while", "although", "though", "since", "plus",
        "um", "uh", "uhm", "umm", "er", "erm", "hmm", "uhh", "ah", "like", "the", "a", "an", "my", "your", "our", "their", "his", "her", "its",
        "to", "of", "i", "i'd", "i'm", "i'll", "i've", "we", "we'd", "we're", "they", "he", "she", "is", "are", "was", "were", "do", "does", "did",
        "can", "could", "will", "would", "should", "has", "have", "had", "be", "been", "not", "no,", "also", "maybe", "actually", "basically",
        "which", "that's", "what's", "whats", "how's", "where's", "who's", "whose", "where", "when", "why", "what", "how", "who",
        "every", "any", "some", "each", "both", "between", "versus", "vs", "until", "till", "during", "through", "around", "whether",
    ]
    private static let fillerTail: Set<String> = [
        "and", "but", "or", "so", "because", "cause", "cuz", "if", "then", "than", "as", "while", "although", "though", "since", "plus",
        "um", "uh", "uhm", "umm", "er", "erm", "hmm", "uhh", "ah", "like", "the", "a", "an", "my", "your", "our", "their", "his", "her", "its", "to", "of", "also",
    ]
    /// Could end a sentence ("what is that for") but usually does not.
    private static let softTail: Set<String> = [
        "for", "about", "with", "from", "into", "on", "in", "at", "by", "you", "that", "this", "it", "up", "out", "off", "over", "after", "before",
        "best", "most", "latest", "next", "last", "new", "other", "same", "only", "all", "any", "more", "less", "many", "much",
    ]
    private static let hardTail2: Set<String> = [
        "can you", "could you", "would you", "will you", "let me", "let's", "tell me", "show me", "give me", "help me", "i want", "i need",
        "i think", "i guess", "i mean", "what about", "how about", "you know", "kind of", "sort of", "going to", "want to", "need to",
        "i would", "do you", "did you", "are you", "is it", "is there", "is that", "is this", "can i", "should i", "what is", "what are",
        "how do", "how does", "how many", "how much", "what time", "what kind", "what type", "one of", "all of", "a lot", "a bit", "a few",
    ]
    private static let openTail2: Set<String> = [
        "tell me", "show me", "give me", "help me", "let me", "let's", "i want", "i need", "i think", "i guess", "i mean", "how about",
        "kind of", "sort of", "going to", "want to", "need to", "i would", "a lot", "a bit", "a few", "one of", "all of", "you know",
    ]
    private static let wh: Set<String> = ["what", "whats", "what's", "how", "why", "when", "where", "who", "which", "whose"]
    private static let aux: Set<String> = ["is", "are", "do", "does", "did", "can", "could", "would", "will", "should", "have", "has", "am", "was", "were"]
    private static let commands: Set<String> = [
        "tell", "show", "give", "check", "open", "close", "run", "start", "stop", "find", "search", "look", "remind", "set", "add", "play",
        "pause", "read", "explain", "summarize", "summarise", "list", "calculate", "convert", "translate", "define", "send", "call", "text",
        "schedule", "remember", "cancel", "restart", "update", "create", "make", "write", "draft", "fix", "debug", "describe", "compare",
        "switch", "turn", "launch", "what's", "whats", "take", "get", "put", "help", "give", "let", "walk", "summarize",
    ]
    /// A whole utterance by itself, when nothing else is coming.
    private static let closers: Set<String> = [
        "yes", "no", "yeah", "yep", "nope", "sure", "thanks", "thank you", "okay", "ok", "stop", "wait", "cancel", "continue", "go on", "go ahead",
        "hold on", "never mind", "nevermind", "that's all", "that is all", "that's it", "perfect", "great", "cool", "nice", "got it", "all right",
        "alright", "please", "do it", "go for it", "sounds good", "exactly", "correct", "right", "thank you so much", "thanks a lot", "that works",
        "keep going", "shut up", "be quiet", "quiet", "enough", "hold up", "one second", "one sec", "hang on", "good", "fine", "awesome",
    ]

    // MARK: end of turn

    /// Is `text` (the transcript so far, wake phrase already removed) a finished thought? Local, instant.
    static func assess(_ text: String) -> Assessment {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let w = words(raw)
        guard !w.isEmpty else { return Assessment(kind: .bare, reason: "no words") }
        let last = w[w.count - 1]
        let lastChar = raw.last!
        let norm = w.joined(separator: " ")

        if closers.contains(norm) { return Assessment(kind: .complete, reason: "closer") }
        if w.count == 1, hardTail.contains(last) { return Assessment(kind: .incomplete, reason: "lone filler or function word") }
        if "…-—:;,".contains(lastChar) || raw.hasSuffix("...") { return Assessment(kind: .incomplete, reason: "trailing punctuation") }
        // verb + object tails that can never end a sentence, whatever punctuation the recognizer guessed ("Can you tell me?")
        if w.count >= 2, openTail2.contains(w[w.count - 2] + " " + last) { return Assessment(kind: .incomplete, reason: "ends on '\(w[w.count - 2]) \(last)'") }
        if lastChar == "?", !Set(["and", "but", "or", "so", "um", "uh", "the", "a", "an", "to", "of"]).contains(last) {
            // "Can you?" alone is not a question yet, but "What are you doing?" / "Who are you?" are
            if w.count == 2, hardTail2.contains(norm) { return Assessment(kind: .incomplete, reason: "bare question opener") }
            return Assessment(kind: .complete, reason: "question mark")
        }

        // a number list or a half-said number
        if isNumber(last) {
            let prev = w.count >= 2 ? w[w.count - 2] : ""
            if operators.contains(prev), prev != "and", prev != "to" || w.contains("plus") == false { return Assessment(kind: .complete, reason: "arithmetic ends on a number") }
            if w.count >= 2, isNumber(prev) { return Assessment(kind: .incomplete, reason: "digits being listed") }
            if raw.filter({ $0 == "," }).count >= 1 { return Assessment(kind: .incomplete, reason: "number list") }
        }
        // a full stop settles verbs, pronouns and wh-words ("tell me what it is."), but not conjunctions, articles or fillers
        let settledByStop = (lastChar == "." || lastChar == "!") && w.count >= 3 && !fillerTail.contains(last)
        if hardTail.contains(last), !settledByStop { return Assessment(kind: .incomplete, reason: "ends on '\(last)'") }
        if !settledByStop, w.count >= 2, hardTail2.contains(w[w.count - 2] + " " + last) {
            // "what is that" is whole; "what is" is not. Only the two-word tail itself counts.
            return Assessment(kind: .incomplete, reason: "ends on '\(w[w.count - 2]) \(last)'")
        }
        if w.count >= 3, ["i want to", "i need to", "i would like", "i'd like to", "i'm going to", "how do i", "what do you", "can you tell", "can you please"]
            .contains(w.suffix(3).joined(separator: " ")) { return Assessment(kind: .incomplete, reason: "unfinished request") }

        let terminal = lastChar == "." || lastChar == "?" || lastChar == "!"
        if lastChar == "?" { return Assessment(kind: .complete, reason: "question mark") }
        if softTail.contains(last), !terminal { return Assessment(kind: .ambivalent, reason: "ends on '\(last)'") }
        if terminal {
            if w.count == 1 { return Assessment(kind: .ambivalent, reason: "one word") }
            // a full stop after a very short non-command ("Every second.") may still be the start of something
            if w.count <= 2, !(commands.contains(w[0]) || closers.contains(norm)) { return Assessment(kind: .ambivalent, reason: "short sentence") }
            return Assessment(kind: .complete, reason: "sentence end")
        }
        // no punctuation at all
        // unpunctuated text is often a transcript of a cut: an auxiliary-led question needs more words before it counts as whole
        if w.count >= 3, wh.contains(w[0]) || commands.contains(w[0]) || (aux.contains(w[0]) && w.count >= 5) {
            return Assessment(kind: .complete, reason: "whole question/command")
        }
        if softTail.contains(last) { return Assessment(kind: .ambivalent, reason: "ends on '\(last)'") }
        return Assessment(kind: .ambivalent, reason: "no punctuation")
    }

    // MARK: meaning of a short utterance

    enum Intent: Equatable { case none, stop, hold, resume, backchannel }

    private static let fluff: Set<String> = ["hey", "tandem", "please", "ok", "okay", "just", "now", "oh", "um", "uh", "so", "alright", "all", "right,", "yeah", "tandem,"]
    private static let stopPhrases: Set<String> = [
        "stop", "stop it", "stop that", "stop talking", "stop right there", "shut up", "shut it", "be quiet", "quiet", "enough", "that's enough",
        "that is enough", "never mind", "nevermind", "cancel", "cancel that", "cancel it", "forget it", "forget that", "drop it", "stand down",
        "stop please", "i'm good", "that's okay", "that's ok", "no thanks", "no thank you", "okay stop", "stop stop", "never mind that", "nvm",
    ]
    private static let holdPhrases: Set<String> = [
        "wait", "wait wait", "wait a second", "wait a sec", "wait a minute", "wait a moment", "hold on", "hold on a second", "hold on a sec",
        "hold on a minute", "hold up", "hold it", "one second", "one sec", "one moment", "just a second", "just a sec", "just a moment",
        "hang on", "hang on a second", "hang on a sec", "give me a second", "give me a sec", "give me a moment", "pause", "pause that", "hold",
        "hold on hold on", "wait hold on", "wait one second",
    ]
    private static let resumePhrases: Set<String> = [
        "go on", "go ahead", "continue", "keep going", "carry on", "go on then", "finish", "finish that", "finish what you were saying",
        "keep talking", "resume", "continue please", "you were saying", "what were you saying", "as you were", "sorry go on", "sorry go ahead",
        "continue talking", "go ahead and finish", "okay go on", "go on go on", "keep going please", "continue with that", "please continue",
        "please go on", "yes go on", "yeah go on", "yes continue", "yes go ahead",
    ]
    private static let backchannelWords: Set<String> = [
        "mm", "mmm", "mhm", "mmhmm", "mm-hmm", "mmhm", "uh-huh", "uhhuh", "uh", "huh", "hm", "hmm", "yeah", "yep", "yup", "ok", "okay", "right", "sure",
        "i", "see", "got", "it", "cool", "nice", "ah", "oh", "alright", "true", "exactly", "gotcha", "aha", "ooh", "wow", "interesting", "good",
        "great", "fine", "yes", "indeed", "totally", "absolutely", "okay,", "um", "mm-hm", "m-hm", "hmmm", "mmhmm.",
    ]

    /// Stripped of wake-phrase words and politeness, lower-case, single spaces.
    static func core(_ text: String) -> String {
        var w = words(text)
        while let f = w.first, fluff.contains(f), w.count > 1 { w.removeFirst() }
        while let l = w.last, ["please", "tandem"].contains(l), w.count > 1 { w.removeLast() }
        return w.joined(separator: " ")
    }

    /// What a (short) utterance means for a conversation in progress.
    static func intent(_ text: String) -> Intent {
        let c = core(text)
        guard !c.isEmpty, c.split(separator: " ").count <= 7 else { return .none }
        if stopPhrases.contains(c) { return .stop }
        if holdPhrases.contains(c) { return .hold }
        if resumePhrases.contains(c) { return .resume }
        return .none
    }

    /// "mm", "yeah", "okay", "right", "uh-huh": the listener's noise, not a turn.
    static func isBackchannel(_ text: String) -> Bool {
        let w = words(text).filter { $0 != "tandem" }
        guard !w.isEmpty, w.count <= 5 else { return false }
        guard intent(text) == .none else { return false }
        // The recognizer writes "mm-hmm" as "M M.", "M H M." or "Ah ha": strings made only of m, h, u, a count as a hum
        func hum(_ x: String) -> Bool { x.count <= 4 && x.allSatisfy { "mhua".contains($0) } }
        if w.allSatisfy(hum) { return true }
        if ["god it", "got is", "got it", "got a"].contains(w.joined(separator: " ")) { return true }
        // every word is a backchannel word, and "i see" / "got it" style pairs are the only multi-word shapes
        if w.count == 1 { return backchannelWords.contains(w[0]) }
        let s = w.joined(separator: " ")
        if ["i see", "got it", "uh huh", "mm hmm", "oh okay", "ah okay", "okay cool", "okay right", "yeah yeah", "oh i see", "yeah right", "oh nice",
            "okay okay", "mhm mhm", "right right", "yeah okay", "okay great", "ah i see", "oh cool", "mm yeah", "yeah sure", "oh wow", "hm okay", "okay sure", "sure sure"]
            .contains(s) { return true }
        return false
    }

    // MARK: same request?

    private static let flips: Set<String> = ["on", "off", "up", "down", "not", "no", "don't", "dont", "never", "before", "after", "yes", "stop", "start", "open", "close", "enable", "disable", "increase", "decrease", "more", "less", "first", "last"]

    private static func norm(_ s: String) -> [String] {
        words(s).filter { !["um", "uh", "hey", "tandem", "please", "okay", "ok"].contains($0) }
    }

    /// The final transcript means what the speculated one did: identical, or only a trivial slip / trailing politeness.
    static func sameRequest(_ spec: String, _ final: String) -> Bool {
        let a = norm(spec), b = norm(final)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        if b.count > a.count, Array(b.prefix(a.count)) == a {
            let extra = b.dropFirst(a.count).joined(separator: " ")
            return ["thanks", "thank you", "right now", "for me", "now", "today", "thank you so much", "thanks a lot"].contains(extra)
        }
        // one word substituted, inserted or dropped in a longer request, and not a word that flips the meaning
        guard max(a.count, b.count) >= 5 else { return false }
        let (d, changed) = editOne(a, b)
        guard d <= 1 else { return false }
        return !changed.contains(where: { flips.contains($0) || isNumber($0) })
    }

    /// `partial` is an earlier, shorter reading of `full` (a recognizer result that was already in flight when the pause was read).
    static func isEarlierReading(_ partial: String, of full: String) -> Bool {
        let a = norm(partial), b = norm(full)
        return !a.isEmpty && a.count <= b.count && Array(b.prefix(a.count)) == a
    }

    private static func editOne(_ a: [String], _ b: [String]) -> (Int, [String]) {
        if abs(a.count - b.count) > 1 { return (9, []) }
        var i = 0
        while i < a.count, i < b.count, a[i] == b[i] { i += 1 }
        var ea = a.count, eb = b.count
        while ea > i, eb > i, a[ea - 1] == b[eb - 1] { ea -= 1; eb -= 1 }
        if (ea - i) > 1 || (eb - i) > 1 { return (9, []) }
        return ((ea - i) == 0 && (eb - i) == 0 ? 0 : 1, Array(a[i..<ea]) + Array(b[i..<eb]))
    }

    /// True when the first words of `text` make it a plain answer to a question Tandem might have asked: never speculate on these.
    static func looksLikeConfirmation(_ text: String) -> Bool {
        let w = norm(text)
        guard let f = w.first else { return false }
        return ["yes", "yeah", "yep", "yup", "sure", "confirm", "confirmed", "go", "do", "approved", "approve", "proceed", "no", "nope", "don't"].contains(f) && w.count <= 6
    }
}
