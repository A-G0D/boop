import SwiftUI
import AppKit
import AVFoundation

extension AppController {
    // MARK: debug

    /// `Tandem --no-audio --sim "question" [--fixed-end] [--no-spec] [--no-voice] [--sim-resume "more words"]`: plays a spoken turn
    /// through the real flow (end-of-turn rule, speculation, agent, voice) without a microphone, pacing the words like
    /// speech, and prints a timeline in milliseconds since the last word. `--fixed-end` replays the old fixed 0.77 s end of turn
    /// without speculation. `--sim-resume`: the user pauses after the first part, then adds the rest.
    func simulateUtterance(_ text: String, wordsPerSecond: Double = 3) async {
        try? await Task.sleep(nanoseconds: (CommandLine.arguments.contains("--no-voice") ? 1_000_000_000 : 6_000_000_000))
        let args = CommandLine.arguments
        let fixed = args.contains("--fixed-end")
        let more = args.firstIndex(of: "--sim-resume").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        let asrMs: UInt64 = 60          // measured: the recognizer needs ~50-60 ms for a short utterance
        func words(_ t: String) -> [String] { t.split(separator: " ").map(String.init) }
        beginConversationIfNeeded()
        prefire.begin()
        listeningAfterWake = true; finishing = false; specTried = false
        state.phase = .listening; overlay.phaseChanged()
        mode.set(.listening)
        var acc: [String] = []
        simSpeechStart = Date()
        func say(_ ws: [String]) async {
            for w in ws {
                acc.append(w)
                apply(update: Transcriber.Update(text: "Hey Tandem, " + acc.joined(separator: " "), isFinal: false))
                try? await Task.sleep(nanoseconds: UInt64(1_000_000_000 / wordsPerSecond))
            }
        }
        func punctuated() -> String { "Hey Tandem, " + acc.joined(separator: " ") + (acc.joined(separator: " ").hasSuffix("?") ? "" : ".") }
        await say(words(text))
        simClock = Date()
        print("turn[   +0 ms]: speech end (\(fixed ? "old fixed end, no speculation" : "adaptive end + speculation"))")
        if let more {
            // a short pause, then the user adds more: a speculative start (if any) must be dropped silently
            if !fixed {
                try? await Task.sleep(nanoseconds: 260_000_000 + asrMs * 1_000_000)
                let a = Turn.assess(acc.joined(separator: " "))
                pauseHeard(punctuated(), a)
                try? await Task.sleep(nanoseconds: 120_000_000)
            } else { try? await Task.sleep(nanoseconds: 300_000_000) }
            userResumed()
            let t0 = simClock; simClock = nil
            await say(words(more))
            simClock = Date(); _ = t0
            print("turn[   +0 ms]: second speech end")
        }
        let a = Turn.assess(acc.joined(separator: " "))
        if fixed {
            try? await Task.sleep(nanoseconds: (UInt64(Turn.silenceFixedOld) * 32 + asrMs) * 1_000_000)
        } else {
            try? await Task.sleep(nanoseconds: (Turn.pauseMs + asrMs) * 1_000_000)
            pauseHeard(punctuated(), a)
            let rest = max(0, UInt64(a.silenceSeconds * 1000) - Turn.pauseMs - asrMs)
            try? await Task.sleep(nanoseconds: rest * 1_000_000)      // the quiet that ends the turn; the pause text is the final text
        }
        EventLog.write("sim: user stopped speaking")
        apply(update: Transcriber.Update(text: punctuated(), isFinal: true))
    }

    /// `Tandem --no-audio --sim "question" --sim-interrupt "wait"`: after the turn has started, the user says an interruption
    /// without the wake phrase (during thinking), then, a few seconds later, "go on" (with a pretend unheard remainder).
    func simulateInterrupt(_ phrase: String, afterMs: UInt64) async {
        try? await Task.sleep(nanoseconds: afterMs * 1_000_000)
        guard state.phase != .hidden else { return }
        tl("user says \"\(phrase)\" (no wake phrase)")
        let wasDone = agentDone
        handleWake(WakeEngine.Detection(similarity: 1, accepted: true, distance: -1, followUp: true))
        apply(update: Transcriber.Update(text: phrase, isFinal: true))
        print("sim: right after \"\(phrase)\": phase \(state.phase), agentDone \(agentDone) (was \(wasDone)), holding \(holdingAgent), voice speaking \(voice.isSpeaking), reply \"\(state.reply)\"")
        fflush(stdout)
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        print("sim: 2.5 s later: phase \(state.phase), agentDone \(agentDone), tokens seen since: \(firstTokenLogged), reply \"\(state.reply)\"")
        resumeText = "and that is the rest of what I was going to say."; resumeAt = Date()
        tl("user says \"go on\"")
        handleWake(WakeEngine.Detection(similarity: 1, accepted: true, distance: -1, followUp: true))
        apply(update: Transcriber.Update(text: "Go on.", isFinal: true))
        try? await Task.sleep(nanoseconds: 500_000_000)
        print("sim: after \"go on\": phase \(state.phase), reply \"\(state.reply)\"")
    }

    // MARK: demo

    func runDemo() {
        Task {
            state.transcript = ""
            state.phase = .listening; overlay.phaseChanged()
            for i in 0..<18 {
                state.level = Float(0.2 + 0.6 * abs(sin(Double(i) * 0.6)))
                try? await Task.sleep(nanoseconds: 90_000_000)
            }
            let words = "what's on my calendar today and is the build still failing".split(separator: " ")
            var acc: [Substring] = []
            for w in words {
                acc.append(w)
                state.transcript = acc.joined(separator: " ")
                state.level = Float.random(in: 0.2...0.8)
                try? await Task.sleep(nanoseconds: 230_000_000)
            }
            state.level = 0
            state.query = state.transcript
            state.transcript = ""
            state.activity = "Asking DeepSeek"
            state.phase = .thinking
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            state.reply = "You have two meetings today, standup at ten and a design review at three. The build is still failing on one test."
            state.phase = .replying
            try? await Task.sleep(nanoseconds: 9_000_000_000)
            dismiss()
        }
    }
}
