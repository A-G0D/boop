import Foundation

/// Cross-chat user memory (tools/memory_store.py), behind TANDEM_MEMORY=1 (or defaults key `memory`). Default OFF: with the flag off nothing here
/// reads or writes anything and the prompt is byte-identical to before.
///  - prompt: a tiny "remembered about the user" block is appended to the END of the system prompt. It is read once per app launch (frozen), so every
///    spawn, respawn and --resume in a run sends the same bytes (cache-stable); facts learned during the run are reachable through memory_recall.
///  - learn: after each assistant reply the Python helper extracts entities and facts from the new turns (rules every turn, DeepSeek every few turns).
///  - roll: past ~40k tokens the helper compacts the chat and leaves <support>/roll/<chat>.json; the next question starts a fresh agent session whose
///    first message carries the summary block plus the last few raw turns.
enum MemoryHook {
    static var enabled: Bool {
        if let v = ProcessInfo.processInfo.environment["TANDEM_MEMORY"] { return v == "1" }
        return UserDefaults.standard.bool(forKey: "memory")
    }
    static let python = Repo.python(".venv-decider")
    static let cli = Repo.path("agent/memory_cli.py")
    private static let queue = DispatchQueue(label: "tandem.memory", qos: .utility)
    private static var running = false

    /// Frozen for the life of the process on purpose (see above).
    static let frozenBlock: String = {
        guard enabled, let s = try? String(contentsOf: Paths.support.appendingPathComponent("known_block.txt"), encoding: .utf8) else { return "" }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }()
    static var promptSuffix: String { frozenBlock.isEmpty ? "" : "\n\n" + frozenBlock }

    private static var idleFlush: DispatchWorkItem?

    /// Fire and forget; at most one helper at a time (the next reply catches up, the helper keeps a per-chat watermark).
    /// The LLM pass runs every few user turns; 2 minutes after the last reply a forced pass picks up whatever is left.
    static func learn(chat id: UUID, force: Bool = false) {
        guard enabled else { return }
        if !force {
            queue.async {
                idleFlush?.cancel()
                let w = DispatchWorkItem { learn(chat: id, force: true) }
                idleFlush = w; queue.asyncAfter(deadline: .now() + 120, execute: w)
            }
        }
        queue.async {
            if running { return }
            running = true; defer { running = false }
            guard FileManager.default.isExecutableFile(atPath: python), FileManager.default.fileExists(atPath: cli) else { return }
            let p = Process(); p.executableURL = URL(fileURLWithPath: python); p.arguments = [cli, "learn", id.uuidString] + (force ? ["--force"] : [])
            var env = ProcessInfo.processInfo.environment; env["TANDEM_SUPPORT_DIR"] = Paths.support.path; env["TANDEM_MEMORY"] = "1"; p.environment = env
            let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return }
            p.waitUntilExit()
            if let s = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8), s.contains("\"rolled\": true") { EventLog.write("memory: chat \(id.uuidString.prefix(8)) rolled up") }
        }
    }

    /// The text that replaces a rolled chat's raw history in a fresh agent session (nil when no roll is pending). Consumed once.
    static func takeRoll(_ chat: Chat) -> String? {
        guard enabled else { return nil }
        let url = Paths.support.appendingPathComponent("roll/\(chat.id.uuidString).json")
        guard let d = try? Data(contentsOf: url), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let block = o["block"] as? String, !block.isEmpty else { return nil }
        try? FileManager.default.removeItem(at: url)
        let keep = (o["keep"] as? Int) ?? 6
        let tail = chat.messages.suffix(keep).map { "\($0.role.rawValue): \(String($0.text.prefix(400)))" }.joined(separator: "\n")
        return "[Earlier in this chat, compacted so the conversation stays fast]\n\(block)\n[Last turns, verbatim]\n\(tail)\n[End of earlier context]"
    }
}
