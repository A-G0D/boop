import Foundation

extension AgentSession {
    // MARK: warm path

    /// `anyTier`: a live process of the other thinking tier is fine (prewarm must not respawn one just for the tier).
    func ensureWarmLocked(thinking: Int, anyTier: Bool = false) -> WarmProc? {
        let shots = shotsDir?.path, engine = engineName, sid = _sessionId
        if let w = warm {
            if w.alive, w.boundSession == sid, w.shots == shots, w.engine == engine, anyTier || (w.thinking > 0) == (thinking > 0) { return w }
            if w.alive, (w.thinking > 0) != (thinking > 0) { EventLog.write("agent: thinking \(thinking > 0 ? "on" : "off") for this turn, restarting the warm process (resume \(w.boundSession ?? sid ?? "none"))") }
            retire(w)
        }
        try? FileManager.default.createDirectory(atPath: Self.workDir, withIntermediateDirectories: true)
        signal(SIGPIPE, SIG_IGN)
        let w = WarmProc(resume: sid, shots: shots, engine: engine, thinking: thinking)
        let p = w.process
        p.executableURL = URL(fileURLWithPath: launcher.exe)
        p.arguments = launcher.prefix + ["-p", "--input-format", "stream-json"] + commonArgs(system: warmSystemPrompt, resume: sid)
        p.currentDirectoryURL = URL(fileURLWithPath: Self.workDir)
        p.environment = makeEnv(thinking: thinking, shots: shots, engine: engine)
        p.standardInput = w.stdin
        p.standardOutput = w.out
        p.standardError = FileHandle.nullDevice
        w.out.fileHandleForReading.readabilityHandler = { [weak self, weak w] handle in
            let chunk = handle.availableData
            guard let w else { handle.readabilityHandler = nil; return }
            if chunk.isEmpty { handle.readabilityHandler = nil; return }
            w.q.async { self?.feed(chunk, w) }
        }
        p.terminationHandler = { [weak self] proc in
            w.out.fileHandleForReading.readabilityHandler = nil
            w.q.async {
                if let rest = try? w.out.fileHandleForReading.readToEnd(), !rest.isEmpty { self?.feed(rest, w) }
                self?.warmExited(w, status: proc.terminationStatus)
            }
        }
        do { try p.run() } catch {
            EventLog.write("agent: warm spawn failed: \(error.localizedDescription)")
            return nil
        }
        warm = w
        EventLog.write("agent: warm process started (pid \(p.processIdentifier), resume \(sid ?? "none"))")
        scheduleIdle(w)
        return w
    }

    func retire(_ w: WarmProc) {
        lock.lock()
        w.retired = true
        if warm === w { warm = nil }
        lock.unlock()
        if w.process.isRunning { w.process.terminate() }
    }

    func retireWarm() { lock.lock(); let w = warm; lock.unlock(); if let w { retire(w) } }

    func scheduleIdle(_ w: WarmProc, after delay: TimeInterval? = nil) {
        DispatchQueue.global().asyncAfter(deadline: .now() + (delay ?? idleTimeout) + 0.2) { [weak self, weak w] in
            guard let self, let w else { return }
            self.lock.lock()
            let idle = self.warm === w && w.turns.isEmpty && Date().timeIntervalSince(w.lastActivity) >= self.idleTimeout
            let again = self.warm === w && !idle
            let remaining = max(0.1, self.idleTimeout - Date().timeIntervalSince(w.lastActivity))
            self.lock.unlock()
            if idle { EventLog.write("agent: warm process idle, shutting down"); self.retire(w) }
            else if again { self.scheduleIdle(w, after: remaining) }
        }
    }

    func runWarm(_ text: String, gen: Int, attempt: Int, deep: Bool = false) {
        let budget = thinkingBudget(for: text, deep: deep)
        lock.lock()
        guard gen == generation else { lock.unlock(); return }   // superseded while we were retrying
        guard let w = ensureWarmLocked(thinking: budget) else {
            lock.unlock(); noteWarmFailure(); runOneShot(text, gen: gen, retried: false, deep: deep); return
        }
        let turn = Turn(gen: gen, text: text, attempt: attempt, epoch: sessionEpoch)
        turn.deep = deep || budget > 0      // `deep` alone ends the <think-harder/> retry when the engine has no deep tier
        turn.resumed = (w.turnsDone == 0 && w.turns.isEmpty) ? w.resumeArg : nil
        w.turns.append(turn)
        w.lastActivity = Date()
        var ok = true
        // (no set_max_thinking_tokens: DeepSeek ignores it mid-session; the process was spawned with the right tier)
        // the clock goes in every message: the warm process's system prompt cannot carry it
        let stamped = "[now: \(nowLine)]\n\(text)"
        ok = ok && w.send(["type": "user", "message": ["role": "user", "content": [["type": "text", "text": stamped]]]])
        lock.unlock()
        emit(turn) { onActivity?("Thinking") }
        if !ok { EventLog.write("agent: warm write failed"); if w.process.isRunning { w.process.terminate() } }

        let limit = turnLimit
        DispatchQueue.global().asyncAfter(deadline: .now() + limit) { [weak self, weak w, weak turn] in
            guard let self, let w, let turn else { return }
            self.lock.lock(); defer { self.lock.unlock() }
            guard w.turns.contains(where: { $0 === turn }), !turn.cancelled else { return }
            w.turns.removeAll { $0 === turn }
            EventLog.write("agent: turn timed out after \(Int(limit))s")
            self.retire(w)
            self.emit(turn) { self.onFailure?(LeadEngine.unreachable) }
            turn.cancelled = true
        }
    }

