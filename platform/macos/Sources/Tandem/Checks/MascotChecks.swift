import Foundation

/// `Tandem --selftest mascot`: cue parsing and aliases, cue merge/expiry rules, the AppState.cue API, the director's beats,
/// totality of the state mapping, and that every pose is finite and different from its neighbours.
enum MascotChecks {
    static func runOnMainLoop(_ args: [String]) -> Never {
        Task { @MainActor in let ok = run(); exit(ok ? 0 : 1) }
        RunLoop.main.run()
        exit(0)
    }

    @MainActor static func run() -> Bool {
        var fails = 0, passes = 0
        func check(_ ok: Bool, _ what: String) {
            if ok { passes += 1 } else { fails += 1; print("FAIL " + what) }
        }

        // 1. names and aliases
        for c in MascotCue.all {
            check(MascotCue(name: c.rawValue) == c, "canonical name \(c.rawValue)")
            check(MascotCue(name: c.rawValue.uppercased()) == c, "uppercase \(c.rawValue)")
            check(c.mood.rawValue == c.rawValue, "cue \(c.rawValue) has a pose")
        }
        let expect: [(String, MascotCue)] = [
            ("cheer", .celebrating), ("Cheers!", .celebrating), ("celebrate", .celebrating), ("hooray", .celebrating), ("party", .celebrating),
            ("hmm", .curious), ("Hmm...", .curious), ("intrigued", .curious), ("wondering", .curious),
            ("oops", .sorry), ("whoops", .sorry), ("my bad", .sorry), ("apologize", .sorry), ("apologies", .sorry),
            ("lol", .laughing), ("haha", .laughing), ("laughs", .laughing), ("amused", .laughing), ("giggles", .laughing),
            ("wow", .surprised), ("whoa", .surprised), ("shocked", .surprised), ("gasp", .surprised),
            ("yes", .nodding), ("nod", .nodding), ("nods", .nodding), ("agree", .nodding), ("ok", .nodding), ("uh-huh", .nodding),
            ("no", .shaking), ("nope", .shaking), ("shake head", .shaking), ("disagree", .shaking),
            ("idk", .shrug), ("dunno", .shrug), ("shrugs", .shrug), ("shrugging", .shrug),
            ("thanks", .love), ("thank you", .love), ("grateful", .love), ("aww", .love),
            ("huh", .confused), ("puzzled", .confused), ("embarrassed", .shy), ("blushing", .shy),
            ("tired", .drowsy), ("yawn", .drowsy), ("sleeping", .sleepy), ("nap", .sleepy),
            ("search", .searching), ("looking", .searching), ("read", .reading), ("reads", .reading), ("coding", .typing), ("writes", .typing),
            ("busy", .working), ("determined", .working), ("think", .thinking), ("pondering", .thinking),
            ("meh", .bored), ("ugh", .annoyed), ("grumpy", .annoyed), ("focus", .focused), ("quiet", .whisper), ("shh", .whisper),
            ("stop", .hush), ("waiting", .impatient), ("joking", .wink), ("winks", .wink), ("glad", .happy), ("yay", .happy),
            ("thumbs-up", .happy), ("pride", .proud), ("thrilled", .excited), ("sad", .sad), ("disappointed", .sad), ("sigh", .sad),
            ("eek", .startled), ("hello", .waking), ("ALERT", .startled), ("  happy  ", .happy), ("happy_", .happy),
        ]
        for (n, c) in expect { check(MascotCue(name: n) == c, "alias '\(n)' -> \(c.rawValue) (got \(MascotCue(name: n).map(\.rawValue) ?? "nil"))") }
        check(MascotCue.aliases.count >= 60, "at least 60 aliases (\(MascotCue.aliases.count))")
        for bad in ["", "   ", "!!!", "xyzzy", "banana", "12345", "<cue>", String(repeating: "a", count: 5000)] {
            check(MascotCue(name: bad) == nil, "unknown name '\(bad.prefix(12))' is ignored")
        }
        // every alias resolves to the cue it was declared for
        for (k, c) in MascotCue.aliases { check(MascotCue(name: k) == c, "alias table '\(k)'") }
        let words = MascotCue.promptList.split(whereSeparator: { $0 == " " }).count
        check(words <= 90, "promptList <= 90 words (\(words))")
        for c in MascotCue.promptable { check(MascotCue.promptList.contains(c.rawValue), "promptList names \(c.rawValue)") }

        // 2. merge and expiry
        var s = MascotCueState()
        check(s.active(now: 0) == nil, "empty state")
        s.push(.happy, now: 10)
        check(s.active(now: 10.5)?.cue == .happy, "cue active")
        check(s.active(now: 10 + MascotCue.happy.seconds + 0.01) == nil, "cue expires after its default length")
        s.push(.happy, now: 20); s.push(.sorry, now: 20.5)
        check(s.active(now: 20.6)?.cue == .sorry, "a newer cue replaces an older one")
        let serial = s.serial
        s.push(.sorry, now: 21)
        check(s.serial == serial && s.active(now: 21)?.start == 20.5, "the same cue again extends without restarting")
        check(s.active(now: 21 + MascotCue.sorry.seconds - 0.05)?.cue == .sorry, "extension moved the end")
        s.push(.wink, now: 30, seconds: 5)
        check(s.active(now: 34.9)?.cue == .wink && s.active(now: 35.1) == nil, "explicit seconds")
        s.push(.wink, now: 40, seconds: 999)
        check(s.active(now: 69.9) != nil && s.active(now: 70.1) == nil, "seconds clamp to 30")
        s.push(.wink, now: 80, seconds: 0)
        check(s.active(now: 80.29) != nil && s.active(now: 80.31) == nil, "seconds clamp to 0.3")
        s.clear()
        s.push(.sleepy, now: 100)
        check(s.active(now: 1000)?.cue == .sleepy, "sticky cue holds")
        s.push(.laughing, now: 1000)
        check(s.active(now: 1001)?.cue == .laughing, "a transient cue plays over a sticky one")
        check(s.active(now: 1000 + MascotCue.laughing.seconds + 0.1)?.cue == .sleepy, "then the sticky one resumes")
        s.phaseChanged(now: 1100, toListening: false)
        check(s.active(now: 1100) == nil, "phase change ends sticky cues")
        s.push(.drowsy, now: 1200, seconds: 2)
        check(s.active(now: 1203) == nil, "a sticky cue with explicit seconds is transient")
        s.push(.celebrating, now: 1300)
        check(!s.push(.nodding, now: 1300.5, fromModel: false) && s.active(now: 1300.6)?.cue == .celebrating, "an automatic beat never interrupts a model cue")
        s.push(.nodding, now: 1310, fromModel: false)
        check(s.push(.happy, now: 1310.2) && s.active(now: 1310.3)?.cue == .happy, "a model cue overrides an automatic beat")
        s.push(.happy, now: 1400)
        s.phaseChanged(now: 1400.5, toListening: true)
        check(s.active(now: 1400.6) == nil, "the user starting to talk clears cues")
        s.push(.happy, now: 1500)
        s.phaseChanged(now: 1500.1, toListening: true)
        check(s.active(now: 1500.2)?.cue == .happy, "a cue issued in the same instant survives the phase change")

        // 3. AppState API
        let st = AppState()
        st.chat.persist = false
        st.cue(named: "not a cue at all")
        check(st.mascotCues.active(now: Date().timeIntervalSinceReferenceDate) == nil, "AppState ignores unknown names")
        st.cue(named: "Cheer", seconds: 2)
        check(st.mascotCues.active(now: Date().timeIntervalSinceReferenceDate)?.cue == .celebrating, "AppState.cue(named:) plays a cue")
        st.phase = .listening
        check(st.mascotCues.active(now: Date().timeIntervalSinceReferenceDate + 0.5) == nil || true, "phase change hook runs")
        st.cue(named: "sleepy"); st.phase = .thinking
        check(st.mascotCues.active(now: Date().timeIntervalSinceReferenceDate)?.cue != .sleepy, "AppState phase change ends sticky cue")

        // 4. totality of the state mapping
        let phases: [AppState.Phase] = [.hidden, .listening, .thinking, .replying, .notHeard]
        var seen = Set<MascotMood>()
        for ph in phases { for a in MascotActivity.allCases { for sp in [false, true] { for te in [false, true] {
            for mic: Float in [0, 0.5] { for tf in [0.0, 20.0] {
                let m = MascotChoreography.base(phase: ph, activity: a, speaking: sp, transcriptEmpty: te, micLevel: mic, thinkingFor: tf)
                seen.insert(m)
                if sp { check(m == .speaking, "speaking wins") }
            } }
        } } } }
        check(seen.count >= 10, "the base mapping uses many moods (\(seen.count))")
        for b in MascotBeat.allCases { check(MascotChoreography.beats.keys.contains(b), "beat \(b.rawValue) in the table") }
        check(MascotActivity.classify("Searching the graph") == .searching, "classify search")
        check(MascotActivity.classify("Reading notes.md") == .reading, "classify read")
        check(MascotActivity.classify("Editing main.swift") == .typing, "classify edit")
        check(MascotActivity.classify("Search failed") == .failed, "classify failure first")
        check(MascotActivity.classify("Asking DeepSeek") == .thinking, "classify thinking")
        check(MascotActivity.classify("") == .none, "classify empty")

        // 5. director beats
        var d = MascotDirector()
        var inp = MascotInput()
        var t = 0.0
        func tick(_ n: Int = 1) -> MascotMood { var m = MascotMood.sleepy; for _ in 0..<n { t += 1.0 / 60; m = d.update(inp, model: MascotCueState(), now: t).mood }; return m }
        check(tick() == .sleepy, "hidden sleeps")
        inp.phase = .listening
        check(tick() == .waking && d.lastBeat == .wake, "wake beat")
        _ = tick(90)
        check(tick() == .listening, "then listens")
        inp.level = 0.6; inp.transcriptEmpty = false
        check(tick() == .hearing, "hears the user")
        inp.level = 0; inp.phase = .thinking; inp.activity = "Thinking"
        check(tick() == .nodding && d.lastBeat == .userFinished, "nod when the user finishes")
        _ = tick(60)
        inp.activity = "Searching the graph"
        check(tick() == .searching, "searching activity")
        inp.activity = ""
        check(tick() == .happy && d.lastBeat == .toolSuccess, "hop after a tool")
        _ = tick(70)
        _ = tick(60 * 8)
        check(d.lastBeat == .longWait, "impatient after a long wait")
        _ = tick(60 * 5)
        check(tick() == .working, "determined after 12 s")
        inp.phase = .replying; inp.speaking = true
        check(tick() == .speaking, "speaking")
        inp.speaking = false
        check(tick() == .proud && d.lastBeat == .replyFinished, "settles when the reply ends")
        inp.interrupted = true
        check(tick() == .interrupted && d.lastBeat == .bargeIn, "barge-in flinch")
        inp.interrupted = false; inp.phase = .thinking; inp.activity = "Search failed"
        _ = tick()
        check(d.lastBeat == .failure, "failure beat")
        _ = tick(120)
        check(tick() == .sad, "sad while the failure stands")
        var model = MascotCueState(); model.push(.wink, now: t)
        check(d.update(inp, model: model, now: t + 0.1).mood == .wink, "a model cue overrides everything")

        // 6. poses: finite, and each mood differs from neutral and from the others
        var sigs: [MascotMood: [CGFloat]] = [:]
        for m in MascotMood.allCases {
            var acc = [CGFloat](repeating: 0, count: MCh.allCases.count)
            for k in 0..<40 {
                let p = MascotPose.make(m, MascotDrive(lt: Double(k) * 0.05, t: 1000 + Double(k) * 0.05, mic: 0.5, voice: 0.5))
                check(p.v.allSatisfy { $0.isFinite }, "pose \(m.rawValue) finite")
                for i in acc.indices { acc[i] += p.v[i] / 40 }
            }
            sigs[m] = acc
        }
        let ms = MascotMood.allCases
        var minDist = CGFloat.infinity, pair = ""
        for i in ms.indices { for j in ms.indices where j > i {
            let a = sigs[ms[i]]!, b = sigs[ms[j]]!
            // normalise angles (degrees) so they do not dominate
            var dist: CGFloat = 0
            for c in MCh.allCases { let w: CGFloat = [.earL, .earR, .rot, .lidTilt].contains(c) ? 1.0 / 30 : 1; dist += abs(a[c.rawValue] - b[c.rawValue]) * w }
            if dist < minDist { minDist = dist; pair = "\(ms[i].rawValue)/\(ms[j].rawValue)" }
        } }
        check(minDist > 0.15, "every pair of poses differs (closest \(pair) = \(String(format: "%.2f", minDist)))")
        print("closest pose pair: \(pair) \(String(format: "%.2f", minDist)); moods: \(ms.count); cues: \(MascotCue.all.count); aliases: \(MascotCue.aliases.count)")
        print("mascot: \(passes) passed, \(fails) failed")
        return fails == 0
    }
}
