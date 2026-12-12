import Foundation

extension AgentSession {
    // MARK: event handling (both paths)

    func handle(_ obj: [String: Any], turn: Turn, warm w: WarmProc?) {
        lock.lock(); defer { lock.unlock() }      // held through the callbacks: see emit()
        guard turn.gen == generation, !turn.cancelled else { return }
        switch obj["type"] as? String {
        case "assistant":
            guard let message = obj["message"] as? [String: Any], let content = message["content"] as? [[String: Any]] else { return }
            for item in content where (item["type"] as? String) == "tool_use" {
                onActivity?(Self.label(tool: item["name"] as? String ?? "", input: item["input"] as? [String: Any] ?? [:]))
            }
        case "stream_event":
            guard let event = obj["event"] as? [String: Any] else { return }
            if (event["type"] as? String) == "content_block_delta",
               let delta = event["delta"] as? [String: Any], (delta["type"] as? String) == "text_delta",
               var raw = delta["text"] as? String {
                if !turn.headDone {
                    // <think-harder/> as the first thing in the reply: re-ask this turn with thinking on (once per turn)
                    turn.head += raw
                    switch ThinkingTier.headCheck(turn.head) {
                    case .wait: return
                    case .tag(let rest):
                        turn.headDone = true
                        if !turn.deep { thinkHarder(turn, warm: w); return }
                        raw = rest                                                   // already deep: just drop the tag
                    case .text: turn.headDone = true; raw = turn.head
                    }
                    turn.head = ""
                }
                let text = turn.scrub.feed(turn.marker.feed(raw)); if !text.isEmpty { turn.sawText = true; onTextDelta?(text) }
            }
            else if (event["type"] as? String) == "message_stop" { let rest = turn.scrub.flush(); if !rest.isEmpty { turn.sawText = true; onTextDelta?(rest) } }
            else if (event["type"] as? String) == "message_start" { turn.marker.reset(); turn.scrub.reset(); onTextDelta?("\u{0001}") }   // new assistant message
        case "result":
            if !turn.headDone, !turn.head.isEmpty { turn.headDone = true; let h = turn.scrub.feed(turn.marker.feed(turn.head)); turn.head = ""; if !h.isEmpty { turn.sawText = true; onTextDelta?(h) } }
            let rest = turn.scrub.flush(); if !rest.isEmpty { turn.sawText = true; onTextDelta?(rest) }
            turn.sawError = (obj["is_error"] as? Bool) ?? false
            turn.finalText = (obj["result"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let u = obj["usage"] as? [String: Any] {
                turn.promptTokens = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"].reduce(0) { $0 + ((u[$1] as? Int) ?? 0) }
            }
            // a failed --resume reports the dead id back: do not adopt it
            let deadResume = turn.sawError && !turn.sawText && turn.resumed != nil
            if let sid = obj["session_id"] as? String, !deadResume {
                lock.lock(); _sessionId = sid; w?.boundSession = sid; lock.unlock()
                turn.sessionSeen = sid
                onSession?(sid)
            }
        default: break
        }
    }

    /// The fast attempt asked for <think-harder/>: drop it before anything was shown or spoken and run the same turn again
    /// on a thinking-enabled lead (the warm process is respawned with --resume on the deep tier). Once per turn: the deep
    /// attempt ignores the tag.
    func thinkHarder(_ t: Turn, warm w: WarmProc?) {
        lock.lock()
        guard t.gen == generation, !t.cancelled else { lock.unlock(); return }
        t.cancelled = true
        let p = process
        lock.unlock()
        EventLog.write("agent: <think-harder/> at the start of the reply, asking again with thinking on")
        onActivity?("Thinking harder")
        if let w {
            _ = w.send(["type": "control_request", "request_id": "int-\(UUID().uuidString.prefix(8))", "request": ["subtype": "interrupt"]])
            runWarm(t.text, gen: t.gen, attempt: t.attempt, deep: true)
        } else {
            if let p, p.isRunning { p.terminate() }
            runOneShot(t.text, gen: t.gen, retried: true, deep: true)
        }
    }

    static func label(tool: String, input: [String: Any]) -> String {
        switch tool {
        case "Read": return "Reading a file"
        case "Glob", "Grep": return "Searching files"
        case "WebSearch": return "Searching the web"
        case "WebFetch": return "Reading a page"
        case "Bash":
            let cmd = (input["command"] as? String) ?? ""
            if cmd.contains("delegate.sh") {
                if LeadEngine.isLocal { return "Asking a local worker" }
                if cmd.contains(" haiku") { return "Asking a Haiku worker" }
                return "Asking DeepSeek"
            }
            return "Checking the machine"
        default:
            if tool.hasPrefix("mcp__local-graph") { return "Searching your graph" }
            if tool.hasPrefix("mcp__tandem-tools__") {
                switch String(tool.dropFirst("mcp__tandem-tools__".count)) {
                case "projects_list", "project_overview", "project_changes", "project_todos": return "Checking your projects"
                case "project_read", "project_search": return "Looking through the code"
                case "project_ask": return LeadEngine.isLocal ? "Asking a local worker about it" : "Asking DeepSeek about it"
                case "project_action": return "Running a project check"
                case "project_task": return "Setting up a worker"
                case "jobs", "job_result", "job_cancel": return "Checking your tasks"
                case "system_status", "processes", "services", "disk_report": return "Checking the machine"
                case "service_control": return "Managing a service"
                case "usage_status": return "Checking your usage"
                case "github_overview": return "Checking GitHub"
                case "notes_search": return "Checking your notes"
                case "deep_think": return "Thinking it through"
                default: return "Working"
                }
            }
            return "Working"
        }
    }
}
