import Foundation
import SpeechVAD
import SpeechWakeWord

/// Offline wake-word lab: `Tandem --selftest wake <mode> ...` (no microphone, no audio output).
enum WakeChecks {
    static func run(_ a: [String]) async {
        do {
            switch a.first {
            case "replay": try await replay(Array(a.dropFirst()))
            case "cadence": try await cadence(Array(a.dropFirst()))
            case "trace": try await trace(Array(a.dropFirst()))
            case "cutneg": try await cutneg(Array(a.dropFirst()))
            case "framecmp": try await framecmp(Array(a.dropFirst()))
            case "shift": try await shift(Array(a.dropFirst()))
            case "e2e": try await e2e(Array(a.dropFirst()))
            case "fa": try await fa(Array(a.dropFirst()))
            case "segments": try await segments(Array(a.dropFirst()))
            case "featdump": try await featdump(Array(a.dropFirst()))
            default: print("wake modes: featdump <dir> <out.bin> <take|neg> [maxSeconds] [quietChunks]")
            }
        } catch { print("error: \(error)") }
    }

    static func cadence(_ a: [String]) async throws {
        let det = try await WakeWordDetector.fromPretrained(keywords: [KeywordSpec(phrase: "hey tandem")])
        guard let (_, x) = SelfTest.clips(a[0]).first else { return }
        let sess = try det.createSession(options: WakeWordDecodingOptions(beam: 1, numTrailingBlanks: 1, autoResetSeconds: 600))
        var total = 0
        var line = ""
        sess.encoderFrameHandler = { total += $0.count }
        var i = 0
        while i < x.count {
            let e = min(i + 512, x.count)
            _ = try sess.pushAudio(Array(x[i..<e])); i = e
            line += "\(total) "
        }
        print("frames after each 512-sample push: \(line)")
        _ = try sess.finalize(); print("after finalize \(total) for \(x.count / 640) expected")
    }

    /// usage: trace <dir> <heldOutFromName 1|0> [noaug]   prints per scoring round: T name round frames samples d start end tmpl sim
    /// Held-out: a file named take-NN_* is scored by a bank without take NN. Accept threshold is zero so the whole trajectory is recorded.
    static func trace(_ a: [String]) async throws {
        let lab = try await WakeLab.make()
        let useAug = !a.contains("noaug")
        let held = a.count > 1 && a[1] == "1"
        let centroid = lab.profile.speakerCentroid
        var banks: [Int?: WakeBank] = [:]
        for (name, x) in SelfTest.clips(a[0]) {
            var h: Int? = nil
            if held, let r = name.range(of: "take-"), let n = Int(name[r.upperBound...].prefix(2)) { h = n - 1 }
            if banks[h] == nil { banks[h] = lab.bank(heldOut: h, useAug: useAug) }
            let b = banks[h]!
            b.tuning.accept = 0
            let p = lab.processor(bank: b)
            var round = 0
            p.trace = { frames, samples, d, st, en, idx, voice in
                round += 1
                var sim = Float(-9)
                if d < 0.62 { sim = VectorMath.cosine(VectorMath.normalize(lab.spk.embed(audio: voice, sampleRate: 16000)), centroid) }
                print(String(format: "T %@ %d %d %d %.4f %d %d %d %.3f", name, round, frames, samples, d, st, en, idx, sim))
            }
            autoreleasepool { _ = p.replay(x) }
            print("E \(name) \(x.count)")
        }
    }

    /// usage: cutneg <dir> <outdir> <quietChunks>: one wav per utterance start (first 4 s, then 1.3 s of silence), for stream-level false-accept tests.
    static func cutneg(_ a: [String]) async throws {
        let vad = try await SileroVADModel.fromPretrained(engine: .coreml)
        try? FileManager.default.createDirectory(atPath: a[1], withIntermediateDirectories: true)
        var n = 0
        for (name, x) in SelfTest.clips(a[0]) {
            for (k, st) in onsets(x, vad: vad, quietChunks: Int(a[2]) ?? 6).enumerated() {
                let clip = Array(x[st..<min(x.count, st + 4 * 16000)]) + [Float](repeating: 0, count: 20800)
                WavFile.write(clip, to: URL(fileURLWithPath: a[1]).appendingPathComponent("\(name.replacingOccurrences(of: ".wav", with: ""))#\(k).wav"))
                n += 1
            }
        }
        print("wrote \(n) clips")
    }

