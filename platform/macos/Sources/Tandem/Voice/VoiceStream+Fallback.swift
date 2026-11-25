import AVFoundation

extension VoiceStream {
    // MARK: engine health, fallback to the batch voice


    func setStatus(_ s: String) {
        lock.lock(); status = s; lock.unlock()
        DispatchQueue.main.async { self.onStatus?(s) }
    }

    func stat(job: UInt32, rtf: Double, slowestMs: Double, firstMs: Double) {
        lock.lock()
        let isStream = watching.contains(job) && outstandingJobs.contains(job)
        if firstMs > 0 { lastFirstAudioMs = firstMs }
        if rtf > 0 { lastRTF = rtf }
        if rtf > fallbackRTF { rtfHigh += 1 } else if rtf > 0 { rtfHigh = 0 }
        let trip = isStream && (rtfHigh >= 2 || rtf > 1.25)
        let warn = rtf > 0.75 && helper == nil
        lock.unlock()
        setStatus(String(format: "Streaming voice: %@, first audio %.0f ms, speed %.2fx real time%@", String(voiceID.dropFirst(7)),
                         lastFirstAudioMs, rtf, fallbackCount > 0 ? ", \(fallbackCount) fallback\(fallbackCount == 1 ? "" : "s")" : ""))
        if warn { DispatchQueue.main.async { self.ensureHelper() } }     // getting slow: have the batch voice ready in case
        if trip { DispatchQueue.main.async { self.armFallback(job: job, reason: String(format: "realtime factor %.2f", rtf)) } }
    }

    func startWatchdog(_ job: UInt32) {
        lock.lock(); let new = watching.insert(job).inserted; lock.unlock()
        guard new else { return }
        func tick() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let open = self.outstandingJobs.contains(job) && !self.fbActive
                let idle = self.idleJobs.contains(job)
                let last = self.lastPCMAt[job]
                let opened = self.streamOpenedAt
                let isOpen = self.streamJob == job
                self.lock.unlock()
                guard open else { self.lock.lock(); self.watching.remove(job); self.lock.unlock(); return }
                if !idle {
                    if let last, Date().timeIntervalSince(last) * 1000 > self.stallMs {
                        self.fallBack(String(format: "no audio for %.0f ms", Date().timeIntervalSince(last) * 1000), job: job); return
                    }
                    if last == nil, isOpen, let o = opened, Date().timeIntervalSince(o) > 2.5 {
                        self.fallBack("no first audio after 2.5 s", job: job); return
                    }
                }
                tick()
            }
        }
        tick()
    }

    /// The streaming engine cannot keep up: what it has already produced plays out, the words it has not produced go to
    /// the Kokoro helper (started now if needed), and so does the rest of this answer. Streaming is retried after 60 s.
    func fallBack(_ reason: String, job requested: UInt32? = nil) {
        releaseHeldAudio()                                // what is already here plays
        lock.lock()
        let job = requested ?? streamJob
        guard job != 0, outstandingJobs.contains(job), !fbActive, let item = queue.first(where: { $0.id == job }) else { lock.unlock(); return }
        let stillFeeding = streamJob == job               // the LLM is still writing this answer: later text follows it
        let margin = Int(0.3 * sampleRate)
        let covered = item.words.filter { $0.offset + margin <= item.received }.count
        let words = Self.serverWords(item.text)
        let k = min(covered, words.count)
        item.handedOff = k
        let rest = words[k...].joined(separator: " ")
        outstandingJobs.remove(job)                       // later audio of this job is dropped; what was received plays
        idleJobs.remove(job)
        if stillFeeding { streamJob = 0; chunking = false }
        fbActive = true; chunker.reset()
        fallbackCount += 1
        fbCooldownUntil = Date().addingTimeInterval(60)
        lock.unlock()
        send(["op": "cancel"])
        EventLog.write("voice: streaming engine fell back to \(Self.fallbackVoice) for the rest of the answer (\(reason)); \(k) words were already spoken, \(words.count - k) handed over")
        setStatus("Streaming voice: fell back to Kokoro (\(reason))")
        ensureHelper()
        lock.lock()
        var pieces = chunker.feed(rest + " ")
        if !stillFeeding { if let r = chunker.flush() { pieces.append(r) }; fbActive = false }   // the answer was complete
        lock.unlock()
        enqueueFallback(pieces.map { SpeechChunker.speakable($0) }.filter { $0.contains(where: { $0.isLetter || $0.isNumber }) })
        // fed text keeps arriving through feed() -> route() -> chunker -> helper while fbActive
        notifyIfChanged()
    }

    /// Too slow but still producing audio: keep the streaming voice going (the jitter buffer grows) until the batch helper
    /// is up, then switch. A stall (no audio at all) switches at once instead.
    func armFallback(job: UInt32, reason: String) {
        lock.lock(); let live = outstandingJobs.contains(job) && !fbActive; let h = helper; lock.unlock()
        guard live else { return }
        if h?.ready == true { fallBack(reason, job: job); return }
        if h == nil { ensureHelper() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.armFallback(job: job, reason: reason) }
    }

    func ensureHelper() {
        lock.lock()
        if helper != nil { fbLastUse = Date(); lock.unlock(); return }
        let h = VoiceStream(voiceOverride: Self.fallbackVoice)
        h.logName = "voice-fallback.log"
        h.headless = headless
        h.commandOverride = fallbackCommand
        helper = h; fbLastUse = Date()
        lock.unlock()
        h.onLevel = { [weak self] v in self?.onLevel?(v) }
        h.onSpeakingChanged = { [weak self] _ in self?.notifyIfChanged() }
        if !headless, let e = engine {
            if ownsEngine { h.attachOwnEngine() } else { h.attach(to: e) }
        }
        h.start()
        if e2eRunning { h.engineDidStart() }
        EventLog.write("voice: batch helper \(Self.fallbackVoice) starting (streaming engine is slow)")
        scheduleHelperReap()
    }

    func scheduleHelperReap() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 600) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let idle = Date().timeIntervalSince(self.fbLastUse) > 590 && Date() > self.fbCooldownUntil
            let h = self.helper
            if idle { self.helper = nil }
            self.lock.unlock()
            if idle, let h, !h.isSpeaking { h.stopServer(); EventLog.write("voice: batch helper stopped (unused 10 min)") }
            else if !idle { self.scheduleHelperReap() }
        }
    }

    func enqueueFallback(_ pieces: [String]) {
        guard !pieces.isEmpty else { return }
        lock.lock(); fbQueue += pieces; fbLastUse = Date(); let pumping = fbPumping; fbPumping = true; lock.unlock()
        notifyIfChanged()
        if !pumping { pumpFallback() }
    }

    /// Hands queued pieces to the helper once it is ready and the streaming audio already received has (nearly) played.
    func pumpFallback() {
        lock.lock()
        let h = helper
        let remaining = Double(scheduledEnd - playedSampleTime()) / sampleRate
        let canGo = (h?.ready ?? false) && remaining < 0.25 && held.isEmpty
        var pieces: [String] = []
        if canGo { pieces = fbQueue; fbQueue.removeAll() }
        let more = !canGo || !fbQueue.isEmpty
        if !more { fbPumping = false }
        lock.unlock()
        for p in pieces { h?.speak(p) }
        if more || !pieces.isEmpty {
            lock.lock(); let left = !fbQueue.isEmpty; if !left { fbPumping = false }; lock.unlock()
            if left || !canGo {
                lock.lock(); fbPumping = true; lock.unlock()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.pumpFallback() }
            }
        }
        notifyIfChanged()
    }
}
