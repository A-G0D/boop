import SwiftUI
import AppKit
import AVFoundation

extension AppController {
    // MARK: agent output gate (speculation, held output)

    /// Called on the agent's reader thread. The token read here is compared on the main actor: a turn that was cancelled or
    /// replaced in between can no longer show, speak or save anything.
    nonisolated func fromAgent(_ e: AgentEvent) {
        let t = agentToken.get()
        Task { @MainActor in
            guard self.agentToken.get() == t else { return }
            if self.holdingAgent { self.held.append(e) } else { self.deliver(e) }
        }
    }

    /// Connects an agent session's callbacks to the pill. `chat` = the chat a pooled session belongs to (nil: the single legacy session).
    func wire(_ a: AgentSession, chat: UUID?) {
        let live: @Sendable (AgentSession?) -> Bool = { [weak self] s in
            guard chat != nil else { return true }
            return s.map { ObjectIdentifier($0) } == self?.activeAgent.get()
        }
        a.onActivity = { [weak self, weak a] x in if live(a) { self?.fromAgent(.activity(x)) } }
        a.onTextDelta = { [weak self, weak a] d in if live(a) { self?.fromAgent(.delta(d)) } }
        a.onReply = { [weak self, weak a] t in if live(a) { self?.fromAgent(.reply(t, false)) } }
        a.onFailure = { [weak self, weak a] t in if live(a) { self?.fromAgent(.reply(t, true)) } }
        a.onTrace = { [weak self, weak a] e in if live(a) { self?.turnTrace.apply(e) } }
        a.onSession = { [weak self] sid in Task { @MainActor in
            guard let self else { return }
            self.state.chat.setSession(sid, chatID: chat ?? self.turnChatID)
        } }
    }

    func makeAgent(chatID: UUID) -> AgentSession {
        let a = AgentSession()
        wire(a, chat: chatID)
        return a
    }

    func deliver(_ e: AgentEvent) {
        switch e {
        case .activity(let a): agentActivity(a)
        case .delta(let d): handleDelta(d)
        case .reply(let t, let failed): agentFinished(t, failed: failed)
        }
    }

    /// Stop the agent and forget any buffered or speculative output.
    func cancelAgent() {
        agent.cancel()
        agentToken.set(agentToken.get() + 1)       // after cancel(): see AgentSession.emit, nothing of the old turn can read the new token
        turnLive = false; turnSeq += 1
        spec = nil; holdingAgent = false; held = []
    }

    /// `keepHold`: the user is already talking again, so this turn's output starts out held.
    func askAgent(_ prompt: String, keepHold: Bool = false) {
        let hold = keepHold && holdingAgent
        cancelAgent()
        turnLive = true
        if hold { holdingAgent = true }
        var prompt = prompt
        if let ctx = MemoryHook.takeRoll(state.chat.current) { agent.sessionID = nil; state.chat.setSession(nil); prompt = ctx + "\n\n" + prompt }   // TANDEM_MEMORY=1: rolled-up chat
        agent.ask(prompt)
    }

    /// Show the output that was held back (the user's speech turned out not to be a message).
    func releaseHold() {
        guard holdingAgent, spec == nil else { return }
        holdingAgent = false
        let evs = held; held = []
        for e in evs { deliver(e) }
    }

    func tl(_ s: String) {
        let ref = simClock ?? speechEndAt
        let ms = ref.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0
        let line = String(format: "turn[%+5d ms]: %@", ms, s)
        EventLog.write(line)
        if simClock != nil { print(line); fflush(stdout) }
    }

    // MARK: speculative start

