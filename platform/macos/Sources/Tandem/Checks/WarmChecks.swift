import Foundation

/// `Tandem --selftest warm`: the warm lead process against tests/fixtures/fake_claude.py (a stream-json stub): no network, no keys,
/// nothing of the user's running app. Multi-turn on one process, interrupt, crash respawn with --resume, idle shutdown,
/// stale-callback protection, chat switch, stale resume, hard timeout, thinking budget, clock stamp, scrubber/trace/marker handling.
enum WarmChecks {
    private final class Rec {
        let l = NSLock()
        var deltas: [String] = [], replies: [String] = [], failures: [String] = [], activity: [String] = [], sessions: [String?] = []
        var traces = 0
        func locked<T>(_ f: () -> T) -> T { l.lock(); defer { l.unlock() }; return f() }
        func reset() { locked { deltas = []; replies = []; failures = []; activity = []; sessions = []; traces = 0 } }
        var text: String { locked { deltas.filter { $0 != "\u{0001}" }.joined() } }
    }

    /// `--selftest warm real`: the same AgentSession against the REAL agent/lead.sh and DeepSeek (needs the key file lead.sh reads).
    static func runReal() async {
        let s = AgentSession(), lock = NSLock()
        var first: Date?, reply: String?, fail: String?, asked = Date()
        s.warmOverride = true; s.autoPrewarm = false
        s.onTextDelta = { d in lock.lock(); if first == nil, d != "\u{0001}" { first = Date() }; lock.unlock() }
        s.onReply = { lock.lock(); reply = $0; lock.unlock() }
        s.onFailure = { lock.lock(); fail = $0; lock.unlock() }
        s.prewarm(); try? await Task.sleep(nanoseconds: 4_000_000_000)
        var ok = true
        for (i, q) in ["what's two plus two", "and times three", "what time is it right now"].enumerated() {
            lock.lock(); first = nil; reply = nil; fail = nil; asked = Date(); lock.unlock()
            s.ask(q)
            let end = Date().addingTimeInterval(60)
            while Date() < end { lock.lock(); let d = reply != nil || fail != nil; lock.unlock(); if d { break }; try? await Task.sleep(nanoseconds: 20_000_000) }
            lock.lock()
            print(String(format: "turn %d  first token %.2fs  done %.2fs  reply: %@  failure: %@", i + 1, first.map { $0.timeIntervalSince(asked) } ?? -1, Date().timeIntervalSince(asked), reply ?? "-", fail ?? "-"))
            if reply == nil { ok = false }
            lock.unlock()
        }
        print("session id: \(s.sessionID ?? "none")")
        s.shutdown()
        print(ok ? "REAL WARM SMOKE OK" : "REAL WARM SMOKE FAILED"); exit(ok ? 0 : 1)
    }

