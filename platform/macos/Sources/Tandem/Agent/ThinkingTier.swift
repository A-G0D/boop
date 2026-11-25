import Foundation

/// The lead's thinking tier. Thinking is OFF by default (measured: first token 0.3 to 1.3 s sooner, no thinking events at
/// all; lead.sh sends DeepSeek `thinking: {type: disabled}` via CLAUDE_CODE_EXTRA_BODY because MAX_THINKING_TOKENS=0,
/// `alwaysThinkingEnabled=false` and `set_max_thinking_tokens` do not reliably stop it). A turn STARTS on the deep tier only
/// when ThinkingBudget's heuristic calls the question hard (debug / why / compare / design / plan ..., very long, multi-part).
/// Otherwise the model itself asks for more: the `deep_think` tool, or `<think-harder/>` at the start of its reply.
enum ThinkingTier {
    static let fast = 0
    static var deep: Int { Int(ProcessInfo.processInfo.environment["TANDEM_DEEP_THINKING"] ?? "") ?? ThinkingBudget.high }

    /// The user's own words out of a turn message (the continuation wrapper carries drafts and JSON that would look "long").
    static func userText(_ message: String) -> String {
        if let a = message.range(of: "<user_message>"), let b = message.range(of: "</user_message>"), a.upperBound <= b.lowerBound {
            return String(message[a.upperBound..<b.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return message
    }

    /// Thinking tokens to start this turn with: 0 unless the question is clearly hard.
    static func start(for message: String) -> Int {
        if PrefirePlan.enabled, message.contains("<fast_plan"), message.contains("\"escalate\": \"think_harder\"") || message.contains("\"escalate\": \"stronger_model\"") {
            return deep         // the fast plan asked for more thinking
        }
        return ThinkingBudget.tokens(for: userText(message)) >= ThinkingBudget.high ? deep : fast
    }

    enum Head: Equatable { case wait, text, tag(rest: String) }
    private static let names = ["<think-harder", "<think_harder", "<thinkharder"]

    /// Is the start of a reply a <think-harder/> tag? `.wait` while it still could be.
    static func headCheck(_ head: String) -> Head {
        let t = head.drop(while: { $0.isWhitespace })
        if t.isEmpty { return .wait }
        let low = t.lowercased()
        for n in names {
            if low.count < n.count { if n.hasPrefix(low) { return .wait } else { continue } }
            guard low.hasPrefix(n) else { continue }
            guard let close = t.firstIndex(of: ">") else { return t.count < n.count + 6 ? .wait : .text }
            let between = t[t.index(t.startIndex, offsetBy: n.count)..<close].trimmingCharacters(in: .whitespaces)
            guard between.isEmpty || between == "/" else { return .text }
            return .tag(rest: String(t[t.index(after: close)...]))
        }
        return .text
    }
}
