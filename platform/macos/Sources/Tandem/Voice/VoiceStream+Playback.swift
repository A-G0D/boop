import AVFoundation

extension VoiceStream {
    // MARK: playback with a jitter buffer (streaming engine)

    func play(_ payload: Data, job: UInt32, silence: Bool = false) {
        guard format != nil, !payload.isEmpty else { return }
        // audio of a job that was cancelled while it was still on the pipe is dropped, never played
        lock.lock()
        guard outstandingJobs.contains(job) else { lock.unlock(); return }
        lastPCMAt[job] = Date()
        let item = queue.first(where: { $0.id == job })
        if !silence { item?.received += payload.count / 4 }
        let wasIdle = idleJobs.remove(job) != nil
        if isStreamingEngine {
            let now = playedSampleTime()
            let dry = scheduledEnd <= now
            if !holding && dry {
                // the player has nothing left: buffer `jitterMs` before (re)starting so a slow frame does not stutter
                if let it = item, !it.buffers.isEmpty, !wasIdle, !it.done {
                    underruns += 1; lastUnderrunAt = Date()
                    jitterMs = min(400, jitterMs + 80)
                    EventLog.write(String(format: "voice: underrun %d (jitter now %.0f ms)", underruns, jitterMs))
                } else if Date().timeIntervalSince(lastUnderrunAt) > 60, jitterMs > jitterBaseMs {
                    jitterMs = max(jitterBaseMs, jitterMs - 40); lastUnderrunAt = Date()   // a clean minute: shrink
                }
                holding = true; holdGen += 1
                let g = holdGen
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    guard let self else { return }
                    self.lock.lock(); let same = self.holding && self.holdGen == g; self.lock.unlock()
                    if same { self.releaseHeldAudio() }
                }
            }
            if holding {
                held.append((payload, job, silence)); heldSamples += payload.count / 4
                let enough = Double(heldSamples) >= jitterMs / 1000 * sampleRate
                lock.unlock()
                if enough { releaseHeldAudio() }
                return
            }
        }
        lock.unlock()
        schedule(payload, job: job, silence: silence)
    }

    func releaseHeldAudio() {
        lock.lock()
        let items = held; held.removeAll(); heldSamples = 0; holding = false
        lock.unlock()
        for (p, j, s) in items { schedule(p, job: j, silence: s) }
    }

    func schedule(_ payload: Data, job: UInt32, silence: Bool) {
        guard let f = format else { return }
        lock.lock(); let live = outstandingJobs.contains(job) || queue.contains { $0.id == job && $0.done }; let epoch = playEpoch; lock.unlock()
        guard live else { return }
        let count = payload.count / 4
        guard let buf = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(count)) else { return }
        buf.frameLength = AVAudioFrameCount(count)
        payload.withUnsafeBytes { raw in
            if let src = raw.baseAddress?.assumingMemoryBound(to: Float.self), let dst = buf.floatChannelData?[0] {
                dst.update(from: src, count: count)
            }
        }
        if firstAudioMark[job] == nil, !silence, let t0 = requestMark[job] {
            firstAudioMark[job] = Date()
            let ms = Date().timeIntervalSince(t0) * 1000
            EventLog.write(String(format: "voice: first audio %.0f ms after text", ms))
        }
        if recordsPlayback { lock.lock(); playedSamples.append(contentsOf: UnsafeBufferPointer(start: buf.floatChannelData![0], count: count)); lock.unlock() }
        lock.lock()
        guard epoch == playEpoch else { lock.unlock(); return }      // cancelled while the buffer was being filled
        pendingBuffers += 1
        let start = max(scheduledEnd, playedSampleTime())
        scheduledEnd = start + Int64(count)
        if !silence { queue.first(where: { $0.id == job })?.buffers.append((start, count)) }
        let endIn = Double(scheduledEnd - playedSampleTime()) / sampleRate
        lock.unlock()
        let done: () -> Void = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard epoch == self.playEpoch else { self.lock.unlock(); return }
            self.pendingBuffers = max(0, self.pendingBuffers - 1)
            self.lock.unlock()
            self.notifyIfChanged()
        }
        if headless {
            DispatchQueue.global().asyncAfter(deadline: .now() + max(0, endIn), execute: done)
        } else {
            player.scheduleBuffer(buf, completionHandler: done)
            if engine?.isRunning == true, !player.isPlaying { player.play() }
        }
        notifyIfChanged()
    }

    func notifyIfChanged() {
        let now = isSpeaking
        lock.lock(); let changed = (now != wasSpeaking); wasSpeaking = now; lock.unlock()
        if changed { DispatchQueue.main.async { self.onSpeakingChanged?(now) } }
    }
}
