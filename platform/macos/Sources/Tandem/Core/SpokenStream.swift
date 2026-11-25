import Foundation

/// A mood cue found in the reply: play it once `words` spoken words of this reply have been heard.
struct SpokenCue: Equatable {
    var name: String
    var words: Int
}

/// What one delta of the reply turned into.
struct SpokenOut {
    /// Text to append to the on-screen reply: raw markdown (rendered rich by RichText), tags removed, voice-only and hidden text excluded.
    var display = ""
    /// Cleaned pieces for the voice right now (VoiceStream.speak), or running text for VoiceStream.feed when `streaming`.
    var speak: [String] = []
    /// Spoken-only (<say>) text, for the trace ("spoken, not shown").
    var spokenOnly = ""
    /// Hidden notes (<hidden>/<note>), for the trace ("notes").
    var notes = ""
    /// Mood cues, positioned by the number of this reply's spoken words before them.
    var cues: [SpokenCue] = []
    /// The reply started with <think-harder/>.
    var thinkHarder = false
}

/// Per-delta glue for a streamed reply: output channels + sentence chunking + speech cleanup.
///
/// `streaming = true` (a text-streaming voice): `speak` is instead cleaned running text cut only at word boundaries
/// (whitespace kept, a trailing partial word held back until its space arrives) for VoiceStream.feed.
///
/// Speech never contains formatting: code fences, table rows and horizontal rules are dropped, heading/list/quote
/// markers, emphasis markers and backticks are removed, links keep their text, URLs become "a link" and a path is
/// reduced to its file name (SpokenMarkdown). <say> text skips that markdown pass (the model chose those words).
struct SpokenStream {
    private var parser = VoiceTagParser()
    private var chunker = SpeechChunker()
    private var md = SpokenMarkdown()
    private var lastKind: VoiceChannel?
    private var lastSpeakChar: Character = " "
    /// Set before the first feed of a reply; survives reset().
    var streaming = false
    private var words = StreamWords()
    private var wordCount = 0                  // words of this reply that went into the speech path so far
    private var midWord = false

    mutating func reset() {
        parser.reset(); chunker.reset(); md.reset(); lastKind = nil; lastSpeakChar = " "; words.reset(); wordCount = 0; midWord = false
    }

    mutating func feed(_ delta: String) -> SpokenOut {
        handle(parser.feed(delta))
    }

    mutating func flush() -> SpokenOut {
        var r = handle(parser.flush())
        toSpeech(md.flush(), &r.speak)
        if streaming {
            let t = words.flush()
            if !t.isEmpty { r.speak.append(t) }
            if !r.speak.isEmpty { r.speak = [r.speak.joined()] }
            return r
        }
        if let rest = chunker.flush() {
            let t = SpeechChunker.speakable(rest)
            if !t.isEmpty, t.contains(where: { $0.isLetter || $0.isNumber }) { r.speak.append(t) }
        }
        return r
    }

    private mutating func toSpeech(_ text: String, _ speak: inout [String]) {
        guard !text.isEmpty else { return }
        for ch in text {
            if ch.isWhitespace { midWord = false } else if !midWord { midWord = true; wordCount += 1 }
        }
        if streaming { let t = words.feed(text); if !t.isEmpty { speak.append(t) } }
        else { speak += pieces(chunker.feed(text)) }
        if let c = text.last { lastSpeakChar = c }
    }

    private mutating func handle(_ segs: [VoiceSegment]) -> SpokenOut {
        var out = SpokenOut()
        for s in segs {
            if let cue = s.cue {
                toSpeech(md.boundary(), &out.speak)            // the words before the cue are complete
                out.cues.append(SpokenCue(name: cue, words: wordCount))
                continue
            }
            if s.thinkHarder { out.thinkHarder = true; continue }
            let kind = s.channel
            if kind == .hidden { out.notes += s.text; continue }
            // a channel boundary ends the spoken word/sentence so the chunker releases it at once
            if let k = lastKind, k != kind {
                if k == .both { toSpeech(md.boundary(), &out.speak) }
                if k == .both || k == .voice, !lastSpeakChar.isWhitespace { toSpeech(" ", &out.speak) }
            }
            lastKind = kind
            if s.display { out.display += s.text }
            if s.speak {
                if kind == .voice { out.spokenOnly += s.text; toSpeech(s.text, &out.speak) }
                else { toSpeech(md.feed(s.text), &out.speak) }
            }
        }
        if streaming, !out.speak.isEmpty { out.speak = [out.speak.joined()] }
        return out
    }