    /// framecmp <takeWav>: offline (one push + finalize) vs streaming (small pushes) frames of the same audio, and with a different start.
    static func framecmp(_ a: [String]) async throws {
        let vad = try await SileroVADModel.fromPretrained(engine: .coreml)
        let det = try await WakeWordDetector.fromPretrained(keywords: [KeywordSpec(phrase: "hey tandem")])
        guard let x = SelfTest.load16k(a[0]), let on = AcousticFeatures.speechOnset(x, vad: vad) else { return }
        let seg = Array(x[max(0, on - 5000)...])
        func stream(_ audio: [Float], chunk: Int, options: WakeWordDecodingOptions? = nil, finalize: Bool) throws -> [[Float]] {
            let s = options == nil ? try det.createSession() : try det.createSession(options: options!)
            var fr: [[Float]] = []
            s.encoderFrameHandler = { fr.append(contentsOf: $0) }
            var i = 0
            while i < audio.count { let e = min(i + chunk, audio.count); _ = try s.pushAudio(Array(audio[i..<e])); i = e }
            if finalize { _ = try s.finalize() }
            return fr
        }
        let off = try stream(seg, chunk: seg.count, finalize: true)
        let st1 = try stream(seg, chunk: 1600, options: WakeWordDecodingOptions(beam: 1, numTrailingBlanks: 1, autoResetSeconds: 600), finalize: false)
        let st2 = try stream(seg, chunk: 512, finalize: true)
        func cmp(_ a: [[Float]], _ b: [[Float]]) -> String {
            (0..<min(a.count, b.count)).map { String(format: "%.2f", VectorMath.cosine(a[$0], b[$0])) }.joined(separator: " ")
        }
        print("frames: offline \(off.count) stream1600 \(st1.count) stream512 \(st2.count)")
        print("offline vs stream1600(beam1): \(cmp(off, st1))")
        print("offline vs stream512: \(cmp(off, st2))")
    }

    /// shift: best held-out distance of each take when its window starts at different offsets before the speech onset.
    static func shift(_ a: [String]) async throws {
        let lab = try await WakeLab.make()
        var cost: [Float] = []
        let offsets = [2000, 3600, 5000, 6400, 8000, 10000, 12800]
        var table = [[Float]](repeating: [], count: offsets.count)
        for (ti, (_, x)) in lab.takes.enumerated() {
            guard let on = AcousticFeatures.speechOnset(x, vad: lab.vad) else { continue }
            let bank = lab.bank(heldOut: ti, useAug: !a.contains("noaug"))
            for (oi, off) in offsets.enumerated() {
                let st = max(0, on - off)
                var f: [[Float]] = []
                autoreleasepool { f = AcousticFeatures.extract(Array(x[st..<min(x.count, st + 4 * 16000)]), detector: lab.det) }
                var fb = WakeFrameBuffer(mean: lab.profile.acoustic.mean)
                for fr in f { fb.append(fr) }
                bank.tuning.maxStart = 100
                table[oi].append(bank.score(fb, cost: &cost).result.distance)
            }
        }
        for (oi, off) in offsets.enumerated() {
            let v = table[oi].sorted()
            print(String(format: "start %5d samples before onset: held-out best distance median %.3f p90 %.3f max %.3f", off, v[v.count / 2], v[Int(Double(v.count) * 0.9)], v.last ?? 0))
        }
    }

    /// segments <dir> vad=..: how many utterance segments each non-speech recording opens (noise should open none).
    static func segments(_ a: [String]) async throws {
        let lab = try await WakeLab.make()
        for (name, x) in SelfTest.clips(a[0]) {
            let p = lab.processor(bank: lab.bank(heldOut: nil))
            p.vadThreshold = vadArg(a)
            var n = 0, fired = 0
            p.onSegmentEnd = { _, _ in n += 1 }
            autoreleasepool { if p.replay(x) != nil { fired += 1 } }
            print(String(format: "%@: %.0f s, %d segments, fired %d", name, Double(x.count) / 16000, n, fired))
        }
    }

