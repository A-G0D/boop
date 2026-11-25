import Foundation

/// One tool call the agent made while answering.
struct TraceStep: Codable, Identifiable, Equatable {
    var id: String                 // the tool_use id
    var tool: String               // raw tool name, e.g. mcp__local-graph__graph_search
    var title: String              // humanised, past tense: "Searched your graph"
    var input: String              // short, redacted summary of the arguments
    var output: String? = nil      // short, redacted excerpt of the result (nil while running)
    var startedAt: Date
    var ms: Int? = nil             // duration, nil while running
}

/// What the agent did for one reply: its thinking, its tool calls, and the screenshots it took.
struct Trace: Codable, Equatable {
    var thinking: String = ""
    var steps: [TraceStep] = []
    var screenshots: [String] = []   // absolute PNG paths
    var spoken: String? = nil        // voice-only text (<say>): spoken, not shown
    var notes: String? = nil         // hidden notes (<hidden>/<note>): neither shown nor spoken
    var isEmpty: Bool { thinking.isEmpty && steps.isEmpty && screenshots.isEmpty && (spoken ?? "").isEmpty && (notes ?? "").isEmpty }
}

enum TraceEvent {
    case thinking(String)
    case toolStarted(TraceStep)
    case toolFinished(id: String, output: String, ms: Int)
    case screenshot(String)
}

/// Folds trace events into a Trace for the turn in progress.
struct TraceBuilder {
    var trace = Trace()
    /// Output-channel text (SpokenStream): voice-only words and hidden notes, appended as they stream.
    mutating func addSpoken(_ t: String) { guard !t.isEmpty else { return }; trace.spoken = (trace.spoken ?? "") + t }
    mutating func addNote(_ t: String) {
        let s = t.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return }
        trace.notes = (trace.notes.map { $0 + "\n" } ?? "") + s
    }
    mutating func apply(_ e: TraceEvent) {
        switch e {
        case .thinking(let t):
            let s = t.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !s.isEmpty else { return }
            trace.thinking += (trace.thinking.isEmpty ? "" : "\n\n") + s
        case .toolStarted(let step):
            if !trace.steps.contains(where: { $0.id == step.id }) { trace.steps.append(step) }
        case .toolFinished(let id, let out, let ms):
            if let i = trace.steps.firstIndex(where: { $0.id == id }) { trace.steps[i].output = out; trace.steps[i].ms = ms }
        case .screenshot(let p):
            if !trace.screenshots.contains(p) { trace.screenshots.append(p) }
        }
    }
}

/// Light redaction of anything that looks like a key or token, and a length cap, for text shown in the UI.
enum Redact {
    private static let plain: [NSRegularExpression] = [
        #"sk-[A-Za-z0-9_\-]{12,}"#,
        #"\b(?:ghp|gho|ghs|ghu)_[A-Za-z0-9]{16,}"#, #"github_pat_[A-Za-z0-9_]{20,}"#,
        #"xox[abprs]-[A-Za-z0-9\-]{10,}"#, #"AKIA[0-9A-Z]{16}"#,
        #"Bearer\s+[A-Za-z0-9._\-]{12,}"#,
        #"eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{5,}"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }
    private static let keyed = try? NSRegularExpression(
        pattern: #"((?:api[_\-]?key|secret|token|passw(?:or)?d|authorization)["']?\s*[:=]\s*["']?)[^\s"',;}]{6,}"#, options: [.caseInsensitive])

    static func clean(_ s: String, cap: Int = 600) -> String {
        var t = s
        for re in plain { t = re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "[hidden]") }
        if let k = keyed { t = k.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "$1[hidden]") }
        t = t.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count > cap { t = String(t.prefix(cap)) + "\u{2026}" }
        return t
    }
}

/// Past-tense, human names for tool calls, and a short summary of their arguments.
enum TraceNames {
    static func title(tool: String, input: [String: Any]) -> String {
        let lower = tool.lowercased()
        if lower.contains("screenshot") { return "Took screenshots" }
        if lower.contains("ocr") || lower.contains("read_screen") { return "Read the screen" }
        let present = AgentSession.label(tool: tool, input: input)
        if present != "Working" {
            let map: [(String, String)] = [("Reading", "Read"), ("Searching", "Searched"), ("Checking", "Checked"), ("Asking", "Asked"),
                                           ("Looking", "Looked"), ("Running", "Ran"), ("Setting up", "Set up"), ("Managing", "Managed")]
            for (a, b) in map where present.hasPrefix(a) { return b + present.dropFirst(a.count) }
            return present
        }
        var name = tool
        if name.hasPrefix("mcp__") { name = name.components(separatedBy: "__").last ?? name }
        let words = name.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        return "Used " + words.lowercased()
    }

