import Foundation
import AVFoundation
import SpeechVAD
import ParakeetASR
import SpeechWakeWord

enum SelfTest {
    static func load16k(_ path: String) -> [Float]? {
        guard let f = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { return nil }
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        guard let conv = AVAudioConverter(from: f.processingFormat, to: fmt),
              let inBuf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)) else { return nil }
        try? f.read(into: inBuf)
        let cap = AVAudioFrameCount(Double(inBuf.frameLength) * 16000 / f.processingFormat.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: cap) else { return nil }
        var given = false
        conv.convert(to: out, error: nil) { _, st in
            if given { st.pointee = .noDataNow; return nil }
            given = true; st.pointee = .haveData; return inBuf
        }
        guard let ch = out.floatChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: ch, count: Int(out.frameLength)))
    }

    static func clips(_ dir: String) -> [(String, [Float])] {
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".wav") }.sorted()
        return files.compactMap { f in load16k(dir + "/" + f).map { (f, $0) } }
    }

    /// usage: --selftest tune <takesDir> <negativesDir> [otherVoicesDir]
    static func run(_ a: [String]) {
        if a.first == "prefire" { PrefireChecks.runOnMainLoop(Array(a.dropFirst())) }   // never returns (needs the main run loop)
        if a.first == "plan" { PlanChecks.runOnMainLoop(Array(a.dropFirst())) }   // never returns (main run loop)
        if a.first == "interject" { InterjectChecks.runOnMainLoop(Array(a.dropFirst())) }   // never returns (main run loop)
        if a.first == "scrub" { ReplyScrubberChecks.run(Array(a.dropFirst())) }
        if a.first == "background" { BackgroundChecks.runOnMainLoop(Array(a.dropFirst())) }   // never returns (Timer needs the main run loop)
        if a.first == "streamtts" { StreamTTSChecks.runOnMainLoop(Array(a.dropFirst())) }   // never returns (main run loop)
        if a.first == "channels" { ChannelChecks.runOnMainLoop(Array(a.dropFirst())) }   // never returns (main run loop)
        if a.first == "personal" { PersonalChecks.runOnMainLoop(Array(a.dropFirst())) }   // never returns (main run loop)
        if a.first == "router" { RouterChecks.runOnMainLoop(Array(a.dropFirst())) }   // never returns (main run loop)
        if a.first == "privacy" { PrivacyChecks.runOnMainLoop(Array(a.dropFirst())) }   // never returns (main run loop)
        if a.first == "chats" { ChatsChecks.runOnMainLoop(Array(a.dropFirst())) }   // never returns (ChatStore lives on the main actor)
        if a.first == "setup" { SetupFlowChecks.runOnMainLoop(Array(a.dropFirst())) }   // never returns (main run loop)
        if a.first == "ui" { UIChecks.runOnMainLoop(Array(a.dropFirst())) }   // never returns (offscreen rendering on the main actor)
        if a.first == "mascot" { MascotChecks.runOnMainLoop(Array(a.dropFirst())) }   // never returns (AppState is main-actor)
        let sem = DispatchSemaphore(value: 0)
        Task {
            defer { sem.signal() }
            if a.first == "wake" { await WakeChecks.run(Array(a.dropFirst())); return }
            if a.first == "voice" { await VoiceChecks.run(Array(a.dropFirst())); return }
            if a.first == "warm" { await WarmChecks.run(Array(a.dropFirst())); return }
            if a.first == "turn" { await TurnChecks.run(Array(a.dropFirst())); return }
            if a.first == "bargein" { await BargeInChecks.run(Array(a.dropFirst())); return }
            if a.first == "computer" { await ComputerChecks.run(Array(a.dropFirst())); return }
            if a.first == "control" { await ControlChecks.run(Array(a.dropFirst())); return }
            do {
                if a.first == "qbye", a.count >= 3 {
                    let vad = try await SileroVADModel.fromPretrained(engine: .coreml)
                    let det = try await WakeWordDetector.fromPretrained(keywords: [KeywordSpec(phrase: "hey tandem")])
                    let takes = clips(a[1])
                    // templates: first 1.2 s after speech onset
                    var rawT: [[[Float]]] = []
                    for (_, x) in takes {
                        guard let on = AcousticFeatures.speechOnset(x, vad: vad) else { rawT.append([]); continue }
                        let end = min(x.count, on + Int(AcousticModel.templateSeconds * 16000) + 2400)
                        rawT.append(AcousticFeatures.extract(Array(x[on..<end]), detector: det))
                    }
                    // negatives: first 3 s of every utterance in the negative clips
                    var negWindows: [(String, [[Float]])] = []
                    for dir in a.dropFirst(2) {
                        for (name, x) in clips(dir) {
                            for st in AcousticFeatures.utteranceStarts(x, vad: vad) {
                                let end = min(x.count, st + 3 * 16000)
                                negWindows.append((name, AcousticFeatures.extract(Array(x[st..<end]), detector: det)))
                            }
                        }
                    }
                    let all = rawT.flatMap { $0 } + negWindows.flatMap { $0.1 }
                    var mean = [Float](repeating: 0, count: all[0].count)
                    for f in all { for k in 0..<mean.count { mean[k] += f[k] } }
                    mean = mean.map { $0 / Float(all.count) }
                    let prepared = rawT.map { AcousticModel.prepare($0, mean: mean) }
                    print("templates \(prepared.count) (frames: \(prepared.map { $0.count })), negative windows \(negWindows.count)")
                    // leave-one-out scores for the takes
                    var loo: [Float] = []
                    for i in 0..<prepared.count {
                        var best: Float = 2
                        for j in 0..<prepared.count where j != i {
                            best = min(best, AcousticModel.distance(template: prepared[j], test: prepared[i]))
                        }
                        loo.append(best)
                        print(String(format: "  %@ leave-one-out distance %.3f", takes[i].0, best))
                    }
                    let model = AcousticModel(mean: mean, templates: prepared, threshold: 0)
                    var negScores: [(String, Float)] = []
                    for (name, f) in negWindows { negScores.append((name, model.score(testFrames: f).distance)) }
                    negScores.sort { $0.1 < $1.1 }
                    print("closest negatives: \(negScores.prefix(8).map { String(format: "%@ %.3f", $0.0, $0.1) })")
                    print(String(format: "positives: min %.3f median %.3f max %.3f | negatives: min %.3f median %.3f", loo.min() ?? 0, loo.sorted()[loo.count / 2], loo.max() ?? 0, negScores.first?.1 ?? 0, negScores.map(\.1)[negScores.count / 2]))
                    return
                }
                if a.first == "directed" {
                    for t in a.dropFirst() {
                        let q = Directedness.quick(t)
                        var line = "quick: \(q)"
                        if q == .unsure {
                            let t0 = Date()
                            let v = await DirectednessJudge.ask(text: t, lastReply: "I can draft code in a reply, but I can't edit your files myself here.", age: 12)
                            line += String(format: "  judge: %@ (%.1fs)", v.map { $0 ? "YES" : "NO" } ?? "unknown", Date().timeIntervalSince(t0))
                        }
                        print("\(line)  | \(t.prefix(90))")
                    }
                    return
                }
                if a.first == "manual" {
                    let engine = WakeEngine()
                    try await engine.load { _ in }
                    let t0 = Date()
                    engine.onUpdate = { u in print(String(format: "  [%.1fs] %@ \"%@\"", Date().timeIntervalSince(t0), u.isFinal ? "FINAL  " : "partial", u.text)) }
                    engine.onListenTimeout = { print(String(format: "  [%.1fs] gave up: nothing said", Date().timeIntervalSince(t0))) }
                    engine.beginManualListening()
                    Thread.sleep(forTimeInterval: 0.3)
                    for _ in 0..<130 {                      // 13 s of room quiet with a little noise
                        let chunk = (0..<1600).map { _ in Float.random(in: -0.004...0.004) }
                        engine.feedListening(chunk)
                        Thread.sleep(forTimeInterval: 0.1)
                    }
                    print("done: no text was produced from silence if nothing is listed above")
                    return
                }
                if a.first == "stt", a.count >= 2 {
                    let t = Transcriber(model: try await Transcriber.loadModel())
                    for (name, x) in clips(a[1]) { print("\(name): \(t.transcribe(x))") }
                    return
                }
                if a.first == "spk", a.count >= 2 {
                    guard let profile = VoiceProfile.load() else { print("no profile"); return }
                    let spk = try await WeSpeakerModel.fromPretrained(engine: .coreml)
                    for dir in a.dropFirst() {
                        for (name, x) in clips(dir) {
                            let e = VectorMath.normalize(spk.embed(audio: x, sampleRate: 16000))
                            print(String(format: "%@ similarity to your voiceprint %.3f", name, VectorMath.cosine(e, profile.speakerCentroid)))
                        }
                    }
                    return
                }
                if a.first == "listen", a.count >= 2 {
                    let engine = WakeEngine()
                    try await engine.load { _ in }
                    engine.speakerLock = a.contains("--no-lock") ? false : true
                    if a.contains("--followup") { engine.setFollowUp(true); Thread.sleep(forTimeInterval: 0.3) }
                    let t0 = Date()
                    func ts() -> String { String(format: "%.2fs", Date().timeIntervalSince(t0)) }
                    let done = DispatchSemaphore(value: 0)
                    engine.onWake = { d in print("  [\(ts())] wake: accepted \(d.accepted), voice \(d.similarity.map { String(format: "%.2f", $0) } ?? "n/a"), followUp \(d.followUp)") }
                    engine.onUpdate = { u in print("  [\(ts())] \(u.isFinal ? "FINAL  " : "partial") \"\(u.text)\""); if u.isFinal { print("     stats: \(engine.lastStats.speechChunks) speech, \(engine.lastStats.loudChunks) loud; command = \"\(PhraseMatcher.stripLeadingPhrase(u.text, trusted: true))\""); done.signal() } }
                    engine.onListenTimeout = { print("  [\(ts())] gave up: \(engine.lastStats.speechChunks) speech chunks, \(engine.lastStats.loudChunks) loud chunks -> \(engine.lastStats.seemsLikeSpeechOrNoise ? "SAY \"I didn't quite catch that\"" : "close quietly")"); done.signal() }
                    for (name, x) in clips(a[1]) {
                        print(name)
                        let t1 = Date()
                        // feed in 100 ms chunks at roughly real time so timings are meaningful
                        var i = 0
                        let feedStart = Date()
                        while i < x.count {
                            let e = min(i + 1600, x.count)
                            engine.feed(Array(x[i..<e])); engine.feedListening(Array(x[i..<e]))
                            i = e
                            let target = Double(i) / 16000
                            let wait = target - Date().timeIntervalSince(feedStart)
                            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                        }
                        for _ in 0..<45 {   // 4.5 s of room quiet
                            engine.feed([Float](repeating: 0, count: 1600)); engine.feedListening([Float](repeating: 0, count: 1600))
                            Thread.sleep(forTimeInterval: 0.1)
                            if done.wait(timeout: .now()) == .success { break }
                        }
                        _ = t1
                        Thread.sleep(forTimeInterval: 0.6)
                        engine.endListening(); Thread.sleep(forTimeInterval: 0.4)
                    }
                    return
                }
                if a.first == "followup", a.count >= 2 {
                    guard let profile = VoiceProfile.load() else { print("no profile"); return }
                    let vad = try await SileroVADModel.fromPretrained(engine: .coreml)
                    let det = try await WakeWordDetector.fromPretrained(keywords: [KeywordSpec(phrase: "hey tandem")])
                    let spk = try await WeSpeakerModel.fromPretrained(engine: .coreml)
                    let proc = WakeProcessor(vad: vad, detector: det, model: profile.acoustic)
                    proc.followUp = true
                    let thr = max(0.15, profile.speakerThreshold - 0.08)
                    for dir in a.dropFirst() {
                        var accepted = 0, started = 0, total = 0
                        for (_, x) in clips(dir) {
                            total += 1
                            guard let hit = proc.replay(x) else { continue }
                            started += 1
                            let e = VectorMath.normalize(spk.embed(audio: hit.window, sampleRate: 16000))
                            if VectorMath.cosine(e, profile.speakerCentroid) >= thr { accepted += 1 }
                        }
                        print("\(dir): speech started a follow-up in \(started)/\(total) clips, voice accepted \(accepted)")
                    }
                    return
                }
                if a.first == "dims", a.count >= 2 {
                    let det = try await WakeWordDetector.fromPretrained(keywords: [KeywordSpec(phrase: "hey tandem")])
                    let sess = try det.createSession()
                    var n = 0, d = 0
                    sess.encoderFrameHandler = { fr in n += fr.count; d = fr.first?.count ?? 0 }
                    if let x = clips(a[1]).first?.1 { _ = try sess.pushAudio(x); _ = try sess.finalize() }
                    print("frames \(n) dim \(d) for \(clips(a[1]).first?.0 ?? "")")
                    return
                }
                guard a.first == "tune", a.count >= 3 else { print("usage: --selftest tune <takes> <negatives> [others]"); return }
                let vad = try await SileroVADModel.fromPretrained(engine: .coreml)
                let det = try await WakeWordDetector.fromPretrained(keywords: [KeywordSpec(phrase: "hey tandem")])
                let spk = try await WeSpeakerModel.fromPretrained(engine: .coreml)
                let takes = clips(a[1]), negs = clips(a[2])
                print("takes \(takes.count), negative recordings \(negs.count)")
                guard let r = EnrollmentTuner.tune(takes: takes.map(\.1), negatives: negs.map(\.1), vad: vad, detector: det,
                                                   speaker: spk,
                                                   phrase: "hey tandem", progress: { _ in }) else { print("tuning failed"); return }
                for (i, t) in takes.enumerated() {
                    print(String(format: "  %@ self-match %@  held-out distance %.3f", t.0, r.takeHits[i] ? "yes" : "NO ", i < r.looDistances.count ? r.looDistances[i] : 0))
                }
                print("recognised \(r.profile.detectedTakes)/\(r.profile.takeCount); held-out \(r.profile.heldOutDetected)/\(r.profile.takeCount); false triggers \(r.falseTriggers)")
                print(String(format: "threshold %.3f  (hardest take %.3f, nearest ordinary speech %.3f)", r.profile.acoustic.threshold, r.profile.farthestPositive, r.profile.closestNegative))
                print("speaker sims: \(r.speakerSims.map { String(format: "%.2f", $0) }.joined(separator: " "))  threshold \(String(format: "%.2f", r.profile.speakerThreshold))")
                if a.contains("--save") {
                    try r.profile.save()
                    print("saved profile to \(Paths.profile.path)")
                }
                if a.count >= 4, a[3] != "--save" {
                    let proc = WakeProcessor(vad: vad, detector: det, model: r.profile.acoustic)
                    var accepted = 0
                    for (name, x) in clips(a[3]) {
                        if let hit = proc.replay(x) {
                            let e = VectorMath.normalize(spk.embed(audio: hit.window, sampleRate: 16000))
                            let s = VectorMath.cosine(e, r.profile.speakerCentroid)
                            let ok = s >= r.profile.speakerThreshold
                            if ok { accepted += 1 }
                            print(String(format: "  other voice %@: wake matched (dist %.3f), voice sim %.2f -> %@", name, hit.distance, s, ok ? "ACCEPTED" : "rejected"))
                        } else { print("  other voice \(name): no match") }
                    }
                    print("other voices accepted: \(accepted)")
                }
            } catch { print("error: \(error)") }
        }
        sem.wait()
    }
}
