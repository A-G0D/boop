import Foundation

/// File-based control channel between the agent's MCP tools (agent/mcp/pill_tools.py) and the app.
/// Tools drop `<epoch_ms>-<uuid>.json` = {"cmd": "...", "args": {...}} into `<support>/control/`; the bus polls at 5 Hz,
/// runs files strictly in order through `handler` on the main actor, deletes them and writes `<name>.result.json` = {"ok","message"}.
///
/// Commands (args validated here before `handler` is called):
///   pill.extend {seconds 1..120}   pill.close   pill.show {text, seconds 1..120 (default 8)}
///   chat.open [{id | title}]   chat.close   chat.clear   chat.search {query}   chat.new   chat.list   trace.open
///   (chat.open with no argument shows the chat window; with an id or title words it opens that chat in the pill)
///   voice.stop  voice.say {text}  voice.speed {value 0.8..1.8}  listen.extend {seconds 1..60}
final class ControlBus: @unchecked Sendable {
    typealias Result = (ok: Bool, message: String)
    static let knownCommands: [String] = [
        "pill.extend", "pill.close", "pill.show", "chat.open", "chat.close", "chat.clear",
        "chat.search", "screen.capture", "chat.new", "chat.list", "trace.open", "voice.stop", "voice.say", "voice.speed", "listen.extend",
    ]
    static let staleSeconds: Double = 60

    /// Set by the orchestrator. Called strictly one at a time, in order, on the main actor (see `onMain`).
    var handler: (String, [String: Any]) async -> Result = { cmd, _ in (false, "no handler for \(cmd)") }
    /// true (default): handler runs on the main actor. Headless selftests, whose main thread is blocked, pass false.
    var onMain = true
    private struct Args: @unchecked Sendable { let v: [String: Any] }

    let dir: URL
    private let timer: DispatchSourceTimer
    private var busy = false
    private var running = false

    init(dir: URL? = nil) {
        self.dir = dir ?? Paths.support.appendingPathComponent("control", isDirectory: true)
        timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "tandem.control"))
    }

    func start() {
        guard !running else { return }
        running = true
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let d = dir
        timer.schedule(deadline: .now() + 0.2, repeating: 0.2)
        timer.setEventHandler { [weak self] in
            let names = Self.pending(in: d)
            guard !names.isEmpty else { return }
            Task { [weak self] in await self?.drain() }
        }
        timer.resume()
    }

    func stop() {
        guard running else { return }
        running = false
        timer.cancel()
    }

    nonisolated static func pending(in d: URL) -> [String] {
        let all = (try? FileManager.default.contentsOfDirectory(atPath: d.path)) ?? []
        return all.filter { $0.hasSuffix(".json") && !$0.hasSuffix(".result.json") }.sorted { epoch($0) < epoch($1) }
    }

    nonisolated static func epoch(_ name: String) -> Int64 {
        Int64(name.split(separator: "-", maxSplits: 1).first.map(String.init) ?? "") ?? 0
    }

    private func drain() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        let fm = FileManager.default
        for name in Self.pending(in: dir) {
            let url = dir.appendingPathComponent(name)
            let result = dir.appendingPathComponent(String(name.dropLast(5)) + ".result.json")
            let ms = Self.epoch(name)
            let age = Date().timeIntervalSince1970 - Double(ms) / 1000
            if ms == 0 || age > Self.staleSeconds { try? fm.removeItem(at: url); continue }   // stale or badly named
            guard let data = try? Data(contentsOf: url) else { continue }
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if obj == nil && data.isEmpty { continue }   // maybe mid-write; becomes stale and is dropped if it never fills
            try? fm.removeItem(at: url)
            guard let obj, let cmd = obj["cmd"] as? String else { write(result, false, "malformed command file"); continue }
            let args = obj["args"] as? [String: Any] ?? [:]
            if let bad = Self.validate(cmd, args) { write(result, bad.ok, bad.message); continue }
            let out: Result = onMain ? await Self.onMainActor(handler, cmd, Args(v: args)) : await handler(cmd, args)
            EventLog.write("control \(cmd) -> \(out.ok) \(out.message)")
            write(result, out.ok, out.message)
        }
        // sweep result files nobody collected
        for f in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where f.hasSuffix(".result.json") {
            let u = dir.appendingPathComponent(f)
            if let m = (try? fm.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date,
               Date().timeIntervalSince(m) > 120 { try? fm.removeItem(at: u) }
        }
    }

    @MainActor private static func onMainActor(_ h: (String, [String: Any]) async -> Result, _ cmd: String, _ a: Args) async -> Result {
        await h(cmd, a.v)
    }

    private func write(_ url: URL, _ ok: Bool, _ message: String) {
        let body = (try? JSONSerialization.data(withJSONObject: ["ok": ok, "message": message])) ?? Data()
        try? body.write(to: url, options: .atomic)
    }

    nonisolated static func number(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }

    /// A failure result when the command is unknown or its arguments are invalid; nil when it may be dispatched.
    nonisolated static func validate(_ cmd: String, _ args: [String: Any]) -> Result? {
        guard knownCommands.contains(cmd) else { return (false, "unknown command '\(cmd)'") }
        func range(_ key: String, _ lo: Double, _ hi: Double) -> Result? {
            guard let v = number(args[key]), v >= lo, v <= hi else { return (false, "\(cmd): \(key) must be a number from \(lo) to \(hi)") }
            return nil
        }
        func text(_ key: String) -> Result? {
            guard let s = args[key] as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return (false, "\(cmd): \(key) is required") }
            return nil
        }
        switch cmd {
        case "pill.extend": return range("seconds", 1, 120)
        case "pill.show": return text("text") ?? (args["seconds"] == nil ? nil : range("seconds", 1, 120))
        case "chat.search": return text("query")
        case "voice.say": return text("text")
        case "voice.speed": return range("value", 0.8, 1.8)
        case "listen.extend": return range("seconds", 1, 60)
        default: return nil
        }
    }
}
