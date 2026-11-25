import Foundation

/// Decides whether the start of an utterance is the wake phrase, tolerant of how a speech
/// recognizer mishears "tandem" ("tandum", "tend them", "tan dem" ...).
struct PhraseMatcher {
    static let target = "tandem"
    /// Spellings learned from the user's own takes, joined without spaces.
    var aliases: Set<String> = ["tantam", "tendthem", "tenthem", "tandum", "tendem"]

    static func levenshtein(_ a: String, _ b: String) -> Int {
        let x = Array(a), y = Array(b)
        if x.isEmpty { return y.count }
        if y.isEmpty { return x.count }
        var prev = Array(0...y.count)
        for i in 1...x.count {
            var cur = [i] + [Int](repeating: 0, count: y.count)
            for j in 1...y.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return prev[y.count]
    }

    static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter }.map(String.init)
    }

    /// Best-matching window (1 to 3 words, within the first 4) and its distance from "tandem".
    static func bestWindow(in text: String) -> (joined: String, distance: Int)? {
        let head = Array(words(text).prefix(4))
        var best: (String, Int)?
        for start in 0..<head.count {
            for len in 1...3 where start + len <= head.count {
                let joined = head[start..<start + len].joined()
                guard joined.count >= 4 else { continue }
                let d = levenshtein(joined, target)
                if best == nil || d < best!.1 { best = (joined, d) }
            }
        }
        return best
    }

    func matches(_ text: String) -> Bool {
        let head = Array(Self.words(text).prefix(4))
        for start in 0..<head.count {
            for len in 1...2 where start + len <= head.count {
                let joined = head[start..<start + len].joined()
                guard joined.count >= 4 else { continue }
                if aliases.contains(joined) { return true }
                if Self.levenshtein(joined, Self.target) <= 1 { return true }
            }
        }
        return false
    }

    /// A greeting followed by a (misheard) name: "Hey Tim, check the build".
    static func hasGreetingLead(_ text: String) -> Bool {
        let tokens = text.split(whereSeparator: { $0 == " " }).map(String.init)
        guard tokens.count >= 3, let first = tokens.first?.lowercased().filter({ $0.isLetter }) else { return false }
        return ["hey", "hay", "hi", "hate", "they", "eight"].contains(first)
    }

    /// Is the wake phrase (however it was misheard) at the start of this transcript?
    static func containsPhrase(_ text: String) -> Bool {
        let tokens = text.split(whereSeparator: { $0 == " " }).map(String.init)
        if let best = bestWindow(in: text), best.distance <= 3 { return true }
        if tokens.count <= 3, let first = tokens.first?.lowercased().filter({ $0.isLetter }),
           ["hey", "hay", "hi", "hate", "they", "eight"].contains(first) { return true }
        return false
    }

    /// Strict check used before learning from an utterance: the recognizer itself heard "tandem" (or a near spelling) in the first words.
    static func confirmsPhrase(_ text: String) -> Bool {
        guard let best = bestWindow(in: text) else { return false }
        return best.distance <= 1 || PhraseMatcher().aliases.contains(best.joined)
    }

    /// Removes the wake phrase (however the recognizer spelled it) from the start of a transcript.
    /// `trusted` means the wake detector already confirmed the phrase was spoken, so a very short transcript
    /// can only be the (misheard) phrase itself and is treated as such.
    static func stripLeadingPhrase(_ text: String, trusted: Bool = false) -> String {
        let tokens = text.split(whereSeparator: { $0 == " " }).map(String.init)
        if trusted, tokens.count <= 2 { return "" }
        let head = Array(tokens.prefix(4))
        var best: (end: Int, distance: Int)?
        for start in 0..<head.count {
            for len in 1...3 where start + len <= head.count {
                let joined = head[start..<start + len].map { $0.lowercased().filter { $0.isLetter } }.joined()
                guard joined.count >= 4 else { continue }
                let d = levenshtein(joined, target)
                if d <= 3, best == nil || d < best!.distance { best = (start + len, d) }
            }
        }
        guard let b = best else {
            // the recognizer wrote the name as something else entirely ("hey Tim, ..."): when we know the
            // phrase was spoken, a leading greeting plus one word is the phrase
            if trusted, tokens.count >= 3 {
                let first = tokens[0].lowercased().filter { $0.isLetter }
                if ["hey", "hay", "hi", "hate", "they", "eight", "okay", "ok", "a"].contains(first) {
                    return tokens.dropFirst(2).joined(separator: " ")
                        .trimmingCharacters(in: CharacterSet(charactersIn: " ,.!?:;-").union(.whitespacesAndNewlines))
                }
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var rest = tokens.dropFirst(b.end).joined(separator: " ")
        rest = rest.trimmingCharacters(in: CharacterSet(charactersIn: " ,.!?:;-").union(.whitespacesAndNewlines))
        return rest
    }
}
