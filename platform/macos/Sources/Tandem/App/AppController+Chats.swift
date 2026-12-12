import SwiftUI
import AppKit
import AVFoundation

extension AppController {
    // MARK: voice router (flag voiceRouter, default off)

    /// The open chats as the router sees them (the active chat only when it has messages; an empty one is "new").
    func routeChats() -> [RouteChat] {
        guard VoiceRouter.enabled else { return [] }
        briefs.refresh(state.chat.current)
        return state.chat.chats.map { RouteChat(id: $0.id, title: $0.title, summary: briefs.text(for: $0), updated: $0.updated) }
    }

    /// Decide where `spoken` goes, then carry on with finish() (or speak a check / handle a navigation command instead).
    func routeThenFinish(_ spoken: String) {
        let chats = routeChats()
        let cur: UUID? = state.chat.current.messages.isEmpty ? nil : state.chat.current.id
        let recent = Array(state.chat.current.messages.suffix(3))
        let t0 = Date(), seq = turnSeq, gen = judgeGeneration
        Task { [weak self] in
            guard let self else { return }
            let nav = NavParser.looksLikeCommand(spoken, chats: chats)
            let probs: RouteProbs? = (nav || chats.isEmpty) ? nil : await self.routerHelper.route(spoken, recent: recent, chats: chats, current: cur)
            guard self.turnSeq == seq, self.judgeGeneration == gen else { self.tl("router answer dropped: something newer happened"); return }
            if self.routerHelper.ready { self.brain.thr = self.routerHelper.thresholds }
            let out = self.brain.plan(spoken, chats: chats, current: cur, probs: probs)
            self.tl("router: \(out) in \(Int(Date().timeIntervalSince(t0) * 1000)) ms (\(probs == nil ? "lexical" : "model"))")
            EventLog.write("router: \"\(spoken.prefix(60))\" -> \(out)")
            self.applyRoute(out, spoken: spoken)
        }
    }

    func applyRoute(_ out: RouteOutcome, spoken: String) {
        switch out {
        case .run(let target, let text, let note):
            if case .chat(let id) = target, id == state.chat.current.id {} else { discardSpec("routed to another chat"); routeSwitch(target) }
            state.routeNote = note
            routeBypass = text
            finishing = false
            finish(text)
        case .ask(let line):
            discardSpec("router check"); speakRouterLine(line)
        case .recap(let id, let line):
            discardSpec("router recap"); routeSwitch(.chat(id)); speakRouterLine(line)
        case .navigate(let target, let line):
            discardSpec("router navigation"); routeSwitch(target); speakRouterLine(line)
        case .say(let line):
            discardSpec("router"); speakRouterLine(line)
        }
    }

    /// Move the pill to another chat for a routed turn. The old chat's agent keeps its warm process (only its running turn is stopped).
    func routeSwitch(_ target: RouteTarget) {
        cancelAgent()                                  // the old chat's running turn, if any (cancelAgent resolves the agent before the switch)
        switch target {
        case .chat(let id): _ = state.chat.open(id)
        case .new: state.chat.newChat()
        }
        EventLog.write("router: now in \"\(state.chat.current.title)\"")
        lifecycle.opened()
        state.showChats = false
        state.islandBase = state.chat.messages.count
        state.routeNote = nil
    }

    /// Say a short line from the router (a check, a recap, "switched to X") without involving the agent; it is not added to the chat.
    func speakRouterLine(_ line: String) {
        judgeGeneration += 1
        wake.endListening()
        mode.set(.idle)
        agentDone = true; replySaved = false
        dismissWork?.cancel()
        state.transcript = ""; state.query = ""; state.activity = ""
        state.unheardNote = nil
        replyText = line
        state.reply = line
        state.replyIsLive = false
        state.phase = .replying
        overlay.phaseChanged()
        if speakReplies, voice.ready { voice.speak(SpeechChunker.speakable(line)) }
        finishing = false
        if !(speakReplies && voice.ready) { turnSettled(hold: 20) }
    }

