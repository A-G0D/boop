import Foundation
import SpeechVAD

/// `--selftest bargein [trace|sweep|e2e|all] [quick]`
/// Feeds synthetic mic streams (Tandem's leaked voice, with and without the user, and other voices) to a WakeEngine in
/// barge-in mode. `trace` records voiceprint scores over time, `sweep` searches the decision rule on that trace,
/// `e2e` runs the real engine (WakeEngine.setBargeIn / onBargeIn / transcription) with the shipped defaults.
enum BargeInChecks {
    struct Ev: Codable { var t: Float; var rms: Float; var floor: Float; var run: Int; var sims: [Float]; var embs: [Data] }
    struct Scn: Codable { var id = 0; var kind: String; var name: String; var echo: String; var level: Float; var onsetT: Float; var events: [Ev] }
    struct Clip { var name: String; var audio: [Float]; var onset: Int }

    static let windows: [Double] = [0.6, 0.8, 1.0]
    static let home = NSHomeDirectory()
    static let tracePath = Repo.testData + "/bargein/trace.json"

    // MARK: material

    static func wavs(_ dir: String, prefix: String = "") -> [(String, [Float])] {
        SelfTest.clips(dir).filter { $0.0.hasPrefix(prefix) }
    }

    static func rmsActive(_ x: [Float]) -> Float {
        let peak = x.map { abs($0) }.max() ?? 0
        var e: Float = 0, n = 0
        for v in x where abs(v) > 0.1 * peak { e += v * v; n += 1 }
        return n > 0 ? (e / Float(n)).squareRoot() : 0
    }

    struct Rng { var s: UInt64
        mutating func next() -> Float { s = s &* 6364136223846793005 &+ 1442695040888963407; return Float((s >> 40) & 0xFFFFFF) / Float(0xFFFFFF) }
        mutating func gauss() -> Float { (0..<6).reduce(0) { a, _ in a + next() } - 3 }   // ~N(0, 0.7)
    }

    nonisolated(unsafe) static var lastClean: [Float] = []
    static func mix(echo: [Float], level: Float, delayMs: Int, user: [Float]?, userPos: Int, gain: Float, noise: Float, seed: UInt64) -> [Float] {
        let delay = delayMs * 16
        let userEnd = user.map { userPos + $0.count } ?? 0
        let n = max(echo.count + delay, userEnd) + 24000
        var out = [Float](repeating: 0, count: n)
        var rng = Rng(s: seed)
        for i in 0..<n { out[i] = noise * rng.gauss() }
        var clean = out      // the same stream without Tandem's voice: what the mic hears once Tandem has been silenced
        for i in 0..<echo.count { out[i + delay] += level * echo[i] }
        if let user { for i in 0..<user.count { out[userPos + i] += gain * user[i]; clean[userPos + i] += gain * user[i] } }
        lastClean = clean
        return out
    }

    // MARK: entry

    static func run(_ args: [String]) async {
        let mode = args.first(where: { ["trace", "sweep", "e2e", "all"].contains($0) }) ?? "all"
        let quick = args.contains("quick")
        do {
            if mode == "trace" || mode == "all" { try await trace(quick: quick) }
            if mode == "sweep" || mode == "all" { try sweep() }
            if mode == "e2e" || mode == "all" { try await e2e(quick: quick) }
        } catch { print("bargein check failed: \(error)") }
    }

    // MARK: scenario set

    struct Plan { var clean: [Float] = []; var kind: String; var name: String; var echoName: String; var level: Float; var mic: [Float]; var onset: Int }

