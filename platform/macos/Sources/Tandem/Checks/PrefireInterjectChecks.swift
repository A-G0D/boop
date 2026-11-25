import Foundation

/// `--selftest interject`: dialogue-act detector, interjection chooser / state machine, backchannel rule, draft parsing and
/// the "already said" propagation. No network, mock voice.
final class MockInterjectionVoice: InterjectionVoice {
    var ready = true
    var isStreamingEngine = false
    var isSpeaking = false
    var renderedKeys: Set<String> = []
    var renders: [String] = []
    var played: [String] = []          // "render:key" / "phrase:key" / "speak:text"
    var autoRender = true
    func render(key: String, text: String) { renders.append(key); if autoRender { renderedKeys.insert(key) } }
    func isRendered(key: String) -> Bool? { renderedKeys.contains(key) ? true : (renders.contains(key) ? false : nil) }
    func playRendered(key: String) -> UInt32 { played.append("render:" + key); return 1 }
    func speak(_ text: String) -> UInt32 { played.append("speak:" + text); return 1 }
    func phrase(_ key: String) -> UInt32 { played.append("phrase:" + key); return 1 }
}

enum InterjectChecks {
    static func runOnMainLoop(_ args: [String]) -> Never {
        Task { @MainActor in let ok = await run(args); exit(ok ? 0 : 1) }
        RunLoop.main.run()
        exit(0)
    }

    @MainActor static func run(_ args: [String]) async -> Bool {
        var pass = 0, fail = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            if ok { pass += 1; print("PASS  \(name)\(detail.isEmpty ? "" : ": " + detail)") } else { fail += 1; print("FAIL  \(name)\(detail.isEmpty ? "" : ": " + detail)") }
        }

        // 1. dialogue acts on the shared 40-utterance set (core/spec/interject_eval.json) + a held-out set written separately
        let path = Repo.path("core/spec/interject_eval.json")
        var evalSet: [(String, String)] = []
        if let d = FileManager.default.contents(atPath: path), let a = try? JSONSerialization.jsonObject(with: d) as? [[String: String]] {
            evalSet = a.compactMap { o in o["text"].flatMap { t in o["act"].map { (t, $0) } } }
        }
        let heldOut: [(String, String)] = [
            ("do I have any meetings after lunch", "lookup"), ("how's the battery doing", "lookup"), ("search my notes for the onboarding doc", "lookup"),
            ("what's the latest on the hacker news front page", "lookup"), ("did the deploy go through", "lookup"),
            ("rename the file to final draft", "command"), ("can you start the dev server", "command"), ("mute notifications for an hour", "command"),
            ("why is the sky blue", "question"), ("what's a good name for a voice assistant", "question"), ("how do I center a div", "question"),
            ("the demo went really well today", "good_news"), ("I just got accepted into the program", "good_news"),
            ("my laptop died in the middle of the call", "bad_news"), ("the build is broken again", "bad_news"),
            ("thanks Tandem", "thanks"), ("hello there", "greeting"), ("no the one from yesterday", "correction"),
            ("I'm just thinking out loud here", "chat"), ("it's a nice day outside", "chat"),
        ]
        func score(_ set: [(String, String)], _ name: String) -> Int {
            var ok = 0
            let t0 = Date()
            for (t, want) in set {
                let got = DialogueActDetector.detect(t).rawValue
                if got == want { ok += 1 } else { print("      miss: \"\(t)\" want \(want) got \(got)") }
            }
            let us = Date().timeIntervalSince(t0) / Double(max(1, set.count)) * 1e6
            print("  \(name): \(ok)/\(set.count) acts right, \(String(format: "%.0f", us)) us per call")
            return ok
        }
        let e = score(evalSet, "eval set (40)")
        let h = score(heldOut, "held-out set (20)")
        check("detector on eval set >= 36/40", evalSet.count == 40 && e >= 36, "\(e)/\(evalSet.count)")
        check("detector on held-out set >= 16/20", h >= 16, "\(h)/20")
        let t0 = Date(); for _ in 0..<1000 { _ = DialogueActDetector.detect("can you check whether the voice project build passed") }
        let perCall = Date().timeIntervalSince(t0)    // 1000 calls
        check("detector < 1 ms per call", perCall < 1.0, String(format: "%.3f ms", perCall))
        // draft refines what the rules cannot see
        check("draft lookup refines", DialogueActDetector.detect("who scored first", draft: PrefireDraft(intent: "lookup", idea: "x")) == .lookup)
        check("draft factual beats a weak word cue", DialogueActDetector.detect("is it better to use sqlite or postgres for a small side project",
                                                                               draft: PrefireDraft(intent: "factual", idea: "x")) == .question)