    static func summary(tool: String, input: [String: Any]) -> String {
        let order = ["query", "command", "pattern", "file_path", "path", "url", "text", "question", "task", "name", "project", "app", "id"]
        var parts: [String] = []
        for k in order { if let v = input[k] { parts.append(flat(v)) } ; if parts.count == 2 { break } }
        if parts.isEmpty {
            for k in input.keys.sorted().prefix(2) { parts.append("\(k): \(flat(input[k] as Any))") }
        }
        return Redact.clean(parts.joined(separator: " \u{00B7} "), cap: 240)
    }

    private static func flat(_ v: Any) -> String {
        let s = (v as? String) ?? ((v is NSNumber || v is Bool) ? "\(v)" : (String(data: (try? JSONSerialization.data(withJSONObject: v)) ?? Data(), encoding: .utf8) ?? ""))
        return s.replacingOccurrences(of: "\n", with: " ")
    }
}

/// Reads the agent's stream-json and turns it into trace events: thinking, tool calls with timing, tool results, screenshots.
struct TraceParser {
    private var started: [String: Date] = [:]
    private var seenTools = Set<String>()
    private var seenThinking = Set<String>()
    var fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }

    private static let marker = try? NSRegularExpression(pattern: #"\[screenshot:\s*(/[^\]\n]*?\.(?:png|jpe?g|webp|heic))[^\]\n]*\]"#, options: [.caseInsensitive])

    static func screenshotPaths(in text: String) -> [String] {
        guard let re = marker else { return [] }
        return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range(at: 1), in: text).map { String(text[$0]).trimmingCharacters(in: .whitespaces) }
        }
    }

    mutating func feed(_ obj: [String: Any], now: Date = Date()) -> [TraceEvent] {
        guard let type = obj["type"] as? String, type == "assistant" || type == "user",
              let message = obj["message"] as? [String: Any], let content = message["content"] as? [[String: Any]] else { return [] }
        var out: [TraceEvent] = []
        for block in content {
            switch block["type"] as? String {
            case "thinking":
                let t = (block["thinking"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty, seenThinking.insert(t).inserted { out.append(.thinking(t)) }
            case "tool_use":
                guard type == "assistant", let id = block["id"] as? String, seenTools.insert(id).inserted else { continue }
                let tool = block["name"] as? String ?? ""
                let input = block["input"] as? [String: Any] ?? [:]
                started[id] = now
                out.append(.toolStarted(TraceStep(id: id, tool: tool, title: TraceNames.title(tool: tool, input: input),
                                                  input: TraceNames.summary(tool: tool, input: input), startedAt: now)))
            case "tool_result":
                guard type == "user", let id = block["tool_use_id"] as? String, let t0 = started.removeValue(forKey: id) else { continue }
                var text = ""
                if let s = block["content"] as? String { text = s }
                else if let parts = block["content"] as? [[String: Any]] {
                    text = parts.compactMap { ($0["type"] as? String) == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
                }
                out.append(.toolFinished(id: id, output: Redact.clean(text), ms: max(0, Int(now.timeIntervalSince(t0) * 1000))))
                for p in Self.screenshotPaths(in: text) where fileExists(p) { out.append(.screenshot(p)) }
            default: break
            }
        }
        return out
    }
}

/// Thread-safe holder for the trace of the turn in progress (events arrive on the agent's reader thread).
final class TraceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var builder = TraceBuilder()
    func apply(_ e: TraceEvent) { lock.lock(); builder.apply(e); lock.unlock() }
    func addSpoken(_ t: String) { lock.lock(); builder.addSpoken(t); lock.unlock() }
    func addNote(_ t: String) { lock.lock(); builder.addNote(t); lock.unlock() }
    func reset() { lock.lock(); builder = TraceBuilder(); lock.unlock() }
    var trace: Trace { lock.lock(); defer { lock.unlock() }; return builder.trace }
}
