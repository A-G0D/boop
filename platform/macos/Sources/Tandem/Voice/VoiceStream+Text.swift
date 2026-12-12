import AVFoundation

extension VoiceStream {
    // MARK: text streaming

    /// Opens an answer for `feed`. Called by the first feed() if not called explicitly. Returns the job id (0 = batch engine).
    @discardableResult
    func beginStream() -> UInt32 {
        lock.lock()
        if streamJob != 0 || chunking { let j = streamJob; lock.unlock(); return j }
        feedHold = ""
        if !isStreamingEngine || Date() < fbCooldownUntil {
            // batch engine, or the streaming engine was too slow a moment ago: pieces for the batch path
            chunking = true; chunker.reset()
            fbActive = isStreamingEngine
            lock.unlock()
            if isStreamingEngine { ensureHelper(); EventLog.write("voice: answer on \(Self.fallbackVoice) (streaming engine cooling down after a fallback)") }
            return 0
        }
        lock.unlock()
        let id = register(text: "")
        lock.lock(); streamJob = id; streamOpenedAt = nil; rtfHigh = 0; lock.unlock()
        return id
    }

    /// Append reply text as it streams in. Only whole words go to the server (a trailing partial word waits for its
    /// space; a word ending in punctuation is released after 150 ms even without one).
    func feed(_ delta: String) {
        guard !delta.isEmpty, ready else { return }
        if !isStreaming { beginStream() }
        lock.lock()
        feedHold += delta
        var out = ""
        if let cut = feedHold.lastIndex(where: { $0.isWhitespace }) {
            out = String(feedHold[...cut]); feedHold = String(feedHold[feedHold.index(after: cut)...])
        }
        let tailPunct = feedHold.last.map { ".!?,;:".contains($0) } ?? false
        lock.unlock()
        holdFlush?.cancel()
        if tailPunct {
            let w = DispatchWorkItem { [weak self] in self?.releaseHeld() }
            holdFlush = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: w)
        }
        if !out.isEmpty { route(out) }
    }

    func releaseHeld() {
        lock.lock(); let t = feedHold; feedHold = ""; lock.unlock()
        if !t.isEmpty { route(t + " ") }
    }

    /// No more text for this answer: the last words are spoken and the job ends.
    func endStream() {
        holdFlush?.cancel()
        lock.lock(); let t = feedHold; feedHold = ""; lock.unlock()
        if !t.isEmpty { route(t + " ") }
        lock.lock()
        let job = streamJob, wasChunking = chunking
        streamJob = 0; chunking = false
        var rest: String? = nil
        if wasChunking || fbActive { rest = chunker.flush() }
        let toHelper = fbActive
        lock.unlock()
        if job != 0 && !toHelper { send(["op": "end", "id": job]) }
        if let r = rest {
            let piece = SpeechChunker.speakable(r)
            if !piece.isEmpty { toHelper ? enqueueFallback([piece]) : { _ = speak(piece) }() }
        }
        if toHelper { lock.lock(); fbActive = false; lock.unlock() }
    }

    func route(_ text: String) {
        lock.lock()
        if chunking || fbActive {
            let pieces = chunker.feed(text).map { SpeechChunker.speakable($0) }.filter { $0.contains(where: { $0.isLetter || $0.isNumber }) }
            let toHelper = fbActive
            lock.unlock()
            if toHelper { enqueueFallback(pieces) } else { for p in pieces { speak(p) } }
            return
        }
        let job = streamJob
        if job != 0 {
            queue.first(where: { $0.id == job })?.text += text
            if requestMark[job] == nil { requestMark[job] = Date() }
            if streamOpenedAt == nil { streamOpenedAt = Date() }
        }
        lock.unlock()
        guard job != 0 else { return }
        send(["op": "feed", "id": job, "text": text])
        notifyIfChanged()
        startWatchdog(job)
    }

    /// Play a pre-rendered phrase (saved audio, no generation delay): checking, looking, moment, catch ...
    @discardableResult
    func phrase(_ key: String) -> UInt32 {
        guard ready else { return 0 }
        let id = register(text: "")
        requestMark[id] = Date()
        send(["op": "phrase", "id": id, "key": key])
        notifyIfChanged()
        return id
    }

    /// Generate audio into the server cache under `key` without playing it (play later with playRendered).
    func render(key: String, text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, ready else { return }
        lock.lock(); let id = nextJob; nextJob += 1; renderedText[key] = clean; renderJobs[id] = key; renderedKeys.remove(key); lock.unlock()
        send(["op": "render", "id": id, "key": key, "text": clean])
    }

    /// Whether render(key:text:) has finished (the server answered its job); nil if it was never asked.
    func isRendered(key: String) -> Bool? {
        lock.lock(); defer { lock.unlock() }
        if renderedKeys.contains(key) { return true }
        return renderJobs.values.contains(key) ? false : nil
    }

    /// Keep the model hot: runs a tiny dummy generation on the server (no audio). Call when a turn is likely to start
    /// (wake word heard) so the first spoken word is not slowed by a cold model. The server also does this itself after idle.
    func warm() {
        guard ready else { return }
        lock.lock(); let id = nextJob; nextJob += 1; lock.unlock()
        send(["op": "warm", "id": id])
    }

    /// Play audio rendered earlier with render(key:text:), instantly. Returns 0 if the voice is not ready.
    @discardableResult
    func playRendered(key: String) -> UInt32 {
        guard ready else { return 0 }
        lock.lock(); let text = renderedText[key] ?? ""; lock.unlock()
        let id = register(text: text)
        requestMark[id] = Date()
        send(["op": "phrase", "id": id, "key": key])
        notifyIfChanged()
        return id
    }

    /// Allocates a job id and adds it to the playback queue (a new queue starts when everything was idle).
    func register(text: String) -> UInt32 {
        lock.lock(); defer { lock.unlock() }
        if pendingBuffers == 0 && outstandingJobs.isEmpty && held.isEmpty { queue.removeAll(); cancelSnapshot = nil }
        let id = nextJob; nextJob += 1; outstandingJobs.insert(id)
        queue.append(QItem(id: id, text: text))
        return id
    }

    func playedSampleTime() -> Int64 {
        if headless { return Int64(Date().timeIntervalSince(headlessT0) * sampleRate) }
        guard let lt = player.lastRenderTime, let pt = player.playerTime(forNodeTime: lt) else { return 0 }
        return max(0, pt.sampleTime)
    }

    /// The server's word split (same rule as script_to_entries: ':' '(' ')' are spaces).
    static func serverWords(_ text: String) -> [Substring] {
        let t = text.replacingOccurrences(of: ":", with: " ").replacingOccurrences(of: "(", with: "").replacingOccurrences(of: ")", with: "")
        return Substring(t).split(whereSeparator: { $0.isWhitespace })
    }

    /// A streamed word counts as heard once this much of it has played.
    static let heardMs = 120.0

    func splitLocked() -> (heard: String, unheard: String) {
        let now = playedSampleTime()
        var heard: [Substring] = [], unheard: [Substring] = []
        for item in queue where !item.text.isEmpty {
            var played = 0
            for b in item.buffers { played += Int(max(0, min(Int64(b.count), now - b.start))) }
            if !item.words.isEmpty || item.handedOff != nil || streamJob == item.id {
                // streaming server: exact word start times
                let words = Self.serverWords(item.text)
                let margin = Int(Self.heardMs / 1000 * sampleRate)
                var k = 0
                for w in item.words where w.offset + margin <= played || (item.done && played >= item.total && item.total > 0) { _ = w; k += 1 }
                k = min(k, words.count)
                let end = min(words.count, max(k, item.handedOff ?? words.count))
                heard += words[..<k]; unheard += words[k..<end]
                continue
            }
            let words = item.text.split(whereSeparator: { $0 == " " || $0 == "\n" })
            let total = item.total
            let k: Int
            if item.done && played >= total && total > 0 { k = words.count }
            else if total == 0 || played == 0 { k = 0 }
            else { k = min(words.count, Int((Double(words.count) * Double(played) / Double(total)).rounded())) }
            heard += words[..<k]; unheard += words[k...]
        }
        return (heard.joined(separator: " "), unheard.joined(separator: " "))
    }

    func fullSplitLocked() -> (heard: String, unheard: String) {
        var (h, u) = splitLocked()
        if let hp = helper, fallbackCount > 0 {
            let (h2, u2) = hp.heardSplit()
            if !h2.isEmpty { h = h.isEmpty ? h2 : h + " " + h2 }
            if !u2.isEmpty { u = u.isEmpty ? u2 : u + " " + u2 }
        }
        let rest = (fbQueue + [chunker.pendingText, feedHold]).filter { !$0.isEmpty }.joined(separator: " ")
        if !rest.isEmpty, fbActive || chunking { u = u.isEmpty ? rest : u + " " + rest }
        return (h, u.trimmingCharacters(in: .whitespaces))
    }

    /// How much of the text queued since the voice was last idle has been played, by words. Works right after
    /// cancel() (snapshot taken at cancel time, kept until the next speak).
    func heardSplit() -> (heard: String, unheard: String) {
        lock.lock(); defer { lock.unlock() }
        if let s = cancelSnapshot { return s }
        return fullSplitLocked()
    }

    /// Stop talking right now (barge-in, a new question, or dismissal).
    func cancel() {
        send(["op": "cancel"])
        holdFlush?.cancel()
        lock.lock()
        let h = helper
        lock.unlock()
        h?.cancel()
        lock.lock()
        if cancelSnapshot == nil, !queue.isEmpty || fbActive { cancelSnapshot = fullSplitLocked() }
        outstandingJobs.removeAll(); scheduledEnd = 0; playEpoch += 1
        held.removeAll(); heldSamples = 0; holding = false; holdGen += 1
        streamJob = 0; chunking = false; feedHold = ""; chunker.reset()
        fbActive = false; fbQueue.removeAll(); idleJobs.removeAll()
        lock.unlock()
        if headless {
            lock.lock(); pendingBuffers = 0; _level = 0; headlessT0 = Date(); lock.unlock()
            notifyIfChanged(); return
        }
        // 12 ms fade-out so the cut leaves no click (the snapshot and the job flush above already happened)
        if player.isPlaying { for v: Float in [0.55, 0.25, 0.08, 0] { player.volume = v; Thread.sleep(forTimeInterval: 0.003) } }
        player.stop()
        player.volume = 1
        lock.lock(); pendingBuffers = 0; _level = 0; lock.unlock()
        DispatchQueue.main.async { self.onLevel?(0) }
        if let f = format, engine?.isRunning == true { _ = f; player.play() }
        notifyIfChanged()
    }

    func send(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        stdin?.write(data + Data([0x0A]))
    }
}
