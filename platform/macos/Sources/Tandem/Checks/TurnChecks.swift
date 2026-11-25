import Foundation

/// `Tandem --selftest turn text`   offline checks of the turn-taking heuristics (no models, no audio).
enum TurnChecks {
    static func run(_ a: [String]) async {
        switch a.first {
        case "text", nil: text()
        case "log": logTranscripts()
        case "audio": await audioLab(Array(a.dropFirst()))
        case "backchannel": await backchannelChain()
        case "shortreply": await shortReplies()
        case "chatter": directednessFilter(); if a.contains("judge") { await judgePass() }
        default: print("turn modes: text | log")
        }
    }

    // complete = the speaker is done; incomplete = the speaker is mid-thought (transcript at a mid-sentence pause)
    static let complete: [String] = [
        "What's on my calendar today?", "Check the build.", "What time is it right now?", "How many days until Christmas?",
        "Summarize the Constitution.", "Can you look into my computer?", "What's seventeen plus seventeen?", "And what is that multiplied by two?",
        "Do you have access to my files and projects?", "Open the project folder", "What about Halloween?", "Tell me a joke.",
        "Set a timer for ten minutes.", "Thanks.", "Yes.", "Stop.", "Never mind.", "Go ahead.", "What's the weather like tomorrow",
        "Remind me to call my mom at five.", "Read me the last message.", "Which branch am I on?", "Is the build still failing?",
        "Show me what's on my screen", "Who is the president of France?", "Please close the chat.", "That's all for now.",
        "How are you doing today?", "Where did I leave off yesterday?", "Turn the volume down.",
    ]
    static let incomplete: [String] = [
        "Can you tell me about the", "I want to", "What's on my calendar and", "So, um,", "Check the build, and then", "Hey, I was wondering if",
        "Add milk, eggs, bread,", "My number is five five five", "Could you open the", "Remind me to", "What is the weather like in",
        "Um", "Tell me about my", "The thing is,", "Okay so what I want is for you to", "Look at the file and", "I need you to find the one that",
        "What time is", "Can you", "Let me think...", "I'm trying to figure out how", "Search for the best", "Uh,", "And also",
        "Open the project and then summarize the", "How do I", "Because", "What were the numbers one, two, three,", "Tell me what the", "It's like",
    ]

