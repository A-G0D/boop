import AVFoundation

extension VoiceStream {
    // MARK: server output

    func consume(_ d: Data) {
        buffer.append(d)
        while buffer.count >= 12 {
            let kind = String(decoding: buffer.prefix(4), as: UTF8.self)
            let id = buffer.subdata(in: 4..<8).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            let len = Int(buffer.subdata(in: 8..<12).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
            guard buffer.count >= 12 + len else { return }
            let payload = buffer.subdata(in: 12..<12 + len)
            buffer.removeSubrange(0..<12 + len)
            switch kind {
            case "RATE":
                let rate = Double(payload.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
                sampleRate = rate
                pendingRate = rate
                if headless { format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false) }
                else { self.connect(rate: rate) }
            case "RDY ":
                ready = true
                EventLog.write("voice server ready")
                if isStreamingEngine { setStatus("Streaming voice: \(voiceID.dropFirst(7)) ready") }
                DispatchQueue.main.async { self.onReady?() }
            case "PCM ":
                play(payload, job: id)
            case "SIL ":
                // punctuation pause: silence that is scheduled but not counted as the piece's words (keeps heardSplit exact)
                let n = Int(payload.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
                play(Data(count: n * 4), job: id, silence: true)
            case "WORD":
                guard payload.count >= 4 else { break }
                let off = Int(payload.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
                let w = String(decoding: payload.dropFirst(4), as: UTF8.self)
                lock.lock(); queue.first(where: { $0.id == id })?.words.append((w, off)); lock.unlock()
            case "IDLE":
                lock.lock(); idleJobs.insert(id); lock.unlock()
                releaseHeldAudio()
                notifyIfChanged()
            case "STAT":
                guard payload.count >= 12 else { break }
                let v = payload.withUnsafeBytes { (p: UnsafeRawBufferPointer) -> [Float] in (0..<3).map { p.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) } }
                stat(job: id, rtf: Double(v[0]), slowestMs: Double(v[1]), firstMs: Double(v[2]))
            case "END ":
                lock.lock()
                outstandingJobs.remove(id); idleJobs.remove(id); queue.first(where: { $0.id == id })?.done = true
                if let k = renderJobs.removeValue(forKey: id) { renderedKeys.insert(k) }
                lock.unlock()
                releaseHeldAudio()
                notifyIfChanged()
            default: break
            }
        }
    }

    func connect(rate: Double) {
        guard let engine, format == nil else { return }
        EventLog.write("voice output connected (\(Int(rate)) Hz)")
        let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        format = f
        engine.connect(player, to: engine.mainMixerNode, format: f)
        player.removeTap(onBus: 0)
        player.installTap(onBus: 0, bufferSize: AVAudioFrameCount(f.sampleRate / 30), format: f) { [weak self] buf, _ in
            self?.tapped(buf)
        }
        if ownsEngine, !engine.isRunning { engine.prepare(); do { try engine.start() } catch { EventLog.write("voice engine failed: \(error.localizedDescription)") } }
        if engine.isRunning { player.play() }
    }

    func tapped(_ buf: AVAudioPCMBuffer) {
        guard let ch = buf.floatChannelData?[0], buf.frameLength > 0 else { return }
        var sum: Float = 0
        for i in 0..<Int(buf.frameLength) { sum += ch[i] * ch[i] }
        let target = min(1, (sum / Float(buf.frameLength)).squareRoot() * 8)
        lock.lock()
        var v = target > _level ? 0.4 * _level + 0.6 * target : 0.7 * _level + 0.3 * target
        if v < 0.01 { v = 0 }
        _level = v
        lock.unlock()
        DispatchQueue.main.async { self.onLevel?(v) }
    }

    /// Call after the engine has started.
    func engineDidStart() {
        if format != nil { player.play() }
        helper?.engineDidStart()
    }
}
