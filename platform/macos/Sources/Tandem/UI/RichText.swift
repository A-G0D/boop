import SwiftUI
import AppKit

/// A reply's display text with real formatting: paragraphs with **bold**, *italic*, `code` and links (open in the
/// default browser), headings, bulleted and numbered lists, quotes, rules, tables and fenced code blocks (monospace on a
/// quiet glass fill, horizontal scroll, a "Copy" control). `live`: the text is still streaming (RichMarkdown hides
/// half-typed markers and grows an unclosed fence as a code block).
struct RichText: View {
    let text: String
    var live = false
    var size: CGFloat = 14

    var body: some View {
        let blocks = RichMarkdown.parse(text, streaming: live)
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, b in block(b) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func block(_ b: RichBlock) -> some View {
        switch b {
        case .paragraph(let p):
            prose(p, size: size, color: Theme.fg1)
        case .heading(let level, let t):
            prose(t, size: level <= 1 ? size + 3 : level == 2 ? size + 1.5 : size + 0.5, color: Theme.fg1, weight: .semibold)
                .padding(.top, 2)
        case .list(let items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, it in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(it.marker).font(Theme.ui(size)).monospacedDigit().foregroundStyle(Theme.fg3)
                            .frame(minWidth: it.marker == "\u{2022}" ? 8 : 16, alignment: .trailing)
                        prose(it.text, size: size, color: Theme.fg1)
                    }
                    .padding(.leading, CGFloat(it.indent) * 16)
                }
            }
        case .quote(let q):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1, style: .continuous).fill(Theme.lineStrong).frame(width: 2)
                prose(q, size: size, color: Theme.fg2)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .code(let lang, let code, _):
            CodeBlock(lang: lang, code: code)
        case .table(let header, let rows):
            TableBlock(header: header, rows: rows, size: size)
        case .rule:
            Rectangle().fill(Theme.lineStrong).frame(height: 1).padding(.vertical, 3)
        }
    }

    private func prose(_ s: String, size: CGFloat, color: Color, weight: Font.Weight = .regular) -> some View {
        Text(RichInline.attributed(s, size: size, color: color, weight: weight))
            .font(RichInline.font(size, weight))
            .foregroundStyle(color)
            .lineSpacing(2)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Inline markdown -> AttributedString with Tandem's fonts: bold/italic in Inter, inline code in SF Mono on a faint
/// fill, links underlined (bare URLs are linked too).
enum RichInline {
    /// Theme.ui when Inter is installed; otherwise the system face, whose weights and italics always resolve (a missing
    /// custom font cannot change weight, so **bold** would silently stay regular).
    static let hasInter = NSFont(name: "Inter", size: 13) != nil
    static func font(_ size: CGFloat, _ weight: Font.Weight = .regular, italic: Bool = false) -> Font {
        let f = hasInter ? Theme.ui(size, weight) : Font.system(size: size, weight: weight)
        return italic ? f.italic() : f
    }

    static func attributed(_ s: String, size: CGFloat, color: Color, weight: Font.Weight = .regular) -> AttributedString {
        let opts = AttributedString.MarkdownParsingOptions(allowsExtendedAttributes: false,
                                                           interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                           failurePolicy: .returnPartiallyParsedIfPossible)
        var a = (try? AttributedString(markdown: s, options: opts)) ?? AttributedString(s)
        for run in a.runs {
            let r = run.range
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.code) {
                a[r].font = .system(size: size - 1, weight: .regular, design: .monospaced)
                a[r].backgroundColor = Color.white.opacity(0.09)
                a[r].foregroundColor = Theme.fg1
                continue
            }
            let bold = intent.contains(.stronglyEmphasized)
            let italic = intent.contains(.emphasized)
            if bold || italic {
                a[r].font = font(size, bold ? .semibold : weight, italic: italic)
            }
            if intent.contains(.strikethrough) { a[r].strikethroughStyle = .single }
            if run.link != nil { a[r].underlineStyle = .single; a[r].foregroundColor = Theme.fg1 }
        }
        // bare URLs
        let plain = String(a.characters)
        if plain.contains("http") || plain.contains("www."),
           let det = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            for m in det.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) {
                guard let url = m.url, let rr = Range(m.range, in: plain) else { continue }
                let lo = plain.distance(from: plain.startIndex, to: rr.lowerBound), n = plain.distance(from: rr.lowerBound, to: rr.upperBound)
                let start = a.characters.index(a.startIndex, offsetBy: lo), end = a.characters.index(start, offsetBy: n)
                if a[start..<end].runs.contains(where: { $0.link != nil || ($0.inlinePresentationIntent ?? []).contains(.code) }) { continue }
                a[start..<end].link = url
                a[start..<end].underlineStyle = .single
            }
        }
        return a
    }
}

/// A fenced code block: optional language label, a quiet "Copy" control, monospace text that scrolls sideways.
struct CodeBlock: View {
    let lang: String
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(lang.isEmpty ? "code" : lang.lowercased()).font(Theme.ui(11)).foregroundStyle(Theme.fg4)
                Spacer(minLength: 8)
                Button(copied ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { copied = true }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { copied = false } }
                }
                .buttonStyle(.plain)
                .font(Theme.ui(11)).foregroundStyle(copied ? Theme.fg2 : Theme.fg4)
                .contentShape(Rectangle())
            }
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code.isEmpty ? " " : code)
                    .font(.system(size: 12.5, weight: .regular, design: .monospaced))
                    .foregroundStyle(Theme.fg1)
                    .lineSpacing(2.5)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(.bottom, 2)
            }
        }
        .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
    }
}

/// A markdown table as an aligned grid: header in medium weight, hairlines between rows, sideways scroll when wide.
struct TableBlock: View {
    let header: [String]?
    let rows: [[String]]
    var size: CGFloat = 14

    private var columns: Int { max(header?.count ?? 0, rows.map(\.count).max() ?? 0) }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                if let h = header {
                    GridRow { ForEach(0..<columns, id: \.self) { i in cell(i < h.count ? h[i] : "", head: true) } }
                    Rectangle().fill(Theme.lineStrong).frame(height: 1).gridCellUnsizedAxes(.horizontal)
                }
                ForEach(Array(rows.enumerated()), id: \.offset) { n, r in
                    GridRow { ForEach(0..<columns, id: \.self) { i in cell(i < r.count ? r[i] : "", head: false) } }
                    if n < rows.count - 1 { Rectangle().fill(Theme.line).frame(height: 1).gridCellUnsizedAxes(.horizontal) }
                }
            }
            .padding(.vertical, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func cell(_ s: String, head: Bool) -> some View {
        Text(RichInline.attributed(s, size: size - 1, color: head ? Theme.fg2 : Theme.fg1, weight: head ? .medium : .regular))
            .font(RichInline.font(size - 1, head ? .medium : .regular))
            .monospacedDigit()
            .foregroundStyle(head ? Theme.fg2 : Theme.fg1)
            .textSelection(.enabled)
            .fixedSize()
    }
}