    static func text() {
        func count(_ list: [String], _ want: Turn.Completeness) -> (hit: Int, mid: Int, bad: Int, rows: [String]) {
            var hit = 0, mid = 0, bad = 0
            var rows: [String] = []
            for t in list {
                let r = Turn.assess(t)
                if r.kind == want { hit += 1 } else if r.kind == .ambivalent { mid += 1; rows.append("    ambivalent  \(t)  [\(r.reason)]") } else { bad += 1; rows.append("    WRONG \(r.kind.rawValue)  \(t)  [\(r.reason)]") }
            }
            return (hit, mid, bad, rows)
        }
        let c = count(complete, .complete), i = count(incomplete, .incomplete)
        print("END-OF-TURN HEURISTIC on 60 written utterances (30 finished, 30 mid-thought)")
        print("  finished:   complete \(c.hit), ambivalent \(c.mid), called incomplete \(c.bad)  of \(complete.count)")
        c.rows.forEach { print($0) }
        print("  mid-thought: incomplete \(i.hit), ambivalent \(i.mid), called complete \(i.bad)  of \(incomplete.count)")
        i.rows.forEach { print($0) }
        let strict = Double(c.hit + i.hit) / 60
        let safe = Double(c.hit + c.mid + i.hit + i.mid) / 60
        print(String(format: "  accuracy strict %.0f%%   no-harm (ambivalent counts as the old default) %.0f%%   cut-off risk (mid-thought called complete) %d/30", strict * 100, safe * 100, i.bad))
        // latency: silence each decision waits for
        func waits(_ l: [String]) -> Double { l.map { Turn.assess($0).silenceSeconds }.reduce(0, +) / Double(l.count) }
        let oldWait = Double(Turn.silenceFixedOld) * Turn.chunkSeconds
        print(String(format: "  mean silence before ending a FINISHED turn: old fixed %.2f s -> new %.2f s  (%.0f ms saved)", oldWait, waits(complete), (oldWait - waits(complete)) * 1000))
        print(String(format: "  mean silence before ending a MID-THOUGHT turn: old fixed %.2f s -> new %.2f s (a pause shorter than that no longer cuts the speaker off)", oldWait, waits(incomplete)))
        // mid-thought pauses: how long a pause the speaker may take before being cut off
        let cutOld = incomplete.filter { _ in true }.count
        let survive = incomplete.filter { Turn.assess($0).silenceSeconds > 0.9 }.count
        print("  mid-thought pauses of 0.9 s: old cut \(cutOld)/30, new cut \(30 - survive)/30")

        // independent check: cut real commands from events.log at every word and see how many cuts are (wrongly) called complete
        let path = NSHomeDirectory() + "/Library/Application Support/Tandem/events.log"
        if let log = try? String(contentsOfFile: path, encoding: .utf8) {
            var cmds: [String] = []
            for line in log.split(separator: "\n") {
                guard let e = line.range(of: "\" -> command \"") else { continue }
                let c = String(line[e.upperBound...].dropLast())
                if c.split(separator: " ").count >= 6, c.count < 160, !cmds.contains(c), !c.contains("Tandem") { cmds.append(c) }
            }
            var cuts = 0, calledComplete = 0, calledIncomplete = 0
            var bad: [String] = []
            for c in cmds {
                let toks = c.split(separator: " ").map(String.init)
                for n in 2..<toks.count {            // proper prefixes only (the full text ends the sentence)
                    let prefix = toks[0..<n].joined(separator: " ")
                    if let last = toks[n - 1].last, ".?!".contains(last) { continue }    // a cut right at a sentence end is a real end
                    cuts += 1
                    let k = Turn.assess(prefix).kind
                    if k == .complete { calledComplete += 1; if bad.count < 8 { bad.append(prefix) } } else if k == .incomplete { calledIncomplete += 1 }
                }
            }
            print(String(format: "  mid-sentence cuts of %d real commands: %d cuts, called complete %d (%.0f%%), incomplete %d, ambivalent %d", cmds.count, cuts, calledComplete, 100 * Double(calledComplete) / Double(max(1, cuts)), calledIncomplete, cuts - calledComplete - calledIncomplete))
            bad.forEach { print("    cut called complete: \($0)") }
        }

        print("\nINTENTS")
        let cases: [(String, Turn.Intent)] = [
            ("Wait", .hold), ("Hold on.", .hold), ("hold on a second", .hold), ("Hey Tandem, hold on", .hold), ("Wait a second.", .hold),
            ("Stop.", .stop), ("stop talking", .stop), ("Never mind.", .stop), ("Cancel that.", .stop), ("Shut up", .stop), ("okay stop", .stop), ("that's enough", .stop),
            ("Go on.", .resume), ("continue", .resume), ("Keep going.", .resume), ("go ahead", .resume), ("Please continue", .resume), ("what were you saying", .resume),
            ("Stop the build and check the logs", .none), ("Can you wait for the build to finish", .none), ("hold on to the file", .none), ("continue with the second option please and also update the notes", .none),
            ("what's the weather", .none), ("cancel my 3 pm meeting", .none), ("Go on a walk tomorrow", .none),
        ]
        var ok = 0
        for (t, want) in cases {
            let got = Turn.intent(t)
            if got == want { ok += 1 } else { print("  WRONG \(t): \(got) wanted \(want)") }
        }
        print("  intent classification \(ok)/\(cases.count)")

        print("\nBACKCHANNELS")
        let bc = ["mm", "Mm-hmm.", "Yeah.", "Okay.", "Right.", "Uh-huh.", "I see.", "Got it.", "Okay, cool", "Mhm", "Yeah, right."]
        let notBc = ["Wait", "Stop", "What?", "Why is that?", "Okay but what about the build", "No", "Show me the logs", "Hold on", "Yeah can you check", "Go on", "Tell me more"]
        let bcOK = bc.filter { Turn.isBackchannel($0) }.count, nbOK = notBc.filter { !Turn.isBackchannel($0) }.count
        print("  backchannels recognised \(bcOK)/\(bc.count); real interruptions NOT mistaken for one \(nbOK)/\(notBc.count)")
        for t in bc where !Turn.isBackchannel(t) { print("    missed backchannel: \(t)") }
        for t in notBc where Turn.isBackchannel(t) { print("    WRONG treated as backchannel: \(t)") }

        print("\nSAME REQUEST (adopt the speculative turn?)")
        let same: [(String, String, Bool)] = [
            ("what's on my calendar", "What's on my calendar?", true), ("check the build", "check the build please", true),
            ("what's on my calendar today", "what's on my calendar today and tomorrow", false), ("turn the volume up a bit", "turn the volume down a bit", false),
            ("set a timer for ten minutes", "set a timer for twenty minutes", false), ("open the project folder for me", "open the project folder", false),
            ("what is the weather like in paris", "what is the weather like in paris today", true), ("what time is it", "what time is it right now", true),
            ("summarize the constitution", "summarize the constitution and the amendments", false), ("tell me about the latest build failure on main", "tell me about the latest build failures on main", true),
        ]
        var sOK = 0
        for (a, b, want) in same { let got = Turn.sameRequest(a, b); if got == want { sOK += 1 } else { print("  WRONG '\(a)' vs '\(b)': \(got)") } }
        print("  adopt/restart decision \(sOK)/\(same.count)")
    }