    static func loadProfile(_ path: String) -> VoiceProfile? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(VoiceProfile.self, from: data)
    }

    /// usage: replay <dir> [profile.json|-] : each wav through the live WakeProcessor; prints best distance (never-fire run) and the live firing point.
    static func replay(_ a: [String]) async throws {
        guard a.count >= 1 else { return }
        let vad = try await SileroVADModel.fromPretrained(engine: .coreml)
        let det = try await WakeWordDetector.fromPretrained(keywords: [KeywordSpec(phrase: "hey tandem")])
        guard var prof = (a.count > 1 && a[1] != "-" ? loadProfile(a[1]) : VoiceProfile.load()) else { print("no profile"); return }
        let thr = prof.acoustic.threshold
        var best: Float = 2
        var rows: [(String, Float, Float?, Int?)] = []
        for (name, x) in SelfTest.clips(a[0]) {
            var m = prof.acoustic; m.threshold = 0
            let p0 = WakeProcessor(vad: vad, detector: det, model: m)
            p0.onSegmentEnd = { b, _ in best = b }
            best = 2
            _ = p0.replay(x)
            let p1 = WakeProcessor(vad: vad, detector: det, model: prof.acoustic)
            let hit = p1.replay(x)
            rows.append((name, best, hit?.distance, hit.map { $0.segment.count }))
        }
        _ = prof.acoustic.threshold; prof.acoustic.threshold = thr
        for r in rows { print(String(format: "%@ best %.3f fired %@ at segment %@ samples", r.0, r.1, r.2.map { String(format: "%.3f", $0) } ?? "no", r.3.map(String.init) ?? "-")) }
        let b = rows.map { $0.1 }.sorted()
        print(String(format: "n %d  fired %d  best: median %.3f p90 %.3f max %.3f", rows.count, rows.filter { $0.2 != nil }.count, b[b.count / 2], b[Int(Double(b.count) * 0.9)], b.last ?? 0))
    }

    /// Utterance starts after at least `quietChunks` (32 ms each) of non-speech; same look-back as AcousticFeatures.utteranceStarts.
    static func onsets(_ audio: [Float], vad: SileroVADModel, quietChunks: Int) -> [Int] {
        vad.resetState()
        var starts: [Int] = []
        var run = 0, quiet = 1000, quietAtOnset = 1000, i = 0
        while i + 512 <= audio.count {
            let p = vad.processChunk(Array(audio[i..<i + 512]))
            if p > 0.5 {
                if run == 0 { quietAtOnset = quiet }
                run += 1; quiet = 0
                if run == 3 && quietAtOnset >= quietChunks { starts.append(max(0, i - 2 * 512 - 2400)) }
            } else { run = 0; quiet += 1 }
            i += 512
        }
        return starts
    }

    /// Writes encoder frames per utterance window: [name, frames x 320]. `take` = from speech onset, `neg` = every utterance start.
    static func featdump(_ a: [String]) async throws {
        guard a.count >= 3 else { print("usage: featdump <dir> <out.bin> <take|neg> [maxSeconds] [quietChunks]"); return }
        let vad = try await SileroVADModel.fromPretrained(engine: .coreml)
        let det = try await WakeWordDetector.fromPretrained(keywords: [KeywordSpec(phrase: "hey tandem")])
        let maxSec = a.count > 3 ? Double(a[3]) ?? 1e9 : 1e9
        var out = Data()
        func i32(_ v: Int) { var x = Int32(v); out.append(Data(bytes: &x, count: 4)) }
        var used = 0.0, windows = 0
        let t0 = Date()
        for (name, x) in SelfTest.clips(a[0]) {
            if used > maxSec { break }
            used += Double(x.count) / 16000
            var starts: [Int] = []
            if a[2] == "take" { if let on = AcousticFeatures.speechOnset(x, vad: vad) { starts = [on] } }
            else { starts = onsets(x, vad: vad, quietChunks: a.count > 4 ? Int(a[4]) ?? 22 : 22) }
            for (k, st) in starts.enumerated() {
                let end = min(x.count, st + (a[2] == "take" ? 4 * 16000 : 4 * 16000))
                var f: [[Float]] = []
                autoreleasepool { f = AcousticFeatures.extract(Array(x[st..<end]), detector: det) }
                guard f.count >= 8 else { continue }
                let nm = Array("\(name)#\(k)".utf8)
                i32(nm.count); out.append(contentsOf: nm)
                i32(f.count); i32(f[0].count)
                for fr in f { fr.withUnsafeBufferPointer { out.append(Data(buffer: $0)) } }
                windows += 1
                if a[2] == "take" {      // the template form used at enrollment
                    var tf: [[Float]] = []
                    let tend = min(x.count, st + Int(AcousticModel.templateSeconds * 16000) + 2400)
                    autoreleasepool { tf = AcousticFeatures.extract(Array(x[st..<tend]), detector: det) }
                    let tn = Array("\(name)#T".utf8)
                    i32(tn.count); out.append(contentsOf: tn)
                    i32(tf.count); i32(tf.first?.count ?? 320)
                    for fr in tf { fr.withUnsafeBufferPointer { out.append(Data(buffer: $0)) } }
                }
            }
        }
        try out.write(to: URL(fileURLWithPath: a[1]))
        let el = Date().timeIntervalSince(t0)
        print(String(format: "%d windows from %.0f s of audio in %.1f s (%.1fx realtime)", windows, used, el, used / el))
    }
}

