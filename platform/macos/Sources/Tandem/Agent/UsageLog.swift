import Foundation

/// Per-turn token accounting for the lead agent, appended to `usage.jsonl` in the support folder
/// (~/Library/Application Support/Tandem/usage.jsonl). Read it with `scripts/usage_report.py`.
/// One line per finished turn (cancelled ones too: they were still billed):
///   ts, chat, session, model, kind, deep, hit, miss, out, calls, ctx, tools, ms
/// `hit`/`miss` are prompt tokens served from / missing the provider's prefix cache. DeepSeek's Anthropic-compatible endpoint reports
/// them as cache_read_input_tokens / input_tokens (the native names prompt_cache_hit_tokens / prompt_cache_miss_tokens are accepted too).
/// `ctx` is the size of the LAST prompt of the turn (hit+miss of one API call), unlike hit/miss which sum every call in the turn.
final class UsageTally {
    private(set) var tools: [String] = []
    private(set) var model: String?
    private(set) var lastCtx = 0
    private let lock = NSLock()
    /// Feed every stream-json event of the turn; returns true when this was the closing `result`.
    func observe(_ obj: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        guard (obj["type"] as? String) == "assistant", let m = obj["message"] as? [String: Any] else { return }
        if let name = m["model"] as? String { model = name }
        if let u = m["usage"] as? [String: Any] {
            let ctx = UsageLog.hitMiss(u)
            if ctx.hit + ctx.miss > 0 { lastCtx = ctx.hit + ctx.miss }
        }
        for item in (m["content"] as? [[String: Any]] ?? []) where (item["type"] as? String) == "tool_use" {
            if let n = item["name"] as? String { tools.append(n.replacingOccurrences(of: "mcp__", with: "")) }
        }
    }
    fileprivate func snapshot() -> (tools: [String], model: String?, ctx: Int) { lock.lock(); defer { lock.unlock() }; return (tools, model, lastCtx) }
}

enum UsageLog {
    private static let queue = DispatchQueue(label: "tandem.usagelog")
    static var url: URL { Paths.support.appendingPathComponent("usage.jsonl") }

    static func hitMiss(_ u: [String: Any]) -> (hit: Int, miss: Int) {
        func n(_ k: String) -> Int { (u[k] as? Int) ?? 0 }
        if u["prompt_cache_hit_tokens"] != nil || u["prompt_cache_miss_tokens"] != nil { return (n("prompt_cache_hit_tokens"), n("prompt_cache_miss_tokens")) }
        return (n("cache_read_input_tokens"), n("input_tokens") + n("cache_creation_input_tokens"))
    }

    /// Call for every event of a turn. Non-result events only feed the tally; the `result` writes the line.
    static func observe(_ obj: [String: Any], tally: UsageTally, chat: String?, deep: Bool, started: Date, kind: String) {
        tally.observe(obj)
        guard (obj["type"] as? String) == "result", let u = obj["usage"] as? [String: Any] else { return }
        let (hit, miss) = hitMiss(u)
        let snap = tally.snapshot()
        let model = snap.model ?? ((obj["modelUsage"] as? [String: Any])?.keys.first)
        var row: [String: Any] = [
            "ts": ISO8601DateFormatter().string(from: Date()), "chat": chat ?? "", "session": (obj["session_id"] as? String) ?? "",
            "model": model ?? "", "kind": kind, "deep": deep, "hit": hit, "miss": miss, "out": (u["output_tokens"] as? Int) ?? 0,
            "calls": (obj["num_turns"] as? Int) ?? 1, "ctx": snap.ctx, "tools": snap.tools,
            "ms": Int(Date().timeIntervalSince(started) * 1000),
        ]
        if (obj["is_error"] as? Bool) == true { row["error"] = true }
        guard var data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        queue.async {
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(data); try? h.close() }
            else { try? data.write(to: url) }
        }
    }
}