    /// The real transcripts in events.log: what the heuristic would have decided for each.
    static func logTranscripts() {
        let path = NSHomeDirectory() + "/Library/Application Support/Tandem/events.log"
        guard let s = try? String(contentsOfFile: path, encoding: .utf8) else { print("no events.log"); return }
        var rows: [(String, Turn.Assessment)] = []
        var seen = Set<String>()
        for line in s.split(separator: "\n") {
            guard let r = line.range(of: "transcript: \""), let e = line.range(of: "\" -> command \"") else { continue }
            let text = String(line[r.upperBound..<e.lowerBound])
            let cmd = String(line[e.upperBound...].dropLast())
            guard !cmd.isEmpty, text.count < 200, seen.insert(cmd).inserted else { continue }
            rows.append((cmd, Turn.assess(cmd)))
        }
        for k in [Turn.Completeness.complete, .ambivalent, .incomplete, .bare] {
            let rs = rows.filter { $0.1.kind == k }
            print("\(k.rawValue): \(rs.count)")
            for r in rs.prefix(60) { print("    \(r.0.prefix(90))  [\(r.1.reason)]") }
        }
        let mean = rows.map { $0.1.silenceSeconds }.reduce(0, +) / Double(max(1, rows.count))
        print(String(format: "unique real commands %d, mean silence needed old 0.77 s -> new %.2f s", rows.count, mean))
    }
}

// MARK: audio lab: synthetic utterances (macOS `say`, written to files only; nothing is played) through the real engine in real time

extension TurnChecks {
    struct Case { let name: String; let say: String; let note: String }
    static let cases: [Case] = [
        Case(name: "calendar", say: "What's on my calendar today?", note: "finished question"),
        Case(name: "build", say: "Check the build and tell me if anything is failing.", note: "finished command"),
        Case(name: "christmas", say: "How many days until Christmas?", note: "finished question"),
        Case(name: "pause-mid", say: "Can you tell me [[slnc 900]] what time it is in Tokyo?", note: "0.9 s pause mid-thought"),
        Case(name: "pause-want", say: "I want to [[slnc 1000]] set a timer for ten minutes.", note: "1.0 s pause after 'I want to'"),
        Case(name: "pause-and", say: "Open the project folder and [[slnc 900]] list the files.", note: "0.9 s pause after 'and'"),
    ]

    static func synth(_ c: Case) -> [Float]? {
        let path = NSTemporaryDirectory() + "turn-\(c.name).wav"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-v", "Samantha", "-r", "175", "-o", path, "--data-format=LEI16@16000", c.say]
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        defer { try? FileManager.default.removeItem(atPath: path) }
        return SelfTest.load16k(path)
    }

    /// Last sample louder than a floor: where the speech really ends.
    static func speechEnd(_ x: [Float]) -> Int {
        var i = x.count - 1
        while i > 0, abs(x[i]) < 0.01 { i -= 1 }
        return i
    }

    final class Timeline: @unchecked Sendable {
        let lock = NSLock()
        var t0 = Date()
        var rows: [(Double, String)] = []
        func mark(_ s: String) { lock.lock(); rows.append((Date().timeIntervalSince(t0), s)); lock.unlock() }
    }