// MARK: - lab: held-out evaluation through the live WakeProcessor

struct WakeLab {
    let vad: SileroVADModel
    let det: WakeWordDetector
    let spk: WeSpeakerModel
    let profile: VoiceProfile
    let takes: [(String, [Float])]
    let aug: [(Int, String, [[Float]])]

    static func make() async throws -> WakeLab {
        let vad = try await SileroVADModel.fromPretrained(engine: .coreml)
        let det = try await WakeWordDetector.fromPretrained(keywords: [KeywordSpec(phrase: "hey tandem")])
        let spk = try await WeSpeakerModel.fromPretrained(engine: .coreml)
        guard let profile = VoiceProfile.load() else { throw NSError(domain: "wake", code: 1, userInfo: [NSLocalizedDescriptionKey: "no profile"]) }
        let takes = SelfTest.clips(Paths.takes.path).filter { $0.0.hasPrefix("take-") }
        let t0 = Date()
        let aug = WakeStore.augmented(profile: profile, takesDir: Paths.takes, vad: vad, detector: det)
        FileHandle.standardError.write(Data(String(format: "augmented templates: %d (%.1f s)\n", aug.count, Date().timeIntervalSince(t0)).utf8))
        return WakeLab(vad: vad, det: det, spk: spk, profile: profile, takes: takes, aug: aug)
    }

    func bank(heldOut: Int?, useAug: Bool = true, live: Bool = true) -> WakeBank {
        let b = WakeBank(mean: profile.acoustic.mean, prepared: profile.acoustic.templates)
        if useAug { for (i, name, f) in aug { b.add(raw: f, source: .augmented(i, name)) } }
        if let h = heldOut {
            b.removeAll { t in
                switch t.source { case .take(let i), .augmented(let i, _): return i == h; case .live: return false }
            }
        }
        return b
    }

    func processor(bank: WakeBank) -> WakeProcessor {
        let p = WakeProcessor(vad: vad, detector: det, model: profile.acoustic)
        p.bank = bank
        return p
    }
}

// MARK: - end-to-end before/after

extension WakeChecks {
    struct Outcome { var fired = false; var accepted = false; var distance: Float = 2; var sim: Float = 0; var fireSeconds: Double = 0; var secondsPerAudio: Double = 0 }

    /// Phrase end in a recording: end of the last chunk Silero calls speech, found with the phrase-only part (first 2.2 s after onset).
    static func speechEnd(_ x: [Float], vad: SileroVADModel, onset: Int) -> Double {
        vad.resetState()
        var last = onset, i = 0
        let limit = min(x.count, onset + Int(2.4 * 16000))
        while i + 512 <= limit {
            if vad.processChunk(Array(x[i..<i + 512])) > 0.5 { last = i + 512 }
            i += 512
        }
        return Double(last) / 16000
    }

    static func vadArg(_ a: [String]) -> Float {
        for x in a where x.hasPrefix("vad=") { return Float(x.dropFirst(4)) ?? 0.5 }
        return WakeProcessor.defaultVAD
    }

