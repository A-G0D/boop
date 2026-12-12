import Foundation

/// Is this speech meant for Tandem? A fast local check settles the clear cases; a short DeepSeek judgment
/// settles the rest. Speech that is not for Tandem (chat with someone else, narrating, thinking aloud,
/// background audio, a stray fragment) is dropped quietly instead of getting an answer.
enum Directedness {
    enum Verdict { case directed, notDirected, unsure }

    private static let fillers: Set<String> = [
        "okay", "ok", "um", "uh", "hmm", "mm", "so", "well", "like", "yeah", "yep", "right", "and", "but", "oh", "ah",
        "alright", "anyway", "basically", "sorry", "please", "now", "hey", "hi", "then", "just", "actually", "wait",
    ]
    private static let wh: Set<String> = ["what", "whats", "what's", "how", "why", "when", "where", "who", "which", "whose"]
    private static let commands: Set<String> = [
        "tell", "show", "give", "check", "open", "close", "run", "start", "stop", "find", "search", "look", "remind",
        "set", "add", "play", "pause", "read", "explain", "summarize", "summarise", "list", "calculate", "convert",
        "translate", "define", "send", "call", "text", "schedule", "remember", "cancel", "restart", "kill", "update",
        "create", "make", "write", "draft", "fix", "debug", "describe", "compare", "switch", "turn", "launch", "spawn",
        "extend", "keep", "hold", "quit", "exit", "dismiss", "repeat", "continue", "go",
    ]
    private static let addressWords: Set<String> = ["you", "your", "you're", "youre", "yours", "tandem", "assistant", "yourself"]
    // a request needs one of these next to "you"; "did you see the game" does not count
    private static let modals: Set<String> = ["can", "could", "would", "will", "should", "please"]
    // words people use with other people, not with an assistant
    private static let social: Set<String> = ["dude", "bro", "man", "lol", "haha", "babe", "honey", "mom", "dad", "mate", "buddy", "guys", "omg", "yo"]

    static func words(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "'" }).map(String.init)
    }

    /// Instant verdict from the shape of the speech.
    static func quick(_ text: String) -> Verdict {
        let all = words(text)
        guard !all.isEmpty else { return .notDirected }
        let content = all.filter { !fillers.contains($0) }
        guard let first = content.first else { return .notDirected }          // only fillers: "okay, um, so"
        let hasQuestion = text.contains("?")

        // "you know" is a verbal tic, not an address
        var words = all
        var i = 0
        while i + 1 < words.count {
            if words[i] == "you", words[i + 1] == "know" { words.removeSubrange(i...i + 1) } else { i += 1 }
        }
        let addressed = words.contains(where: addressWords.contains)

        let hasSocial = words.contains(where: social.contains)
        if hasSocial && !words.contains("tandem") { return .notDirected }
        // "hold on, let me grab my keys": talking to themselves or someone nearby
        if all.count >= 2, ["hold", "hang"].contains(all[0]), all[1] == "on" { return .unsure }
        if first == "let", content.count > 1, content[1] == "me" { return .unsure }
        if commands.contains(first) { return .directed }
        if wh.contains(first) { return (hasQuestion || all.count >= 3) ? .directed : .unsure }
        if all.count <= 2 && !hasQuestion { return .notDirected }              // "Every second."
        if hasQuestion && addressed { return .directed }
        if words.contains("tandem") { return .directed }
        if addressed && all.count >= 3 && words.contains(where: modals.contains) { return .directed }
        return .unsure
    }

    /// What to do when the judge is unavailable: lean towards staying quiet, except for a plain question.
    static func fallback(_ text: String) -> Bool { text.contains("?") && words(text).count <= 14 }
}

/// Asks DeepSeek (through agent/judge.py, which holds the key) whether speech is addressed to the assistant.
enum DirectednessJudge {
    static let script = Repo.path("agent/judge.py")
    static let python = Repo.python()

    /// true = for Tandem, false = not, nil = could not tell (offline, slow, unreadable).
    static func ask(text: String, lastReply: String?, age: Double?) async -> Bool? {
        if LeadEngine.isLocal { return nil }         // the judge is a cloud call: the local rule (Directedness.fallback) decides
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: python)
                p.arguments = [script]
                let inPipe = Pipe(), outPipe = Pipe()
                p.standardInput = inPipe; p.standardOutput = outPipe; p.standardError = FileHandle.nullDevice
                var payload: [String: Any] = ["text": text]
                if let lastReply { payload["last_reply"] = lastReply }
                if let age { payload["age"] = age }
                guard let data = try? JSONSerialization.data(withJSONObject: payload), (try? p.run()) != nil else {
                    cont.resume(returning: nil); return
                }
                inPipe.fileHandleForWriting.write(data)
                inPipe.fileHandleForWriting.closeFile()
                let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 3.0, execute: killer)
                p.waitUntilExit()
                killer.cancel()
                let out = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                cont.resume(returning: out == "YES" ? true : (out == "NO" ? false : nil))
            }
        }
    }
}
