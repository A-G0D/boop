import Foundation

/// Deterministic last line of defence against AI tells in what Tandem says and shows. The persona prompt
/// (PromptLibrary) asks the model not to produce these; this removes whatever still slips through.
/// Per piece, no state, no model call. Never returns an empty string for a non-empty input.
enum ReplyScrubber {
    // MARK: public

    /// For text that is SPOKEN: scrubs filler openers, narration, generic sign-offs, markdown, em dashes and vocabulary tells.
    static func clean(_ text: String) -> String { scrub(text, spoken: true) }

    /// For text that is only SHOWN (the pill / chat): same, but leaves list structure, backticks and line breaks
    /// alone so code and tables inside <display> survive.
    static func cleanDisplay(_ text: String) -> String { scrub(text, spoken: false) }

    /// True when `text` is filler: an acknowledgement or narration opener, or a generic offer (used to veto prefires).
    static func isFiller(_ text: String) -> Bool {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return false }
        // a spoken self-correction ("Actually, it's Canberra.") is content: judge only what follows the opener
        if let r = correctionOpener.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)), let rr = Range(r.range, in: t) {
            let rest = String(t[rr.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if rest.isEmpty { return false }
            t = rest
        }
        return matches(ackOpener, t) || matches(narrationSentence, firstSentence(t)) || matches(tailOffer, t) || matches(tellAnywhere, t)
    }

    /// "Actually, ...", "Wait, no, ...", "Correction, ...", "Scratch that, ...": the reply correcting what was already said
    /// aloud (a draft sentence). Allowed ONLY as a real correction; the scrubber treats it as content, never as filler.
    static func isCorrectionOpener(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return matches(correctionOpener, t)
    }

    // MARK: patterns

    private static let correctionOpener = re(#"^\s*(?:(?:oh,?\s+|hm+,?\s+)?actually|wait,?\s+no|no,?\s+wait|oh\s+wait|wait|correction|scratch that|sorry,?\s+(?:no|i mean|that'?s wrong)|i mean|no,?\s+sorry|let me correct that|to correct (?:that|myself))\b[\s,.:;!\-–—]*"#)

    private static func re(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: [.caseInsensitive]) }
    private static func matches(_ r: NSRegularExpression, _ s: String) -> Bool {
        r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }
    private static func replace(_ r: NSRegularExpression, _ s: String, _ with: String) -> String {
        r.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: with)
    }

    /// Acknowledgement words at the very start ("Sure, ", "Great question! ", "Okay so ").
    private static let ackOpener = re(#"^\s*(?:(?:sure|surely|certainly|absolutely|definitely|of course|okay|ok|alright|all right|great question|good question|good one|nice one|got it|understood|no problem|no worries|you bet|hmm+|um+|uh+)\b[\s,.!:;\-–—]*(?:(?:so|well|then)\b[\s,]*)?)+"#)

    /// A whole leading sentence that only narrates what is about to happen.
    private static let narrationSentence = re(#"^\s*(?:i'?d be (?:happy|glad|delighted) to|i'?m happy to|happy to|glad to|let me|let'?s|i'?ll|i will|i'?m going to|i am going to|i'?m about to|one moment|one sec(?:ond)?|give me a (?:sec|second|moment|minute)|just a (?:sec|second|moment)|hang on|hold on|bear with me|looking (?:into|at|for)|checking|taking a look|pulling up|working on|on it|i can (?:check|take a look|look)|let me just)\b"#)

    /// Generic sign-offs and offers (concrete "Want me to retest those?" questions are deliberately kept).
    private static let tailOffer = re(#"(?:let me know|feel free|hope (?:this|that|it)(?: helps| is helpful)?|happy to help|glad to help|is there anything else|anything else (?:i can|you)|don'?t hesitate|just (?:ask|say the word)|i'?m here if|if you (?:need|want|have) (?:anything|any(?: other| more)? (?:questions|help))|reach out|here to help|at your service)"#)

    private static let tellAnywhere = re(#"\b(?:as an ai|i hope this helps|great question|good question|i'?d be happy to|delve|tapestry|testament to|in today'?s (?:fast-paced|digital)|it'?s worth noting|it is worth noting|navigate the)\b"#)

    private static let vocab: [(NSRegularExpression, String)] = [
        (re(#"\bdelve(?:s|d)? into\b"#), "dig into"), (re(#"\bin order to\b"#), "to"),
        (re(#"\butili[sz]es\b"#), "uses"), (re(#"\butili[sz]ed\b"#), "used"), (re(#"\butili[sz]ing\b"#), "using"), (re(#"\butili[sz]e\b"#), "use"),
        (re(#"\bleverag(?:e|es|ed|ing)\b"#), "use"), (re(#"\bseamlessly\b"#), "smoothly"), (re(#"\bseamless\b"#), "smooth"),
        (re(#"\brobust\b"#), "solid"), (re(#"\bit(?:'s| is) worth noting that\s*"#), ""), (re(#"\bit(?:'s| is) important to note that\s*"#), ""),
        (re(#"\bI hope this helps[.!]?\s*"#), ""),
    ]

    // MARK: pipeline

    private static func scrub(_ input: String, spoken: Bool) -> String {
        if !spoken {
            // the screen copy keeps its markdown; code (fenced blocks and inline spans) is never touched
            let (masked, code) = maskCode(input)
            let out = scrubText(masked, spoken: false)
            return unmask(out, code)
        }
        return scrubText(input, spoken: true)
    }

    private static let codeSpan = re(#"```[\s\S]*?(?:```|$)|`[^`\n]+`"#)

    /// Replaces code with placeholders that no other pattern can touch.
    static func maskCode(_ t: String) -> (String, [String]) {
        var code: [String] = []
        var out = ""
        var last = t.startIndex
        for m in codeSpan.matches(in: t, range: NSRange(t.startIndex..., in: t)) {
            guard let r = Range(m.range, in: t) else { continue }
            out += t[last..<r.lowerBound]
            out += "\u{E000}\(code.count)\u{E001}"
            code.append(String(t[r]))
            last = r.upperBound
        }
        out += t[last...]
        return (out, code)
    }

    static func unmask(_ t: String, _ code: [String]) -> String {
        var s = t
        for (i, c) in code.enumerated() { s = s.replacingOccurrences(of: "\u{E000}\(i)\u{E001}", with: c) }
        return s
    }

    private static func scrubText(_ input: String, spoken: Bool) -> String {
        var s = input
        if spoken { s = collapseMarkdown(s) }
        s = dashes(s)
        for (r, w) in vocab { s = replace(r, s, w) }
        s = collapseSpaces(s, keepNewlines: !spoken)
        let result = dropEdges(s)
        let out = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return out.isEmpty ? input.trimmingCharacters(in: .whitespacesAndNewlines) : out
    }

    private static func collapseMarkdown(_ t: String) -> String {
        var s = t
        s = replace(re(#"\[([^\]]+)\]\((?:[^)]+)\)"#), s, "$1")                 // links keep their text
        s = replace(re(#"(?m)^\s{0,3}#{1,6}\s*"#), s, "")                        // headings
        s = replace(re(#"(?m)^\s*>\s?"#), s, "")                                // quotes
        s = replace(re(#"(?m)^\s*(?:[-*•]|\d{1,2}[.)])\s+"#), s, "")           // bullets and numbering
        s = replace(re(#"(?m)^\s*[-*_]{3,}\s*$"#), s, "")                       // rules
        s = replace(re(#"\*\*([^*]+)\*\*"#), s, "$1")
        s = replace(re(#"__([^_]+)__"#), s, "$1")
        s = replace(re(#"(?<![\w*])\*([^*\n]+)\*(?![\w*])"#), s, "$1")
        s = replace(re(#"`{1,3}([^`]*)`{1,3}"#), s, "$1")
        s = s.replacingOccurrences(of: "**", with: "")
        return s
    }

    /// Em and en dashes read as breathless asides when spoken: make them commas or full stops.
    private static func dashes(_ t: String) -> String {
        var s = t
        s = replace(re(#"\s*[—–]\s*"#), s, ", ")
        s = replace(re(#",\s*,"#), s, ",")
        s = replace(re(#"([.!?]),\s"#), s, "$1 ")
        return s
    }

    private static func collapseSpaces(_ t: String, keepNewlines: Bool) -> String {
        var s = t
        if keepNewlines {
            s = replace(re(#"[ \t]{2,}"#), s, " ")
        } else {
            s = replace(re(#"\s*\n+\s*"#), s, " ")
            s = replace(re(#"\s{2,}"#), s, " ")
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: sentences

    static func sentences(_ t: String) -> [String] {
        var out: [String] = [], cur = ""
        let chars = Array(t)
        var i = 0
        while i < chars.count {
            cur.append(chars[i])
            if ".!?".contains(chars[i]) {
                var j = i + 1
                while j < chars.count, ".!?\"')".contains(chars[j]) { cur.append(chars[j]); j += 1 }
                if j >= chars.count || chars[j].isWhitespace {
                    while j < chars.count, chars[j].isWhitespace { cur.append(chars[j]); j += 1 }
                    out.append(cur); cur = ""
                }
                i = j; continue
            }
            i += 1
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }
    /// Sentence-level hooks for StreamScrubber.
    static func stripLeadingAck(_ s: String) -> String {
        guard let m = ackOpener.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), let r = Range(m.range, in: s) else { return s }
        let rest = String(s[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.isEmpty ? "" : capitalize(rest) + (s.last?.isWhitespace == true ? " " : "")
    }
    static func isNarrationLead(_ s: String) -> Bool { matches(narrationSentence, s) && wordCount(s) <= 14 && !isCorrectionOpener(s) }
    static func isOffer(_ s: String) -> Bool { matches(tailOffer, s) && wordCount(s) <= 18 }
    static func polish(_ s: String) -> String {
        let (masked, code) = maskCode(s)
        var t = dashes(masked)
        for (r, w) in vocab { t = replace(r, t, w) }
        return unmask(t, code)
    }
    private static func firstSentence(_ t: String) -> String { sentences(t).first ?? t }
    private static func wordCount(_ s: String) -> Int { s.split(whereSeparator: \.isWhitespace).count }

    private static func capitalize(_ s: String) -> String {
        guard let f = s.first else { return s }
        return f.uppercased() + s.dropFirst()
    }

    /// Removes leading acknowledgements / narration and trailing generic offers, keeping at least one real sentence.
    private static func dropEdges(_ t: String) -> String {
        var s = t.trimmingCharacters(in: .whitespacesAndNewlines)
        // 1. acknowledgement words glued to the real start: "Sure, it's two thirty." -> "It's two thirty."
        if let m = ackOpener.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), let r = Range(m.range, in: s) {
            let rest = String(s[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rest.isEmpty { s = capitalize(rest) }
        }
        // 2. narration sentences at the front ("Let me check on that.") while a real answer follows
        var parts = sentences(s)
        while parts.count > 1, matches(narrationSentence, parts[0]), wordCount(parts[0]) <= 14, !isCorrectionOpener(parts[0]) { parts.removeFirst() }
        // a leading acknowledgement sentence that survived ("Great question.") goes too
        while parts.count > 1, matches(ackOpener, parts[0]), wordCount(parts[0]) <= 4 { parts.removeFirst() }
        // 3. generic sign-offs at the end
        while parts.count > 1, let last = parts.last, matches(tailOffer, last), wordCount(last) <= 18 { parts.removeLast() }
        // a tell inside the same sentence as the answer's last clause ("..., hope that helps.")
        var joined = parts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        joined = replace(re(#",?\s*(?:hope (?:this|that) helps|let me know if[^.!?]*|feel free to[^.!?]*)(?=[.!?]?$)"#), joined, "")
        return capitalize(joined)
    }
}


/// Streaming version of the scrubber, used between the agent's text deltas and the controller: it drops a leading
/// acknowledgement / narration sentence and a trailing generic offer, one sentence at a time. Text reaches the
/// controller a sentence at a time (the voice chunks by sentence anyway); offers are held until the next sentence
/// or the end of the message shows whether they were the last thing said.
/// Markdown survives for the rich display: bold markers are kept, a ``` code block passes through verbatim line by line
/// (never polished, never held for a sentence end), and once real content has started a finished line (a list item,
/// a table row) is released at its line break. Leading self-closing tags (<mood .../>, <think-harder/>) and an opening
/// <say>/<both> do not hide an acknowledgement from the opener check.
struct StreamScrubber {
    private var partial = ""
    private var emitted = false
    private var heldLead = ""      // narration / ack sentence held until real content follows
    private var heldOffer = ""     // an offer sentence held until we know it is not the last
    private var streamed = 0       // characters of the opening sentence already released word by word
    private var eagerActive = false
    private var inFence = false    // inside a ``` block: pass through verbatim
    private var fenceHeader = false // still on the fence's opening line ("```swift")
    private var fenceLine = ""     // the undecided start of the current line inside the fence

    mutating func reset() { self = StreamScrubber() }

    private static let leadTags = try! NSRegularExpression(pattern: #"^(?:\s*<(?:mood[^<>\n]{0,48}|think[-_]?harder\s*/?|(?:say|voice|both))\s*>\s*)+"#, options: [.caseInsensitive])

    /// Splits leading tags off a sentence so the opener checks see the words.
    static func splitLeadingTags(_ s: String) -> (tags: String, body: String) {
        guard let m = leadTags.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), let r = Range(m.range, in: s) else { return ("", s) }
        return (String(s[..<r.upperBound]), String(s[r.upperBound...]))
    }

    private static func dashFix(_ s: String) -> String {
        s.replacingOccurrences(of: " \u{2014} ", with: ", ").replacingOccurrences(of: "\u{2014}", with: ", ")
    }

    /// The opening sentence is released word by word once its first four words are clearly real content (not an
    /// acknowledgement, narration or offer): that is what lets a streaming voice start speaking mid-sentence.
    private mutating func eager() -> String {
        guard !partial.isEmpty, !emitted || eagerActive else { return "" }
        if !eagerActive {
            let body = Self.splitLeadingTags(partial).body
            guard body.split(separator: " ").count >= 4 else { return "" }
            guard ReplyScrubber.stripLeadingAck(body) == body,
                  !ReplyScrubber.isNarrationLead(body), !ReplyScrubber.isOffer(body) else { return "" }
        }
        let chars = Array(partial)
        guard let lastSpace = chars.lastIndex(of: " "), lastSpace + 1 > streamed else { return "" }
        let chunk = String(chars[streamed...lastSpace])
        streamed = lastSpace + 1
        eagerActive = true; emitted = true
        return Self.dashFix(chunk)
    }

    /// Index of an opening ``` in `buf`, if any.
    private static func fenceStart(_ buf: String) -> String.Index? { buf.range(of: "```")?.lowerBound }

    mutating func feed(_ delta: String) -> String {
        var out = ""
        var pending = delta
        while true {
            if inFence {
                let (passed, rest) = fenceFeed(pending)
                out += passed
                guard let r = rest else { return out }
                pending = r
                continue
            }
            let buf = partial + pending
            if let f = Self.fenceStart(buf) {
                // everything before the fence is complete text; the fence then streams through untouched
                let before = String(buf[..<f])
                partial = ""
                for s in ReplyScrubber.sentences(before) { out += take(s, final: false) }
                if eagerActive { streamed = 0; eagerActive = false }
                inFence = true; fenceHeader = true; fenceLine = ""
                out += "```"
                pending = String(buf[buf.index(f, offsetBy: 3)...])
                continue
            }
            partial = ""
            out += normal(buf)
            return out
        }
    }

    /// Inside a fence: returns the text to pass through, and the text after the closing fence (nil while still inside).
    private mutating func fenceFeed(_ text: String) -> (String, String?) {
        var out = ""
        let chars = Array(fenceLine + text)
        fenceLine = ""
        var i = 0
        var lineStart = true
        // `fenceLine` only ever holds an undecided line start (spaces and backticks)
        while i < chars.count {
            let ch = chars[i]
            if fenceHeader {
                // the opening line: "```swift\n"; a second ``` on it closes an inline triple-backtick span
                if ch == "\n" { fenceHeader = false; out.append(ch); i += 1; lineStart = true; continue }
                if ch == "`" {
                    var j = i; while j < chars.count, chars[j] == "`" { j += 1 }
                    if j == chars.count { fenceLine = String(chars[i...]); return (out, nil) }
                    if j - i >= 3 { out += String(chars[i..<j]); inFence = false; fenceHeader = false; return (out, String(chars[j...])) }
                    out += String(chars[i..<j]); i = j; continue
                }
                out.append(ch); i += 1; continue
            }
            if lineStart {
                var j = i
                while j < chars.count, chars[j] == " " || chars[j] == "\t" { j += 1 }
                var k = j
                while k < chars.count, chars[k] == "`" { k += 1 }
                if k == chars.count { fenceLine = String(chars[i...]); return (out, nil) }   // undecided: wait
                if k - j >= 3 {                                                            // closing fence
                    out += String(chars[i..<k]); inFence = false
                    var rest = String(chars[k...])
                    if rest.hasPrefix("\n") { out += "\n"; rest.removeFirst() }
                    return (out, rest)
                }
                lineStart = false
                out += String(chars[i..<k]); i = k; continue
            }
            out.append(ch)
            if ch == "\n" { lineStart = true }
            i += 1
        }
        return (out, nil)
    }

    /// Sentence logic for text outside code.
    private mutating func normal(_ buf: String) -> String {
        let all = ReplyScrubber.sentences(buf)
        guard !all.isEmpty else { return "" }
        var complete = all
        // a piece is complete only when it ends in a sentence terminator (plus optional closing quote and spaces)
        func done(_ x: String) -> Bool { let t = x.trimmingCharacters(in: .whitespaces); guard let c = t.last, let l = x.last else { return false }; return l.isWhitespace && ".!?\"')".contains(c) }
        if let last = complete.last, !done(last) { partial = last; complete.removeLast() } else { partial = "" }
        var out = ""
        for s in complete { out += take(s, final: false) }
        // a finished line (list item, table row, heading) goes out at its line break once real content has started
        if let nl = partial.lastIndex(of: "\n") {
            let head = String(partial[...nl])
            let body = Self.splitLeadingTags(head).body.trimmingCharacters(in: .whitespacesAndNewlines)
            let content = emitted || (!body.isEmpty && ReplyScrubber.stripLeadingAck(body) == body && !ReplyScrubber.isNarrationLead(body) && !ReplyScrubber.isOffer(body))
            if content {
                partial = String(partial[partial.index(after: nl)...])
                out += take(head, final: false)
            }
        }
        out += eager()
        return out
    }

    /// End of an assistant message.
    mutating func flush() -> String {
        var out = ""
        if inFence { out += fenceLine; fenceLine = ""; inFence = false; fenceHeader = false }
        if eagerActive {                      // the opening sentence was already released up to `streamed`
            let rest = String(partial.dropFirst(streamed))
            partial = ""; streamed = 0; eagerActive = false; heldLead = ""; heldOffer = ""; emitted = false
            return out + Self.dashFix(rest)
        }
        if !partial.isEmpty { let p = partial; partial = ""; out += take(p, final: true) }
        if !heldLead.isEmpty { if !emitted { out += ReplyScrubber.polish(heldLead) }; heldLead = "" }
        heldOffer = ""                       // a trailing offer is dropped (kept only if it was all there was)
        emitted = false
        return out
    }

    private mutating func take(_ sentence: String, final: Bool) -> String {
        var s = sentence
        var out = ""
        if eagerActive {                      // finishing the opening sentence that was released word by word
            let rest = String(s.dropFirst(streamed))
            streamed = 0; eagerActive = false; emitted = true
            return Self.dashFix(rest)
        }
        if !emitted {
            let (tags, body) = Self.splitLeadingTags(s)
            let stripped = ReplyScrubber.stripLeadingAck(body)
            if stripped.isEmpty {                                                            // "Great question." alone
                if heldLead.isEmpty { heldLead = body }
                return tags                                                                    // a mood cue is never lost
            }
            s = tags + stripped
            if ReplyScrubber.isNarrationLead(stripped) {
                if final { return ReplyScrubber.polish(s) }                                 // it is all there is: keep it
                if heldLead.isEmpty { heldLead = stripped }
                return tags
            }
        }
        if ReplyScrubber.isOffer(s) {
            if final { if !emitted { emitted = true; return ReplyScrubber.polish(s) }; return "" }
            if !heldOffer.isEmpty { out += ReplyScrubber.polish(heldOffer) }
            heldOffer = s
            return out
        }
        if !heldOffer.isEmpty { out += ReplyScrubber.polish(heldOffer); heldOffer = "" }
        heldLead = ""
        emitted = true
        return out + ReplyScrubber.polish(s)
    }
}
