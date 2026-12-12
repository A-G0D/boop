import Foundation

extension AgentSession {
    // MARK: one-shot path (the original behaviour, kept as the fallback)

    func startOneShot(_ text: String, retried: Bool) {
        cancel()
        lock.lock(); let gen = generation; lock.unlock()
        runOneShot(text, gen: gen, retried: retried)
    }

    func runOneShot(_ text: String, gen: Int, retried: Bool, deep: Bool = false) {
        let budget = thinkingBudget(for: text, deep: deep)
        try? FileManager.default.createDirectory(atPath: Self.workDir, withIntermediateDirectories: true)
        let resumed = sessionID
        // same prompt shape as the warm path: a clock-free system prompt (a resumed session keeps the system prompt it started with, so a
        // clock in it goes stale) and the live clock in the message tail (cache bench, archived)
        let args = launcher.prefix + ["-p", "[now: \(nowLine)]\n\(text)"] + commonArgs(system: warmSystemPrompt, resume: resumed)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: launcher.exe)
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: Self.workDir)
        p.environment = makeEnv(thinking: budget, shots: shotsDir?.path, engine: engineName)
        p.standardInput = FileHandle.nullDevice
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice

        var buffer = Data()
        let turn = Turn(gen: gen, text: text, attempt: 0, epoch: 0)
        turn.deep = deep || budget > 0
        turn.resumed = resumed

        out.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            let chunk = handle.availableData
            if chunk.isEmpty { return }
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: buffer.startIndex..<nl)
                buffer.removeSubrange(buffer.startIndex...nl)
                guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                self.emit(turn) { for e in turn.parser.feed(obj) { self.onTrace?(e) } }
                UsageLog.observe(obj, tally: turn.usage, chat: self.shotsDir?.lastPathComponent, deep: turn.deep, started: turn.started, kind: "oneshot")
                self.handle(obj, turn: turn, warm: nil)
            }
        }

        p.terminationHandler = { [weak self] proc in
            out.fileHandleForReading.readabilityHandler = nil
            guard let self else { return }
            self.lock.lock(); let current = (gen == self.generation) && !turn.cancelled; self.lock.unlock()
            guard current else { return }      // superseded, or replaced by a <think-harder/> retry
            EventLog.write(String(format: "agent finished in %.1fs (status %d)", Date().timeIntervalSince(turn.started), proc.terminationStatus))
            if let t = turn.finalText, !t.isEmpty, !turn.sawError { self.emit(turn) { self.onReply?(ReplyScrubber.cleanDisplay(t)) } }
            else if resumed != nil, !retried, !turn.sawText {
                // the saved session could not be resumed (expired or gone): start this chat's agent fresh, once
                EventLog.write("agent: resume of \(resumed ?? "") failed, retrying fresh")
                self.sessionID = nil; self.onSession?(nil)
                self.startOneShot(text, retried: true)
            }
            else { self.emit(turn) { self.onFailure?(self.failureText(turn)) } }
        }

        // started under the lock: a cancel() that came first means it never starts, one that comes later sees `process` and ends it
        lock.lock()
        guard gen == generation else { lock.unlock(); out.fileHandleForReading.readabilityHandler = nil; return }
        do { try p.run(); process = p } catch {
            lock.unlock()
            emit(turn) { onFailure?("I couldn't start my agent: \(error.localizedDescription)") }
            return
        }
        lock.unlock()
        emit(turn) { onActivity?("Thinking") }

        // hard stop so a stuck agent cannot hold the overlay forever
        DispatchQueue.global().asyncAfter(deadline: .now() + turnLimit) { [weak self, weak p] in
            guard let self, let p, p.isRunning else { return }
            self.lock.lock(); let current = (gen == self.generation); self.lock.unlock()
            if current { p.terminate() }
        }
    }
}
