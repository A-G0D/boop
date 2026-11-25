import Foundation

/// Where a run of reply text goes.
///   both    shown and spoken (untagged text, or <both>..</both>)
///   screen  shown, never spoken (<show>..</show>, alias <display>)
///   voice   spoken, never shown (<say>..</say>, alias <voice>)
///   hidden  neither (<hidden>..</hidden>, alias <note>): kept for the trace Details and the agent's own context
enum VoiceChannel: String, Equatable { case both, screen, voice, hidden }

/// One run of reply text and where it goes. A cue or think-harder marker has empty text and display = speak = false.
struct VoiceSegment: Equatable {
    var text: String
    var display: Bool
    var speak: Bool
    var hidden = false            // a note (<hidden>/<note>): not shown, not spoken, kept in the trace
    var cue: String? = nil        // <mood name="x"/>: the mascot cue to play once the words before it are spoken
    var thinkHarder = false       // <think-harder/> at the very start of the reply

    init(text: String, display: Bool, speak: Bool, hidden: Bool = false, cue: String? = nil, thinkHarder: Bool = false) {
        self.text = text; self.display = display; self.speak = speak; self.hidden = hidden; self.cue = cue; self.thinkHarder = thinkHarder
    }
    static func cueMark(_ name: String) -> VoiceSegment { VoiceSegment(text: "", display: false, speak: false, cue: name) }
    static let thinkHarderMark = VoiceSegment(text: "", display: false, speak: false, thinkHarder: true)
    var isMarker: Bool { cue != nil || thinkHarder }
    var channel: VoiceChannel { hidden ? .hidden : display && speak ? .both : display ? .screen : speak ? .voice : .hidden }
}

/// Streaming parser for the model's output channels.
///
/// GRAMMAR (tag names case-insensitive):
///   untagged text, <both>..</both>        shown and spoken
///   <show>..</show>, <display>..</display> shown only (code, paths, URLs, tables, long lists)
///   <say>..</say>, <voice>..</voice>       spoken only
///   <hidden>..</hidden>, <note>..</note>   neither; a scratch note kept in the trace and the agent's context
///   <mood name="x"/>, <mood:x/>, <mood x>  a mascot cue (self-closing, removed from text), anywhere outside code
///   <think-harder/>                         only as the first thing in the reply: re-ask this turn with thinking on
///
/// RULES
/// * Streaming safe: a tag split across deltas ("<sh" + "ow>") is held back and never emitted half-way.
/// * Content streams out as it arrives (a <show> code block grows on screen), except <hidden>, which is held to its close.
/// * Never nest. Inside a channel tag, other channel tags are literal text ("<say> inside <show>" is just shown).
///   The closing tag of the open channel always closes it, even inside an unclosed code fence.
/// * Code is literal: inside a ``` fence or an inline `code` span no tag is recognised except that closing tag, so
///   code that contains "<say>" or "<mood" is shown as written.
/// * Unknown tags, a lone "<", "a < b" pass through as text. A stray closing tag is dropped.
/// * Unclosed at the end of the reply: <show> stays shown-only (code is never read aloud late), <say> text that was
///   spoken is also shown, an unclosed <hidden> is shown (never spoken), <both> is plain. Nothing invisible is lost
///   and nothing meant only for the screen is ever spoken.
/// * A <think-harder/> after any real text is dropped (it only means something at the start).
struct VoiceTagParser {
    private static let channelNames: [String: VoiceChannel] = [
        "say": .voice, "voice": .voice, "show": .screen, "display": .screen, "both": .both, "hidden": .hidden, "note": .hidden,
    ]
    private static let markerNames = ["mood", "think-harder", "think_harder", "thinkharder"]
    private static var allNames: [String] { Array(channelNames.keys) + markerNames }

    private var open: VoiceChannel? = nil   // nil = untagged
    private var hold = ""                   // possible start of a tag (or a backtick run) at the end of the last delta
    private var hiddenBody = ""             // <hidden> content, emitted at its close
    private var sayText = ""                // spoken-only text since <say> opened (shown too if it never closes)
    private var fence = false               // inside a ``` code fence
    private var inline = false              // inside an inline `code` span (ends at a line break)
    private var started = false             // some real (non-space) text has been emitted in any channel

    mutating func reset() { self = VoiceTagParser() }

    /// The old two-tag explanation, kept for reference; the prompt now uses PromptOutput.channels.
    static let promptSection = """
    Voice output: your reply is spoken aloud and also shown on screen. Untagged text is shown and spoken. \
    Wrap what should only be seen in <show>...</show> (code, paths, URLs, tables) and what should only be heard in \
    <say>...</say>. Never nest tags and always close them.
    """

    mutating func feed(_ delta: String) -> [VoiceSegment] { process(hold + delta, final: false) }

    mutating func flush() -> [VoiceSegment] {
        var out = process(hold, final: true)
        hold = ""
        switch open {
        case .hidden?: if !hiddenBody.isEmpty { append(&out, VoiceSegment(text: hiddenBody, display: true, speak: false)) }
        case .voice?: if !sayText.isEmpty { append(&out, VoiceSegment(text: sayText, display: true, speak: false)) }
        default: break
        }
        let s = started
        reset(); started = s
        return out
    }

    // MARK: core

