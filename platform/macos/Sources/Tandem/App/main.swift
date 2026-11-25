import AppKit
import Foundation

let args = CommandLine.arguments

// Headless checks used while developing: `Tandem --selftest <wav> ...` replays recordings through the live wake path.
if args.count > 1, args[1] == "--selftest" {
    SelfTest.run(Array(args.dropFirst(2)))
    exit(0)
}

// Dev modes for the screen-context tools: `Tandem --ocr <png>` and `Tandem --windows` print and exit (no app, no menu bar).
if args.count > 2, args[1] == "--ocr" {
    print(ScreenOCR.readingOrder(ScreenOCR.recognize(path: args[2])))
    exit(0)
}
if args.count > 1, args[1] == "--windows" {
    print(ScreenOCR.windowsJSON())
    exit(0)
}

if args.count > 2, args[1] == "--login" {
    if let err = LoginItem.set(args[2] == "on") { print("login item error: \(err)") }
    print("login item: \(LoginItem.statusText)")
    exit(0)
}

// `Tandem --ask "question"` runs a question through the agent with no microphone, for testing.
if args.count > 2, args[1] == "--ask" {
    let agent = AgentSession()
    for question in args.dropFirst(2) {
        let done = DispatchSemaphore(value: 0)
        agent.onActivity = { print("[activity] \($0)") }
        agent.onReply = { print("[reply] \($0)"); done.signal() }
        agent.onFailure = { print("[failed] \($0)"); done.signal() }
        let t0 = Date()
        print("[you] \(question)")
        // the toolkit checks this file to confirm that the user really said yes
        if let data = try? JSONSerialization.data(withJSONObject: ["text": question, "time": Date().timeIntervalSince1970]) {
            try? data.write(to: Paths.support.appendingPathComponent("last_user.json"), options: .atomic)
        }
        agent.ask(question)
        _ = done.wait(timeout: .now() + 130)
        print(String(format: "[%.1fs]", Date().timeIntervalSince(t0)))
    }
    exit(0)
}