    static func buildPlans(engine: WakeEngine, quick: Bool) throws -> [Plan] {
        guard let vad = engine.vad else { throw NSError(domain: "bargein", code: 1) }
        let tandem = wavs(Repo.testData + "/bargein/tandem") + wavs(Repo.testData + "/tts_out/voices", prefix: "kokoro_")
        let say = wavs(Repo.testData + "/bargein/say") + wavs(Repo.testData + "/synth/other") + wavs(Repo.testData + "/tts_out/voices", prefix: "qwen_")
        // the user's recordings: the 20 takes (the wake phrase, plus commands in 16/17) and free speech cut from a long recording
        var users: [Clip] = []
        let takesDir = Paths.takes.path
        for (n, x) in SelfTest.clips(takesDir) where n.hasPrefix("take-") {
            if let o = AcousticFeatures.speechOnset(x, vad: vad) { users.append(Clip(name: n, audio: x, onset: o + 2400)) }
        }
        if let long = SelfTest.load16k(Repo.testData + "/ref/me_16k_full.wav") {
            var st = 0, i = 0
            while st + 56000 <= long.count {
                let seg = Array(long[st..<st + 56000])
                if BargeDetector.rms(seg[0..<4800]) > 0.012 { users.append(Clip(name: "free-\(i)", audio: seg, onset: 800)); i += 1 }
                st += 56000
            }
        }
        var imposters: [Clip] = []
        for (n, x) in say { if let o = AcousticFeatures.speechOnset(x, vad: vad) { imposters.append(Clip(name: n, audio: x, onset: o + 2400)) } }
        let target = users.map { rmsActive($0.audio) }.sorted()[users.count / 2]
        print("material: \(tandem.count) Tandem clips, \(users.count) user clips (\(users.filter { $0.name.hasPrefix("take") }.count) takes), \(imposters.count) imposter clips, user active rms \(String(format: "%.3f", target))")
        let levels: [Float] = [0.03, 0.08, 0.20]
        let delays = [30, 45, 60]
        var plans: [Plan] = []
        let pos = 24000
        func place(_ c: Clip, _ gain: Float) -> ([Float], Int) {
            let from = max(0, c.onset - 800)
            return (Array(c.audio[from...]), pos - (c.onset - from))
        }
        // (a) Tandem alone, three echo levels, plus a stress level
        for (i, t) in tandem.enumerated() {
            for (j, lv) in (levels + [0.40]).enumerated() {
                let m = mix(echo: t.1, level: lv, delayMs: delays[(i + j) % 3], user: nil, userPos: 0, gain: 0, noise: 0.0015, seed: UInt64(1000 + i * 7 + j))
                plans.append(Plan(clean: lastClean, kind: lv > 0.3 ? "A-stress" : "A", name: t.0, echoName: t.0, level: lv, mic: m, onset: -1))
            }
        }
        // (b) echo + the user from 1.5 s, and (c) the user alone
        for (i, u) in users.enumerated() {
            let (seg, at) = place(u, 1)
            for (j, lv) in levels.enumerated() {
                let e = tandem[(i * 3 + j) % tandem.count]
                for (g, gain) in [Float(1.0), 0.5].enumerated() {
                    let m = mix(echo: e.1, level: lv, delayMs: delays[(i + j + g) % 3], user: seg, userPos: at, gain: gain, noise: 0.0015, seed: UInt64(5000 + i * 11 + j * 3 + g))
                    plans.append(Plan(clean: lastClean, kind: u.name.hasPrefix("take") ? (u.name == "take-16.wav" || u.name == "take-17.wav" ? "B-cmd" : "B-take") : "B-free",
                                      name: "\(u.name)@\(Int(gain * 100))%", echoName: e.0, level: lv, mic: m, onset: pos))
                }
            }
            let m = mix(echo: [], level: 0, delayMs: 0, user: seg, userPos: at, gain: 1, noise: 0.0015, seed: UInt64(9000 + i))
            plans.append(Plan(clean: lastClean, kind: "C-alone", name: u.name, echoName: "-", level: 0, mic: m, onset: pos))
        }
        // (d) other voices over the echo, at the user's level
        for (i, im) in imposters.enumerated() {
            let (seg0, at) = place(im, 1)
            let k = target / max(rmsActive(im.audio), 1e-4)
            let seg = seg0.map { $0 * k }
            for (j, lv) in levels.enumerated() {
                let e = tandem[(i * 5 + j) % tandem.count]
                let m = mix(echo: e.1, level: lv, delayMs: delays[(i + j) % 3], user: seg, userPos: at, gain: 1, noise: 0.0015, seed: UInt64(7000 + i * 13 + j))
                plans.append(Plan(clean: lastClean, kind: "D", name: im.name, echoName: e.0, level: lv, mic: m, onset: pos))
            }
        }
        if quick { plans = plans.enumerated().filter { $0.offset % 4 == 0 }.map(\.element) }
        return plans
    }

    static func loadEngine() async throws -> WakeEngine {
        let engine = WakeEngine()
        try await engine.load { print("  \($0)") }
        guard engine.profile != nil else { throw NSError(domain: "bargein", code: 2, userInfo: [NSLocalizedDescriptionKey: "no enrolled voice profile"]) }
        return engine
    }

    // MARK: trace

