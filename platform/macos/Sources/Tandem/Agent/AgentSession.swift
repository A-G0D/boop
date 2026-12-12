import Foundation

/// Runs what the user said through a real agent (Claude Code, headless) and reports progress.
/// The lead is Claude Haiku for speed. For heavier work it calls `delegate.sh`, which hands the task to a
/// DeepSeek worker by default or to a Haiku worker. Everything is read-only for now.
/// By default the lead is a WARM process (claude stream-json input mode) kept alive per chat, so a turn costs model latency only;
/// the original spawn-per-turn path remains as the fallback (UserDefaults `warmLead` = false, or when the warm path fails).
final class AgentSession {
    static let leadScript = Repo.path("agent/lead.sh")
    static let mcpConfig = Repo.agentHome + "/mcp.json"
    static let delegatePath = Repo.path("agent/delegate.sh")
    static let workDir = Repo.agentHome

    var onActivity: ((String) -> Void)?
    var onTextDelta: ((String) -> Void)?
    var onReply: ((String) -> Void)?
    var onFailure: ((String) -> Void)?
    /// Thinking, tool calls (with timing and result excerpts) and screenshots, in the order they happen.
    var onTrace: ((TraceEvent) -> Void)?
    /// The agent's session id after a turn (nil when a stale session had to be dropped).
    var onSession: ((String?) -> Void)?

    // MARK: state

    /// Warm path switch: UserDefaults `warmLead` (default ON). `warmOverride` is for tests.
    var warmOverride: Bool?
    var warmEnabled: Bool {
        if let o = warmOverride { return o }
        return (UserDefaults.standard.object(forKey: "warmLead") as? Bool) ?? true
    }
    /// How the lead process is launched: executable plus leading arguments (the claude arguments follow). Tests point it at a stub.
    var launcher: (exe: String, prefix: [String]) = ("/bin/bash", [AgentSession.leadScript])
    var idleTimeout: TimeInterval = 600       // no turn for this long: the warm process is shut down (respawned on demand)
    var turnTimeout: TimeInterval = 120       // hard stop per turn
    var interruptGrace: TimeInterval = 3      // an interrupted turn must report within this, else the process is killed
    var recycleTurns = 40                     // a warm process is replaced (with --resume) after this many turns ...
    var recycleTokens = 150_000               // ... or when the last prompt was this large
    var autoPrewarm = true                    // spawn the warm process when the chat (session / screenshot folder) is set
    var extraEnv: [String: String] = [:]      // tests only

    var process: Process?             // one-shot path
    var warm: WarmProc?
    var _sessionId: String?
    /// The session to --resume on the next question. The app sets it per chat (nil = a fresh conversation).
    var sessionID: String? {
        get { lock.lock(); defer { lock.unlock() }; return _sessionId }
        set {
            lock.lock()
            let changed = _sessionId != newValue
            _sessionId = newValue
            if changed { sessionEpoch += 1 }
            lock.unlock()
            if changed { schedulePrewarm() }
        }
    }
    var sessionEpoch = 0
    var generation = 0
    var prewarmToken = 0
    var warmFailures = 0
    var warmDisabledUntil = Date.distantPast
    let lock = NSRecursiveLock()

    /// One user turn: its own parser and scrubbers so a cancelled turn can never leak into the next one.
    final class Turn {
        let gen: Int, text: String, attempt: Int, epoch: Int
        var deep = false             // this attempt runs with thinking on (a hard question, or a <think-harder/> retry)
        var head = ""                // the reply's first characters, held until they cannot be <think-harder/>
        var headDone = false
        var cancelled = false
        var resumed: String?
        var parser = TraceParser()
        var marker = ScreenshotMarkerFilter()
        var scrub = StreamScrubber()
        var finalText: String?
        var sawError = false
        var sawText = false
        var sessionSeen: String?
        var promptTokens = 0
        let started = Date()
        let usage = UsageTally()     // token accounting for scripts/usage_report.py (UsageLog.swift)
        init(gen: Int, text: String, attempt: Int, epoch: Int) { self.gen = gen; self.text = text; self.attempt = attempt; self.epoch = epoch }
    }