    /// After an assistant reply: confirmation bookkeeping and the periodic summary upgrade for the active chat.
    func routeAfterReply(_ reply: String) {
        guard VoiceRouter.enabled else { return }
        let chat = state.chat.current
        brain.noteAssistantReply(chat: chat.id, text: reply)
        if briefs.refresh(chat), routerHelper.ready {
            let prev = briefs.entries[chat.id]?.text ?? ""
            Task { [weak self] in
                guard let self, let s = await self.routerHelper.brief(title: chat.title, prev: prev, turns: chat.messages, chat: chat.id) else { return }
                self.briefs.setLLM(s, for: chat)
            }
        }
    }

    // MARK: chats

    /// A conversation that starts after the pill had fully dismissed is a new chat (fresh agent session); follow-ups continue it.
    func beginConversationIfNeeded() {
        agent.prewarm()      // the agent process starts while the user is still talking
        voice.warm()
        if VoiceRouter.enabled { lifecycle.opened(); return }      // one continuous session: the router decides which chat a turn joins
        guard lifecycle.begin() else { return }
        state.chat.newChat()
        agent.sessionID = state.chat.sessionID
        state.islandBase = 0
        state.showChats = false
    }

    /// Switch what the pill shows to the current chat. `fromAgent`: the agent itself asked, so its running turn must not be cut off.
    func chatSwitched(fromAgent: Bool) {
        if !fromAgent {
            followUps.clear(); followUpSnapshot = nil      // they were meant for the conversation the user just left
            cancelAgent(); voice.cancel(); dismissWork?.cancel()
            fillerWork?.cancel(); quickFillerWork?.cancel(); interject.cancel()
            agentDone = true; replyText = ""; spoken.reset()
            state.replyIsLive = false; state.query = ""; state.reply = ""; state.activity = ""
        }
        agent.sessionID = state.chat.sessionID
        lifecycle.opened()
        state.showChats = false
        if state.phase == .hidden {
            overlay.setExpanded(true)
        } else if !fromAgent, state.phase == .thinking || state.phase == .replying {
            state.phase = .replying; overlay.phaseChanged()
            openFollowUpWindow(hold: 30)
        }
        state.islandBase = 0
    }

    @discardableResult
    func openChat(_ id: UUID, fromAgent: Bool = false) -> Bool {
        let leaving = agent                          // with the router on every chat has its own: cancel the one being left, not the new one
        guard state.chat.open(id) else { return false }
        if !fromAgent { leaving.cancel() }
        if VoiceRouter.enabled, !fromAgent { brain.userClicked(id) }      // a click overrides the route for the next turn
        EventLog.write("chat opened: \(state.chat.current.title)")
        chatSwitched(fromAgent: fromAgent)
        return true
    }

    func startNewChat(fromAgent: Bool = false) {
        if !fromAgent { agent.cancel() }
        state.chat.newChat()
        if VoiceRouter.enabled, !fromAgent { brain.userClicked(state.chat.current.id) }
        EventLog.write("new chat")
        chatSwitched(fromAgent: fromAgent)
    }

