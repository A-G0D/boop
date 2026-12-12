import SwiftUI
import AppKit
import AVFoundation

extension AppController {
    // MARK: the user spoke over Tandem

    func handleBargeIn(_ hit: BargeInHit) {
        guard mode.get() == .idle else { return }         // a newer listening session already owns the microphone
        guard voice.isSpeaking || !agentDone || state.phase != .hidden else { wake.endListening(); return }   // closed meanwhile
        EventLog.write(String(format: "barge-in: user spoke over Tandem (voice match %.2f, %d ms after onset) \"%@\"", hit.similarity, hit.msSinceOnset, hit.text))
        let said = Turn.intent(hit.text)
        if said == .stop || said == .hold { handleStopIntent(said, hit.text); return }   // "wait", "stop": no listening, just stop
        bargedIn = false
        if !holdWork() {                                 // only an acknowledgement was playing: the work goes on underneath
            let before = (phase: state.phase, reply: state.reply, query: state.query, activity: state.activity)
            bargedIn = interruptAnswer().active          // the answer itself: stop at once
            followUpSnapshot = bargedIn ? nil : before   // it had just ended by itself: this is an ordinary follow-up
        }
        specTried = false; earlyJudge = nil; userSaidAt = nil
        // the interruption is now a normal message being listened to
        judgeGeneration += 1
        dismissWork?.cancel()
        listeningAfterWake = false
        finishing = false
        lastTextAt = nil
        wakeStartedAt = Date()
        state.query = ""; state.reply = ""; state.activity = ""; state.transcript = ""
        state.phase = .listening
        overlay.phaseChanged()
        prefire.begin()
        mode.set(.listening)
        setStatus("Listening")
    }

    // MARK: "wait", "stop", "never mind", "go on"

    /// What was heard and not heard of the speech so far (nothing when the voice is not playing: the player node may not be attached).
    func heardSplit() -> (heard: String, unheard: String) { voice.isSpeaking ? voice.heardSplit() : ("", "") }

    /// Stops the voice and the agent at once, says a quiet "Okay", and keeps the pill open listening.
    func handleStopIntent(_ intent: Turn.Intent, _ text: String) {
        let active = voice.isSpeaking || !agentDone || holdingAgent || bargedIn || !followUps.items.isEmpty
        let dropped = followUps.items.count
        followUps.clear()                // stop means everything, also what was waiting
        followUpSnapshot = nil
        bargedIn = false; summoned = false; state.typingReady = false; state.notice = nil
        EventLog.write("intent: \(intent == .hold ? "hold on" : "stop") (\"\(text.prefix(40))\"), \(active ? "interrupting an answer" : "nothing was running")")
        tl("stop intent \"\(text.prefix(30))\"")
        judgeGeneration += 1
        discardSpec("stop intent")
        wake.endListening()
        finishing = true
        mode.set(.idle)
        guard active else {
            // nothing to stop: "never mind" closes the pill, "wait" keeps the conversation open a little longer
            if intent == .hold {
                finishing = false
                state.transcript = ""
                openFollowUpWindow(hold: 30)
            } else { dismiss() }
            return
        }
        interruptAnswer()
        pendingUnheardNote = ""
        dismissWork?.cancel()
        state.transcript = ""; state.query = ""; state.activity = ""
        state.reply = dropped == 0 ? "Okay." : "Okay. I dropped the \(dropped) waiting too."
        state.phase = .replying
        overlay.phaseChanged()
        if speakReplies, voice.ready { voice.speak("Okay.") }
        setStatus("Listening")
        openFollowUpWindow(hold: intent == .hold ? 30 : 20)
        finishing = false
    }

    /// "Go on" after being cut off: say what was not heard, without asking the agent again.
    func resumeSpeaking(_ said: String) {
        let t = resumeText
        resumeText = ""
        pendingUnheardNote = ""; bargedIn = false
        EventLog.write("intent: resume (\"\(said.prefix(30))\"), \(t.split(separator: " ").count) unheard words")
        tl("resume from the unheard part")
        judgeGeneration += 1
        discardSpec("resume")
        wake.endListening()
        mode.set(.idle)
        beginConversationIfNeeded()
        cancelAgent()
        agentDone = true
        dismissWork?.cancel()
        state.transcript = ""; state.query = ""; state.activity = ""
        state.unheardNote = nil
        replyText = t
        state.reply = Self.displayClean(t)
        state.phase = .replying
        overlay.phaseChanged()
        state.chat.add(.assistant, Self.displayClean(t))
        replySaved = true                // cut off again, it can be resumed again
        if speakReplies, voice.ready { voice.speak(SpeechChunker.speakable(t)) }
        finishing = false
        if !(speakReplies && voice.ready) { turnSettled(hold: 20) }
    }
}
