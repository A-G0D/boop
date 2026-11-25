import Foundation

/// Block structure of a reply's display text (the screen channel), parsed for RichText. Pure logic, no SwiftUI,
/// so `--selftest rich` can check it. Streaming safe: an unclosed ``` fence is a growing code block, a trailing
/// half-typed fence or table line is held back, and unclosed inline markers at the very end ("**bo", "`co",
/// "[link](ht") are hidden instead of flashing as raw symbols.
struct RichListItem: Equatable {
    var indent: Int          // 0, 1, 2 ... nesting level
    var marker: String       // "•" or "3."
    var text: String
}

enum RichBlock: Equatable {
    case paragraph(String)
    case heading(Int, String)
    case list([RichListItem])
    case quote(String)
    case code(lang: String, text: String, closed: Bool)
    case table(header: [String]?, rows: [[String]])
    case rule
}

enum RichMarkdown {
    // MARK: fences on their own lines

    /// Puts every ``` fence on its own line ("Here it is. ```swift\nx\n``` Done." -> separate lines), so a code block
    /// that arrived inline (e.g. from a <show> tag inside a sentence) still renders as a block. A ```one-liner``` is kept
    /// as a block too.
    static func normalizeFences(_ t: String) -> String {
        guard t.contains("```") else { return t }
        var out = ""
        let c = Array(t)
        var i = 0
        var inFence = false
        var openedOnLine = false
        func atLineStart() -> Bool {
            var k = out.endIndex
            while k > out.startIndex {
                let p = out.index(before: k)
                if out[p] == "\n" { return true }
                if out[p] != " " && out[p] != "\t" { return false }
                k = p
            }
            return true
        }
        while i < c.count {
            if c[i] == "`", i + 2 < c.count, c[i + 1] == "`", c[i + 2] == "`" {
                var j = i; while j < c.count, c[j] == "`" { j += 1 }
                let ticks = String(c[i..<j])
                if !inFence {
                    if !atLineStart() { while out.last == " " { out.removeLast() }; out += "\n" }
                    out += ticks; inFence = true; openedOnLine = true
                    // a one-liner: ```code``` on one line -> header-less block
                    if let close = (j..<c.count).first(where: { k in c[k] == "`" && k + 2 < c.count && c[k + 1] == "`" && c[k + 2] == "`" }),
                       !c[j..<close].contains("\n"), close > j {
                        let body = String(c[j..<close])
                        if body.contains(" ") || body.count > 12 || !body.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" }) {
                            out += "\n" + body + "\n" + ticks
                            var k = close; while k < c.count, c[k] == "`" { k += 1 }
                            inFence = false
                            if k < c.count, c[k] != "\n" { out += "\n"; while k < c.count, c[k] == " " { k += 1 } }
                            i = k; continue
                        }
                    }
                    i = j; continue
                }
                if atLineStart() || openedOnLine {
                    if !atLineStart() { out += "\n" }
                    out += ticks; inFence = false
                    var k = j
                    if k < c.count, c[k] != "\n" { out += "\n"; while k < c.count, c[k] == " " { k += 1 } }
                    i = k; continue
                }
                out += ticks; i = j; continue
            }
            if c[i] == "\n" { openedOnLine = false }
            out.append(c[i]); i += 1
        }
        return out
    }

    // MARK: blocks

    private static func re(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p) }
    private static let headingRe = re(#"^\s{0,3}(#{1,6})\s+(.*?)\s*#*\s*$"#)
    private static let ruleRe = re(#"^\s{0,3}(?:-\s*){3,}$|^\s{0,3}(?:\*\s*){3,}$|^\s{0,3}(?:_\s*){3,}$"#)
    private static let listRe = re(#"^(\s*)([-*+\u2022]|\d{1,3}[.)])\s+(.*)$"#)
    private static let quoteRe = re(#"^\s{0,3}>\s?(.*)$"#)
    private static let tableSepRe = re(#"^\s*\|?\s*:?-{2,}:?\s*(?:\|\s*:?-{2,}:?\s*)*\|?\s*$"#)

    private static func groups(_ r: NSRegularExpression, _ s: String) -> [String]? {
        guard let m = r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (0..<m.numberOfRanges).map { i in Range(m.range(at: i), in: s).map { String(s[$0]) } ?? "" }
    }

    static func cells(_ line: String) -> [String] {
        var t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("|") { t.removeFirst() }
        if t.hasSuffix("|") { t.removeLast() }
        return t.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// `streaming`: the text is still arriving (the last line may be incomplete).
    static func parse(_ raw: String, streaming: Bool = false) -> [RichBlock] {
        var text = normalizeFences(raw.replacingOccurrences(of: "\r\n", with: "\n"))
        if streaming { text = holdBackTail(text) }
        var lines = text.components(separatedBy: "\n")
        while let l = lines.last, l.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        var blocks: [RichBlock] = []
        var para: [String] = []
        func endPara() {
            if !para.isEmpty {
                let p = para.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !p.isEmpty { blocks.append(.paragraph(p)) }
                para = []
            }
        }
        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                endPara()
                let fence = String(trimmed.prefix(3))
                let lang = String(trimmed.drop(while: { $0 == "`" || $0 == "~" })).trimmingCharacters(in: .whitespaces)
                var body: [String] = []
                var j = i + 1
                var closed = false
                while j < lines.count {
                    if lines[j].trimmingCharacters(in: .whitespaces).hasPrefix(fence) { closed = true; break }
                    body.append(lines[j]); j += 1
                }
                blocks.append(.code(lang: lang, text: body.joined(separator: "\n"), closed: closed))
                i = closed ? j + 1 : j
                continue
            }
            if trimmed.isEmpty { endPara(); i += 1; continue }
            if trimmed.hasPrefix("|") {
                endPara()
                var rows: [[String]] = []
                var header: [String]?
                var j = i
                while j < lines.count, lines[j].trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                    let l = lines[j]
                    if groups(tableSepRe, l) != nil {
                        if header == nil, rows.count == 1 { header = rows.removeFirst() }
                    } else { rows.append(cells(l)) }
                    j += 1
                }
                blocks.append(.table(header: header, rows: rows))
                i = j; continue
            }
            if let g = groups(headingRe, line) { endPara(); blocks.append(.heading(g[1].count, g[2])); i += 1; continue }
            if groups(ruleRe, line) != nil { endPara(); blocks.append(.rule); i += 1; continue }
            if groups(listRe, line) != nil {
                endPara()
                var items: [RichListItem] = []
                var j = i
                var indents: [Int] = []
                while j < lines.count {
                    let l = lines[j]
                    if let g = groups(listRe, l) {
                        let spaces = g[1].replacingOccurrences(of: "\t", with: "    ").count
                        if indents.isEmpty { indents = [spaces] }
                        else if spaces >= indents.last! + 2 { indents.append(spaces) }
                        else { while indents.count > 1, spaces <= indents[indents.count - 2] + 1 { indents.removeLast() } }
                        let level = indents.count - 1
                        let m = g[2]
                        let marker = m.first!.isNumber ? (m.hasSuffix(")") ? String(m.dropLast()) + "." : m) : "\u{2022}"
                        items.append(RichListItem(indent: min(level, 3), marker: marker, text: g[3]))
                        j += 1
                    } else if !l.trimmingCharacters(in: .whitespaces).isEmpty, l.hasPrefix("  "), !items.isEmpty,
                              !l.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        items[items.count - 1].text += "\n" + l.trimmingCharacters(in: .whitespaces)   // continuation line
                        j += 1
                    } else { break }
                }
                blocks.append(.list(items))
                i = j; continue
            }
            if let g = groups(quoteRe, line) {
                endPara()
                var q = [g[1]]
                var j = i + 1
                while j < lines.count, let g2 = groups(quoteRe, lines[j]) { q.append(g2[1]); j += 1 }
                blocks.append(.quote(q.joined(separator: "\n")))
                i = j; continue
            }
            para.append(line)
            i += 1
        }
        endPara()
        if streaming, let last = blocks.last {
            switch last {
            case .paragraph(let p): blocks[blocks.count - 1] = .paragraph(hideOpenInline(p))
            case .heading(let n, let p): blocks[blocks.count - 1] = .heading(n, hideOpenInline(p))
            case .quote(let p): blocks[blocks.count - 1] = .quote(hideOpenInline(p))
            case .list(var items):
                if let l = items.last { items[items.count - 1].text = hideOpenInline(l.text) }
                blocks[blocks.count - 1] = .list(items)
            default: break
            }
        }
        return blocks
    }

    /// The reply as plain text (markers removed, code and table cells kept) for one-line or measuring contexts that
    /// cannot render RichText (e.g. the legacy small pill's `primary` line).
    static func plainText(_ t: String) -> String {
        func inline(_ s: String) -> String {
            let o = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
            return (try? AttributedString(markdown: s, options: o)).map { String($0.characters) } ?? s
        }
        return parse(t).map { b -> String in
            switch b {
            case .paragraph(let p), .heading(_, let p), .quote(let p): return inline(p)
            case .list(let items): return items.map { "\($0.marker) \(inline($0.text))" }.joined(separator: "\n")
            case .code(_, let c, _): return c
            case .table(let h, let rows): return ([h].compactMap { $0 } + rows).map { $0.map(inline).joined(separator: "  ") }.joined(separator: "\n")
            case .rule: return ""
            }
        }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// While streaming: an unfinished last line that could still become a fence or a heading/list marker is not shown yet.
    static func holdBackTail(_ t: String) -> String {
        guard let nl = t.lastIndex(of: "\n") else {
            return isUndecided(t) ? "" : t
        }
        let last = String(t[t.index(after: nl)...])
        return isUndecided(last) ? String(t[...nl]) : t
    }

    private static func isUndecided(_ line: String) -> Bool {
        let s = line.trimmingCharacters(in: .whitespaces)
        if s.isEmpty { return false }
        if s.allSatisfy({ $0 == "`" }) { return true }                       // "``" may become a fence
        if s.allSatisfy({ $0 == "#" }) { return true }                       // "##" may become a heading
        if s == "-" || s == "*" || s == "|" || s == ">" { return true }      // list / table / quote markers
        return false
    }

    /// Hides inline markers that are not closed yet at the end of streaming text.
    static func hideOpenInline(_ p: String) -> String {
        var s = p
        // a half-typed link: "[text](htt" -> "text", "[tex" -> "tex"
        s = s.replacingOccurrences(of: #"\[([^\]\n]*)\]\([^)\n]*$"#, with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\[([^\]\n]*)$"#, with: "$1", options: .regularExpression)
        if s.hasSuffix("]") , s.range(of: #"\[[^\]\n]*\]$"#, options: .regularExpression) != nil, !s.hasSuffix("](") {
            // "[text]" may still get its "(url)": show the text plainly for now
            s = s.replacingOccurrences(of: #"\[([^\]\n]*)\]$"#, with: "$1", options: .regularExpression)
        }
        // odd number of backticks: the last span is still open
        if s.filter({ $0 == "`" }).count % 2 == 1, let r = s.range(of: "`", options: .backwards) { s.removeSubrange(r) }
        // odd number of "**" / "__": drop the last one
        for m in ["**", "__", "~~"] {
            let n = s.components(separatedBy: m).count - 1
            if n % 2 == 1, let r = s.range(of: m, options: .backwards) { s.removeSubrange(r) }
        }
        // a single trailing "*" or "_" (an emphasis opener with nothing after it yet)
        if let last = s.last, last == "*" || last == "_" {
            let before = s.dropLast()
            if before.last == " " || before.isEmpty { s.removeLast() }
        }
        // an emphasis opener "*word" with no closer: hide the lone star
        let singles = s.replacingOccurrences(of: "**", with: "").filter { $0 == "*" }.count
        if singles % 2 == 1, let r = s.range(of: #"(?<![\*\w])\*(?=\S)(?!.*\*)"#, options: [.regularExpression, .backwards]) { s.removeSubrange(r) }
        return s
    }
}