    static func audioLab(_ a: [String]) async {
        let engine = WakeEngine()
        do { try await engine.load { print("  \($0)") } } catch { print("load failed: \(error)"); return }
        let only = a.first(where: { !$0.hasPrefix("-") })
        // the first recognizer run after loading is slow: warm it up so it does not distort the first case
        if let w = synth(cases[0]) { _ = engine.asrModel?.transcribe(audio: w, sampleRate: 16000); _ = engine.asrModel?.transcribe(audio: w, sampleRate: 16000) }
        for c in cases where only == nil || c.name == only {
            guard var x = synth(c) else { print("say failed"); continue }
            let end = speechEnd(x)
            x += [Float](repeating: 0, count: 16000 * 3)
            print("\n[\(c.name)] \"\(c.say)\"  (\(c.note)); speech ends at \(String(format: "%.2f", Double(end) / 16000)) s")
            for adaptive in [false, true] {
                let tl = Timeline()
                var finalText = ""
                var finalAt = -1.0
                engine.adaptiveTurn = adaptive
                engine.onUpdate = { u in
                    if u.isFinal { finalText = u.text; finalAt = Date().timeIntervalSince(tl.t0); tl.mark("FINAL \"\(u.text)\"") } else { tl.mark("partial \"\(u.text)\"") }
                }
                engine.onPause = { t, asm in tl.mark("pause: \(asm.kind.rawValue) [\(asm.reason)] \"\(t)\"") }
                engine.onResume = { tl.mark("resumed talking") }
                engine.traceTurn = { k, t in tl.mark(k) }
                engine.flush()
                engine.debugBeginListening()
                tl.t0 = Date()
                var i = 0
                while i < x.count, finalAt < 0 {
                    let e = min(i + 1600, x.count)
                    engine.feedListening(Array(x[i..<e]))
                    i = e
                    // real time: 100 ms of audio per 100 ms of wall clock
                    let target = tl.t0.addingTimeInterval(Double(i) / 16000)
                    let wait = target.timeIntervalSinceNow
                    if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
                }
                engine.flush()
                let rel = finalAt - Double(end) / 16000
                print(String(format: "  %@: final \"%@\" at %.2f s  -> %+.2f s after the last word", adaptive ? "adaptive" : "fixed 0.77 s", finalText, finalAt, rel))
                if a.contains("-v") { tl.rows.forEach { print(String(format: "      %5.2f  %@", $0.0, $0.1)) } }
                engine.endListening(); engine.flush()
            }
        }
    }
}

// MARK: backchannel chain (speech -> recognizer -> classifier) and side-chatter filtering

extension TurnChecks {
    static func sayClip(_ text: String, voice: String, rate: Int = 175) -> [Float]? {
        let path = NSTemporaryDirectory() + "turn-bc-\(abs(text.hashValue))-\(voice).wav"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-v", voice, "-r", String(rate), "-o", path, "--data-format=LEI16@16000", text]
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        defer { try? FileManager.default.removeItem(atPath: path) }
        return SelfTest.load16k(path)
    }

    /// Short sounds a listener makes vs. real interruptions, spoken by several macOS voices, read by the real recognizer.
    static func backchannelChain() async {
        guard let asr = try? await Transcriber.loadModel() else { print("asr load failed"); return }
        let t = Transcriber(model: asr)
        _ = t.transcribe([Float](repeating: 0.01, count: 16000))
        let voices = ["Samantha", "Daniel", "Karen", "Moira"]
        let back = ["mm hmm", "yeah", "okay", "right", "uh huh", "I see", "got it", "mhm", "sure", "cool"]
        let real = ["wait", "stop", "hold on", "what about the build", "no actually", "can you repeat that", "why", "never mind", "go on", "tell me more"]
        var bcHit = 0, bcTotal = 0, realKept = 0, realTotal = 0
        var misses: [String] = []
        var ms: [Double] = []
        for (list, isBack) in [(back, true), (real, false)] {
            for ph in list {
                for v in voices {
                    guard let x = sayClip(ph, voice: v) else { continue }
                    let t0 = Date()
                    let text = t.transcribe(x)
                    ms.append(Date().timeIntervalSince(t0) * 1000)
                    let verdict = Turn.isBackchannel(text)
                    if isBack { bcTotal += 1; if verdict { bcHit += 1 } else { misses.append("backchannel missed: \(v) '\(ph)' -> '\(text)' (\(String(format: "%.1f", Double(x.count) / 16000)) s)") } }
                    else { realTotal += 1; if !verdict { realKept += 1 } else { misses.append("WRONG real interruption swallowed: \(v) '\(ph)' -> '\(text)'") } }
                }
            }
        }
        misses.forEach { print("  " + $0) }
        print("BACKCHANNEL CHAIN (macOS voices, real recognizer): backchannels swallowed \(bcHit)/\(bcTotal); real interruptions kept \(realKept)/\(realTotal)  [recognizer time median \(String(format: "%.0f", ms.sorted()[ms.count / 2])) ms]")
    }