    static func trace(quick: Bool) async throws {
        let engine = try await loadEngine()
        let plans = try buildPlans(engine: engine, quick: quick)
        guard let spk = engine.speaker, let centroid = engine.profile?.speakerCentroid else { return }
        engine.wakePhraseInBarge = false
        engine.bargeDetector.config.gated = false
        engine.bargeDetector.config.neverFire = true
        engine.bargeDetector.config.evalEvery = 3200
        engine.bargeDetector.config.rules = [BargeRule(windowSec: 1.0, minSpeechChunks: 0, minRms: 0, floorRatio: 0, strong: 9, sim: 9, confirm: 1)]
        var cur: [Ev] = []
        engine.bargeTrace = { det, run in
            let embs = windows.map { w in VectorMath.normalize(spk.embed(audio: det.tail(Int(w * 16000)), sampleRate: 16000)) }
            let sims = embs.map { VectorMath.cosine($0, centroid) }
            let blobs = embs.map { e in e.withUnsafeBufferPointer { Data(buffer: $0) } }
            cur.append(Ev(t: Float(det.samplesSeen) / 16000, rms: det.recentRms(), floor: det.echoFloor(), run: run, sims: sims, embs: blobs))
        }
        var out: [Scn] = []
        let t0 = Date()
        for (k, p) in plans.enumerated() {
            cur = []
            engine.setBargeIn(false); engine.setBargeIn(true)
            var i = 0
            while i < p.mic.count { let e = min(i + 1600, p.mic.count); engine.feed(Array(p.mic[i..<e])); i = e }
            engine.flush()
            out.append(Scn(kind: p.kind, name: p.name, echo: p.echoName, level: p.level, onsetT: p.onset < 0 ? -1 : Float(p.onset) / 16000, events: cur))
            if k % 25 == 0 { print("  traced \(k + 1)/\(plans.count)  \(Int(Date().timeIntervalSince(t0))) s") }
        }
        engine.setBargeIn(false)
        try JSONEncoder().encode(out).write(to: URL(fileURLWithPath: tracePath))
        print("trace: \(out.count) scenarios, \(out.reduce(0) { $0 + $1.events.count }) checks in \(Int(Date().timeIntervalSince(t0))) s -> \(tracePath)")
    }

    // MARK: sweep

    struct Rule { var w: Int; var run: Int; var minRms: Float; var ratio: Float; var sim: Float; var strong: Float; var confirm: Int; var lambda: Float
        var text: String { String(format: "win %.1fs run>=%d rms>=%.3f ratio>=%.1f sim>=%.2f strong>=%.2f confirm %d lambda %.1f", windows[w], run, minRms, ratio, sim, strong, confirm, lambda) } }

    /// For each check: cosine of its window to the running centroid of earlier "echo-like" windows (nil before any).
    static func echoSims(_ s: Scn, w: Int) -> [Float] {
        var ref = [Float](repeating: 0, count: 0)
        var out: [Float] = []
        for e in s.events {
            let v = e.embs[w].withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            out.append(ref.isEmpty ? 0 : VectorMath.cosine(v, ref))
            let loud = e.rms >= 1.5 * e.floor && e.rms >= 0.006 && e.floor > 0
            if !loud {
                if ref.isEmpty { ref = v } else { for i in 0..<ref.count { ref[i] = 0.8 * ref[i] + 0.2 * v[i] } }
            }
        }
        return out
    }

    static func fireTime(_ s: Scn, _ r: Rule, _ echo: [Float]) -> Float? {
        var streak = 0
        for (k, e) in s.events.enumerated() {
            guard e.run >= r.run, e.rms >= r.minRms, e.rms >= r.ratio * e.floor else { streak = 0; continue }
            let sim = e.sims[r.w] - r.lambda * echo[k]
            if sim >= r.strong { return e.t }
            if sim >= r.sim { streak += 1 } else { streak = 0 }
            if streak >= r.confirm { return e.t }
        }
        return nil
    }

    static func pct(_ v: [Float], _ q: Double) -> Float { v.isEmpty ? .nan : v.sorted()[min(v.count - 1, Int(Double(v.count - 1) * q))] }