    private func kind(_ c: VoiceChannel?) -> (display: Bool, speak: Bool) {
        switch c {
        case nil, .both?: return (true, true)
        case .screen?: return (true, false)
        case .voice?: return (false, true)
        case .hidden?: return (false, false)
        }
    }

    private mutating func append(_ out: inout [VoiceSegment], _ s: VoiceSegment) {
        if s.isMarker { out.append(s); return }
        guard !s.text.isEmpty else { return }
        if s.text.contains(where: { !$0.isWhitespace }), !s.hidden { started = true }
        if let last = out.last, !last.isMarker, last.display == s.display, last.speak == s.speak, last.hidden == s.hidden {
            out[out.count - 1].text += s.text
        } else { out.append(s) }
    }

    private mutating func put(_ out: inout [VoiceSegment], _ text: String) {
        guard !text.isEmpty else { return }
        if open == .hidden { hiddenBody += text; return }
        if open == .voice { sayText += text }
        let k = kind(open)
        append(&out, VoiceSegment(text: text, display: k.display, speak: k.speak))
    }

    /// What a "<..." at the head of `rest` is.
    private enum TagMatch { case partial, none, tag(length: Int, close: Bool, name: String, attr: String) }

    private static func matchTag(_ rest: [Character]) -> TagMatch {
        // rest[0] == "<"
        var i = 1
        var close = false
        if i < rest.count, rest[i] == "/" { close = true; i += 1 }
        var name = ""
        while i < rest.count, rest[i].isLetter || rest[i] == "-" || rest[i] == "_" { name.append(Character(rest[i].lowercased())); i += 1 }
        if i >= rest.count {                                    // ran out while reading the name
            return name.isEmpty || allNames.contains(where: { $0.hasPrefix(name) }) ? .partial : .none
        }
        guard allNames.contains(name) else { return .none }
        let isMarker = markerNames.contains(name)
        // attributes up to '>' (markers only); channel tags must be exactly <name> or </name>
        var attr = ""
        while i < rest.count, rest[i] != ">" {
            let c = rest[i]
            if !isMarker && !(c == "/" || c == " ") { return .none }
            if c == "<" || c == "\n" || attr.count > 48 { return .none }
            attr.append(c); i += 1
        }
        if i >= rest.count { return .partial }
        if !isMarker {
            let a = attr.trimmingCharacters(in: .whitespaces)
            if !a.isEmpty { return .none }
        }
        return .tag(length: i + 1, close: close, name: name, attr: attr)
    }

    static func moodName(_ attr: String) -> String? {
        var a = attr.trimmingCharacters(in: .whitespaces)
        if a.hasSuffix("/") { a = String(a.dropLast()).trimmingCharacters(in: .whitespaces) }
        if a.hasPrefix(":") { a = String(a.dropFirst()) }
        if let r = a.range(of: #"^name\s*=\s*"#, options: [.regularExpression, .caseInsensitive]) { a = String(a[r.upperBound...]) }
        a = a.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
        guard !a.isEmpty, a.count <= 24, a.first!.isLetter, a.allSatisfy({ $0.isLetter || $0 == "-" || $0 == "_" }) else { return nil }
        return a.lowercased()
    }

    private mutating func process(_ input: String, final: Bool) -> [VoiceSegment] {
        var out: [VoiceSegment] = []
        let chars = Array(input)
        hold = ""
        var run = ""                     // text for the current channel not yet put
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "`" {
                var j = i
                while j < chars.count, chars[j] == "`" { j += 1 }
                if j == chars.count && !final { put(&out, run); run = ""; hold = String(chars[i...]); return out }
                let n = j - i
                if n >= 3 { if !inline { fence.toggle() } }
                else if !fence { inline.toggle() }
                run += String(chars[i..<j]); i = j; continue
            }
            if ch == "\n" { inline = false }
            if ch != "<" { run.append(ch); i += 1; continue }
            switch Self.matchTag(Array(chars[i...])) {
            case .partial where !final:
                put(&out, run); run = ""; hold = String(chars[i...]); return out
            case .partial, .none:
                run.append(ch); i += 1
            case .tag(let len, let close, let name, let attr):
                let inCode = fence || inline
                let ch2 = Self.channelNames[name]
                // the closing tag of the open channel always works, even inside code
                if close, let c = ch2, c == open {
                    put(&out, run); run = ""
                    if c == .hidden { append(&out, VoiceSegment(text: hiddenBody, display: false, speak: false, hidden: true)); hiddenBody = "" }
                    open = nil; sayText = ""; fence = false; inline = false
                    i += len; continue
                }
                if inCode { run.append(ch); i += 1; continue }
                if !close, Self.markerNames.contains(name) {
                    put(&out, run); run = ""
                    if name == "mood" { if let m = Self.moodName(attr) { append(&out, .cueMark(m)) } }
                    else if !started && open != .hidden { append(&out, .thinkHarderMark) }
                    i += len; continue
                }
                if close {
                    if ch2 == nil || open == nil { i += len; continue }    // stray closer (or </mood>): dropped
                    run.append(ch); i += 1; continue                       // a closer of another channel inside a channel: literal
                }
                if open == nil, let c = ch2 {                            // open a channel
                    put(&out, run); run = ""
                    open = c; sayText = ""; hiddenBody = ""
                    i += len; continue
                }
                run.append(ch); i += 1                                    // nested channel tag: literal
            }
        }
        put(&out, run)
        return out
    }
}