        // 2. chooser: bank, recency, silence, draft ack, fallbacks
        let v = MockInterjectionVoice()
        let ij = LiveInterjection(voice: v)
        var log: [String] = []
        ij.onEvent = { log.append($0) }
        ij.cooldown = 0; ij.probability = 1; ij.gate = 0.05
        for _ in 0..<80 { ij.prerenderStep(idle: { true }) }       // bank rendered (mock renders instantly)
        let prog = ij.bankProgress
        check("bank pre-rendered", prog.rendered == prog.total && prog.total >= 40, "\(prog.rendered)/\(prog.total) phrases (+ \(InterjectionBank.cachedKeys.count) disk-cached)")
        check("bank total size", InterjectionBank.all.count >= 50, "\(InterjectionBank.all.count) phrases")
        check("no ack for thanks", ij.plan(for: "thanks that was helpful", draft: nil, ack: nil) == nil)
        check("no ack for greeting", ij.plan(for: "hey how's it going", draft: nil, ack: nil) == nil)
        check("no ack for chat", ij.plan(for: "I'm heading to the gym later", draft: nil, ack: nil) == nil)
        let bad = ij.plan(for: "my build failed again", draft: nil, ack: nil)
        check("bad news gets an empathetic ack", bad?.act == .badNews && (InterjectionBank.phrases[.badNews] ?? []).contains(bad?.text ?? ""), bad?.text ?? "nil")
        // never the same twice in a row, over many turns
        var last = "", repeats = 0, said: [String] = []
        for i in 0..<30 {
            ij.resetTurn()
            _ = ij.plan(for: i % 2 == 0 ? "what's on my calendar tomorrow" : "open the local graph project", draft: nil, ack: nil)
            ij.fireNow(label: "Tool", blocked: false)
            if let s = ij.spokenThisTurn { if s == last { repeats += 1 }; last = s; said.append(s) }
        }
        check("never the same text twice in a row (30 turns)", repeats == 0 && said.count == 30, "\(Set(said).count) distinct")
        // draft ack preferred for tool work
        ij.resetTurn()
        let pa = ij.plan(for: "what's on my calendar tomorrow", draft: PrefireDraft(intent: "lookup", idea: "check calendar", needsTools: ["calendar"]),
                         ack: PrefireChoice(key: "pa1-2", text: "Let me check your calendar."))
        check("draft ack used for lookups", pa?.text == "Let me check your calendar." && pa?.source == .draftAck("pa1-2"), pa.map { "\($0.text) via \(LiveInterjection.describe($0.source))" } ?? "nil")
        ij.fireNow(label: "calendar", blocked: false)
        check("draft ack played from its render", v.played.last == "render:pa1-2", v.played.last ?? "")
        ij.resetTurn()
        let pc = ij.plan(for: "open the local graph project", draft: PrefireDraft(intent: "command", idea: "open it"),
                         ack: PrefireChoice(key: "pa1-3", text: "Opening the local graph project."))
        check("command: action-announcing draft ack replaced by a neutral bank phrase", pc != nil && pc?.source != .draftAck("pa1-3"), pc?.text ?? "nil")
        // gate: answer already started -> nothing
        ij.resetTurn(); v.played = []
        _ = ij.plan(for: "open the local graph project", draft: nil, ack: nil)
        ij.arm(answerStarted: { true }, blocked: { false })
        try? await Task.sleep(nanoseconds: 150_000_000)
        check("gate: answer started -> silent", v.played.isEmpty && ij.spokenThisTurn == nil)
        // gate: slow answer -> plays once
        ij.resetTurn()
        _ = ij.plan(for: "open the local graph project", draft: nil, ack: nil)
        ij.arm(answerStarted: { false }, blocked: { false })
        try? await Task.sleep(nanoseconds: 150_000_000)
        ij.fireNow(label: "Tool", blocked: false)          // a tool call afterwards: no second one
        check("gate: slow answer -> exactly one ack", v.played.count == 1 && ij.spokenThisTurn != nil, v.played.joined(separator: ", "))
        // blocked (user talking again / barge-in) -> nothing
        ij.resetTurn(); v.played = []
        _ = ij.plan(for: "open the local graph project", draft: nil, ack: nil)
        ij.arm(answerStarted: { false }, blocked: { true })
        try? await Task.sleep(nanoseconds: 150_000_000)
        check("blocked -> silent", v.played.isEmpty)
        // cooldown and probability
        ij.cooldown = 60; ij.resetTurn(); v.played = []
        _ = ij.plan(for: "open the local graph project", draft: nil, ack: nil)
        ij.arm(answerStarted: { false }, blocked: { false })
        try? await Task.sleep(nanoseconds: 150_000_000)
        check("cooldown -> silent", v.played.isEmpty)
        ij.cooldown = 0; ij.probability = 0; ij.resetTurn()
        _ = ij.plan(for: "open the local graph project", draft: nil, ack: nil)
        ij.arm(answerStarted: { false }, blocked: { false })
        try? await Task.sleep(nanoseconds: 150_000_000)
        check("probability 0 -> silent", v.played.isEmpty)
        // fallbacks: nothing rendered
        let v2 = MockInterjectionVoice(); let ij2 = LiveInterjection(voice: v2); ij2.cooldown = 0; ij2.probability = 1
        let fb = ij2.plan(for: "what's the weather this weekend", draft: nil, ack: nil)
        check("batch voice, bank not rendered -> disk-cached phrase", { if case .cached = fb?.source { return true }; return false }(), fb.map { "\($0.text) via \(LiveInterjection.describe($0.source))" } ?? "nil")
        v2.isStreamingEngine = true
        let fb2 = ij2.plan(for: "why do cats purr", draft: nil, ack: nil)
        check("streaming voice, not rendered -> live speak or cached", fb2 != nil, fb2.map { "\($0.text) via \(LiveInterjection.describe($0.source))" } ?? "nil")
        v2.ready = false
        check("voice not ready -> no plan", ij2.plan(for: "open the project", draft: nil, ack: nil) == nil)
        // prerender waits for idle and for each render to finish
        let v3 = MockInterjectionVoice(); v3.autoRender = false; let ij3 = LiveInterjection(voice: v3)
        ij3.prerenderStep(idle: { false }); ij3.prerenderStep(idle: { false })
        check("prerender: nothing while busy", v3.renders.isEmpty)
        ij3.prerenderStep(idle: { true }); ij3.prerenderStep(idle: { true })
        check("prerender: one render in flight at a time", v3.renders.count == 1, "\(v3.renders.count)")
        v3.renderedKeys.insert(v3.renders[0]); ij3.prerenderStep(idle: { true })
        check("prerender: next after the first finished", v3.renders.count == 2 && ij3.rendered.count == 1)
        // acceptable acks from the draft
        for (t, want) in [("Let me check your calendar.", true), ("On it.", true), ("Oh, nice.", true), ("It's done.", false), ("The build passed.", false),
                          ("Want me to check?", false), ("Checking 3 files.", false), ("Let me look into this for you right now.", false)] {
            check("ack filter: \(t)", LiveInterjection.isAcceptableAck(t) == want)
        }