    /// A short pause (~0.26 s of quiet) after words that look finished: start the answer now, silently. If the user then
    /// keeps talking it is cancelled; if the final text means the same, the running turn is adopted.
    func pauseHeard(_ raw: String, _ a: Turn.Assessment) {
        guard mode.get() == .listening, !finishing else { return }
        tl("pause heard: \(a.kind.rawValue) (\(a.reason)) \"\(raw.prefix(60))\"")
        guard speculationEnabled, spec == nil, !specTried, a.kind == .complete else { return }
        guard !holdingAgent, agentDone else { return }     // a turn is being worked on underneath: speculating would kill it
        let text = Self.stripWakePhrase(raw, trusted: listeningAfterWake || PhraseMatcher.containsPhrase(raw))
        guard Turn.words(text).count >= 3, Turn.intent(text) == .none, !Turn.looksLikeConfirmation(text) else { return }
        if VoiceRouter.enabled, NavParser.looksLikeCommand(text, chats: routeChats()) || brain.expectsAnswer() { return }   // routed first, never speculated on
        let phraseEvidence = summoned || bargedIn || PhraseMatcher.containsPhrase(raw) || PhraseMatcher.hasGreetingLead(raw)
        if !(phraseEvidence || Directedness.quick(text) == .directed) {
            // mid-conversation and unclear whether it is meant for Tandem: ask the judge now, in parallel with the speculative
            // start, so the verdict is usually in by the time the turn ends (its answer decides whether the speculation is kept)
            guard Directedness.quick(text) == .unsure, let last = state.chat.messages.last(where: { $0.role == .assistant }),
                  Date().timeIntervalSince(last.date) < 90 else { return }
            let age = Date().timeIntervalSince(last.date), lastText = last.text
            earlyJudge = (text, Task { await DirectednessJudge.ask(text: text, lastReply: lastText, age: age) })
            tl("judge started in parallel")
        }
        specTried = true
        turnTrace.reset()
        turnChatID = state.chat.current.id
        agent.shotsDir = state.chat.shotsDir()
        // the fast layer's draft (and a spoken draft sentence, played at the end of the turn if the speculation is adopted)
        let snap = prefire.peek(finalText: text)
        specSnapshot = (speakReplies && voice.ready) ? snap : PrefireSnapshot(choice: nil, draft: snap.draft, draftWords: snap.draftWords, ack: nil)
        let plan = specSnapshot?.choice == nil && !bargedIn ? interject.plan(for: text, draft: snap.draft, ack: snap.ack) : nil
        let msg = PromptLibrary.turnMessage(finalText: text, draft: snap.draft, draftWords: snap.draftWords,
                                            spoken: specSnapshot?.choice?.text, interjection: plan?.text)
        if msg != text { tl("agent message: " + msg.replacingOccurrences(of: "\n", with: " | ")) }
        askAgent(pendingUnheardNote.isEmpty ? msg : msg + "\n\n" + pendingUnheardNote)
        holdingAgent = true; held = []
        prefire.pause()                 // the real answer is on its way: no new checkpoints (answers in flight still land)
        spec = Spec(text: text, startedAt: Date())
        tl("speculative start on \"\(text.prefix(60))\"")
    }

    func discardSpec(_ why: String) {
        guard spec != nil else { return }
        cancelAgent()
        turnTrace.reset()
        tl("speculation cancelled: \(why)")
    }

    /// The user began talking again after a pause.
    func userResumed() {
        guard mode.get() == .listening else { return }
        tl("user resumed talking")
        discardSpec("user kept talking")
        prefire.resume()                // checkpoints continue on the longer utterance
    }

    // MARK: wake flow

    func handleWake(_ d: WakeEngine.Detection) {
        guard mode.get() == .idle else { return }
        guard d.accepted else {
            ignoredCount += 1
            setStatus("Ignored a wake that did not sound like you (\(ignoredCount))")
            return
        }
        NotificationCenter.default.post(name: .tandemSetupWake, object: nil)   // the setup flow's final test listens
        if state.phase == .hidden { interruptAnswer() }      // closed over running work: file it in its own chat before a new one starts
        beginConversationIfNeeded()
        judgeGeneration += 1
        listeningAfterWake = !d.followUp
        specTried = false
        userSaidAt = nil
        earlyJudge = nil
        firstTokenLogged = false; firstSpeakLogged = false
        bargedIn = false
        // the user spoke while the answer was still being worked out (with or without the wake phrase): keep working, but hold the
        // output until it is clear whether this is one more request, a correction, "stop", or just a remark (takeFollowUp)
        if !holdWork() {
            // an answer being spoken is interrupted
            let before = (phase: state.phase, reply: state.reply, query: state.query, activity: state.activity)
            let active = interruptAnswer().active
            bargedIn = active && !d.followUp
            followUpSnapshot = d.followUp && !active ? before : nil
        }
        dismissWork?.cancel()
        state.query = ""; state.reply = ""; state.activity = ""
        finishing = false
        wakeStartedAt = Date()
        lastTextAt = nil
        state.transcript = ""
        state.phase = .listening
        overlay.phaseChanged()
        if !d.followUp { NSSound(named: "Pop")?.play() }
        prefire.begin()
        backchannel.reset()
        mode.set(.listening)
        setStatus("Listening")
    }