    func noteWarmFailure() {
        lock.lock()
        warmFailures += 1
        if warmFailures >= 3 { warmDisabledUntil = Date().addingTimeInterval(600); warmFailures = 0; EventLog.write("agent: warm path keeps failing, using one-shot for 10 min") }
        lock.unlock()
    }

    func feed(_ chunk: Data, _ w: WarmProc) {
        w.buffer.append(chunk)
        while let nl = w.buffer.firstIndex(of: 0x0A) {
            let line = w.buffer.subdata(in: w.buffer.startIndex..<nl)
            w.buffer.removeSubrange(w.buffer.startIndex...nl)
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            warmEvent(obj, w)
        }
    }

    func warmEvent(_ obj: [String: Any], _ w: WarmProc) {
        let type = obj["type"] as? String
        lock.lock(); let t = w.turns.first; let cancelled = t?.cancelled ?? false; lock.unlock()
        guard let t else {
            // a result with no turn in flight: a --resume that points at nothing makes the process report and exit
            if type == "result", (obj["is_error"] as? Bool) == true, w.resumeArg != nil, w.turnsDone == 0 { w.staleResume = true }
            return
        }
        UsageLog.observe(obj, tally: t.usage, chat: shotsDir?.lastPathComponent, deep: t.deep, started: t.started,
                         kind: t.attempt > 0 ? "retry" : cancelled ? "cancelled" : w.turnsDone == 0 ? (t.resumed != nil ? "first_resumed" : "first_fresh") : "warm")
        if cancelled {
            // an interrupted turn: drop everything it still says, but its `result` ends it and frees the queue
            if type == "result" {
                lock.lock()
                w.turns.removeAll { $0 === t }; w.lastActivity = Date()
                var adopted: String?
                if let sid = obj["session_id"] as? String, w.boundSession == nil, !w.retired {
                    w.boundSession = sid
                    if _sessionId == nil, sessionEpoch == t.epoch { _sessionId = sid; adopted = sid }
                }
                lock.unlock()
                if let adopted { onSession?(adopted) }
            }
            return
        }
        emit(t) { for e in t.parser.feed(obj) { onTrace?(e) } }
        handle(obj, turn: t, warm: w)
        if type == "result" { finishWarm(t, w, obj) }
    }

    func finishWarm(_ t: Turn, _ w: WarmProc, _ obj: [String: Any]) {
        lock.lock()
        w.turns.removeAll { $0 === t }
        w.turnsDone += 1; w.lastActivity = Date(); w.promptTokens = t.promptTokens
        let current = !t.cancelled
        let badResume = t.sawError && !t.sawText && t.resumed != nil
        let recycle = w.turns.isEmpty && (w.turnsDone >= recycleTurns || w.promptTokens >= recycleTokens)
        if !badResume { warmFailures = 0 }
        lock.unlock()
        guard current else { return }
        EventLog.write(String(format: "agent warm turn %d finished in %.1fs", w.turnsDone, Date().timeIntervalSince(t.started)))
        if badResume {
            // the saved session could not be resumed (expired or gone): start this chat's agent fresh, once
            EventLog.write("agent: resume of \(t.resumed ?? "") failed, retrying fresh")
            retire(w)
            sessionID = nil; onSession?(nil)
            runWarm(t.text, gen: t.gen, attempt: t.attempt + 1, deep: t.deep)
            return
        }
        emit(t) {
            if let f = t.finalText, !f.isEmpty, !t.sawError { onReply?(ReplyScrubber.cleanDisplay(f)) }
            else { onFailure?(failureText(t)) }
        }
        if recycle {
            EventLog.write("agent: recycling warm process (turns \(w.turnsDone), prompt tokens \(w.promptTokens))")
            retire(w); schedulePrewarm()
        }
    }

    /// The agent's own error text, or for the local engine a sentence that says what to check (the raw error goes to the log).
    func failureText(_ t: Turn) -> String {
        guard LeadEngine.isLocal else { return t.finalText ?? LeadEngine.unreachable }
        EventLog.write("agent: local engine failed: \((t.finalText ?? "no reply").prefix(200))")
        return LeadEngine.unreachable
    }

    func warmExited(_ w: WarmProc, status: Int32) {
        lock.lock()
        if warm === w { warm = nil }
        let pending = w.turns.filter { !$0.cancelled }
        w.turns.removeAll()
        let stale = w.staleResume
        lock.unlock()
        if stale && pending.isEmpty && !w.retired {
            EventLog.write("agent: saved session \(w.resumeArg ?? "") is gone, dropping it")
            lock.lock(); let same = _sessionId == w.resumeArg; lock.unlock()
            if same { sessionID = nil; onSession?(nil) }
        }
        guard let t = pending.last else { return }   // idle exit, or only interrupted turns were pending
        EventLog.write("agent: warm process exited (status \(status)) during a turn")
        if t.sawText { emit(t) { onFailure?(LeadEngine.unreachable) }; return }
        if t.attempt == 0 {
            if w.turnsDone == 0, w.resumeArg != nil || stale {   // died on its first turn while resuming: the session is bad
                sessionID = nil; onSession?(nil)
            }
            noteWarmFailure()
            runWarm(t.text, gen: t.gen, attempt: 1, deep: t.deep)
        } else {
            noteWarmFailure()
            lock.lock(); let current = (t.gen == generation); lock.unlock()
            if current { runOneShot(t.text, gen: t.gen, retried: false, deep: t.deep) }   // warm path is not working: the plain one-shot way
        }
    }
}
