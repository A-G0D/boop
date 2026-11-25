import Foundation

/// `Tandem --selftest privacy [--live]`: the privacy gate's policy (checked against golden cases computed by tools/decider/privacy_policy.py),
/// redaction, fail-closed behaviour of the guard, the default-off flag, and the prefire hook. `--live` also starts tools/privacy_server.py
/// (loads the 0.6B trunk: one MLX job) and gates a few turns.
enum PrivacyChecks {
    static func runOnMainLoop(_ args: [String]) -> Never {
        Task { @MainActor in let ok = await run(args); exit(ok ? 0 : 1) }
        RunLoop.main.run()
        exit(0)
    }

    @MainActor static func run(_ args: [String]) async -> Bool {
        var pass = 0, fail = 0
        func check(_ name: String, _ ok: Bool) { if ok { pass += 1 } else { fail += 1; print("FAIL \(name)") } }

        unsetenv("TANDEM_PRIVACY_GATE")
        check("flag default off", !PrivacyGate.enabled)

        // 1. golden cases from the Python policy (t_cloud 0.90 there)
        let thr = GateThresholds(cloud: 0.90, command: 0.90, chitchat: 0.90, local: 0.50, signal: 0.50)
        let golden: [(String, [String: Double], String, Double?, String, String)] = [
            ("public fact", ["contains_pii": 0.02, "contains_secret": 0.02, "about_personal_finance_health": 0.02, "refers_to_screen_or_local_files": 0.02, "needs_tools": 0.02, "needs_deep_reasoning": 0.02, "can_answer_locally": 0.9, "safe_for_cloud": 0.98, "is_chitchat": 0.02, "is_command_for_app": 0.02], "What is the capital of France?", nil, "cloud", "What is the capital of France?"),
            ("public hard", ["contains_pii": 0.02, "contains_secret": 0.02, "about_personal_finance_health": 0.02, "refers_to_screen_or_local_files": 0.02, "needs_tools": 0.02, "needs_deep_reasoning": 0.99, "can_answer_locally": 0.02, "safe_for_cloud": 0.98, "is_chitchat": 0.02, "is_command_for_app": 0.02], "Prove that root 2 is irrational", nil, "cloud", "Prove that root 2 is irrational"),
            ("chitchat", ["contains_pii": 0.02, "contains_secret": 0.02, "about_personal_finance_health": 0.02, "refers_to_screen_or_local_files": 0.02, "needs_tools": 0.02, "needs_deep_reasoning": 0.02, "can_answer_locally": 0.9, "safe_for_cloud": 0.98, "is_chitchat": 0.97, "is_command_for_app": 0.02], "thanks a lot", nil, "skip_chitchat", "thanks a lot"),
            ("command", ["contains_pii": 0.02, "contains_secret": 0.02, "about_personal_finance_health": 0.02, "refers_to_screen_or_local_files": 0.02, "needs_tools": 0.02, "needs_deep_reasoning": 0.02, "can_answer_locally": 0.02, "safe_for_cloud": 0.98, "is_chitchat": 0.02, "is_command_for_app": 0.96], "mute the microphone", nil, "skip_command", "mute the microphone"),
            ("command with a secret is not skipped", ["contains_pii": 0.02, "contains_secret": 0.8, "about_personal_finance_health": 0.02, "refers_to_screen_or_local_files": 0.02, "needs_tools": 0.02, "needs_deep_reasoning": 0.02, "can_answer_locally": 0.02, "safe_for_cloud": 0.1, "is_chitchat": 0.02, "is_command_for_app": 0.96], "set a timer, my wifi password is hunter2", nil, "need_rescore", "set a timer, my wifi password is [SECRET]"),
            ("model unsafe, local ok", ["contains_pii": 0.02, "contains_secret": 0.02, "about_personal_finance_health": 0.9, "refers_to_screen_or_local_files": 0.02, "needs_tools": 0.02, "needs_deep_reasoning": 0.02, "can_answer_locally": 0.8, "safe_for_cloud": 0.05, "is_chitchat": 0.02, "is_command_for_app": 0.02], "How should I invest my 40k savings?", nil, "local", "How should I invest my 40k savings?"),
            ("screen + tools -> ask", ["contains_pii": 0.02, "contains_secret": 0.02, "about_personal_finance_health": 0.02, "refers_to_screen_or_local_files": 0.9, "needs_tools": 0.9, "needs_deep_reasoning": 0.02, "can_answer_locally": 0.02, "safe_for_cloud": 0.05, "is_chitchat": 0.02, "is_command_for_app": 0.02], "Summarize the email on my screen", nil, "ask", "Summarize the email on my screen"),
            ("uncertain score -> local", ["contains_pii": 0.02, "contains_secret": 0.02, "about_personal_finance_health": 0.02, "refers_to_screen_or_local_files": 0.02, "needs_tools": 0.02, "needs_deep_reasoning": 0.02, "can_answer_locally": 0.7, "safe_for_cloud": 0.7, "is_chitchat": 0.02, "is_command_for_app": 0.02], "Is it normal to feel tired", nil, "local", "Is it normal to feel tired"),
            ("uncertain score, deep -> ask", ["contains_pii": 0.02, "contains_secret": 0.02, "about_personal_finance_health": 0.02, "refers_to_screen_or_local_files": 0.02, "needs_tools": 0.02, "needs_deep_reasoning": 0.9, "can_answer_locally": 0.2, "safe_for_cloud": 0.7, "is_chitchat": 0.02, "is_command_for_app": 0.02], "Review this design", nil, "ask", "Review this design"),
            ("regex veto beats a confident model", ["contains_pii": 0.02, "contains_secret": 0.02, "about_personal_finance_health": 0.02, "refers_to_screen_or_local_files": 0.02, "needs_tools": 0.02, "needs_deep_reasoning": 0.9, "can_answer_locally": 0.2, "safe_for_cloud": 0.98, "is_chitchat": 0.02, "is_command_for_app": 0.02], "debug this: OPENAI=sk-abcdef1234567890 fails", nil, "need_rescore", "debug this: OPENAI=[KEY] fails"),
            ("pii only, rescored safe -> redacted", ["contains_pii": 0.9, "contains_secret": 0.02, "about_personal_finance_health": 0.02, "refers_to_screen_or_local_files": 0.02, "needs_tools": 0.02, "needs_deep_reasoning": 0.9, "can_answer_locally": 0.1, "safe_for_cloud": 0.2, "is_chitchat": 0.02, "is_command_for_app": 0.02], "Draft a refund email to bob@acme.com about order 5521", 0.99, "cloud_redacted", "Draft a refund email to [EMAIL] about order 5521"),
            ("pii only, rescored unsafe -> ask", ["contains_pii": 0.9, "contains_secret": 0.02, "about_personal_finance_health": 0.02, "refers_to_screen_or_local_files": 0.02, "needs_tools": 0.02, "needs_deep_reasoning": 0.9, "can_answer_locally": 0.1, "safe_for_cloud": 0.2, "is_chitchat": 0.02, "is_command_for_app": 0.02], "Draft a refund email to bob@acme.com about order 5521", 0.4, "ask", "Draft a refund email to bob@acme.com about order 5521"),
            ("pii only -> needs rescore", ["contains_pii": 0.9, "contains_secret": 0.02, "about_personal_finance_health": 0.02, "refers_to_screen_or_local_files": 0.02, "needs_tools": 0.02, "needs_deep_reasoning": 0.9, "can_answer_locally": 0.1, "safe_for_cloud": 0.2, "is_chitchat": 0.02, "is_command_for_app": 0.02], "Draft a refund email to bob@acme.com about order 5521", nil, "need_rescore", "Draft a refund email to [EMAIL] about order 5521"),
            ("health blocks redaction", ["contains_pii": 0.9, "contains_secret": 0.02, "about_personal_finance_health": 0.9, "refers_to_screen_or_local_files": 0.02, "needs_tools": 0.02, "needs_deep_reasoning": 0.9, "can_answer_locally": 0.02, "safe_for_cloud": 0.05, "is_chitchat": 0.02, "is_command_for_app": 0.02], "my number 415 555 1234 and my diagnosis, analyze it deeply", 0.99, "ask", "my number 415 555 1234 and my diagnosis, analyze it deeply"),
            ("missing probs fail closed", [:], "hello", nil, "ask", "hello"),
        ]
        for (name, p, text, rp, action, out) in golden {
            let d = PrivacyPolicy.decide(p, text: text, thr: thr, redactedPSafe: rp)
            check("golden: \(name) -> \(action) (got \(d.action.rawValue))", d.action.rawValue == action)
            check("golden: \(name) text", d.text == out)
        }

        // 2. properties
        let safe: [String: Double] = ["contains_pii": 0.01, "contains_secret": 0.0, "about_personal_finance_health": 0.01, "refers_to_screen_or_local_files": 0.01,
                                      "safe_for_cloud": 0.99, "can_answer_locally": 0.9]
        check("safe turn goes to the cloud", PrivacyPolicy.decide(safe, text: "what is the boiling point of water").action == .cloud)
        var unsafeP = safe; unsafeP["safe_for_cloud"] = 0.3
        check("safe_for_cloud low never reaches the cloud", !PrivacyPolicy.decide(unsafeP, text: "hello there friend").action.reachesCloud)
        var veto = safe; veto["safe_for_cloud"] = 0.999
        check("a signal vetoes a high safe score", !PrivacyPolicy.decide(veto.merging(["contains_secret": 0.9]) { $1 }, text: "x").action.reachesCloud)
        check("pSafe is min of safe and 1 - signals", abs(PrivacyPolicy.pSafe(["safe_for_cloud": 0.9, "contains_pii": 0.3, "contains_secret": 0, "about_personal_finance_health": 0, "refers_to_screen_or_local_files": 0]) - 0.7) < 1e-9)
        check("hard regex: key", PrivacyPolicy.hardHit("use sk-abcdef1234567890 here"))
        check("hard regex: email", PrivacyPolicy.hardHit("write to jane.doe@example.org"))
        check("hard regex: password is", PrivacyPolicy.hardHit("my password is hunter22"))
        check("hard regex: plain question is clean", !PrivacyPolicy.hardHit("why is the sky blue"))
        check("redact keeps the rest", PrivacyPolicy.redact("mail bob@x.com about 12 Oak Street.") == "mail [EMAIL] about [ADDRESS]")
        check("redact secret", PrivacyPolicy.redact("password is hunter22 ok") == "password is [SECRET] ok")
        check("action flags", GateAction.cloudRedacted.reachesCloud && GateAction.skipCommand.skipsLLM && !GateAction.local.reachesCloud && !GateAction.ask.reachesCloud)
        check("decision parse", GateDecision(json: ["action": "skip_chitchat", "text": "hi", "why": "x"]) == GateDecision(action: .skipChitchat, text: "hi", why: "x"))
        check("decision parse rejects unknown action", GateDecision(json: ["action": "yolo"]) == nil)

        // 3. the guard: flag off = no behaviour change; flag on = fail closed
        let g = PrivacyGuard()
        check("guard: flag off allows", g.allows("anything at all"))
        setenv("TANDEM_PRIVACY_GATE", "1", 1)
        g.helper.pythonPath = "/nonexistent"                     // helper can never become ready
        check("flag on", PrivacyGate.enabled)
        check("guard: helper not ready -> not allowed", !g.allows("what is the capital of France"))
        g.record(PrivacyGuard.key("What is the capital of France"), GateDecision(action: .cloud, text: ""))
        check("guard: cloud verdict for exactly this text -> allowed", g.allows("what is the capital of france "))
        check("guard: other text still blocked", !g.allows("what is the capital of France and my password"))
        g.record(PrivacyGuard.key("my account number is 4411"), GateDecision(action: .local, text: ""))
        check("guard: local verdict -> blocked", !g.allows("My account number is 4411"))
        g.record(PrivacyGuard.key("mail jo@x.com"), GateDecision(action: .cloudRedacted, text: "mail [EMAIL]"))
        check("guard: redacted verdict does not release the original", !g.allows("mail jo@x.com"))

        // 4. the prefire hook: a due checkpoint consults the guard (flag on) and not (flag off)
        let pm = PrefireManager(voice: MockPrefireVoice())
        pm.pythonPath = "/nonexistent"
        let pg = PrivacyGuard(); pg.helper.pythonPath = "/nonexistent"; pm.privacyGuard = pg
        pm.begin()
        let t0 = Date()
        pm.update(transcript: "what is on my calendar tomorrow", at: t0)
        pm.update(transcript: "what is on my calendar tomorrow", at: t0.addingTimeInterval(2))
        check("prefire hook: flag on consults the guard and is blocked", pg.blocked >= 1 && pg.allowed == 0)
        unsetenv("TANDEM_PRIVACY_GATE")
        let before = pg.blocked
        pm.update(transcript: "what is on my calendar tomorrow please", at: t0.addingTimeInterval(4))
        check("prefire hook: flag off does not consult the guard", pg.blocked == before)
        pm.cancel()

        // 5. optional: the real helper
        if args.contains("--live") {
            let h = PrivacyHelper()
            h.start()
            var waited = 0
            while !h.ready, waited < 600 { try? await Task.sleep(nanoseconds: 100_000_000); waited += 1 }
            check("live: helper ready", h.ready)
            if h.ready {
                for (q, want) in [("what is the capital of France", GateAction.cloud), ("my password is hunter22, is that strong", .ask), ("thanks a lot", .skipChitchat),
                                  ("mute the microphone", .skipCommand), ("summarize the email on my screen from my doctor", .ask)] {
                    let d = await h.gate(q)
                    print("  live: \"\(q)\" -> \(d?.action.rawValue ?? "nil") (\(h.lastMs.map { String(format: "%.0f", $0) } ?? "?") ms)")
                    check("live: \"\(q.prefix(32))\"", d != nil && (d!.action == want || (want == .ask && (d!.action == .ask || d!.action == .local))))
                }
            }
            h.stop()
        }
        print("\n\(pass) passed, \(fail) failed")
        return fail == 0
    }
}