    static let chatter: [String] = [
        "Yeah I think the meeting is at three.", "Hold on, let me grab my keys.", "Did you see the game last night?", "Honey, can you pass the salt?",
        "I told him we should just ship it on Friday.", "Okay, so then what I did was restart the router.", "That's so funny, dude.", "Mom, I'll call you back in a bit.",
        "Anyway, we can talk about it tomorrow.", "Oh my god, look at that.", "I'm going to get some coffee.", "She said the flight lands at nine.",
        "Hey, are you coming to dinner tonight?", "Let me check my calendar real quick.", "I need to finish this report before lunch.", "Where did I put my phone?",
        "No no no, the other one.", "Right, so that's what I thought.", "It's going to rain this weekend apparently.", "Can you hear me okay?",
        "We should probably get going soon.", "That was a great episode.", "I'll send you the link later.", "What time does the store close?",
        "Yeah, no, I totally agree with that.", "Just give me a second.", "He's not answering his phone.", "Thanks, bro, appreciate it.",
        "I wonder if the build passed.", "Okay, cool, sounds good.",
    ]
    static let addressed: [String] = [
        "What's on my calendar tomorrow?", "Check the build.", "Can you tell me what time it is?", "And what about the day after?", "Summarize that for me.",
        "How many unread emails do I have?", "Open the Tandem project.", "Why did the test fail?", "What does that error mean?", "Remind me to call Sam at five.",
        "Tell me more about that.", "Run the tests again.", "Who is the CEO of Anthropic?", "Is it going to rain tomorrow?", "Read that back to me.",
    ]

    static func directednessFilter() {
        var chatterDirected = 0, chatterUnsure = 0, chatterRejected = 0
        for c in chatter { switch Directedness.quick(c) { case .directed: chatterDirected += 1; print("  chatter accepted outright: \(c)"); case .unsure: chatterUnsure += 1; case .notDirected: chatterRejected += 1 } }
        var addrDirected = 0, addrUnsure = 0, addrRejected = 0
        for c in addressed { switch Directedness.quick(c) { case .directed: addrDirected += 1; case .unsure: addrUnsure += 1; case .notDirected: addrRejected += 1; print("  addressed but rejected: \(c)") } }
        print("DIRECTEDNESS (unchanged rules) side-chatter 30: accepted outright \(chatterDirected), sent to the judge \(chatterUnsure), dropped locally \(chatterRejected)")
        print("                              addressed 15: accepted outright \(addrDirected), sent to the judge \(addrUnsure), dropped locally \(addrRejected)")
        // real transcripts without the wake phrase (follow-ups): where did they land
        let path = NSHomeDirectory() + "/Library/Application Support/Tandem/events.log"
        if let log = try? String(contentsOfFile: path, encoding: .utf8) {
            var d = 0, u = 0, n = 0
            var seen = Set<String>()
            for line in log.split(separator: "\n") {
                guard let r = line.range(of: "transcript: \""), let e = line.range(of: "\" -> command \"") else { continue }
                let raw = String(line[r.upperBound..<e.lowerBound])
                guard !PhraseMatcher.containsPhrase(raw), !PhraseMatcher.hasGreetingLead(raw), seen.insert(raw).inserted else { continue }
                switch Directedness.quick(raw) { case .directed: d += 1; case .unsure: u += 1; case .notDirected: n += 1 }
            }
            print("                              \(d + u + n) real follow-up transcripts from events.log (several are Tandem's own test replies heard back): directed \(d), unsure \(u), dropped \(n)")
        }
    }
}