        // 3. backchannel rule (prototype)
        check("backchannel: mid-thought pause fires", BackchannelDetector.shouldFire(transcript: "so I was thinking about the pricing and the way we", quiet: 0.7))
        check("backchannel: finished sentence does not", !BackchannelDetector.shouldFire(transcript: "what is the capital of australia and its population?", quiet: 0.7))
        check("backchannel: too few words", !BackchannelDetector.shouldFire(transcript: "so I was", quiet: 0.9))
        check("backchannel: short quiet", !BackchannelDetector.shouldFire(transcript: "so I was thinking about the pricing and the way we", quiet: 0.3))
        check("backchannel: off by default", !BackchannelDetector().enabled)

        // 4. draft parsing + propagation into the agent message
        let good: [String: Any] = ["intent": "factual", "idea": "Canberra is the capital.", "spoken": "Canberra is the capital of Australia.", "ack": "",
                                   "facts": ["Canberra is the capital"], "needs_tools": [], "uncertain": [], "confidence": 0.97, "complete": true]
        check("draft parses", PrefireDraft(good) != nil)
        var badIntent = good; badIntent["intent"] = "weather"
        check("draft: unknown intent rejected", PrefireDraft(badIntent) == nil)
        var badList = good; badList["facts"] = "Canberra"
        check("draft: wrong type rejected", PrefireDraft(badList) == nil)
        var md = good; md["idea"] = "**Canberra** is the capital"
        check("draft: markdown rejected", PrefireDraft(md) == nil)
        let d1 = PrefireDraft(good)!
        var d2 = d1; d2.intent = "lookup"
        var d3 = d1; d3.idea = "Canberra is the capital city."
        check("draft change: intent flip is substantial", PrefireDraft.changedSubstantially(d1, d2))
        check("draft change: rewording is not", !PrefireDraft.changedSubstantially(d1, d3))
        let msg = PromptLibrary.turnMessage(finalText: "what's on my calendar tomorrow", draft: PrefireDraft(intent: "lookup", idea: "Check tomorrow's calendar.", needsTools: ["calendar"]),
                                            draftWords: 5, spoken: nil, interjection: "Let me check your calendar.")
        print("  agent message with an interjection:\n" + msg.split(separator: "\n").map { "    " + $0 }.joined(separator: "\n"))
        check("already-said block carries the interjection", msg.contains("<already_said>Let me check your calendar.</already_said>") && msg.contains("do not repeat it"))
        check("draft JSON in the message", msg.contains("\"needs_tools\": [\"calendar\"]"))
        let msg2 = PromptLibrary.turnMessage(finalText: "what's the capital of australia", draft: d1, draftWords: 5, spoken: "Sydney is the capital of Australia.", interjection: nil)
        check("spoken draft sentence in already-said + correction cue", msg2.contains("<already_said>Sydney is the capital of Australia.</already_said>") && msg2.contains("correct them out loud"))

        print("\n\(pass) passed, \(fail) failed")
        return fail == 0
    }
}