    /// A long-lived `claude -p --input-format stream-json` process and its queue of in-flight turns (FIFO: one `result` per turn).
    final class WarmProc {
        let process = Process()
        let stdin = Pipe(), out = Pipe()
        let q = DispatchQueue(label: "tandem.warmlead")
        var turns: [Turn] = []
        var boundSession: String?
        let resumeArg: String?
        let shots: String?
        let engine: String
        var thinking: Int
        var turnsDone = 0
        var promptTokens = 0
        var lastActivity = Date()
        let spawned = Date()
        var retired = false          // we are shutting it down on purpose
        var staleResume = false      // exited right after start because --resume pointed at nothing
        var buffer = Data()
        init(resume: String?, shots: String?, engine: String, thinking: Int) {
            resumeArg = resume; boundSession = resume; self.shots = shots; self.engine = engine; self.thinking = thinking
        }
        var alive: Bool { process.isRunning && !retired }
        func send(_ obj: [String: Any]) -> Bool {
            guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return false }
            data.append(0x0A)
            do { try stdin.fileHandleForWriting.write(contentsOf: data); return true } catch { return false }
        }
    }

    var nowLine: String {
        let f = DateFormatter(); f.dateFormat = "EEEE, MMMM d, yyyy 'at' h:mm a zzz"
        return f.string(from: Date())
    }

    /// One-shot path: persona, tool rules and the control/computer/vision/voice-tag sections live in PromptLibrary.
    var systemPrompt: String { PromptLibrary.system(now: nowLine, delegatePath: Self.delegatePath) }
    /// Warm path: no clock in the prompt (it would go stale); each message carries a `[now: ...]` line instead.
    var warmSystemPrompt: String { PromptLibrary.systemWarm(delegatePath: Self.delegatePath) }

    var allowedTools: String {
        [
            "Read", "Glob", "Grep", "WebSearch", "WebFetch",
            "Bash(\(Self.delegatePath):*)",
            "Bash(ls:*)", "Bash(git status:*)", "Bash(git log:*)", "Bash(git diff:*)",
            "Bash(df:*)", "Bash(uptime:*)", "Bash(date:*)", "Bash(sw_vers:*)", "Bash(vm_stat:*)", "Bash(pmset -g batt:*)",
            "Bash(rg:*)", "Bash(wc:*)", "Bash(head:*)", "Bash(tail:*)", "Bash(git branch:*)", "Bash(git show:*)", "Bash(git remote -v:*)",
            // the user's LG knowledge graph: read-only tools only (no file proposals, no agent runs)
            "mcp__local-graph__graph_search", "mcp__local-graph__graph_read",
            "mcp__local-graph__graph_related", "mcp__local-graph__graph_activity",
            // Tandem's toolkit (projects, machine, jobs). Anything that changes things confirms by voice inside the tool.
            "mcp__tandem-tools",
        ].joined(separator: ",")
    }

    /// The claude arguments shared by both paths (everything after `-p [text]`, minus the system prompt).
    func commonArgs(system: String, resume: String?) -> [String] {
        var args = ["--output-format", "stream-json", "--verbose", "--include-partial-messages",
                    "--setting-sources", "project", "--permission-mode", "default",
                    "--allowedTools", LeadEngine.withoutCloudTools(allowedTools),
                    "--disallowedTools", (PromptLean.enabled ? PromptLean.disallowedTools : "Agent,Task,Workflow") + (LeadEngine.isLocal ? ",WebSearch,WebFetch" : ""),
                    // startup diet (measured with a lead-turn bench, archived): no skills, no Chrome integration, a short built-in tool
                    // list (less schema to prefill) and per-machine prompt sections moved out of the cached system prompt
                    "--disable-slash-commands", "--no-chrome", "--exclude-dynamic-system-prompt-sections",
                    "--tools", LeadEngine.withoutCloudTools(PromptLean.enabled ? PromptLean.builtinTools : "Read,Glob,Grep,WebSearch,WebFetch,Bash"),
                    "--add-dir", NSHomeDirectory(),
                    PromptLean.enabled && PromptLean.replaceBasePrompt ? "--system-prompt" : "--append-system-prompt", system]
        if FileManager.default.fileExists(atPath: Self.mcpConfig) { args += ["--mcp-config", Self.mcpConfig, "--strict-mcp-config"] }
        if let sid = resume { args += ["--resume", sid] }
        return args
    }

    func makeEnv(thinking: Int, shots: String?, engine: String) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(NSHomeDirectory())/.local/bin:\(NSHomeDirectory())/.local/share/mise/installs/jq/latest:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        env["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
        env["DISABLE_AUTOUPDATER"] = "1"; env["CLAUDE_CODE_DISABLE_AUTO_MEMORY"] = "1"; env["DISABLE_TELEMETRY"] = "1"
        if let d = shots { env["TANDEM_SHOTS_DIR"] = d }
        // Thinking is OFF by default (ThinkingTier): lead.sh then sends DeepSeek thinking:{type:disabled}, the only switch
        // that reliably stops it. The tier is fixed for the process lifetime, so a tier change respawns the warm process.
        env["MAX_THINKING_TOKENS"] = String(thinking)
        env["TANDEM_THINKING"] = thinking > 0 ? "on" : "off"
        env["TANDEM_LEAD"] = engine
        for (k, v) in extraEnv { env[k] = v }
        return env
    }

    var engineName: String { LeadEngine.current }

    /// Thinking tokens for a turn. Local: always the fast tier (a tier change respawns the process, which re-reads the whole prompt).
    func thinkingBudget(for text: String, deep: Bool) -> Int {
        if LeadEngine.isLocal { return ThinkingTier.fast }
        return deep ? ThinkingTier.deep : ThinkingTier.start(for: text)
    }
    /// A local model may need minutes for its first prompt.
    var turnLimit: TimeInterval { LeadEngine.isLocal ? max(turnTimeout, 600) : turnTimeout }

    /// Runs a turn's callbacks only while that turn is the current one. The lock is held meanwhile, and cancel() needs the same
    /// lock to end the turn, so once cancel() has returned no callback of the old turn is running or can still start.
    func emit(_ t: Turn, _ body: () -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard t.gen == generation, !t.cancelled else { return }
        body()
    }

    // MARK: public API

    /// The current chat's screenshot folder, handed to the agent process as TANDEM_SHOTS_DIR (a new folder = a new warm process).
    var shotsDir: URL? { didSet { if oldValue != shotsDir { schedulePrewarm() } } }

    /// Forget the conversation (used when switching the model behind the answers).
    func resetSession() { sessionID = nil }

    /// Stops the current turn. Warm path: interrupts it and keeps the process; late events of that turn are dropped.
    func cancel() {
        lock.lock(); generation += 1
        let p = process; process = nil
        var interrupt: WarmProc?
        if let w = warm { for t in w.turns where !t.cancelled { t.cancelled = true; interrupt = w } }
        lock.unlock()
        if let p, p.isRunning { p.terminate() }
        if let w = interrupt {
            _ = w.send(["type": "control_request", "request_id": "int-\(UUID().uuidString.prefix(8))", "request": ["subtype": "interrupt"]])
            DispatchQueue.global().asyncAfter(deadline: .now() + interruptGrace) { [weak self, weak w] in
                guard let self, let w else { return }
                self.lock.lock(); let stuck = w.turns.contains { $0.cancelled } && self.warm === w; self.lock.unlock()
                if stuck { EventLog.write("agent: interrupt not acknowledged, restarting the warm process"); self.retire(w) }
            }
        }
    }

    func ask(_ text: String, retried: Bool = false) {
        cancel()
        lock.lock(); let gen = generation; lock.unlock()
        if warmEnabled, Date() >= warmDisabledUntil { runWarm(text, gen: gen, attempt: 0) }
        else { retireWarm(); runOneShot(text, gen: gen, retried: retried) }
    }

    /// Starts the warm process now if it is not running for the current chat (call at wake-word time or when a chat opens).
    func prewarm() {
        guard warmEnabled, Date() >= warmDisabledUntil else { return }
        lock.lock(); defer { lock.unlock() }
        if let w = warm, w.turns.contains(where: { !$0.cancelled }) { return }   // busy
        _ = ensureWarmLocked(thinking: ThinkingTier.fast, anyTier: true)
    }

    func schedulePrewarm() {
        guard autoPrewarm else { return }
        lock.lock(); prewarmToken += 1; let tok = prewarmToken; lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            self.lock.lock(); let current = tok == self.prewarmToken; self.lock.unlock()
            if current { self.prewarm() }
        }
    }

    /// Stops the warm process (app quit, tests).
    func shutdown() { retireWarm() }

    /// A turn is in flight (the chat pool never evicts a busy session).
    var isBusy: Bool {
        lock.lock(); defer { lock.unlock() }
        return (warm?.turns.contains { !$0.cancelled } ?? false) || (process?.isRunning ?? false)
    }

}