    private func pieces(_ raw: [String]) -> [String] {
        raw.map { SpeechChunker.speakable($0) }.filter { $0.contains(where: { $0.isLetter || $0.isNumber }) }
    }
}

/// Streaming markdown stripper for the SPOKEN copy of shown-and-spoken text. Line aware: a ``` fence and everything up
/// to its closing fence, table rows ("| a | b |") and horizontal rules are dropped; heading "#", quote ">", bullet and
/// "1." markers at the start of a line are removed. Word aware: emphasis markers and backticks are removed, a markdown
/// link keeps its text, a URL becomes "a link", a path becomes its last component. Line breaks are kept (StreamWords
/// turns a break after a bare word into a short pause). Partial words and undecided line starts are held back.
struct SpokenMarkdown {
    private enum State { case start, text, skip, fence, fenceHeader }
    private var state: State = .start
    private var lineHead = ""       // the start of a line, held until it is clear what kind of line it is
    private var word = ""           // trailing partial word
    private var fenceLine = ""      // the current line inside a fence (to find the closing fence)

    mutating func reset() { self = SpokenMarkdown() }

    mutating func feed(_ s: String) -> String {
        var out = ""
        for ch in s { step(ch, &out) }
        return out
    }

    /// A channel boundary or a cue: release the held word and line start (the fence state is kept).
    mutating func boundary() -> String {
        var out = ""
        if state == .start, !lineHead.isEmpty { decide(force: true, &out) }
        if !word.isEmpty { out += Self.cleanWord(word); word = "" }
        return out
    }

    /// End of the reply.
    mutating func flush() -> String {
        let out = boundary()
        reset()
        return out
    }

    private mutating func step(_ ch: Character, _ out: inout String) {
        switch state {
        case .fenceHeader:
            if ch == "\n" { state = .fence; fenceLine = "" }
        case .fence:
            if ch == "\n" {
                if fenceLine.drop(while: { $0 == " " || $0 == "\t" }).hasPrefix("```") { state = .start; out += "\n" }
                fenceLine = ""
                return
            }
            let t = fenceLine.drop(while: { $0 == " " || $0 == "\t" })
            if t.count >= 3, t.allSatisfy({ $0 == "`" }), ch != "`" {
                // "```" closing, with text after it on the same line
                state = .text; fenceLine = ""
                if ch.isWhitespace { out += " " } else { inline(ch, &out) }
                return
            }
            fenceLine.append(ch)
        case .skip:
            if ch == "\n" { state = .start; out += "\n" }
        case .start:
            if ch == "\n" {
                if lineHead.contains(where: { !$0.isWhitespace }) { decide(force: true, &out) }
                lineHead = ""
                switch state {
                case .text: inline(ch, &out); state = .start
                case .fenceHeader: state = .fence; fenceLine = ""
                default: state = .start; out += "\n"
                }
                return
            }
            lineHead.append(ch)
            decide(force: false, &out)
        case .text:
            inline(ch, &out)
            if ch == "\n" { state = .start }
        }
    }