    static func decide(_ lab: WakeLab, hit: WakeHit, legacy: Bool, bank: WakeBank?, centroid: [Float]) -> (Bool, Float) {
        let e = VectorMath.normalize(lab.spk.embed(audio: hit.window, sampleRate: 16000))
        let sim = VectorMath.cosine(e, centroid)
        let base = lab.profile.speakerThreshold
        let need = legacy ? base : (bank?.tuning.requiredSimilarity(base: base, distance: hit.distance) ?? base)
        return (sim >= need, sim)
    }

    /// e2e <aug dir> : takes + aug (held-out bank), new vs legacy pipeline. Prints a JSON-ish line per file and summary.
    static func e2e(_ a: [String]) async throws {
        let lab = try await WakeLab.make()
        let centroid = lab.profile.speakerCentroid
        var cases: [(String, [Float])] = lab.takes
        if let d = a.first { cases += SelfTest.clips(d) }
        var banks: [Int: WakeBank] = [:]
        var legacyModels: [Int: AcousticModel] = [:]
        for (name, x) in cases {
            guard let r = name.range(of: "take-"), let n = Int(name[r.upperBound...].prefix(2)) else { continue }
            let h = n - 1
            if banks[h] == nil {
                banks[h] = lab.bank(heldOut: h)
                var m = lab.profile.acoustic
                m.templates.remove(at: h)
                legacyModels[h] = m
            }
            let onset = AcousticFeatures.speechOnset(x, vad: lab.vad) ?? 0
            let end = speechEnd(x, vad: lab.vad, onset: onset)
            for legacy in [true, false] {
                let p = WakeProcessor(vad: lab.vad, detector: lab.det, model: legacy ? legacyModels[h] : lab.profile.acoustic)
                if legacy { p.legacy = true } else { p.bank = banks[h]; banks[h]!.tuning = .current; p.vadThreshold = vadArg(a) }
                var out = Outcome()
                var hit: WakeHit?
                autoreleasepool { hit = p.replay(x) }
                if let hit {
                    out.fired = true; out.distance = hit.distance
                    out.fireSeconds = Double(p.samplesFedAtHit) / 16000
                    let (ok, sim) = decide(lab, hit: hit, legacy: legacy, bank: banks[h], centroid: centroid)
                    out.accepted = ok; out.sim = sim
                }
                print(String(format: "R %@ %@ fired %d accepted %d d %.3f sim %.3f latency %.3f", legacy ? "old" : "new", name, out.fired ? 1 : 0, out.accepted ? 1 : 0, out.distance, out.sim, out.fired ? out.fireSeconds - end : 0))
            }
        }
    }
}

extension WakeChecks {
    /// fa <dir> [noaug]: every clip through the old and the new pipeline (full template sets). Prints R lines and CPU time per audio second.
    static func fa(_ a: [String]) async throws {
        let lab = try await WakeLab.make()
        let centroid = lab.profile.speakerCentroid
        let bank = lab.bank(heldOut: nil)
        bank.tuning = .current
        var secs = 0.0
        var cpu = [true: 0.0, false: 0.0]
        var counts = [true: [0, 0], false: [0, 0]]
        var n = 0
        for (name, x) in SelfTest.clips(a[0]) {
            secs += Double(x.count) / 16000
            n += 1
            for legacy in [true, false] {
                let p = WakeProcessor(vad: lab.vad, detector: lab.det, model: lab.profile.acoustic)
                if legacy { p.legacy = true } else { p.bank = bank; p.vadThreshold = vadArg(a) }
                var hit: WakeHit?
                let t0 = Date()
                autoreleasepool { hit = p.replay(x) }
                cpu[legacy]! += Date().timeIntervalSince(t0)
                guard let hit else { continue }
                let (ok, sim) = decide(lab, hit: hit, legacy: legacy, bank: bank, centroid: centroid)
                counts[legacy]![0] += 1; if ok { counts[legacy]![1] += 1 }
                print(String(format: "R %@ %@ fired 1 accepted %d d %.3f sim %.3f latency 0", legacy ? "old" : "new", name, ok ? 1 : 0, hit.distance, sim))
            }
        }
        print(String(format: "S clips %d audio %.0f s | old: acoustic fires %d, after voiceprint %d, cpu %.3f s per audio second | new: acoustic fires %d, after voiceprint %d, cpu %.3f s per audio second",
                     n, secs, counts[true]![0], counts[true]![1], cpu[true]! / secs, counts[false]![0], counts[false]![1], cpu[false]! / secs))
    }
}
