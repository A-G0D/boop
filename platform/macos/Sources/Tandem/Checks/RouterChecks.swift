import Foundation

/// `Tandem --selftest router [--live]`: the voice router's logic without a window, microphone or model: policy thresholds, the
/// spoken navigation commands, the confirm flow (checks, click override, destructive guard), summaries, the per-chat agent pool
/// and the status line. `--live` also starts decider/route_server.py (loads the 0.6B trunk: one MLX job) and routes a few turns.
enum RouterChecks {
    static func runOnMainLoop(_ args: [String]) -> Never {
        Task { @MainActor in let ok = await run(args); exit(ok ? 0 : 1) }
        RunLoop.main.run()
        exit(0)
    }

    static let tax = UUID(), garden = UUID(), rust = UUID(), trip = UUID()
    static func chats() -> [RouteChat] {
        [RouteChat(id: tax, title: "doing my taxes this year", summary: "Gathering 2025 receipts, home office deduction is about 1,200 dollars, missing the 1099 from Dana.", updated: Date()),
         RouteChat(id: garden, title: "tomato garden plan", summary: "Raised beds in April, ordering cherry and roma seedlings, fix the drip irrigation timer.", updated: Date()),
         RouteChat(id: rust, title: "rust cli tool", summary: "Photo renamer in Rust, stuck on a borrow checker error in the directory walker.", updated: Date()),
         RouteChat(id: trip, title: "lisbon trip in may", summary: "Five nights in Lisbon, choosing between two hotels in Alfama, day trip to Sintra.", updated: Date())]
    }
    static func probs(_ p: [UUID: Double], new: Double = 0) -> RouteProbs { RouteProbs(chat: p, new: new) }

