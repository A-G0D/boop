import SwiftUI
import AppKit

/// The user speaks (or types) while a turn is running. Two cases:
///  * the answer is being spoken: that is an interruption, the answer stops (`interruptAnswer`);
///  * the agent is working and nothing of the answer is audible: the work goes on with its output held (`holdWork`) until the words
///    are understood, then they wait their turn, replace the work, stop it, or turn out to be nothing (`takeFollowUp`).
extension AppController {
    // MARK: hold or interrupt

    /// A turn is being worked on and the voice is silent or only acknowledging.
    var workIsSilent: Bool { turnLive && !agentDone && spec == nil && (!voice.isSpeaking || replyText.isEmpty || ackPlaying) }

    /// Keeps the running turn going while the user talks. False when there is nothing to keep (or it is being spoken): interrupt instead.
    func holdWork() -> Bool {
        // a speculative start that already became the turn, still waiting for its draft sentence (finish): from here an ordinary held turn
        if spec != nil, !agentDone { spec = nil; specSnapshot = nil }
        guard workIsSilent, state.phase != .hidden else { return false }
        if !holdingAgent { held = []; holdingAgent = true }
        if followUpSnapshot == nil {
            followUpSnapshot = (state.phase == .listening ? .thinking : state.phase, state.reply, state.query, state.activity)
        }
        quickFillerWork?.cancel(); interject.cancel()
        if voice.isSpeaking { voice.cancel() }
        ackPlaying = false
        tl("work goes on, output held while the user talks")
        return true
    }

    /// Stops the voice and the agent at once and keeps what was said, marked with the part that was not heard.
    /// `active` is false when nothing was being said or worked on.
    @discardableResult
    func interruptAnswer() -> (heard: String, unheard: String, active: Bool) {
        let working = turnLive && !agentDone, active = working || voice.isSpeaking
        let isAnswer = (working || replySaved) && !ackPlaying
        // read before cancel(): afterwards the voice is no longer speaking and the split is gone
        var heard = "", unheard = ""
        if isAnswer, !replyText.isEmpty { (heard, unheard) = heardSplit() }
        voice.cancel()
        cancelAgent()
        fillerWork?.cancel(); quickFillerWork?.cancel(); interject.cancel()
        agentDone = true; ackPlaying = false
        let shown = Self.displayClean(replyText)
        if working, !shown.isEmpty {
            state.chat.add(.assistant, shown, interrupted: unheard.isEmpty ? LiveStatus.genericUnheard : unheard, trace: turnTrace.trace)
        } else if replySaved, !unheard.isEmpty { state.chat.markInterrupted(unheard) }
        if active {
            if !unheard.isEmpty { resumeText = unheard; resumeAt = Date() }
            state.unheardNote = unheard.isEmpty ? nil : unheard
            pendingUnheardNote = BargeIn.unheardNote(heard: heard, unheard: unheard)
        }
        replyText = ""; spoken.reset(); replySaved = false
        state.replyIsLive = false
        return (heard, unheard, active)
    }

    /// The pill shows the running turn again after the user's words were dealt with.
    func restoreWork() {
        guard let s = followUpSnapshot else { return }
        followUpSnapshot = nil
        state.transcript = ""
        state.reply = s.reply; state.query = s.query; state.activity = s.activity
        state.phase = s.phase
        overlay.phaseChanged()
    }

    // MARK: take the words

    /// Words that arrived while a turn was running. True when they are dealt with; false when they should be sent as a normal message now.
    func takeFollowUp(_ text: String) -> Bool {
        let action = FollowUpRule.decide(text)
        EventLog.write("follow-up while working: \(action) \"\(text.prefix(80))\"")
        switch action {
        case .replace:
            interruptAnswer()
            tl("running work replaced")
            return false
        case .stop:
            handleStopIntent(.stop, text)
        case .ignore:
            ignoreFollowUp()
            if turnLive { state.notice = "Still working on it" }
        case .queue:
            let added = followUps.add(text, heardAt: Date())
            tl("follow-up \(added), \(followUps.items.count) waiting")
            finishing = false; summoned = false; state.typingReady = false; quietIgnores = 0
            restoreWork()
            state.notice = added == .full ? "Already \(FollowUpQueue.limit) waiting, not added" : nil
            acknowledge(added)
            releaseHold()                // may finish the turn, and so start this follow-up, right here
            if !agentDone { wake.setFollowUp(!voice.isSpeaking) }
        }
        return true
    }

    /// Short audible answer to a queued follow-up. With words of the running answer about to be spoken, a tick instead of "Got it.".
    private func acknowledge(_ added: FollowUpQueue.Added) {
        let quiet = held.allSatisfy { if case .activity = $0 { return true }; return false }
        // (a streaming voice with an open answer would only say it after that answer)
        guard speakReplies, voice.ready, quiet, !voice.isStreaming else { NSSound(named: added == .full ? "Basso" : "Tink")?.play(); return }
        ackPlaying = true
        if added == .full { voice.speak("I already have three waiting.") } else { voice.phrase("got_it") }
    }

    // MARK: start the next one

    /// A turn is over and its voice is silent: the next waiting follow-up, or the usual window for a reply.
    func turnSettled(hold: Double) {
        if !startNextFollowUp() { openFollowUpWindow(hold: hold) }
    }

    /// `evenIfAsked`: the user left the agent's confirmation question unanswered, so it no longer holds up the queue.
    @discardableResult
    func startNextFollowUp(evenIfAsked: Bool = false) -> Bool {
        guard !followUps.items.isEmpty, agentDone, !turnLive, !holdingAgent, !voice.isSpeaking, mode.get() == .idle else { return false }
        if !evenIfAsked, confirmationOpen {
            tl("queue waits: the user was asked to confirm something")
            state.notice = "Waiting for your answer first"
            return false
        }
        guard let item = followUps.next() else { return false }
        tl("next follow-up: \"\(item.text.prefix(60))\"")
        dismissWork?.cancel()
        finishing = false; routeBypass = nil
        pendingUnheardNote = ""; bargedIn = false
        userSaidAt = item.heardAt
        finish(item.text)
        return true
    }

    /// The last reply asked the user to approve something. A queued message must not go out as the answer, so the queue waits.
    /// Read from the gates' own files (agent/mcp/tandem_tools.py, agent/safety.py), with the wording of the reply as a second sign.
    var confirmationOpen: Bool {
        if RouteSafety.asksConfirmation(replyText) { return true }
        let url = Paths.support.appendingPathComponent("pending_confirms.json")
        if let d = try? Data(contentsOf: url), let o = try? JSONSerialization.jsonObject(with: d) as? [String: [String: Any]],
           o.values.contains(where: { (($0["issued"] as? Double) ?? 0) >= turnStartedAt.timeIntervalSince1970 }) { return true }
        guard PersonalAgent.enabled, let d = try? Data(contentsOf: PersonalAgent.dir().appendingPathComponent("pending.json")) else { return false }
        return !ConfirmFiles.parsePending(d, now: Date()).isEmpty
    }

    /// The Stop control and Esc. False when there was nothing to stop.
    func stopWork() -> Bool {
        guard !agentDone || !followUps.items.isEmpty || (voice.isSpeaking && !replyText.isEmpty) else { return false }
        handleStopIntent(.stop, "stop control")
        return true
    }

    /// Nothing came of what was heard: go on with what is waiting, else close.
    func closeOrContinue() {
        mode.set(.idle)
        if !startNextFollowUp(evenIfAsked: true) { dismiss() }
    }
}