    func apply(update: Transcriber.Update) {
        guard mode.get() == .listening, !finishing else { return }
        if !listeningAfterWake, PhraseMatcher.containsPhrase(update.text) { listeningAfterWake = true }
        let text = Self.stripWakePhrase(update.text, trusted: listeningAfterWake)
        if update.isFinal {
            speechEndAt = Date().addingTimeInterval(-Double(update.quietMs) / 1000)
            tl("final transcript \"\(text.prefix(60))\"")
            // speech picked up during the follow-up window that is not really a message (noise, a word, someone
            // else): ignore it quietly and let the conversation sit as it was
            if text.isEmpty {
                if !listeningAfterWake, Self.looksLikeJunk(text) { ignoreFollowUp(); return }
                giveUp(); return
            }
            routeUtterance(text, phraseEvidence: summoned || bargedIn || PhraseMatcher.containsPhrase(update.text) || PhraseMatcher.hasGreetingLead(update.text))
            return
        }
        if !text.isEmpty {
            if let s = spec, !Turn.sameRequest(s.text, text), !Turn.isEarlierReading(text, of: s.text) { discardSpec("transcript changed") }
            // a recognizer revision that only drops the last word would flicker: wait for the next update
            if !(state.transcript.count > text.count && state.transcript.lowercased().hasPrefix(text.lowercased())) { state.transcript = text }
            prefire.update(transcript: text)
            backchannel.heard(text)
        }
    }

    /// Only answer speech that is meant for Tandem. Explicitly saying "hey tandem" counts; otherwise the
    /// speech is checked: a quick local look first, then a short DeepSeek judgment if that cannot tell.
    func routeUtterance(_ text: String, phraseEvidence: Bool) {
        switch Turn.intent(text) {
        case .stop, .hold:
            handleStopIntent(Turn.intent(text), text); return
        case .resume where !resumeText.isEmpty && Date().timeIntervalSince(resumeAt) < 180:
            resumeSpeaking(text); return
        default: break
        }
        if VoiceRouter.enabled, brain.expectsAnswer(), ConfirmReply.parse(text) != .other { finish(text); return }   // the answer to a router check
        if phraseEvidence { finish(text); return }
        switch Directedness.quick(text) {
        case .directed: finish(text)
        case .notDirected: quitNotDirected(text, why: "looks like a fragment or chat")
        case .unsure:
            judgeGeneration += 1
            let gen = judgeGeneration
            mode.set(.idle)
            let last = state.chat.messages.last(where: { $0.role == .assistant })
            let age = last.map { Date().timeIntervalSince($0.date) }
            Task {
                let verdict: Bool?
                if let ej = self.earlyJudge, Turn.sameRequest(ej.text, text) { verdict = await ej.task.value }
                else { verdict = await DirectednessJudge.ask(text: text, lastReply: last?.text, age: age) }
                self.earlyJudge = nil
                self.tl("judge answered")
                guard gen == self.judgeGeneration, self.state.phase == .listening else { return }   // something newer happened
                let forTandem = verdict ?? Directedness.fallback(text)
                EventLog.write("judge: \(verdict.map { $0 ? "YES" : "NO" } ?? "unknown") for \"\(text.prefix(80))\"")
                if forTandem { self.finish(text) } else { self.quitNotDirected(text, why: "judged not addressed to me") }
            }
        }
    }

    /// Not meant for Tandem: close quietly, no answer, no "didn't catch that".
    func quitNotDirected(_ text: String, why: String) {
        EventLog.write("not for Tandem (\(why)): \(text.prefix(100))")
        judgeGeneration += 1
        discardSpec("not for Tandem")
        if holdingAgent || !agentDone, followUpSnapshot != nil { ignoreFollowUp(); return }   // an answer is still on its way: leave it alone
        finishing = true
        wake.endListening()
        closeOrContinue()
    }