    private static let dropMarker = try! NSRegularExpression(pattern: #"^(?:#{1,6}|>+|[-*+\u2022]|\d{1,3}[.)])$"#)
    private static let rule = try! NSRegularExpression(pattern: #"^(?:-{3,}|\*{3,}|_{3,})$"#)
    private static func full(_ r: NSRegularExpression, _ s: String) -> Bool { r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }

    /// Classify the held line start once its first token is complete (or `force`).
    private mutating func decide(force: Bool, _ out: inout String) {
        let t = String(lineHead.drop(while: { $0 == " " || $0 == "\t" }))
        if t.isEmpty { if force { lineHead = "" }; return }
        if t.hasPrefix("```") { state = .fenceHeader; lineHead = ""; return }
        if !force, t.allSatisfy({ $0 == "`" }) { return }
        let ended = force || lineHead.last!.isWhitespace
        if !ended, t.count < 8 { return }
        let token = String(t.prefix(while: { !$0.isWhitespace }))
        lineHead = ""
        if token.hasPrefix("|") { state = .skip; return }
        if ended, Self.full(Self.rule, token), t.trimmingCharacters(in: .whitespaces) == token { state = .skip; return }
        state = .text
        if Self.full(Self.dropMarker, token) {
            for c in t.dropFirst(token.count).drop(while: { $0 == " " || $0 == "\t" }) { inline(c, &out) }
            return
        }
        for c in t { inline(c, &out) }
    }

    private mutating func inline(_ ch: Character, _ out: inout String) {
        if ch.isWhitespace { out += Self.cleanWord(word); out.append(ch); word = "" }
        else { word.append(ch) }
    }

    private static let linkTarget = try! NSRegularExpression(pattern: #"\]\([^\s)]*\)?"#)
    private static let url = try! NSRegularExpression(pattern: #"(?i)(?:https?://|www\.)\S+"#)

    /// One whole word (no whitespace) as it should be spoken.
    static func cleanWord(_ w: String) -> String {
        guard !w.isEmpty else { return "" }
        var s = w
        s = linkTarget.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
        s = s.replacingOccurrences(of: "[", with: "")
        // trailing punctuation is kept aside so "now." stays a sentence end
        var tail = ""
        while let c = s.last, ".,;:!?)\"'".contains(c) || c == "*" || c == "_" || c == "`" || c == "~" {
            if ".,;:!?".contains(c) { tail = String(c) + tail }
            s.removeLast()
        }
        while let c = s.first, "*_`~(\"'".contains(c) { s.removeFirst() }
        if url.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil {
            s = url.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "a link")
        } else if s.contains("/"), !s.contains("://") {
            let slashes = s.filter { $0 == "/" }.count
            if s.hasPrefix("~/") || s.hasPrefix("/") || s.hasPrefix("./") || s.hasPrefix("../") || slashes >= 2 {
                s = s.split(separator: "/").last.map(String.init) ?? ""
            }
        }
        s = s.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "~~", with: "").replacingOccurrences(of: "`", with: "")
        return s.isEmpty ? "" : s + tail
    }
}

/// Word-boundary release + speech cleanup for a text-streaming voice. Only complete words (followed by whitespace) are
/// released; markdown markers are removed, links become "a link", list bullets disappear and a line break after a word
/// with no punctuation becomes a comma (a short pause, as a list or heading needs).
struct StreamWords {
    private var pending = ""
    private var lastOut: Character = " "     // last non-space character released (for the line-break rule)
    private var lastSpace = true             // the released text ends in a space (or nothing was released yet)

    mutating func reset() { pending = ""; lastOut = " "; lastSpace = true }

    mutating func feed(_ text: String) -> String {
        pending += text
        guard let cut = pending.lastIndex(where: { $0.isWhitespace }) else { return "" }
        let done = String(pending[...cut])
        pending = String(pending[pending.index(after: cut)...])
        return clean(done)
    }

    /// End of the reply: the held tail (no trailing space needed).
    mutating func flush() -> String {
        let t = pending; pending = ""
        guard !t.isEmpty else { return "" }
        let c = clean(t + " ")
        return c.trimmingCharacters(in: .whitespaces).isEmpty ? "" : c
    }

    private mutating func clean(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "#", with: "")
        t = t.replacingOccurrences(of: #"https?://\S+"#, with: "a link", options: .regularExpression)
        t = t.replacingOccurrences(of: #"(^|\s)[-*•]\s+"#, with: "$1", options: .regularExpression)
        // line breaks: a short pause after a bare word, otherwise just a space
        var out = ""
        var prev = lastOut
        for ch in t {
            if ch == "\n" || ch == "\r" {
                if prev.isLetter || prev.isNumber { out += ","; prev = ","; lastSpace = false }
            }
            if ch.isWhitespace {
                if lastSpace { continue }                 // collapse runs, no leading space
                out.append(" "); lastSpace = true
            } else { out.append(ch); prev = ch; lastSpace = false }
        }
        lastOut = prev
        return out
    }
}