// `Tandem --speak-test "question"`: asks the agent and speaks the streamed answer in the cloned voice, with timings.
if args.count > 2, args[1] == "--speak-test" {
    let mic = MicCapture()
    let voice = VoiceStream()
    voice.recordsPlayback = true
    var micWhileSpeaking: [Float] = []
    var micIdle: [Float] = []
    let lock = NSLock()
    mic.onAudio = { _, rms in lock.lock(); (voice.isSpeaking ? { micWhileSpeaking.append(rms) } : { micIdle.append(rms) })(); lock.unlock() }
    voice.start()
    Thread.sleep(forTimeInterval: 7)          // like the app: the server is up before the audio engine exists
    voice.attach(to: mic.engine)
    var started = false
    do { try mic.start(); started = true; voice.engineDidStart() } catch { print("mic could not start: \(error.localizedDescription)") }
    guard started else { exit(1) }
    let tReady = Date()
    while !voice.ready, Date().timeIntervalSince(tReady) < 90 { Thread.sleep(forTimeInterval: 0.1) }
    if !voice.ready { print("voice server did not become ready"); exit(1) }
    print(String(format: "voice server ready after %.1fs", Date().timeIntervalSince(tReady)))

    let agent = AgentSession()
    var chunker = SpeechChunker()
    var firstDelta: Date?
    var firstSpoken: Date?
    let finished = DispatchSemaphore(value: 0)
    let t0 = Date()
    agent.onActivity = { print(String(format: "  [%.1fs] activity: %@", Date().timeIntervalSince(t0), $0)) }
    agent.onTextDelta = { d in
        if d == "\u{0001}" { return }
        if firstDelta == nil { firstDelta = Date(); print(String(format: "  [%.1fs] first words from the agent", Date().timeIntervalSince(t0))) }
        for piece in chunker.feed(d) {
            if firstSpoken == nil { firstSpoken = Date() }
            print(String(format: "  [%.1fs] speak: %@", Date().timeIntervalSince(t0), piece))
            voice.speak(SpeechChunker.speakable(piece))
        }
    }
    agent.onReply = { _ in
        if let rest = chunker.flush() { print("  speak (rest): \(rest)"); voice.speak(SpeechChunker.speakable(rest)) }
        finished.signal()
    }
    agent.onFailure = { print("  agent failed: \($0)"); finished.signal() }
    agent.ask(args[2])
    voice.phrase("checking")      // the app plays a saved filler the moment the question goes out
    _ = finished.wait(timeout: .now() + 120)
    let tAgentDone = Date().timeIntervalSince(t0)
    // wait for the voice to finish
    while voice.isSpeaking { Thread.sleep(forTimeInterval: 0.1) }
    Thread.sleep(forTimeInterval: 0.5)
    print(String(format: "agent done at %.1fs; voice finished at %.1fs", tAgentDone, Date().timeIntervalSince(t0)))
    lock.lock()
    func mean(_ x: [Float]) -> Float { x.isEmpty ? 0 : x.reduce(0, +) / Float(x.count) }
    let sp = mean(micWhileSpeaking), idle = mean(micIdle)
    lock.unlock()
    let played = voice.playedSamples
    var pr: Float = 0; for v in played { pr += v * v }; pr = played.isEmpty ? 0 : (pr / Float(played.count)).squareRoot()
    // silent stretches inside what was played: these are the audible gaps
    var gaps: [Double] = []; var run = 0
    for v in played { if abs(v) < 0.004 { run += 1 } else { if Double(run) / voice.sampleRate > 0.2 { gaps.append(Double(run) / voice.sampleRate) }; run = 0 } }
    print("gaps over 200 ms inside the spoken answer: \(gaps.map { String(format: "%.2fs", $0) })")
    print(String(format: "spoke %.1fs of audio (rms %.3f). mic level while speaking %.4f vs room quiet %.4f", Double(played.count) / voice.sampleRate, pr, sp, idle))
    exit(0)
}

if args.contains("--setup-demo") { SetupFlowDemo.run(args) }   // setup flow with fake permission states, shots of our own window only
if args.contains("--chats-demo") {   // fake chats in a temp support folder; must run before the controller (and its ChatStore) exists
    MainActor.assumeIsolated { ChatsDemo.prepareEnv() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { MainActor.assumeIsolated { ChatsDemo.start() } }
}

if args.contains("--rich-demo") {   // CHANNELS: formatted reply demo, temp support folder (before the controller exists)
    MainActor.assumeIsolated { RichDemo.prepareEnv() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { MainActor.assumeIsolated { RichDemo.start() } }
}

let app = NSApplication.shared
let controller = MainActor.assumeIsolated { AppController() }
AppWatch.start()
MainActor.assumeIsolated {
    app.delegate = controller
    app.setActivationPolicy(.accessory)
}
if args.contains("--demo") {
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { MainActor.assumeIsolated { controller.runDemo() } }
}
if let i = args.firstIndex(of: "--sim"), i + 1 < args.count {
    let text = args[i + 1]
    Task { @MainActor in await controller.simulateUtterance(text) }
}
if let i = args.firstIndex(of: "--sim-interrupt"), i + 1 < args.count {
    let phrase = args[i + 1]
    let afterMs = UInt64(args.firstIndex(of: "--sim-interrupt-at").flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil } ?? 4500)
    Task { @MainActor in
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        await controller.simulateInterrupt(phrase, afterMs: afterMs)
    }
}
if args.contains("--summon") {
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { MainActor.assumeIsolated { controller.summonPill() } }
}
if args.contains("--mascot-demo") {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { MainActor.assumeIsolated { MascotDemo.start(args) } }
}
if args.contains("--island-demo") {
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { MainActor.assumeIsolated { IslandDemo.start(controller) } }
}
if args.contains("--enroll-ui") {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { MainActor.assumeIsolated { controller.enrollment.show() } }
}
app.run()