    static func sweep() throws {
        var scns = try JSONDecoder().decode([Scn].self, from: Data(contentsOf: URL(fileURLWithPath: tracePath)))
        for i in scns.indices { scns[i].id = i }
        var ech: [Int: [[Float]]] = [:]
        for s in scns { ech[s.id] = (0..<windows.count).map { echoSims(s, w: $0) } }
        let neg = scns.filter { $0.kind == "A" || $0.kind == "D" }
        let stress = scns.filter { $0.kind == "A-stress" }
        let pos = scns.filter { $0.kind == "B-cmd" || $0.kind == "B-free" }   // sentences; the 1.3 s wake-phrase takes are reported apart
        let takes = scns.filter { $0.kind == "B-take" }
        func sims(_ ss: [Scn], _ w: Int) -> [Float] { ss.flatMap { $0.events.map { $0.sims[w] } } }
        print("score distributions (voiceprint cosine, all checks)")
        for w in 0..<windows.count {
            let a = scns.filter { $0.kind == "A" }.flatMap { $0.events.map { $0.sims[w] } }
            let d = scns.filter { $0.kind == "D" }.flatMap { $0.events.filter { Double($0.t) > 1.5 }.map { $0.sims[w] } }
            print(String(format: "  win %.1fs  Tandem echo: median %.2f p99 %.2f max %.2f | imposters after onset: median %.2f p99 %.2f max %.2f", windows[w], pct(a, 0.5), pct(a, 0.99), a.max() ?? 0, pct(d, 0.5), pct(d, 0.99), d.max() ?? 0))
            let u = pos.flatMap { s in s.events.filter { $0.t >= s.onsetT + 0.7 && $0.t <= s.onsetT + 1.2 }.map { $0.sims[w] } }
            print(String(format: "           user over echo 0.7-1.2 s after onset: p5 %.2f p25 %.2f median %.2f", pct(u, 0.05), pct(u, 0.25), pct(u, 0.5)))
        }
        struct Res { var r: Rule; var fp: Int; var fpStress: Int; var tp: Int; var med: Float; var p95: Float; var takeTp: Int }
        var results: [Res] = []
        for w in 0..<windows.count { for run in [6, 10, 12, 16] { for mr: Float in [0.006, 0.010, 0.015] { for ratio: Float in [1.0, 1.5, 2.0, 3.0, 4.0] {
            for sim: Float in stride(from: 0.10, through: 0.50, by: 0.05).map({ Float($0) }) { for strongD: Float in [0.15, 0.25, 9] { for conf in [1, 2, 3] {
                for lam: Float in [0] {
                let r = Rule(w: w, run: run, minRms: mr, ratio: ratio, sim: sim, strong: sim + strongD, confirm: conf, lambda: lam)
                if conf == 1 && strongD != 9 { continue }
                let fp = neg.filter { fireTime($0, r, ech[$0.id]![w]) != nil }.count
                if fp > 2 { continue }
                let fs = stress.filter { fireTime($0, r, ech[$0.id]![w]) != nil }.count
                var delays: [Float] = []
                var tp = 0
                for s in pos { if let t = fireTime(s, r, ech[s.id]![w]), t >= s.onsetT - 0.05 { tp += 1; delays.append(t - s.onsetT) } }
                let tt = takes.filter { s in fireTime(s, r, ech[s.id]![w]).map { $0 >= s.onsetT - 0.05 } ?? false }.count
                results.append(Res(r: r, fp: fp, fpStress: fs, tp: tp, med: pct(delays, 0.5), p95: pct(delays, 0.95), takeTp: tt))
                }
            } } } } } } }
        for w in 0..<windows.count {
            let c = scns.filter { $0.kind == "C-alone" }.flatMap { s in s.events.filter { $0.t >= s.onsetT + 0.7 && $0.t <= s.onsetT + 1.2 }.map { $0.sims[w] } }
            print(String(format: "  user ALONE (no echo) win %.1fs 0.7-1.2 s after onset: p5 %.2f p25 %.2f median %.2f p75 %.2f", windows[w], pct(c, 0.05), pct(c, 0.25), pct(c, 0.5), pct(c, 0.75)))
        }
        if let best = results.filter({ $0.fp == 0 }).max(by: { $0.tp < $1.tp }) {
            print("breakdown for: \(best.r.text)")
            for lv in [Float(0.03), 0.08, 0.20] { for kind in ["B-take", "B-cmd", "B-free"] {
                let g = (pos + takes).filter { $0.kind == kind && abs($0.level - lv) < 0.001 }
                let hit = g.filter { s in fireTime(s, best.r, ech[s.id]![best.r.w]).map { $0 >= s.onsetT - 0.05 } ?? false }.count
                print("  echo \(Int(lv * 100))% \(kind): \(hit)/\(g.count)")
            } }
        }
        // union of one fast rule and one slow rule (either one firing counts)
        let fastC = results.filter { $0.fp <= 2 && $0.med <= 0.5 && $0.p95 <= 0.9 && $0.tp >= 20 }.sorted { $0.tp > $1.tp }.prefix(60)
        let slowC = results.filter { $0.fp <= 1 && $0.tp >= 34 }.sorted { $0.tp > $1.tp }.prefix(60)
        struct U { var f: Rule; var s: Rule; var fp: Int; var fps: Int; var tp: Int; var tt: Int; var med: Float; var p95: Float }
        var unions: [U] = []
        func times(_ r: Rule, _ ss: [Scn]) -> [Float?] { ss.map { fireTime($0, r, ech[$0.id]![r.w]) } }
        let negAll = neg, posAll = pos
        let fN = fastC.map { times($0.r, negAll) }, sN = slowC.map { times($0.r, negAll) }
        let fP = fastC.map { times($0.r, posAll) }, sP = slowC.map { times($0.r, posAll) }
        let fT = fastC.map { times($0.r, takes) }, sT = slowC.map { times($0.r, takes) }
        let fS = fastC.map { times($0.r, stress) }, sS = slowC.map { times($0.r, stress) }
        for (a, f) in fastC.enumerated() { for (b, sl) in slowC.enumerated() {
            let fp = (0..<negAll.count).filter { fN[a][$0] != nil || sN[b][$0] != nil }.count
            if fp > 2 { continue }
            let fps = (0..<stress.count).filter { fS[a][$0] != nil || sS[b][$0] != nil }.count
            var d: [Float] = [], tp = 0
            for i in 0..<posAll.count {
                let t = [fP[a][i], sP[b][i]].compactMap { $0 }.min()
                if let t, t >= posAll[i].onsetT - 0.05 { tp += 1; d.append(t - posAll[i].onsetT) }
            }
            var tt = 0
            for i in 0..<takes.count { if let t = [fT[a][i], sT[b][i]].compactMap({ $0 }).min(), t >= takes[i].onsetT - 0.05 { tt += 1 } }
            unions.append(U(f: f.r, s: sl.r, fp: fp, fps: fps, tp: tp, tt: tt, med: pct(d, 0.5), p95: pct(d, 0.95)))
        } }
        print("UNION fast+slow:")
        for fpMax in [0, 1, 2] {
            for x in unions.filter({ $0.fp <= fpMax }).sorted(by: { ($0.tp * 4 + $0.tt - Int($0.p95 * 10), 0) > ($1.tp * 4 + $1.tt - Int($1.p95 * 10), 0) }).prefix(3) {
                print(String(format: "  FP %d/%d stress %d  TP %d/%d  median %.2f p95 %.2f  takes %d/%d\n    fast: %@\n    slow: %@", x.fp, neg.count, x.fps, x.tp, pos.count, x.med, x.p95, x.tt, takes.count, x.f.text, x.s.text))
            }
        }
        print("fast rules (median <= 0.5 s, p95 <= 0.9 s):")
        for fpMax in [0, 1, 2, 4] {
            let ok = results.filter { $0.fp <= fpMax && $0.med <= 0.5 && $0.p95 <= 0.9 }.sorted { ($0.tp * 4 + $0.takeTp, -$0.p95) > ($1.tp * 4 + $1.takeTp, -$1.p95) }
            for x in ok.prefix(3) { print(String(format: "  FP %d/%d  TP %d/%d  delay median %.2f p95 %.2f  stressFP %d  takes %d/%d  %@", x.fp, neg.count, x.tp, pos.count, x.med, x.p95, x.fpStress, x.takeTp, takes.count, x.r.text)) }
        }
        for fpMax in [0, 1, 2] {
            let ok = results.filter { $0.fp <= fpMax }.sorted { ($0.tp * 4 + $0.takeTp, -$0.p95) > ($1.tp * 4 + $1.takeTp, -$1.p95) }
            print("best rules with <= \(fpMax) false triggers of \(neg.count) negative scenarios (stress \(stress.count)):")
            for x in ok.prefix(fpMax == 0 ? 8 : 3) {
                print(String(format: "  TP %d/%d (%.0f%%)  delay median %.2f s p95 %.2f s  stressFP %d  takes %d/%d  %@", x.tp, pos.count, 100 * Double(x.tp) / Double(pos.count), x.med, x.p95, x.fpStress, x.takeTp, takes.count, x.r.text))
            }
        }
    }