    static func looksLikeJunk(_ text: String) -> Bool {
        let letters = text.filter { $0.isLetter }.count
        let words = text.split(separator: " ").count
        return letters < 6 || words < 2
    }

    func ignoreFollowUp() {
        EventLog.write("ignored speech during the follow-up window (not a message)")
        discardSpec("not a message")
        finishing = false
        wake.endListening()
        mode.set(.idle)                  // the microphone goes back to watching for the next reply
        summoned = false; state.typingReady = false
        restoreWork()
        releaseHold()
        // the user's own voice just spoke: the conversation is still alive, but a few remarks that are not messages in a row end it
        quietIgnores += 1
        if agentDone, voice.isSpeaking { return }             // the held answer is being spoken: its end opens the window
        if agentDone, quietIgnores <= 3 { turnSettled(hold: 12) }
        else { wake.setFollowUp(!voice.isSpeaking); scheduleDismiss(after: max(3, followUpDeadline.timeIntervalSinceNow)) }
    }

    static func stripWakePhrase(_ s: String, trusted: Bool = true) -> String { PhraseMatcher.stripLeadingPhrase(s, trusted: trusted) }

    func onTick() {
        let raw = latestLevel.get()
        let scaled = min(1, raw * 9)
        smoothLevel = smoothLevel * 0.7 + scaled * 0.3
        state.level = smoothLevel
        enrollment.model.level = smoothLevel

    }

    func finish(_ text: String) {
        guard !finishing else { return }
        finishing = true
        EventLog.write("heard: \(text)")
        quietIgnores = 0
        wake.endListening()
        wake.setFollowUp(true)       // while it thinks, "wait" or "stop" can still be said without the wake phrase
        mode.set(.idle)   // wake stays live so a new "hey tandem" can interrupt the agent
        let spoken = text.isEmpty ? state.transcript : text
        guard !spoken.isEmpty else { giveUp(); return }
        // a turn is still being worked on: this waits its turn, corrects it, or stops it
        if holdingAgent, spec == nil, takeFollowUp(spoken) { return }
        if VoiceRouter.enabled, routeBypass != spoken { routeThenFinish(spoken); return }
        routeBypass = nil
        state.transcript = ""
        state.query = spoken
        state.reply = ""
        recordUserMessage(spoken)
        // the speculative turn already has a head start: keep it if the final words mean what it was started on
        var adopt = false
        if let s = spec {
            if Turn.sameRequest(s.text, spoken) { adopt = true } else { discardSpec("final text differs: \"\(spoken.prefix(60))\"") }
        }
        // a draft sentence that can be SAID right now beats the speculation's ~0.1 s head start (the speculative agent was
        // not told about it, so it would repeat it): restart the turn with it
        if adopt, specSnapshot?.choice == nil, speakReplies, voice.ready, prefire.hasCandidate(finalText: spoken) {
            discardSpec("a draft sentence is ready to speak first"); adopt = false
        }
        beginTurn(keepTrace: adopt)
        state.chat.add(.user, spoken)
        state.activity = "Thinking"
        state.phase = .thinking
        overlay.phaseChanged()
        setStatus("Working on it")
        let note = pendingUnheardNote
        let wasBarged = bargedIn
        pendingUnheardNote = ""; bargedIn = false
        if adopt, let s = spec {
            if specSnapshot?.choice == nil, speakReplies, voice.ready, prefire.mayStillSpeak(finalText: spoken) {
                // a spoken draft for exactly these words is still on its way (it lands ~0.1-0.4 s after the end of the turn
                // for short questions): give it up to 0.6 s; the speculative agent keeps working (held) meanwhile
                tl("waiting for a draft sentence in flight")
                Task { [weak self] in
                    guard let self else { return }
                    let t0 = Date()
                    while Date().timeIntervalSince(t0) < 0.6, self.prefire.mayStillSpeak(finalText: spoken),
                          !self.prefire.hasReadyCandidate(finalText: spoken) { try? await Task.sleep(nanoseconds: 20_000_000) }
                    guard self.state.phase == .thinking, self.state.query == spoken, self.spec != nil else { return }
                    if self.prefire.hasReadyCandidate(finalText: spoken) {
                        self.discardSpec("a draft sentence is ready to speak first")
                        self.specSnapshot = nil
                        self.askFresh(spoken, note: note, wasBarged: wasBarged)
                    } else { self.adoptSpec(s) }
                }
                return
            }
            adoptSpec(s)
            return
        }
        specSnapshot = nil
        askFresh(spoken, note: note, wasBarged: wasBarged)
    }

