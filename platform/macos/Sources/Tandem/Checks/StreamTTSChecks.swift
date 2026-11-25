import Foundation

/// `Tandem --selftest streamtts [words|feed|heard|fallback|stall|jitter|idle|all]` — the streaming-voice plumbing without
/// audio hardware: SpokenStream/StreamWords word-boundary release and tag handling, VoiceStream.feed hold-back, WORD-based
/// heardSplit, the jitter buffer, IDLE, and the fallback to the batch voice (RTF and stall triggers). VoiceStream runs
/// `headless` (playback simulated on a clock) against a fake server written to a temp file; nothing is played.
enum StreamTTSChecks {
    static func runOnMainLoop(_ args: [String]) -> Never {
        Task { @MainActor in let f = await run(args); exit(f == 0 ? 0 : 1) }
        RunLoop.main.run()
        exit(0)
    }

    final class Tally {
        var pass = 0, fail = 0
        func check(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
            if ok { pass += 1; print("  ok   \(name)") } else { fail += 1; print("  FAIL \(name) \(detail())") }
        }
    }

    @MainActor static func run(_ a: [String]) async -> Int {
        let mode = a.first ?? "all"
        let t = Tally()
        if mode == "words" || mode == "all" { words(t) }
        if mode == "feed" || mode == "all" { await feed(t) }
        if mode == "heard" || mode == "all" { await heard(t) }
        if mode == "fallback" || mode == "all" { await fallback(t, stall: false) }
        if mode == "stall" || mode == "all" { await fallback(t, stall: true) }
        if mode == "jitter" || mode == "all" { await jitter(t) }
        if mode == "idle" || mode == "all" { await idle(t) }
        if mode == "real" { await real(t, Array(a.dropFirst())) }
        print("streamtts: \(t.pass) passed, \(t.fail) failed")
        print(t.fail == 0 ? "STREAMTTS CHECKS PASS" : "STREAMTTS CHECKS FAILED")
        return t.fail
    }

    // MARK: pure logic