    @MainActor static func run(_ args: [String]) async -> Bool {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-router-check-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        setenv("TANDEM_SUPPORT_DIR", tmp.path, 1)          // before anything touches Paths.support
        var pass = 0, fail = 0
        func check(_ name: String, _ ok: Bool) { if ok { pass += 1 } else { fail += 1; print("FAIL \(name)") } }
        let cs = chats()
        let thr = RouteThresholds(stay: 0.8, move: 0.7)

        // flag default
        unsetenv("TANDEM_ROUTER")
        check("flag default off", !VoiceRouter.enabled)

        // 1. policy
        check("policy: confident stay", RoutePolicy.decide(probs([tax: 0.95, rust: 0.05]), current: tax, thr: thr) == RouteDecision(action: .stay, target: .chat(tax), p: 0.95))
        check("policy: confident move", RoutePolicy.decide(probs([tax: 0.05, rust: 0.95]), current: tax, thr: thr).action == .move)
        check("policy: unsure asks about the best other", RoutePolicy.decide(probs([tax: 0.4, rust: 0.55, garden: 0.05]), current: tax, thr: thr) == RouteDecision(action: .check, target: .chat(rust), p: 0.55))
        check("policy: new chat wins", RoutePolicy.decide(probs([tax: 0.02, rust: 0.02], new: 0.96), current: tax, thr: thr) == RouteDecision(action: .move, target: .new, p: 0.96))
        check("policy: no active chat takes the best", RoutePolicy.decide(probs([rust: 0.9, garden: 0.1]), current: nil, thr: thr).target == .chat(rust))
        let js = "{\"p\": {\"\(tax.uuidString)\": 0.7, \"new\": 0.3}, \"ms\": 20.5}"
        check("probs parse", RouteProbs(json: (try? JSONSerialization.jsonObject(with: Data(js.utf8))) as? [String: Any] ?? [:]) == probs([tax: 0.7], new: 0.3))
        check("probs reject unknown key", RouteProbs(json: ["p": ["nope": 0.5]]) == nil)

        // 2. spoken navigation (the scripted turns the model got wrong are rules here)
        func nav(_ s: String) -> NavCommand? { NavParser.parse(s, chats: cs) }
        check("nav: switch to taxes", nav("switch to taxes") == .switchTo(tax))
        check("nav: go back to the garden one", nav("go back to the garden one") == .switchTo(garden))
        check("nav: open the rust chat", nav("open the rust chat") == .switchTo(rust))
        check("nav: open the calendar is NOT a chat command", nav("open the calendar") == nil)
        check("nav: switch to dark mode is not a chat command", nav("switch to dark mode") == nil)
        check("nav: unknown chat named", nav("switch to the piano chat") == .unresolved("the piano chat"))
        check("nav: recap named", nav("what was I doing in the garden chat?") == .recap(garden))
        check("nav: recap left off", nav("where did we leave off with the lisbon trip") == .recap(trip))
        check("nav: remind me", nav("remind me where we left off in the rust chat") == .recap(rust))
        check("nav: recap current", nav("what was I doing?") == .recapCurrent)
        check("nav: new chat bare", nav("start a new chat") == .newChat(body: nil))
        check("nav: new chat for this", nav("start a new chat for this") == .newChat(body: nil))
        check("nav: new chat with body", nav("start a new chat for this, help me write a birthday toast for my sister") == .newChat(body: "help me write a birthday toast for my sister"))
        check("nav: new chat apps is not a command", nav("new chat apps are everywhere these days") == nil)
        check("nav: ordinary request untouched", nav("why does the borrow checker complain about my iterator") == nil)
        check("nav: words are not commands", !NavParser.looksLikeCommand("what time does the train to Sintra leave", chats: cs))

        // 3. the brain: routing outcomes
        var b = RouterBrain(); b.thr = thr
        var o = b.plan("add the mileage to the deduction list", chats: cs, current: tax, probs: probs([tax: 0.97, rust: 0.03]))
        check("brain: confident stay runs in place", o == .run(.chat(tax), text: "add the mileage to the deduction list", note: nil))
        o = b.plan("why does the borrow checker complain", chats: cs, current: tax, probs: probs([tax: 0.02, rust: 0.96, garden: 0.02]))
        if case .run(.chat(let id), _, let note) = o { check("brain: confident move switches and says so", id == rust && note == "Switched to rust cli tool") } else { check("brain: confident move", false) }
        check("brain: no check open after silent moves", b.pending == nil)

        // 4. confirm flow
        b = RouterBrain(); b.thr = thr
        o = b.plan("when does the train leave", chats: cs, current: tax, probs: probs([tax: 0.45, trip: 0.5, rust: 0.05]))
        check("confirm: unsure asks a spoken check", o == .ask("That sounds like the lisbon trip in may chat, right?") && b.pending != nil)
        check("confirm: nothing was sent yet", b.pending?.text == "when does the train leave")
        o = b.plan("yes", chats: cs, current: tax, probs: nil)
        check("confirm: yes runs the ORIGINAL words in the guessed chat", o == .run(.chat(trip), text: "when does the train leave", note: "Switched to lisbon trip in may") && b.pending == nil)
        o = b.plan("when does the train leave", chats: cs, current: tax, probs: probs([tax: 0.45, trip: 0.5, rust: 0.05]))
        o = b.plan("no", chats: cs, current: tax, probs: nil)
        check("confirm: no keeps the words in the active chat", o == .run(.chat(tax), text: "when does the train leave", note: nil))
        o = b.plan("when does the train leave", chats: cs, current: tax, probs: probs([tax: 0.45, trip: 0.5, rust: 0.05]))
        o = b.plan("what is the capital of France", chats: cs, current: tax, probs: probs([tax: 0.9, rust: 0.1]))
        check("confirm: something else drops the check and routes the new words", b.pending == nil && o == .run(.chat(tax), text: "what is the capital of France", note: nil))
        o = b.plan("something totally new", chats: cs, current: tax, probs: probs([tax: 0.2, rust: 0.2], new: 0.6))
        check("confirm: new chat, unsure -> asks", o == .ask("Should I start a new chat for that?"))
        o = b.plan("yeah", chats: cs, current: tax, probs: nil)
        check("confirm: yes starts the new chat with the original words", o == .run(.new, text: "something totally new", note: "New chat"))
        // a check open, then the user clicks another chat: the old words never run anywhere
        o = b.plan("when does the train leave", chats: cs, current: tax, probs: probs([tax: 0.45, trip: 0.5, rust: 0.05]))
        b.userClicked(garden)
        check("click: cancels the open check", b.pending == nil)
        o = b.plan("yes", chats: cs, current: garden, probs: nil)
        check("click: a later yes only reaches the clicked chat", o == .run(.chat(garden), text: "yes", note: nil))
        // click override: next topical turn goes to the clicked chat, whatever the model says; only for one turn
        b.userClicked(rust)
        o = b.plan("what is the weather", chats: cs, current: rust, probs: probs([rust: 0.05, trip: 0.9, tax: 0.05]))
        check("click: overrides the route once", o == .run(.chat(rust), text: "what is the weather", note: nil))
        o = b.plan("what is the weather", chats: cs, current: rust, probs: probs([rust: 0.05, trip: 0.9, tax: 0.05]))
        if case .run(.chat(let id), _, _) = o { check("click: override lasts one turn", id == trip) } else { check("click: one turn", false) }
        // navigation beats a pin and drops it
        b.userClicked(rust)
        o = b.plan("switch to taxes", chats: cs, current: rust, probs: nil)
        check("nav: switch outcome", o == .navigate(.chat(tax), spoken: "Switched to doing my taxes this year."))
        o = b.plan("what was I doing in the garden chat", chats: cs, current: tax, probs: nil)
        if case .recap(let id, let line) = o { check("nav: recap speaks the summary", id == garden && line.hasPrefix("In tomato garden plan:") && line.contains("seedlings")) } else { check("nav: recap", false) }
        o = b.plan("start a new chat for this", chats: cs, current: tax, probs: nil)
        check("nav: new chat navigation", o == .navigate(.new, spoken: "New chat. Go ahead."))
        o = b.plan("switch to the piano chat", chats: cs, current: tax, probs: nil)
        check("nav: unknown chat is said, not guessed", o == .say("I couldn't find a chat called the piano chat."))

        // 5. destructive actions stay inside the confirmed context
        b = RouterBrain(); b.thr = thr
        check("danger: words", RouteSafety.isDestructive("delete the old receipts") && RouteSafety.isDestructive("please send the email to Dana") && !RouteSafety.isDestructive("what is in the receipts folder"))
        o = b.plan("delete the draft receipts folder", chats: cs, current: rust, probs: probs([rust: 0.03, tax: 0.95, garden: 0.02]))
        check("danger: never moves silently, even when confident", o == .ask("That sounds like the doing my taxes this year chat. Should I do it there?"))
        o = b.plan("no", chats: cs, current: rust, probs: nil)
        check("danger: no runs it nowhere new (stays in the active chat)", o == .run(.chat(rust), text: "delete the draft receipts folder", note: nil))
        o = b.plan("delete the draft receipts folder", chats: cs, current: rust, probs: probs([rust: 0.03, tax: 0.95, garden: 0.02]))
        o = b.plan("yes", chats: cs, current: rust, probs: nil)
        check("danger: yes runs it in the confirmed chat", o == .run(.chat(tax), text: "delete the draft receipts folder", note: "Switched to doing my taxes this year"))
        o = b.plan("delete the draft", chats: cs, current: tax, probs: probs([tax: 0.95, rust: 0.05]))
        check("danger: confident stay is fine", o == .run(.chat(tax), text: "delete the draft", note: nil))
        // the agent in tax asked "are you sure?" ; the user is now in another chat: a bare yes must not be applied there
        b.noteAssistantReply(chat: tax, text: "That will delete 12 files. Are you sure you want me to go ahead?")
        check("confirm-context: the question is remembered", b.expectsAnswer())
        o = b.plan("yes", chats: cs, current: rust, probs: nil)
        check("confirm-context: yes in another chat is refused", o == .say("I asked that in the doing my taxes this year chat. Go back there to answer."))
        o = b.plan("yes", chats: cs, current: tax, probs: nil)
        check("confirm-context: yes in the asking chat goes through", o == .run(.chat(tax), text: "yes", note: nil) && !b.expectsAnswer())
        b.noteAssistantReply(chat: tax, text: "Are you sure?")
        _ = b.plan("never mind, what is two plus two", chats: cs, current: tax, probs: probs([tax: 0.9, rust: 0.1]))
        check("confirm-context: other speech moves on", !b.expectsAnswer())
        b.noteAssistantReply(chat: tax, text: "Are you sure?")
        o = b.plan("yes", chats: cs, current: tax, probs: nil, now: Date().addingTimeInterval(600))
        check("confirm-context: expires after a few minutes", o == .run(.chat(tax), text: "yes", note: nil))
        check("confirm parse", ConfirmReply.parse("yes please") == .yes && ConfirmReply.parse("go ahead") == .yes && ConfirmReply.parse("no") == .no
              && ConfirmReply.parse("no thanks") == .no && ConfirmReply.parse("yes but not that one") == .no && ConfirmReply.parse("tell me more about the trip") == .other)

        // 6. lexical fallback (helper not ready)
        let lx = LexicalRouter.probs("why does the borrow checker complain about the walker", chats: cs, current: tax)
        check("fallback: strong overlap moves", RoutePolicy.decide(lx, current: tax, thr: thr).target == .chat(rust))
        let ln = LexicalRouter.probs("what is the capital of France", chats: cs, current: tax)
        check("fallback: no overlap stays", RoutePolicy.decide(ln, current: tax, thr: thr).action == .stay)
        b = RouterBrain(); b.thr = thr
        o = b.plan("how much is the deduction for the home office", chats: cs, current: tax, probs: nil)
        check("fallback: brain works without a model", o == .run(.chat(tax), text: "how much is the deduction for the home office", note: nil))

        // 7. summaries
        let store = BriefStore(url: tmp.appendingPathComponent("briefs.json"))
        var chat = Chat(); chat.title = "taxes"
        for i in 0..<4 { chat.messages.append(ChatMessage(role: .user, text: "question number \(i) about the home office deduction and the 1099")); chat.messages.append(ChatMessage(role: .assistant, text: "answer \(i)")) }
        let due0 = store.refresh(chat)
        check("brief: extractive from the newest user turns", store.entries[chat.id]?.text.contains("question number 3") == true && store.entries[chat.id]?.text.contains("question number 0") == false)
        check("brief: LLM upgrade is due after enough turns", due0)
        store.setLLM("Doing 2025 taxes; deduction 1,200; waiting on Dana's 1099.", for: chat)
        chat.messages.append(ChatMessage(role: .user, text: "one more thing")); chat.messages.append(ChatMessage(role: .assistant, text: "ok"))
        _ = store.refresh(chat)
        check("brief: a fresh LLM summary is kept for a few turns", store.entries[chat.id]?.text.hasPrefix("Doing 2025") == true)
        check("brief: persists", BriefStore(url: tmp.appendingPathComponent("briefs.json")).entries[chat.id]?.llm == true)

        // 8. one warm agent per chat; routing never touches another chat's process
        var made: [UUID] = []
        let pool = AgentPool { id in
            made.append(id)
            let a = AgentSession(); a.autoPrewarm = false; a.warmOverride = false
            return a
        }
        pool.limit = 3
        var evicted: [UUID] = []
        pool.onEvict = { evicted.append($0) }
        let a1 = pool.session(for: tax, sessionID: "sess-tax")
        check("pool: session id applied at creation", a1.sessionID == "sess-tax")
        let b1 = pool.session(for: rust, sessionID: "sess-rust")
        a1.sessionID = "sess-tax-2"                         // the agent reported a new id for this chat
        _ = pool.session(for: tax, sessionID: "stale-value-from-disk")
        check("pool: same chat reuses its session and keeps its id", pool.session(for: tax, sessionID: nil) === a1 && a1.sessionID == "sess-tax-2")
        check("pool: switching chats leaves the other session alone", pool.session(for: rust, sessionID: "x") === b1 && b1.sessionID == "sess-rust" && a1.sessionID == "sess-tax-2")
        check("pool: one creation per chat", made == [tax, rust])
        _ = pool.session(for: garden, sessionID: nil); _ = pool.session(for: tax, sessionID: nil)   // order: rust, garden, tax
        _ = pool.session(for: trip, sessionID: nil)                                                // 4 > limit 3: the least recent (rust) goes
        check("pool: least recently used idle session is shut down", evicted == [rust] && pool.peek(rust) == nil && pool.count == 3)
        check("pool: the active chat is never evicted", pool.peek(trip) != nil && pool.peek(tax) === a1)
        check("pool: an evicted chat comes back with its saved id", pool.session(for: rust, sessionID: "sess-rust").sessionID == "sess-rust")
        pool.shutdownAll()
        check("pool: shutdown clears", pool.count == 0)

        // 9. the status line names the active chat while the router is on, and nothing when it is off
        let st = AppState()
        check("status: no chat label with the flag off", st.liveStatus.chat == nil)
        setenv("TANDEM_ROUTER", "1", 1)
        st.chat.demoReset()
        st.chat.add(.user, "doing my taxes")
        check("status: chat label with the flag on", VoiceRouter.enabled && st.liveStatus.chat == "doing my taxes")
        st.phase = .thinking; st.activity = "Thinking"; st.routeNote = "Switched to doing my taxes"
        check("status: route note shows while a turn runs", st.liveStatus.detail == "Switched to doing my taxes" && st.liveStatus.kind == .thinking)
        unsetenv("TANDEM_ROUTER")
        check("flag off again", !VoiceRouter.enabled && st.liveStatus.chat == nil)

        // 10. optional: the real helper
        if args.contains("--live") {
            let h = RouterHelper()
            h.start()
            var waited = 0
            while !h.ready, waited < 400 { try? await Task.sleep(nanoseconds: 100_000_000); waited += 1 }
            check("live: helper ready", h.ready)
            if h.ready {
                var msgs: [ChatMessage] = []; msgs.append(ChatMessage(role: .user, text: "what was my deduction")); msgs.append(ChatMessage(role: .assistant, text: "About 1,200 dollars."))
                var best: [String: UUID] = [:]
                for (q, want) in [("why does the borrow checker complain about the walker", rust), ("when does the train to Sintra leave", trip), ("and is the 1099 from Dana here yet", tax)] {
                    let t0 = Date()
                    let p = await h.route(q, recent: msgs, chats: cs, current: tax)
                    let ms = Int(Date().timeIntervalSince(t0) * 1000)
                    let top = p?.chat.max(by: { $0.value < $1.value })?.key
                    print("  live: \"\(q)\" -> \(top.flatMap { id in cs.first { $0.id == id }?.title } ?? "nil") p=\(String(format: "%.2f", p?.chat[top ?? tax] ?? 0)) (\(ms) ms round trip, helper \(h.lastMs.map { String(format: "%.0f", $0) } ?? "?") ms)")
                    if let top { best[q] = top }
                    check("live: routes \"\(q.prefix(30))\"", top == want)
                }
            }
            h.stop()
        }
        try? FileManager.default.removeItem(at: tmp)
        print("\n\(pass) passed, \(fail) failed")
        return fail == 0
    }
}