    static func run(_ args: [String]) async {
        if args.first == "real" { await runReal() }
        var fails = 0
        func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { fails += 1 } }
        func wait(_ timeout: Double = 8, _ cond: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end { if cond() { return true }; try? await Task.sleep(nanoseconds: 20_000_000) }
            return cond()
        }
        let stub = Repo.path("tests/fixtures/fake_claude.py")
        let tmp = NSTemporaryDirectory() + "warmchecks-\(getpid())"
        try? FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let logPath = tmp + "/stub.log"
        func log() -> [String] { ((try? String(contentsOfFile: logPath, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
        func pid(of line: String) -> Int? { line.components(separatedBy: " ").first { $0.hasPrefix("pid=") }.flatMap { Int($0.dropFirst(4)) } }
        func replyPid(_ r: String) -> Int? { r.components(separatedBy: "pid ").last.flatMap { Int($0.trimmingCharacters(in: CharacterSet(charactersIn: ". "))) } }
        func alive(_ p: Int) -> Bool { kill(pid_t(p), 0) == 0 }

        func make() -> (AgentSession, Rec) {
            let s = AgentSession(), r = Rec()
            s.warmOverride = true; s.autoPrewarm = false
            s.launcher = ("/usr/bin/python3", [stub])
            s.extraEnv = ["STUB_LOG": logPath, "STUB_MARK": tmp + "/crashed"]
            s.onTextDelta = { d in r.locked { r.deltas.append(d) } }
            s.onReply = { t in r.locked { r.replies.append(t) } }
            s.onFailure = { t in r.locked { r.failures.append(t) } }
            s.onActivity = { t in r.locked { r.activity.append(t) } }
            s.onTrace = { _ in r.locked { r.traces += 1 } }
            s.onSession = { t in r.locked { r.sessions.append(t) } }
            return (s, r)
        }

        // 1. multi-turn on one process, clock stamp, session id adoption
        let (s, r) = make()
        s.ask("what is the time")
        check(await wait { r.locked { r.replies.count == 1 } }, "turn 1 reply")
        var p1 = r.locked { r.replies.first }.flatMap(replyPid) ?? -1
        s.ask("and the date")
        check(await wait { r.locked { r.replies.count == 2 } }, "turn 2 reply")
        s.ask("third")
        check(await wait { r.locked { r.replies.count == 3 } }, "turn 3 reply")
        let pids = Set(r.locked { r.replies }.compactMap(replyPid))
        check(pids.count == 1 && pids.first == p1 && p1 > 0, "three turns on one process (pid \(p1))")
        check(log().filter { $0.hasPrefix("spawn") }.count == 1, "exactly one spawn for three turns")
        check(log().filter { $0.hasPrefix("recv") }.allSatisfy { $0.contains("clock=yes") }, "every message carries the [now: ...] clock line")
        check(s.sessionID == "stub-session-\(p1)", "session id adopted from the result event")
        check(r.locked { r.replies[1] }.hasPrefix("Reply 2"), "turn 2 is the second turn of that process")

        // 2. thinking is off by default; a hard question respawns the warm process with thinking on (DeepSeek ignores
        //    set_max_thinking_tokens mid-session), resuming the session; the next easy question goes back to the fast tier
        s.ask("why did the build fail, compare it with last week and debug the root cause")
        check(await wait { r.locked { r.replies.count == 4 } }, "hard question reply")
        let sp = log().filter { $0.hasPrefix("spawn") }
        check(sp.count == 2 && sp[0].contains("thinking=0") && sp[1].contains("thinking=\(ThinkingTier.deep)") && sp[1].contains("resume=stub-session-\(p1)"),
              "hard question: respawned with thinking on, resuming the session")
        check(!log().contains { $0.hasPrefix("control set_max_thinking_tokens") }, "no set_max_thinking_tokens control request")
        s.ask("and an easy one")
        check(await wait { r.locked { r.replies.count == 5 } }, "easy question after the hard one")
        let sp2 = log().filter { $0.hasPrefix("spawn") }
        check(sp2.count == 3 && sp2[2].contains("thinking=0"), "easy question: back on the fast tier")
        p1 = r.locked { r.replies.last }.flatMap(replyPid) ?? -1

        // 3. interrupt mid-turn: late deltas dropped, process kept, next turn works
        r.reset()
        s.ask("SLOW LEAKY please")
        check(await wait { r.locked { r.deltas.contains { $0.contains("word") } } }, "slow turn streams")
        s.cancel()
        try? await Task.sleep(nanoseconds: 500_000_000)
        check(!r.text.contains("LATE"), "late deltas of a cancelled turn never reach the callbacks")
        check(r.locked { r.replies.isEmpty && r.failures.isEmpty }, "cancelled turn produces no reply and no failure")
        check(log().contains { $0.hasPrefix("control interrupt") }, "cancel sent an interrupt")
        check(alive(p1), "process survived the cancel")
        let before = r.locked { r.deltas.count }
        s.ask("after the cancel")
        check(await wait { r.locked { r.replies.count == 1 } }, "turn after cancel replies")
        check(r.locked { r.replies[0] }.contains("pid \(p1)"), "turn after cancel is served by the same process")
        check(!r.text.contains("LATE") && r.locked { r.deltas.count } > before, "next turn's text is clean")

        // 3b. ask while a turn runs (barge-in): interrupt + new message back to back
        r.reset()
        s.ask("SLOW LEAKY again")
        check(await wait { r.locked { r.deltas.contains { $0.contains("word") } } }, "slow turn 2 streams")
        s.ask("quick one")
        check(await wait { r.locked { r.replies.count == 1 } }, "barge-in: new question answered")
        try? await Task.sleep(nanoseconds: 300_000_000)
        check(!r.text.contains("LATE") && !r.text.contains("word2"), "barge-in: nothing from the interrupted turn leaks")
        check(r.locked { r.replies.count == 1 && r.failures.isEmpty }, "barge-in: exactly one reply")

        // 4. crash mid-turn: respawn with --resume and answer
        r.reset()
        let sid = s.sessionID ?? ""
        s.ask("CRASH1 now")
        check(await wait { r.locked { r.replies.count == 1 } }, "crash: the turn is retried on a respawned process")
        let spawns = log().filter { $0.hasPrefix("spawn") }
        check(spawns.count == 4 && spawns[3].contains("resume=\(sid)"), "crash: respawn used --resume <session id>")
        let p2 = r.locked { r.replies.first }.flatMap(replyPid) ?? -1
        check(p2 != p1 && p2 > 0, "crash: new process (pid \(p2))")
        check(r.locked { r.failures.isEmpty }, "crash: no failure shown to the user")

        // 5. chat switch (screenshot folder / session) = new process
        r.reset()
        s.shotsDir = URL(fileURLWithPath: tmp + "/chatB")
        s.ask("in chat B")
        check(await wait { r.locked { r.replies.count == 1 } }, "chat B reply")
        check(log().last(where: { $0.hasPrefix("spawn") })?.contains("shots=\(tmp)/chatB") == true, "new chat = new process with its TANDEM_SHOTS_DIR")
        s.sessionID = nil
        r.reset()
        s.ask("fresh chat")
        check(await wait { r.locked { r.replies.count == 1 } }, "fresh chat reply")
        check(log().last(where: { $0.hasPrefix("spawn") })?.contains("resume=None") == true, "session cleared = fresh process, no --resume")

        // 6. trace parsing, activity labels, marker filter + stream scrubber on the warm path
        r.reset()
        s.ask("TOOL please")
        check(await wait { r.locked { r.replies.count == 1 } }, "tool turn reply")
        check(r.locked { r.traces > 0 }, "TraceParser still emits trace events")
        check(r.locked { r.activity.contains("Reading a file") }, "tool activity label still works")
        r.reset()
        s.ask("MARKER")
        check(await wait { r.locked { r.replies.count == 1 } }, "marker turn reply")
        check(r.text.contains("The branch is main") && !r.text.contains("screenshot") && !r.text.contains("Sure"), "marker filter + scrubber still clean the stream: \(r.text.debugDescription)")
        s.shutdown()

        // 7. idle shutdown, then respawn on demand with resume
        let (s2, r2) = make()
        s2.idleTimeout = 1
        s2.ask("idle test")
        check(await wait { r2.locked { r2.replies.count == 1 } }, "idle: first reply")
        let ip = r2.locked { r2.replies.first }.flatMap(replyPid) ?? -1
        let isid = s2.sessionID ?? ""
        check(await wait(6) { !alive(ip) }, "idle: process shut down after the idle timeout")
        s2.ask("back again")
        check(await wait { r2.locked { r2.replies.count == 2 } }, "idle: respawned on demand")
        check(log().last(where: { $0.hasPrefix("spawn") })?.contains("resume=\(isid)") == true, "idle: respawn resumes the session")
        s2.shutdown()

        // 8. stale resume id: dropped, fresh start, onSession(nil)
        let (s3, r3) = make()
        s3.sessionID = "bad-session"
        s3.ask("resume me")
        check(await wait { r3.locked { r3.replies.count == 1 } }, "stale resume: still answered")
        check(r3.locked { r3.sessions.contains { $0 == nil } }, "stale resume: onSession(nil) reported")
        check(s3.sessionID != "bad-session" && s3.sessionID != nil, "stale resume: new session adopted")
        s3.shutdown()

        // 9. hard per-turn timeout
        let (s4, r4) = make()
        s4.turnTimeout = 1
        s4.ask("HANG forever")
        check(await wait(5) { r4.locked { r4.failures.count == 1 } }, "timeout: failure reported")
        s4.ask("works after")
        check(await wait { r4.locked { r4.replies.count == 1 } }, "timeout: next turn on a fresh process")
        s4.shutdown()

        // 10. prewarm: process exists before the first question; one-shot flag path
        let (s5, r5) = make()
        let n0 = log().filter { $0.hasPrefix("spawn") }.count
        s5.prewarm()
        check(await wait(3) { log().filter { $0.hasPrefix("spawn") }.count == n0 + 1 }, "prewarm spawns before any question")
        s5.ask("first after prewarm")
        check(await wait { r5.locked { r5.replies.count == 1 } }, "prewarmed first turn")
        check(log().filter { $0.hasPrefix("spawn") }.count == n0 + 1, "prewarmed process served the first turn (no second spawn)")
        s5.shutdown()
        let (s6, r6) = make()
        s6.warmOverride = false
        s6.ask("one shot please")
        check(await wait { r6.locked { r6.replies.count == 1 } }, "warmLead=false: one-shot path replies")
        check(log().contains { $0.hasPrefix("oneshot") }, "warmLead=false: used the spawn-per-turn path")

        print(fails == 0 ? "ALL WARM CHECKS PASSED" : "\(fails) WARM CHECK(S) FAILED")
        exit(fails == 0 ? 0 : 1)
    }
}