    func beginTurn(keepTrace: Bool = false) {
        usedPrefire = false
        interject.resetTurn()
        beginConversationIfNeeded()
        if !keepTrace { turnTrace.reset() }
        turnChatID = state.chat.current.id
        agent.shotsDir = state.chat.shotsDir()
        resumeText = ""
        firstTokenLogged = false; firstSpeakLogged = false
        state.showChats = false
        summoned = false
        state.unheardNote = nil
        state.voiceOnly = false; state.hasNotes = false
        state.typingReady = false
        if !agentDone, !replyText.isEmpty { state.chat.add(.assistant, SpeechChunker.speakable(replyText) + " \u{2026}") }   // interrupted reply
        state.replyIsLive = true
        replyText = ""
        spoken.reset()
        spoken.streaming = voice.isStreamingEngine     // text-streaming voice: deltas go straight to voice.feed
        fillerSpoken = false
        agentDone = false
        turnLive = true; turnSeq += 1; turnStartedAt = Date()
        replySaved = false; ackPlaying = false; followUpSnapshot = nil
        state.notice = nil
        voice.cancel()
        // A filler is only for answers that are going to take a while. A tool call is the sign of that (see
        // agentActivity); this is the backstop for a model that is simply slow to start.
        fillerWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.replyText.isEmpty, !self.agentDone, self.speakReplies, self.voice.ready,
                  self.mode.get() != .listening, !self.holdingAgent else { return }      // never over the user
            EventLog.write("filler: still")
            self.voice.phrase("still")
        }
        fillerWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 6.0, execute: w)
    }

    /// The answer gets `interject.gate` (~250 ms) to start; if it has not, a live acknowledgement fitted to what the user
    /// said is played (LiveInterjection). With interjections off (UserDefaults `interjections` = false) the old fixed
    /// cached phrases are used after 0.35 s.
    func scheduleFiller(headStart: TimeInterval = 0) {
        quickFillerWork?.cancel()
        if interject.enabled {
            guard speakReplies, voice.ready, !usedPrefire else { return }
            interject.arm(answerStarted: { [weak self] in
                guard let s = self else { return true }
                return !s.replyText.isEmpty || s.agentDone || s.usedPrefire
            }, blocked: { [weak self] in
                guard let s = self else { return true }
                return s.mode.get() == .listening || s.state.phase == .listening || s.state.phase == .hidden
            }, headStart: headStart)
            return
        }
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.replyText.isEmpty, !self.agentDone, !self.holdingAgent else { return }
            if Double.random(in: 0...1) < 0.85 { self.sayFiller() }
        }
        quickFillerWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: w)
    }

    /// One of the saved filler phrases, never the same one twice in a row.
    func sayFiller(_ forced: String? = nil) {
        guard speakReplies, voice.ready, !fillerSpoken, replyText.isEmpty else { return }
        let options = ["checking", "checking", "checking", "moment", "let_me_see", "looking"].filter { $0 != lastFiller }
        let key = forced ?? options.randomElement()!
        lastFiller = key
        fillerSpoken = true
        EventLog.write("filler: \(key)")
        voice.phrase(key)
    }

    func agentActivity(_ label: String) {
        state.activity = label
        // a tool call means this will take a moment: say so right away (not when a prefire already spoke)
        guard label != "Thinking", !usedPrefire else { return }
        if interject.enabled {
            if speakReplies, replyText.isEmpty { interject.fireNow(label: label, blocked: mode.get() == .listening) }
        } else { sayFiller(label.lowercased().contains("screen") ? "looking" : nil) }
    }

    func handleDelta(_ d: String) {
        if d == "\u{0001}" {                 // a new assistant message starts
            if !replyText.isEmpty, !replyText.hasSuffix(" ") { replyText += " " }
            return
        }
        fillerWork?.cancel()
        if !firstTokenLogged { firstTokenLogged = true; tl("first agent token"); interject.cancel(); cueTimer.reset() }
        // the model marks what is only for the screen (<show>), only for the voice (<say>), or neither (<hidden>)
        let r = spoken.feed(d)
        replyText += r.display
        state.reply = Self.displayClean(replyText)
        if state.phase != .replying {
            state.phase = .replying
            overlay.phaseChanged()
            wake.setFollowUp(!(speakReplies && voice.ready))     // a silent answer cannot be mistaken for the user: keep listening
            dismissWork?.cancel()
        }
        if !r.speak.isEmpty { ackPlaying = false }               // from here on the voice is the answer
        if !r.speak.isEmpty, !firstSpeakLogged { firstSpeakLogged = true; tl("first speech piece handed to the voice") }
        if speakReplies, voice.ready { for piece in r.speak { if spoken.streaming { voice.feed(piece) } else { voice.speak(piece) } } }
        channelSide(r)
    }

    /// Screen text: the model's markdown, rendered rich by RichText (formatting is never stripped here).
    static func displayClean(_ t: String) -> String {
        t.trimmingCharacters(in: .whitespacesAndNewlines)
    }


    /// Output channels (call after the pieces went to the voice): voice-only text and notes go to the trace Details.
    func channelSide(_ r: SpokenOut) {
        turnTrace.addSpoken(r.spokenOnly)
        turnTrace.addNote(r.notes)
        if !r.spokenOnly.isEmpty { state.voiceOnly = true }
        if !r.notes.isEmpty { state.hasNotes = true }
        let voiced = speakReplies && voice.ready
        if voiced { cueTimer.handed(r.speak) }
        if !r.cues.isEmpty { cueTimer.add(r.cues, silent: !voiced) }
    }

    func agentFinished(_ text: String, failed: Bool = false) {
        agentDone = true; turnLive = false; ackPlaying = false
        fillerWork?.cancel(); quickFillerWork?.cancel(); interject.cancel()
        let clean = SpeechChunker.speakable(text)
        EventLog.write("reply: \(clean)")
        if replyText.isEmpty {                 // no streamed text arrived: show and speak the final answer
            var whole = SpokenStream(); whole.streaming = voice.isStreamingEngine
            let a = whole.feed(text), b = whole.flush()
            replyText = a.display + b.display
            state.reply = Self.displayClean(replyText)
            state.phase = .replying
            overlay.phaseChanged()
            if speakReplies, voice.ready { for piece in a.speak + b.speak { if whole.streaming { voice.feed(piece) } else { voice.speak(piece) } } }
            if whole.streaming { voice.endStream() }
            cueTimer.reset(); channelSide(a); channelSide(b)
        } else {
            let rest = spoken.flush()
            replyText += rest.display
            state.reply = Self.displayClean(replyText)
            if speakReplies, voice.ready { for piece in rest.speak { if spoken.streaming { voice.feed(piece) } else { voice.speak(piece) } } }
            if spoken.streaming { voice.endStream() }
            channelSide(rest)
        }
        state.chat.add(.assistant, Self.displayClean(replyText), trace: turnTrace.trace)
        replySaved = true
        routeAfterReply(replyText)
        prefire.noteReply(Self.displayClean(replyText))
        state.replyIsLive = false
        agentFailed = failed
        if !voice.isSpeaking { turnSettled(hold: failed ? 6 : 20) }        // last: this may start the next turn
    }

    /// The conversation stays open for 5 seconds (and as long as Tandem is talking).
    func openFollowUpWindow(hold: Double = 20) {
        if mode.get() != .listening { wake.setFollowUp(true) }      // never tear down a listening session in progress
        followUpDeadline = Date().addingTimeInterval(hold)
        scheduleDismiss(after: hold)
    }

    func speakingChanged(_ speaking: Bool) {
        state.speaking = speaking
        if !speaking { state.speakLevel = 0 }
        wake.setBargeIn(speaking)           // the user talking over Tandem stops it
        if speaking {
            wake.setFollowUp(false)             // do not mistake Tandem's own voice for the user
            dismissWork?.cancel()
        } else {
            lastSpokeAt = Date()
            guard !voice.isSpeaking else { return }        // speech started again before this event arrived: its own end will follow
            ackPlaying = false
            if agentDone, state.phase == .replying { turnSettled(hold: agentFailed ? 6 : 20) }
            // a filler or the first words ended and the agent is still working: "wait" or a follow-up can be said again
            else if !agentDone, state.phase == .thinking || state.phase == .replying, mode.get() == .idle { wake.setFollowUp(true) }
        }
    }

    /// A message typed into the box under the reply.
    func submitTyped(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { if raw.isEmpty, agentDone { dismiss() }; return }      // Enter on an empty box never ends running work
        EventLog.write("typed: \(text)")
        wake.endListening(); mode.set(.idle)       // typing replaces the listening window
        judgeGeneration += 1; userSaidAt = nil
        if holdingAgent || workIsSilent, spec == nil {
            state.typed = ""
            if takeFollowUp(text) { return }
        }
        interruptAnswer()
        let note = pendingUnheardNote
        pendingUnheardNote = ""; bargedIn = false
        dismissWork?.cancel()
        wake.setFollowUp(false)
        recordUserMessage(text)
        beginTurn()
        state.chat.add(.user, text)
        state.typed = ""
        state.query = text
        state.reply = ""
        state.activity = "Thinking"
        state.phase = .thinking
        overlay.phaseChanged()
        let plan = interject.plan(for: text, draft: nil, ack: nil)
        let msg = PromptLibrary.turnMessage(finalText: text, draft: nil, draftWords: 0, spoken: nil, interjection: plan?.text)
        askAgent(note.isEmpty ? msg : msg + "\n\n" + note)
        scheduleFiller()
    }
}
