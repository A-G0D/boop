import AppKit
import SwiftUI

/// `Tandem --no-audio --island-demo`: a scripted conversation that drives AppState directly (no mic, agent or voice)
/// to look at the notch island. Env: ISLAND_SHOTS=<dir> saves screenshots at each stage, ISLAND_QUIT=1 exits at the end. Never writes the saved chat history.
@MainActor
enum IslandDemo {
    static func start(_ c: AppController) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 24) { exit(0) }   // watchdog: the demo never lingers
        Task { await run(c) }
    }

    private static func shot(_ name: String) async {
        guard let dir = ProcessInfo.processInfo.environment["ISLAND_SHOTS"] else { return }
        try? await Task.sleep(nanoseconds: 400_000_000)
        DemoShot.save("\(dir)/pill_\(name).png")
    }

    private static func pause(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

    private static func speakReply(_ s: AppState, _ text: String, shotAt: String? = nil) async {
        s.reply = ""
        s.replyIsLive = true
        s.activity = ""
        s.phase = .replying
        s.speaking = true
        var t = 0.0
        let words = text.split(separator: " ")
        for (wi, word) in words.enumerated() {
            if wi == words.count / 2, let n = shotAt { await shot(n) }
            s.reply += (s.reply.isEmpty ? "" : " ") + word
            for _ in 0..<2 {
                t += 0.05
                let env = 0.45 + 0.4 * sin(t * 7.3) * sin(t * 2.1 + 1)
                s.speakLevel = Float(max(0, min(1, env + Double.random(in: -0.1...0.1))))
                await pause(0.05)
            }
        }
        s.speaking = false
        s.speakLevel = 0
        s.chat.add(.assistant, text)
        s.replyIsLive = false
        s.reply = ""
    }

    private static func ask(_ c: AppController, _ text: String, activity: String = "Thinking", think: Double = 0.5, listenShot: String? = nil) async {
        let s = c.state
        s.phase = .listening; c.overlay.phaseChanged()
        for i in 0..<5 { s.level = Float(0.2 + 0.6 * abs(sin(Double(i) * 0.7))); await pause(0.06) }
        var acc: [Substring] = []
        for w in text.split(separator: " ") {
            if acc.count == 3, let n = listenShot { await shot(n) }
            acc.append(w); s.transcript = acc.joined(separator: " "); s.level = Float.random(in: 0.2...0.8); await pause(0.06)
        }
        s.level = 0
        s.transcript = ""
        s.query = text
        s.chat.add(.user, text)
        s.activity = activity
        s.phase = .thinking; c.overlay.phaseChanged()
        await pause(think)
    }

    static func run(_ c: AppController) async {
        let s = c.state
        s.chat.demoReset()
        OverlayController.demoKeepOpen = true
        s.onSubmitTyped = { _ in }                 // nothing typed in the demo reaches an agent
        // older history from yesterday, to scroll up to
        let y = Date().addingTimeInterval(-86_400)
        s.chat.add(.user, "remind me what we decided about the pricing page", date: y)
        s.chat.add(.assistant, "You settled on three tiers with a credit meter, and parked the annual discount for later.", date: y.addingTimeInterval(20))
        s.chat.add(.user, "ok thanks", date: y.addingTimeInterval(60))
        s.chat.add(.assistant, "Anytime.", date: y.addingTimeInterval(62))

        // 1. bare pill, listening
        s.typingReady = true
        s.phase = .listening; c.overlay.phaseChanged()
        s.focusRequest += 1
        await pause(0.8)
        await shot("1_bare_pill")
        s.typingReady = false

        // 2. first message: the pill rises into the island
        await ask(c, "what's on my calendar today")
        await pause(0.6)
        await shot("2_first_message")
        await speakReply(s, "You have a design review at ten and a call with Priya at two. The afternoon is open after that.")
        await pause(0.8)
        await shot("3_one_exchange")

        // 4. two more exchanges: the island grows
        await ask(c, "is the build still failing", listenShot: "10_listening")
        await shot("4_thinking")
        await speakReply(s, "Yes. The last run failed on the signing step, about twenty minutes ago. The tests themselves passed.", shotAt: "11_speaking")
        await ask(c, "can you move the call with Priya to three", activity: "Asking DeepSeek", think: 0.4)
        await shot("12_tool_running")
        s.activity = ""; s.voiceOnly = true; s.hasNotes = true      // a spoken-only lead-in: voice, nothing shown yet
        s.reply = ""; s.replyIsLive = true; s.speaking = true; s.phase = .replying; c.overlay.phaseChanged()
        await pause(0.4)
        await shot("13_voice_only")
        s.speaking = false; s.voiceOnly = false; s.hasNotes = false
        await speakReply(s, "Done. The call with Priya is now at three, and I have let her know.")
        await pause(0.8)
        await shot("5_three_exchanges")

        // 5. interrupted reply
        await ask(c, "read me the release notes", think: 0.3)
        s.reply = ""; s.replyIsLive = false
        s.chat.add(.assistant, "Version two adds the notch island, a calmer voice, and faster follow ups. It also")
        s.chat.markInterrupted("fixes a bug where the pill stayed open too long.")
        s.unheardNote = "fixes a bug where the pill stayed open too long."
        s.phase = .replying; c.overlay.phaseChanged()
        await pause(0.8)
        await shot("6_interrupted")
        s.unheardNote = nil

        // 6. many quick messages: hits the cap
        for i in 1...8 {
            s.chat.add(i % 2 == 1 ? .user : .assistant, i % 2 == 1 ? "quick message number \(i), just filling the list" : "Got it, number \(i - 1) noted. This reply is a little longer so that it wraps onto a second line in the island.")
            await pause(0.2)
        }
        await pause(0.6)
        await shot("7_cap")

        // 7. idle, then dismiss
        s.phase = .replying; s.speaking = false
        await pause(0.3)
        await shot("8_idle")
        s.phase = .hidden; c.overlay.phaseChanged()
        await pause(0.6)
        await shot("9_dismissed")
        await pause(0.5)
        if ProcessInfo.processInfo.environment["ISLAND_QUIT"] != nil { exit(0) }
    }
}
