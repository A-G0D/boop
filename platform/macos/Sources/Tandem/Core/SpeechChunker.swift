import Foundation

/// Turns a stream of words into speakable pieces: the first piece goes out early so Tandem starts talking
/// quickly, later pieces end at a clause or sentence so the voice sounds natural.
struct SpeechChunker {
    private var pending = ""
    private var first = true

    mutating func reset() { pending = ""; first = true }

    mutating func feed(_ text: String) -> [String] {
        pending += text
        // only work with complete words; keep a trailing partial word for the next delta
        guard let lastSpace = pending.lastIndex(where: { $0 == " " || $0 == "\n" }) else { return [] }
        let complete = String(pending[..<lastSpace])
        let tail = String(pending[pending.index(after: lastSpace)...])
        var out: [String] = []
        var cur: [Substring] = []
        for w in complete.split(whereSeparator: { $0 == " " || $0 == "\n" }) {
            cur.append(w)
            let endsClause = w.last.map { ".,;:!?".contains($0) } ?? false
            let endsSentence = w.last.map { ".!?".contains($0) } ?? false
            // Pieces end only at natural boundaries, because every piece is a separate utterance for the voice:
            // cutting mid-sentence gives a pause and a pitch reset between two ordinary words. The first piece may
            // end at the first comma (3+ words) so Tandem starts talking early; everything else ends at a sentence.
            // A run-on with no punctuation at all is cut only after 22 words.
            if (first && cur.count >= 3 && endsClause) || endsSentence || cur.count >= 22 {
                out.append(cur.joined(separator: " "))
                cur.removeAll()
                first = false
            }
        }
        pending = (cur.joined(separator: " ") + (cur.isEmpty ? "" : " ") + tail)
        return out
    }

    mutating func flush() -> String? {
        let rest = pending.trimmingCharacters(in: .whitespacesAndNewlines)
        pending = ""
        return rest.isEmpty ? nil : rest
    }

    /// Light cleanup so markdown and links are not read out.
    static func speakable(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "#", with: "")
        t = t.replacingOccurrences(of: #"https?://\S+"#, with: "a link", options: .regularExpression)
        t = t.replacingOccurrences(of: #"(^|\s)[-*•]\s+"#, with: " ", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