extension TurnChecks {
    /// The unsure ones go to the DeepSeek judge (agent/judge.py) with a pretend previous reply, as in a live conversation.
    static func judgePass() async {
        var chatterYes = 0, chatterUnsure = 0, addrNo = 0, addrUnsure = 0, unknown = 0
        var total = 0.0
        for c in chatter where Directedness.quick(c) == .unsure {
            chatterUnsure += 1
            let t0 = Date()
            let v = await DirectednessJudge.ask(text: c, lastReply: "It's sunny and seventy-two degrees in San Francisco today.", age: 6)
            total += Date().timeIntervalSince(t0)
            if v == true { chatterYes += 1; print("  judge accepted chatter: \(c)") } else if v == nil { unknown += 1 }
        }
        for c in addressed where Directedness.quick(c) == .unsure {
            addrUnsure += 1
            let v = await DirectednessJudge.ask(text: c, lastReply: "It's sunny and seventy-two degrees in San Francisco today.", age: 6)
            if v == false { addrNo += 1; print("  judge rejected addressed: \(c)") }
        }
        let quickYes = chatter.filter { Directedness.quick($0) == .directed }.count
        print("WITH THE JUDGE: side-chatter accepted \(quickYes + chatterYes)/30 (quick \(quickYes) + judge \(chatterYes) of \(chatterUnsure) sent; \(unknown) judge calls failed -> fallback); addressed rejected \(addrNo)/\(addrUnsure) sent; judge mean \(String(format: "%.0f", 1000 * total / Double(max(1, chatterUnsure)))) ms")
    }
}

// MARK: conversation mode: replies shorter than 1.2 s

extension TurnChecks {
    static func shortReplies() async {
        let engine = WakeEngine()
        do { try await engine.load { _ in } } catch { print("load failed: \(error)"); return }
        engine.speakerLock = false          // the macOS voices are not the user's: test the audio path, not the voiceprint
        var hits = 0
        engine.onWake = { d in if d.followUp { hits += 1 } }
        let clips: [(String, Bool)] = [("yes", true), ("thanks", true), ("wait", true), ("go on", true), ("never mind", true), ("okay stop", true),
                                       ("what about tomorrow?", true), ("why is that?", true)]
        for short in [false, true] {
            engine.shortFollowUps = short
            var caught: [String] = [], missed: [String] = []
            var delays: [Double] = []
            for (text, _) in clips {
                guard let x = sayClip(text, voice: "Samantha") else { continue }
                engine.setFollowUp(true); engine.flush()
                hits = 0
                let audio = [Float](repeating: 0, count: 16000) + x + [Float](repeating: 0, count: 16000 * 3)
                var i = 0
                while i < audio.count {
                    let e = min(i + 1600, audio.count)
                    engine.feed(Array(audio[i..<e])); engine.flush()
                    if hits > 0 { delays.append(Double(e - 16000 - speechEnd(x)) / 16000); break }
                    i = e
                }
                if hits > 0 { caught.append(text) } else { missed.append(text) }
                engine.endListening(); engine.flush()
            }
            // noise bursts (a knock, a key click, a cough-like rumble): must not open a conversation turn
            var noiseHits = 0
            var rng = BargeInChecks.Rng(s: 7)
            for k in 0..<6 {
                engine.setFollowUp(true); engine.flush()
                hits = 0
                var n = [Float](repeating: 0, count: 16000)
                n += (0..<(3200 + k * 1600)).map { j in rng.gauss() * 0.15 * Float(exp(-Double(j) / 2500)) }
                n += [Float](repeating: 0, count: 16000 * 3)
                var i = 0
                while i < n.count { let e = min(i + 1600, n.count); engine.feed(Array(n[i..<e])); engine.flush(); i = e }
                if hits > 0 { noiseHits += 1 }
                engine.endListening(); engine.flush()
            }
            print("CONVERSATION MODE, short replies \(short ? "ON " : "OFF (old behaviour)"): caught \(caught.count)/\(clips.count) (\(caught.joined(separator: ", "))); missed: \(missed.joined(separator: ", ")); noise bursts that opened a turn: \(noiseHits)/6; reply taken \(String(format: "%.2f", delays.reduce(0, +) / Double(max(1, delays.count)))) s after the last word on average")
        }
    }
}