    /// The speculative turn started at the pause becomes the turn (its held output is released).
    func adoptSpec(_ s: Spec) {
        prefire.cancel()
        spec = nil
        holdingAgent = false
        // the speculative agent was told about a spoken draft sentence: say it now, before its continuation
        if let choice = specSnapshot?.choice, speakReplies, voice.ready { speakDraftSentence(choice) }
        specSnapshot = nil
        let evs = held; held = []
        tl("speculative turn adopted (running for \(Int(Date().timeIntervalSince(s.startedAt) * 1000)) ms, \(evs.count) events already buffered)")
        for e in evs { deliver(e) }
        if replyText.isEmpty, !agentDone { scheduleFiller(headStart: Date().timeIntervalSince(s.startedAt)) }
    }

    /// Ask the agent now: with the spoken draft sentence (played first) if one fits, the draft idea, and the planned acknowledgement.
    func askFresh(_ spoken: String, note: String, wasBarged: Bool) {
        let seq = turnSeq
        Task { [weak self] in
            guard let self else { return }
            // a prefire written while the user was still talking, if one still fits what they finally said
            var choice = (self.speakReplies && self.voice.ready) ? await self.prefire.resolve(finalText: spoken) : nil
            let snap = self.prefire.peek(finalText: spoken)          // the draft idea (and its acknowledgement), used in every case
            guard self.turnSeq == seq else { return }                // superseded or stopped meanwhile
            if self.holdingAgent { choice = nil }                    // the user is already talking again: ask, but say nothing
            if let choice { self.speakDraftSentence(choice) }
            let plan = (choice == nil && !wasBarged) ? self.interject.plan(for: spoken, draft: snap.draft, ack: snap.ack) : nil
            let prompt = PromptLibrary.turnMessage(finalText: spoken, draft: snap.draft, draftWords: snap.draftWords,
                                                   spoken: choice?.text, interjection: plan?.text)
            if prompt != spoken { self.tl("agent message: " + prompt.replacingOccurrences(of: "\n", with: " | ")) }
            self.tl("agent asked")
            self.askAgent(note.isEmpty ? prompt : prompt + "\n\n" + note, keepHold: true)
            if choice == nil, !wasBarged { self.scheduleFiller() }  // a live acknowledgement if the answer is slow to start
        }
    }

    /// Play a draft sentence the fast layer rendered while the user talked; it is the first sentence of the reply.
    func speakDraftSentence(_ choice: PrefireChoice) {
        usedPrefire = true
        prefire.play(choice)                       // instant: the audio was already rendered
        fillerSpoken = true
        interject.cancel()
        replyText = choice.text + " "
        state.reply = choice.text
        state.phase = .replying
        overlay.phaseChanged()
        EventLog.write("prefire used: \"\(choice.text)\"")
        tl("draft sentence spoken: \"\(choice.text)\"")
    }

    // MARK: the agent's answer, spoken as it streams in

    /// The toolkit checks this to know the user really said yes after it asked.
    /// `time` is when it was SAID: a follow-up that waited in the queue is older than a question asked meanwhile, and the gates
    /// (tandem_tools.need_confirmation, safety.Gate) only accept a yes that is newer than their question.
    func recordUserMessage(_ text: String) {
        let saidAt = userSaidAt ?? Date()
        userSaidAt = nil
        var obj: [String: Any] = ["text": text, "time": saidAt.timeIntervalSince1970]
        if PersonalAgent.enabled { obj["seq"] = PersonalAgent.nextUserSeq() }   // lets the confirm gate see that no other turn came between ask and yes
        if let data = try? JSONSerialization.data(withJSONObject: obj) {
            try? data.write(to: Paths.support.appendingPathComponent("last_user.json"), options: .atomic)
        }
    }
}
