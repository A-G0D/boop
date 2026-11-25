import Foundation

/// `--selftest prefire`: real helper, mock voice.
final class MockPrefireVoice: PrefireVoice, @unchecked Sendable {
    private let lock = NSLock()
    var renderDelay: (String) -> TimeInterval = { _ in 0.25 }
    private var readyAt: [String: Date] = [:]
    private(set) var renders: [(key: String, text: String)] = []
    private(set) var played: [String] = []
    func render(key: String, text: String) {
        lock.lock(); defer { lock.unlock() }
        renders.append((key, text)); readyAt[key] = Date().addingTimeInterval(renderDelay(key))
    }
    func playRendered(key: String) -> UInt32 { lock.lock(); defer { lock.unlock() }; played.append(key); return 1 }
    func isRendered(key: String) -> Bool? { lock.lock(); defer { lock.unlock() }; return readyAt[key].map { Date() >= $0 } }
}

enum PrefireChecks {
    /// The manager is @MainActor, so the main thread must keep running (SelfTest.run normally blocks it).
    static func runOnMainLoop(_ args: [String]) -> Never {
        Task { @MainActor in await run(args); exit(0) }
        RunLoop.main.run()
        exit(0)
    }
    @MainActor static func run(_ args: [String]) async {
        var rows: [(String, String, Bool)] = []
        func row(_ name: String, _ outcome: String, _ ok: Bool) { rows.append((name, outcome, ok)) }
        let fast = args.contains("--quick")

        // 1. pure validity logic
        let w = Directedness.words
        func rej(_ cp: String, _ fin: String) -> String? { PrefireManager.rejection(checkpoint: w(cp), final: w(fin)) }
        let r1 = rej("what's on my calendar tomorrow", "what's on my calendar tomorrow please")
        row("validity: final extends checkpoint", r1 ?? "valid", r1 == nil)
        let r2 = rej("check the build for the voice", "actually what time is it in Tokyo")
        row("validity: topic change", r2 ?? "valid", r2 != nil)
        let r3 = rej("is my mac running out of disk sp", "is my mac running out of disk space right now")
        row("validity: mid-word cut matches", r3 ?? "valid", r3 == nil)
        let r4 = rej("open the tandem project and", "open the tandem project and tell me what changed in the last commit on main")
        row("validity: too many added words", r4 ?? "valid", r4 != nil)
        let r5 = rej("set a timer for ten minutes", "set a timer for ten minutes no wait make it twenty")
        row("validity: contradiction in added words", r5 ?? "valid", r5 != nil)
        let r6 = rej("set a timer for ten", "set a timer for ten minutes never mind")
        row("validity: never mind", r6 ?? "valid", r6 != nil)
        let r7 = rej("what is the weather", "what is the weather")
        row("validity: identical", r7 ?? "valid", r7 == nil)
        let r8 = rej("what's the capital of australia", "what's the capital of australia please")
        row("validity: harmless trailing word", r8 ?? "valid", r8 == nil)
        let r9 = rej("what's the capital of australia", "what's the capital of australia and its population")
        row("validity: substantive extension rejected", r9 ?? "valid", r9 != nil)
        let r10 = rej("what time is it", "what time is it in tokyo")
        row("validity: 'in tokyo' rejected", r10 ?? "valid", r10 != nil)

        // fake helper: answers every request with a fixed substantive sentence (the real helper now returns NONE for most speech)
        let fake = NSTemporaryDirectory() + "pf_fake.sh"
        try? "while read l; do id=$(echo \"$l\" | sed -E 's/.*\"id\":([0-9]+).*/\\1/'); echo \"{\\\"id\\\":$id,\\\"text\\\":\\\"Canberra is the capital of Australia.\\\",\\\"ms\\\":40}\"; done\n".write(toFile: fake, atomically: true, encoding: .utf8)
        func manager(_ voice: MockPrefireVoice, accelerated: Bool, real: Bool = false) -> PrefireManager {
            let m = PrefireManager(voice: voice)
            if !real { m.pythonPath = "/bin/sh"; m.scriptPath = fake }
            if accelerated { m.firstCheckpointAfter = 1.0; m.checkpointEvery = 1.2; m.maxCheckpoints = 12; m.minNewWords = 1 }
            m.onEvent = { print("    · \($0)") }
            return m
        }
        func speak(_ m: PrefireManager, _ words: [String], rate: Double = 3) async {
            for i in 1...words.count {
                m.update(transcript: words[0..<i].joined(separator: " "))
                try? await Task.sleep(nanoseconds: UInt64(1e9 / rate))
            }
        }

        // 2. realistic timing with the fake helper: the user stops right where a checkpoint fired
        print("\n== default timing (first checkpoint at 1.2 s, then every 1 s) ==")
        var voice = MockPrefireVoice()
        var m = manager(voice, accelerated: false)
        m.start(); try? await Task.sleep(nanoseconds: 600_000_000)
        m.begin()
        let q = "hey can you tell me what the capital of australia is".split(separator: " ").map(String.init)
        await speak(m, q)
        var choice = await m.resolve(finalText: q.joined(separator: " "))
        row("default timing, final = last partial", choice.map { "chose \"\($0.text)\"" } ?? "nil", choice != nil && voice.renders.count >= 1)
        if let c = choice { m.play(c) }

        // real helper: a factual question may fire, tool-needing speech must not
        print("\n== real helper: answers vs NONE ==")
        voice = MockPrefireVoice(); m = manager(voice, accelerated: true, real: true); m.start(); try? await Task.sleep(nanoseconds: 600_000_000)
        m.begin()
        let fact = "what's the capital of australia".split(separator: " ").map(String.init)
        for i in 1...fact.count { m.update(transcript: fact[0..<i].joined(separator: " ")) }   // all at once
        try? await Task.sleep(nanoseconds: 1_300_000_000)
        m.update(transcript: fact.joined(separator: " "))
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        let spokenRenders = voice.renders.filter { $0.key.hasPrefix("pf") }
        row("real helper fires on a factual question", spokenRenders.first?.text ?? "none", spokenRenders.count >= 1 && !ReplyScrubber.isFiller(spokenRenders[0].text))
        m.stop()
        voice = MockPrefireVoice(); m = manager(voice, accelerated: true, real: true); m.start(); try? await Task.sleep(nanoseconds: 600_000_000)
        m.begin()
        await speak(m, "check my build for the voice project and tell me".split(separator: " ").map(String.init), rate: 2)
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        let toolSpoken = voice.renders.filter { $0.key.hasPrefix("pf") }
        let acks = voice.renders.filter { $0.key.hasPrefix("pa") }.map(\.text)
        row("real helper says nothing for a tool request", "spoken renders: \(toolSpoken.count), ack renders: \(acks)", toolSpoken.isEmpty)
        m.stop()

        // 3. scripted cases against the fake helper
        print("\n== final = checkpoint + one trailing word -> chosen ==")
        voice = MockPrefireVoice(); m = manager(voice, accelerated: true); m.start(); m.begin()
        let base = "what's the capital of australia".split(separator: " ").map(String.init)
        await speak(m, base)
        try? await Task.sleep(nanoseconds: 1_300_000_000)
        m.update(transcript: base.joined(separator: " "))      // a checkpoint at the full sentence
        try? await Task.sleep(nanoseconds: 600_000_000)
        choice = await m.resolve(finalText: base.joined(separator: " ") + " please")
        row("final extends checkpoint by a trailing word", choice.map { "chose \($0.key)" } ?? "nil", choice != nil)

        print("\n== user keeps talking -> discarded ==")
        voice = MockPrefireVoice(); m = manager(voice, accelerated: true); m.start(); m.begin()
        await speak(m, base)
        try? await Task.sleep(nanoseconds: 600_000_000)
        choice = await m.resolve(finalText: base.joined(separator: " ") + " and what about its population")
        row("user adds a clause", choice == nil ? "nil (discarded)" : "chose \(choice!.key)", choice == nil)

        print("\n== topic change -> discarded ==")
        voice = MockPrefireVoice(); m = manager(voice, accelerated: true); m.start(); m.begin()
        await speak(m, "check the build for the voice project and tell me".split(separator: " ").map(String.init))
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        choice = await m.resolve(finalText: "actually what time is it in Tokyo")
        row("user changes topic", choice == nil ? "nil (discarded)" : "chose \(choice!.key)", choice == nil)

        print("\n== stops just before the next checkpoint -> first one ==")
        voice = MockPrefireVoice(); m = manager(voice, accelerated: true); m.start(); m.begin()
        let w3 = "open the tandem project and show me the last few commits on the main branch today".split(separator: " ").map(String.init)
        await speak(m, Array(w3.prefix(7)))
        try? await Task.sleep(nanoseconds: 1_300_000_000)
        m.update(transcript: w3.prefix(7).joined(separator: " "))        // a checkpoint at exactly 7 words
        try? await Task.sleep(nanoseconds: 700_000_000)                   // rendered
        m.update(transcript: w3.prefix(7).joined(separator: " ") + " please")   // too soon for another checkpoint
        choice = await m.resolve(finalText: w3.prefix(7).joined(separator: " ") + " please")
        row("stop before next checkpoint", choice.map { "chose \($0.key)" } ?? "nil", choice != nil)

        print("\n== audio renders too slowly -> nothing played ==")
        voice = MockPrefireVoice(); voice.renderDelay = { _ in 5 }
        m = manager(voice, accelerated: true); m.start(); m.begin()
        await speak(m, Array(w3.prefix(8)))
        try? await Task.sleep(nanoseconds: 300_000_000)
        let t0 = Date()
        choice = await m.resolve(finalText: w3.prefix(8).joined(separator: " "))
        let waitedSlow = Int(Date().timeIntervalSince(t0) * 1000)
        row("slow render", "nil after \(waitedSlow) ms", choice == nil && waitedSlow < 700)

        print("\n== helper slow -> timeout ==")
        let tmp = NSTemporaryDirectory()
        let slow = tmp + "pf_slow.sh", dead = tmp + "pf_dead.sh"
        try? "while read l; do sleep 5; done\n".write(toFile: slow, atomically: true, encoding: .utf8)
        try? "exit 0\n".write(toFile: dead, atomically: true, encoding: .utf8)
        voice = MockPrefireVoice(); m = manager(voice, accelerated: true)
        m.pythonPath = "/bin/sh"; m.scriptPath = slow; m.start(); m.begin()
        await speak(m, Array(base.prefix(6)))
        let t1 = Date()
        choice = await m.resolve(finalText: base.prefix(6).joined(separator: " "))
        let waited = Int(Date().timeIntervalSince(t1) * 1000)
        row("helper slow", "nil after \(waited) ms", choice == nil && waited < 700)
        m.stop()

        print("\n== helper dead ==")
        voice = MockPrefireVoice(); m = manager(voice, accelerated: true)
        m.pythonPath = "/bin/sh"; m.scriptPath = dead; m.start(); m.begin()
        await speak(m, Array(base.prefix(6)))
        choice = await m.resolve(finalText: base.prefix(6).joined(separator: " "))
        row("helper dead", choice == nil ? "nil, no crash" : "chose?", choice == nil)
        m.stop()
        let m2 = PrefireManager(voice: MockPrefireVoice()); m2.pythonPath = "/nonexistent"; m2.start(); m2.begin()
        m2.update(transcript: "one two three four five six", at: Date().addingTimeInterval(5))
        let c2 = await m2.resolve(finalText: "one two three four five six")
        row("helper missing binary", c2 == nil ? "nil, no crash" : "chose?", c2 == nil)

        // 4. latency + examples: >= 20 helper calls at accelerated timing
        print("\n== helper latency and prefire examples ==")
        voice = MockPrefireVoice(); m = manager(voice, accelerated: true, real: true); m.start()
        try? await Task.sleep(nanoseconds: 500_000_000)
        let utts = [
            "can you check whether the build for the voice project passed and tell me which tests failed because I need to know before the meeting",
            "I want to know what's on my calendar for tomorrow and whether I have any free time in the afternoon to work on the demo",
            "why is my wifi so slow today I think it started right after the last update and I've already tried restarting the router twice",
            "hey Tandem how's it going today did you have a good night or whatever it is you do when I'm not talking to you",
            "set a reminder to call my mom at five and then open the local graph project and summarize the last pull request for me please",
            "what's two thousand and forty seven times thirty one and also convert that number into binary if you don't mind doing that",
        ]
        for u in utts {
            m.begin()
            let ws = u.split(separator: " ").map(String.init)
            await speak(m, ws, rate: fast ? 6 : 3)
            _ = await m.resolve(finalText: u)
        }
        try? await Task.sleep(nanoseconds: 800_000_000)
        for r in voice.renders { print("  \(r.key): \(r.text)") }
        if let p = m.percentiles() {
            print("helper latency over \(p.n) calls: p50 \(p.p50) ms, p95 \(p.p95) ms")
            row("helper latency (n=\(p.n))", "p50 \(p.p50) ms, p95 \(p.p95) ms", p.n >= 10)
        } else { row("helper latency", "no samples", false) }
        m.stop()

        print("\n== summary ==")
        for r in rows { print("\(r.2 ? "PASS" : "FAIL")  \(r.0): \(r.1)") }
        print(rows.allSatisfy { $0.2 } ? "ALL PASS" : "SOME FAILED")
    }
}