    static func words(_ t: Tally) {
        let answer = "Sure, here is the **function**. <display>```swift\nlet x = 1 < 2 ? a : b\n```</display> It sets x to one. "
            + "<voice>That is all.</voice> See <display>~/proj/file.swift</display> or https://example.com/a?b=1 now.\n- first item\n- second"
        let expect = "Sure, here is the function. It sets x to one. That is all. See or a link now. first item, second"
        func run(_ chunks: [String]) -> (String, [String], String) {
            var s = SpokenStream(); s.streaming = true
            var out: [String] = [], disp = ""
            for c in chunks { let r = s.feed(c); out += r.speak; disp += r.display }
            let f = s.flush(); out += f.speak; disp += f.display
            return (out.joined(), out, disp)
        }
        func norm(_ x: String) -> String { x.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
        let (whole, _, disp) = run([answer])
        t.check(norm(whole) == expect, "stream text one-shot", "\"\(norm(whole))\"")
        t.check(!whole.contains("let x") && !whole.contains("proj") && !whole.contains("http") && !whole.contains("*"),
                "no display/code/path/link/markdown in speech")
        t.check(disp.contains("let x = 1") && disp.contains("~/proj/file.swift"), "display keeps code and path")
        let (chars, pieces, _) = run(answer.map { String($0) })
        t.check(norm(chars) == expect, "stream text char-by-char", "\"\(norm(chars))\"")
        // every released piece ends at a word boundary (except the final flush)
        let partial = pieces.dropLast().filter { !($0.last?.isWhitespace ?? true) }
        t.check(partial.isEmpty, "pieces end on whitespace (no partial words)", "\(partial.prefix(3))")
        var bad = 0
        for cut in 0...answer.count {
            let i = answer.index(answer.startIndex, offsetBy: cut)
            let (r, _, _) = run([String(answer[..<i]), String(answer[i...])])
            if norm(r) != expect { bad += 1; if bad < 3 { print("    split@\(cut): \(norm(r))") } }
        }
        t.check(bad == 0, "stream text, every 2-way split (\(answer.count + 1) splits)", "\(bad) differ")
        var w = StreamWords()
        t.check(w.feed("Hel") == "" && w.feed("lo wor") == "Hello " && w.feed("ld") == "" && w.flush() == "world ", "StreamWords holds the partial word")
        var w2 = StreamWords()
        t.check(w2.feed("Summary\nThe build ") == "Summary, The build ", "line break after a bare word is a short pause")
        t.check(VoiceStream.serverWords("At 10:30 (sharp) we go").count == 6, "server word split rule")
    }

    // MARK: fake server

    static let fakeSource = #"""
import sys, os, json, struct, time, select, math
args = dict(zip(sys.argv[1::2], sys.argv[2::2]))
MODE = args.get("--mode", "ok"); LOG = args.get("--log", "/dev/null")
out = sys.stdout.buffer; SR = 24000; FR = 1920
def send(k, j, p=b""): out.write(struct.pack("<4sII", k, j, len(p)) + p); out.flush()
def log(c): open(LOG, "a").write(json.dumps(c) + "\n")
def tone(n, f=180.0): return (0.2 * __import__("numpy").sin(2 * math.pi * f * __import__("numpy").arange(n) / SR)).astype("<f4").tobytes()
send(b"RATE", 0, struct.pack("<I", SR)); send(b"RDY ", 0)
job = 0; words = []; ended = False; sent = 0; t0 = None; wframe = 0; stalled = False; gapped = False; idle = False; buf = b""
WF = int(args.get("--word-frames", "4"))
while True:
    r, _, _ = select.select([sys.stdin], [], [], 0.005)
    lines = []
    if r:
        chunk = os.read(sys.stdin.fileno(), 65536)
        if not chunk: break
        buf += chunk
        while b"\n" in buf:
            line, buf = buf.split(b"\n", 1); lines.append(line)
    for line in lines:
        c = json.loads(line); log(c); op = c.get("op")
        if op == "cancel":
            if job: send(b"END ", job)
            job = 0; words = []; ended = False
        elif op in ("speak", "phrase") and MODE == "batch":
            n = len(c.get("text", "x").split()) or 1
            send(b"PCM ", c["id"], tone(int(0.25 * SR * n))); send(b"END ", c["id"])
        elif op == "phrase":
            send(b"PCM ", c["id"], tone(int(0.3 * SR))); send(b"END ", c["id"])
        elif op == "render": send(b"END ", c["id"])
        elif op in ("feed", "speak"):
            if job != c["id"]: job = c["id"]; words = []; ended = False; sent = 0; t0 = None; wframe = 0; idle = False
            words += c.get("text", "").split(); idle = False
            if op == "speak": ended = True
        elif op == "end" and c.get("id") == job: ended = True
    if not job: continue
    if t0 is not None and sent * 0.08 > time.time() - t0 + (0.0 if MODE == "gap" else 0.3): continue
    if MODE == "stall" and sent >= 8: continue
    if MODE == "gap" and sent == 5 and not gapped: time.sleep(0.26); gapped = True
    if wframe == 0:
        if not words:
            if ended: send(b"END ", job); job = 0
            elif MODE == "idle" and not idle and sent: send(b"IDLE", job); idle = True
            continue
        w = words.pop(0); send(b"WORD", job, struct.pack("<I", sent * FR) + w.encode()); wframe = WF
    if t0 is None: t0 = time.time()
    send(b"PCM ", job, tone(FR)); sent += 1; wframe -= 1
    if MODE == "slow" and sent in (8, 10): send(b"STAT", job, struct.pack("<fff", 1.4, 120.0, 0.0))
"""#

    static func fakePath() -> String {
        let p = NSTemporaryDirectory() + "tandem_fake_stream_tts.py"
        try? fakeSource.write(toFile: p, atomically: true, encoding: .utf8)
        return p
    }
    static let py = Repo.python()

    static func makeVoice(_ mode: String, log: String, wordFrames: Int = 4, jitter: Double = 160) async -> VoiceStream? {
        try? FileManager.default.removeItem(atPath: log)
        let v = VoiceStream(voiceOverride: "kyutai:test", jitterMs: jitter)
        v.headless = true
        v.logName = "voice-selftest.log"
        v.commandOverride = [py, fakePath(), "--mode", mode, "--log", log, "--word-frames", "\(wordFrames)"]
        let hlog = log + ".helper"
        try? FileManager.default.removeItem(atPath: hlog)
        v.fallbackCommand = [py, fakePath(), "--mode", "batch", "--log", hlog]
        v.start()
        for _ in 0..<100 where !v.ready { try? await Task.sleep(nanoseconds: 50_000_000) }
        return v.ready ? v : nil
    }
    static func logged(_ path: String) -> [[String: Any]] {
        ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
    }
    static func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

    // MARK: VoiceStream against the fake

    @MainActor static func feed(_ t: Tally) async {
        let log = NSTemporaryDirectory() + "tandem_fake_feed.jsonl"
        guard let v = await makeVoice("ok", log: log) else { t.check(false, "fake server ready"); return }
        t.check(v.isStreamingEngine, "kyutai: voice selects the streaming engine")
        let deltas = ["The bu", "ild fai", "led on the sig", "ning step", ", but the tests ", "all pass", "ed."]
        for d in deltas { v.feed(d); await sleep(0.01) }
        v.endStream()
        await sleep(0.4)
        let feeds = logged(log).filter { ($0["op"] as? String) == "feed" }.compactMap { $0["text"] as? String }
        t.check(feeds.allSatisfy { $0.last?.isWhitespace ?? false }, "every feed ends on a word boundary", "\(feeds)")
        t.check(feeds.joined() == "The build failed on the signing step, but the tests all passed. ", "fed text is the whole answer", "\"\(feeds.joined())\"")
        t.check(logged(log).contains { ($0["op"] as? String) == "end" }, "endStream sends end")
        // punctuation tail released by the 150 ms timer even without a following space
        try? FileManager.default.removeItem(atPath: log)
        v.feed("Okay."); await sleep(0.3)
        let f2 = logged(log).filter { ($0["op"] as? String) == "feed" }.compactMap { $0["text"] as? String }
        t.check(f2 == ["Okay. "], "a word ending in punctuation is released after 150 ms", "\(f2)")
        v.cancel(); v.stopServer()
    }

    @MainActor static func heard(_ t: Tally) async {
        let log = NSTemporaryDirectory() + "tandem_fake_heard.jsonl"
        guard let v = await makeVoice("ok", log: log, wordFrames: 4) else { t.check(false, "fake server ready"); return }
        let text = "one two three four five six seven eight nine ten eleven twelve"
        v.feed(text + " "); v.endStream()
        // each word is 4 frames = 320 ms; wait until about 1.5 s have played after the jitter buffer
        var started: Int64? = nil
        for _ in 0..<100 { if let s = v.debugQueue().first?.starts.first { started = s; break }; await sleep(0.01) }
        let t0 = Date()
        await sleep(1.5)
        let elapsed = Date().timeIntervalSince(t0)
        v.cancel()
        let (h, u) = v.heardSplit()
        let words = text.split(separator: " ").map(String.init)
        // ground truth: word i starts at i * 0.32 s, heard once 120 ms of it played
        let playedS = elapsed   // playback of the first buffer started at `started` (≈ t0)
        let truth = words.indices.filter { Double($0) * 0.32 + 0.12 <= playedS }.count
        let got = h.split(separator: " ").count
        t.check(started != nil, "audio scheduled")
        t.check(abs(got - truth) <= 1, "heardSplit after cancel at \(String(format: "%.2f", playedS)) s: \(got) heard (truth \(truth))", "heard \"\(h)\" unheard \"\(u)\"")
        t.check((h + " " + u).split(separator: " ").map(String.init) == words, "heard + unheard = the whole text", "\"\(h)\" | \"\(u)\"")
        t.check(!v.isSpeaking, "cancel stops speaking")
        v.stopServer()
    }

    @MainActor static func fallback(_ t: Tally, stall: Bool) async {
        let name = stall ? "stall" : "rtf"
        let log = NSTemporaryDirectory() + "tandem_fake_fb_\(name).jsonl"
        guard let v = await makeVoice(stall ? "stall" : "slow", log: log) else { t.check(false, "fake server ready"); return }
        v.feed("The build failed on the signing step, ")
        await sleep(stall ? 0.9 : 0.6)
        v.feed("but the tests all passed. You have a review at ten.")
        v.endStream()
        for _ in 0..<60 { if !v.isSpeaking { break }; await sleep(0.1) }
        let helperLog = logged(log + ".helper").filter { ($0["op"] as? String) == "speak" }.compactMap { $0["text"] as? String }
        let said = helperLog.joined(separator: " ")
        t.check(v.fallbackCount == 1, "\(name): fell back once", "count \(v.fallbackCount)")
        t.check(v.status.contains("fell back"), "\(name): status line says so", v.status)
        t.check(said.contains("review at ten"), "\(name): the rest of the answer went to the batch voice", "\"\(said)\"")
        t.check(!said.hasPrefix("The build"), "\(name): words already spoken are not repeated", "\"\(said)\"")
        t.check(logged(log).contains { ($0["op"] as? String) == "cancel" }, "\(name): streaming job cancelled on the server")
        // within the cooldown, the next answer goes straight to the helper
        v.feed("Next answer here."); v.endStream()
        await sleep(0.8)
        let again = logged(log + ".helper").filter { ($0["op"] as? String) == "speak" }.compactMap { $0["text"] as? String }
        t.check(again.contains { $0.contains("Next answer") }, "\(name): next answer during cooldown uses the batch voice", "\(again)")
        v.cancel(); v.helper?.stopServer(); v.stopServer()
    }

    @MainActor static func jitter(_ t: Tally) async {
        let log = NSTemporaryDirectory() + "tandem_fake_jitter.jsonl"
        guard let v = await makeVoice("gap", log: log, jitter: 160) else { t.check(false, "fake server ready"); return }
        v.feed("one two three four five six "); v.endStream()
        for _ in 0..<60 { if !v.isSpeaking { break }; await sleep(0.1) }
        t.check(v.underruns == 1, "a 260 ms server gap (frames arriving in real time) is one underrun", "underruns \(v.underruns)")
        t.check(v.jitterMs == 240, "jitter buffer grows by 80 ms after it", "jitter \(v.jitterMs)")
        t.check(v.fallbackCount == 0, "but not a stall (< 400 ms): no fallback", "fallbacks \(v.fallbackCount)")
        v.cancel(); v.helper?.stopServer(); v.stopServer()
    }

    /// The real Kyutai server (own child, killed at the end), headless playback: phrase cache, prefire render, a streamed
    /// answer fed at `tps` tokens/s (first audio, underruns, word timings), cancel. `real [tps] [voice]`.
    @MainActor static func real(_ t: Tally, _ a: [String]) async {
        let tps = Double(a.first ?? "20") ?? 20
        let v = VoiceStream(voiceOverride: a.count > 1 ? a[1] : "kyutai:developer-1")
        v.headless = true; v.logName = "voice-selftest.log"
        let realKokoro = a.contains("--kokoro")
        if !realKokoro { v.fallbackCommand = [py, fakePath(), "--mode", "batch", "--log", NSTemporaryDirectory() + "tandem_real_helper.jsonl"] }
        let t0 = Date()
        v.start()
        for _ in 0..<1200 where !v.ready { await sleep(0.1) }
        t.check(v.ready, String(format: "real server ready in %.1f s", Date().timeIntervalSince(t0)))
        guard v.ready else { v.stopServer(); return }
        // cached phrase: instant
        var p0 = Date(); v.phrase("checking")
        var first: Double? = nil
        for _ in 0..<400 { if let s = v.debugQueue().last?.starts.first { _ = s; first = Date().timeIntervalSince(p0); break }; await sleep(0.005) }
        t.check(first != nil, String(format: "phrase 'checking' first audio %.0f ms (rendered on demand if not cached yet)", (first ?? -1) * 1000))
        for _ in 0..<100 where v.isSpeaking { await sleep(0.05) }
        p0 = Date(); v.phrase("checking"); first = nil
        for _ in 0..<400 { if v.debugQueue().last?.starts.first != nil { first = Date().timeIntervalSince(p0); break }; await sleep(0.002) }
        t.check((first ?? 1) < 0.08, String(format: "cached phrase first audio %.0f ms", (first ?? -1) * 1000))
        for _ in 0..<100 where v.isSpeaking { await sleep(0.05) }
        // prefire: render silently, then play instantly with word timings
        v.render(key: "pf1", text: "The build failed on the signing step.")
        t.check(v.isRendered(key: "pf1") == false, "render pending")
        for _ in 0..<300 where v.isRendered(key: "pf1") != true { await sleep(0.05) }
        t.check(v.isRendered(key: "pf1") == true, "render finished (isRendered)")
        p0 = Date(); v.playRendered(key: "pf1"); first = nil
        for _ in 0..<400 { if v.debugQueue().last?.starts.first != nil { first = Date().timeIntervalSince(p0); break }; await sleep(0.002) }
        t.check((first ?? 1) < 0.08, String(format: "playRendered first audio %.0f ms", (first ?? -1) * 1000))
        await sleep(0.2)
        let pw = v.debugWords().last ?? []
        t.check(pw.count == 7, "prefire render carries word timings (\(pw.count) words)", "\(pw)")
        for _ in 0..<100 where v.isSpeaking { await sleep(0.05) }
        // a streamed answer at `tps`
        let text = "The build failed on the signing step, but the tests all passed. You have a design review at ten, and a call with Priya at two."
        var toks: [String] = []
        for w in text.split(separator: " ") { let s = String(w) + " "; if s.count > 8 { let m = s.index(s.startIndex, offsetBy: s.count / 2); toks += [String(s[..<m]), String(s[m...])] } else { toks.append(s) } }
        let s0 = Date(); var firstAudio: Double? = nil
        for (i, tk) in toks.enumerated() {
            while Date().timeIntervalSince(s0) < Double(i) / tps { await sleep(0.002); if firstAudio == nil, v.debugQueue().last?.starts.first != nil { firstAudio = Date().timeIntervalSince(s0) } }
            v.feed(tk)
        }
        v.endStream()
        while v.isSpeaking { await sleep(0.005); if firstAudio == nil, v.debugQueue().last?.starts.first != nil { firstAudio = Date().timeIntervalSince(s0) } }
        let q = v.debugQueue().last
        t.check(firstAudio != nil, String(format: "streamed answer at %.0f tok/s: first audio scheduled %.0f ms after the first delta (includes the %.0f ms jitter buffer)", tps, (firstAudio ?? -1) * 1000, v.jitterMs))
        t.check(v.underruns == 0, "no underruns (\(v.underruns))")
        t.check(v.fallbackCount == 0, "no fallback (status: \(v.status))")
        let ww = v.debugWords().last ?? []
        t.check(ww.count == VoiceStream.serverWords(text).count, "word timings for every word (\(ww.count))")
        print(String(format: "    audio %.2f s, last rtf %.2f, server first audio %.0f ms", Double(q?.samples ?? 0) / 24000, v.lastRTF, v.lastFirstAudioMs))
        // barge-in: cancel 1.2 s into a second answer, heardSplit by word timing
        v.feed(text + " "); v.endStream()
        var st: Date? = nil
        for _ in 0..<600 { if v.debugQueue().last?.starts.first != nil { st = Date(); break }; await sleep(0.005) }
        await sleep(1.2)
        let c0 = Date(); v.cancel(); let cms = Date().timeIntervalSince(c0) * 1000
        let (h, u) = v.heardSplit()
        let words = v.debugWords().last ?? []
        let playedS = st.map { c0.timeIntervalSince($0) } ?? 0
        let truth = words.filter { Double($0.offset) / 24000 + VoiceStream.heardMs / 1000 <= playedS }.count
        t.check(abs(h.split(separator: " ").count - truth) <= 1, String(format: "cancel at %.2f s: heard %d words (by WORD frames %d): \"%@\" | unheard \"%@\"", playedS, h.split(separator: " ").count, truth, h, String(u.prefix(40))))
        t.check(cms < 50, String(format: "cancel() returned in %.1f ms (headless: no fade)", cms))
        if realKokoro {
            // forced fallback mid-answer to the real Kokoro helper (cold start, then warm)
            for round in 0..<2 {
                for _ in 0..<40 where v.isSpeaking { await sleep(0.05) }
                v.feed(text + " ")
                var st2: Date? = nil
                for _ in 0..<600 { if v.debugQueue().last?.starts.first != nil { st2 = Date(); break }; await sleep(0.005) }
                await sleep(0.8)
                v.fallBack("selftest", job: nil)
                let f0 = Date()
                v.feed("Then it was rerun and it passed. "); v.endStream()
                var helperFirst: Double? = nil
                for _ in 0..<1200 { if let h = v.helper, h.debugQueue().contains(where: { !$0.starts.isEmpty }) { helperFirst = Date().timeIntervalSince(f0); break }; await sleep(0.01) }
                for _ in 0..<400 where v.isSpeaking { await sleep(0.05) }
                let said = v.helper?.debugQueue().map { $0.text }.joined(separator: " ") ?? ""
                t.check(helperFirst != nil && said.contains("rerun"), String(format: "%@ Kokoro fallback: first helper audio %.0f ms after the switch; it said \"%@\"",
                        round == 0 ? "cold (mid-answer switch)" : "warm (next answer, cooldown)", (helperFirst ?? -1) * 1000, String(said.prefix(90))))
                _ = st2
            }
            v.helper?.stopServer()
        }
        v.stopServer()
    }

    @MainActor static func idle(_ t: Tally) async {
        let log = NSTemporaryDirectory() + "tandem_fake_idle.jsonl"
        guard let v = await makeVoice("idle", log: log, wordFrames: 2) else { t.check(false, "fake server ready"); return }
        v.feed("one two ")
        await sleep(1.2)
        t.check(v.isStreaming, "answer still open")
        t.check(!v.isSpeaking, "IDLE: not speaking while waiting for more text", "isSpeaking \(v.isSpeaking)")
        v.feed("three four "); await sleep(0.3)
        t.check(v.isSpeaking, "speaking again when text resumes")
        t.check(v.underruns == 0, "resuming after IDLE is not an underrun", "underruns \(v.underruns)")
        t.check(v.fallbackCount == 0, "and not a stall")
        v.endStream()
        for _ in 0..<40 { if !v.isSpeaking { break }; await sleep(0.1) }
        let (h, _) = v.heardSplit()
        t.check(h == "one two three four", "all four words heard at the end", "\"\(h)\"")
        v.stopServer()
    }
}