    // MARK: end to end with the real engine

    static func e2e(quick: Bool) async throws {
        let engine = try await loadEngine()
        let plans = try buildPlans(engine: engine, quick: quick)
        var hitInfo: BargeInHit?
        var wakeFired = false
        var finals: [String] = []
        engine.onBargeIn = { hitInfo = $0 }
        engine.onWake = { _ in wakeFired = true }
        engine.onUpdate = { if $0.isFinal { finals.append($0.text) } }
        struct Row { var kind: String; var name: String; var level: Float; var fired: Bool; var delay: Float; var est: Int; var sim: Float; var wake: Bool; var text: String }
        var rows: [Row] = []
        for wakeOn in [false, true] {
            engine.wakePhraseInBarge = wakeOn
            if wakeOn { rows.append(Row(kind: "--", name: "wake phrase enabled", level: 0, fired: false, delay: 0, est: 0, sim: 0, wake: false, text: "")) }
            for p in plans where !wakeOn || p.kind == "B-take" {
                hitInfo = nil; wakeFired = false; finals = []
                engine.endListening(); engine.setBargeIn(false); engine.setBargeIn(true); engine.flush()
                var i = 0, tHit: Float = -1
                var listening = false
                while i < p.mic.count {
                    let e = min(i + 1600, p.mic.count)
                    // once the user's words have been caught, Tandem is silenced: the mic then hears no more of its voice
                    let chunk = Array((listening ? p.clean : p.mic)[i..<e])
                    if listening { engine.feedListening(chunk) } else { engine.feed(chunk) }
                    engine.flush()
                    if !listening, hitInfo != nil || wakeFired { listening = true; tHit = Float(e) / 16000 }
                    i = e
                }
                if listening { for _ in 0..<30 { engine.feedListening([Float](repeating: 0, count: 1600)); engine.flush() } }
                if listening { engine.flush() }
                engine.setBargeIn(false); engine.flush()
                let onset = p.onset < 0 ? 0 : Float(p.onset) / 16000
                rows.append(Row(kind: p.kind, name: p.name, level: p.level, fired: hitInfo != nil, delay: tHit - onset, est: hitInfo?.msSinceOnset ?? -1,
                                sim: hitInfo?.similarity ?? 0, wake: wakeFired, text: finals.last ?? ""))
            }
        }
        // report
        let split = rows.firstIndex { $0.kind == "--" } ?? rows.count
        let main = Array(rows[..<split])
        print("\nEND TO END (barge-in only, wake phrase disabled in this mode)")
        for kind in ["A", "A-stress", "D", "C-alone", "B-take", "B-cmd", "B-free"] {
            let rs = main.filter { $0.kind == kind }
            guard !rs.isEmpty else { continue }
            let fired = rs.filter(\.fired)
            let d = fired.map(\.delay)
            let est = fired.map { Float($0.est) / 1000 }
            print(String(format: "  %-9@ fired %3d / %3d   delay after true onset: median %.2f p95 %.2f max %.2f   (detector's own onset estimate median %.2f s)",
                         kind as NSString, fired.count, rs.count, pct(d, 0.5), pct(d, 0.95), d.max() ?? .nan, pct(est, 0.5)))
        }
        for r in main where (r.kind == "A" || r.kind == "A-stress" || r.kind == "D") && r.fired {
            print("  false trigger: \(r.kind) \(r.name) level \(r.level) sim \(String(format: "%.2f", r.sim)) at +\(String(format: "%.2f", r.delay)) s")
        }
        print("  sample transcripts of the interrupting utterance after a hit:")
        for r in main.filter({ $0.fired && !$0.text.isEmpty && ($0.kind == "B-cmd" || $0.kind == "B-free") }).prefix(8) {
            print("    \(r.name) (echo \(r.level)): \"\(r.text)\"")
        }
        if split < rows.count {
            let w = Array(rows[(split + 1)...])
            let viaBarge = w.filter(\.fired).count, viaWake = w.filter { $0.wake && !$0.fired }.count
            print("\nWITH wake phrase enabled in barge mode (user wake-phrase takes over echo): barge-in first \(viaBarge), wake phrase first \(viaWake), neither \(w.count - viaBarge - viaWake) of \(w.count)")
        }
    }
}
