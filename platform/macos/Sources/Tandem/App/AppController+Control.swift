import SwiftUI
import AppKit
import AVFoundation

extension AppController {
    // MARK: control from the agent (pill, chat, voice)

    func handleControl(_ cmd: String, _ args: [String: Any]) async -> (ok: Bool, message: String) {
        func num(_ k: String, _ d: Double) -> Double { (args[k] as? Double) ?? (args[k] as? Int).map(Double.init) ?? d }
        switch cmd {
        case "pill.extend", "listen.extend":
            let s = num("seconds", 20)
            guard state.phase != .hidden || state.expand > 0.5 else { return (false, "The pill is not open.") }
            followUpDeadline = max(followUpDeadline, Date()).addingTimeInterval(s)
            scheduleDismiss(after: max(5, followUpDeadline.timeIntervalSinceNow))
            return (true, cmd == "pill.extend" ? "Pill stays open \(Int(s)) more seconds." : "Listening \(Int(s)) more seconds.")
        case "pill.close":
            dismiss(keepQueue: true); return (true, "Pill closed.")
        case "pill.show":
            let text = (args["text"] as? String) ?? ""
            guard !text.isEmpty else { return (false, "No text to show.") }
            agentDone = true
            state.query = ""; state.reply = text
            state.phase = .replying
            overlay.phaseChanged()
            followUpDeadline = Date().addingTimeInterval(num("seconds", 8))
            scheduleDismiss(after: num("seconds", 8))
            return (true, "Shown.")
        case "chat.open":
            let want = ((args["id"] as? String) ?? (args["title"] as? String) ?? (args["chat"] as? String) ?? (args["query"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !want.isEmpty else { overlay.openChat(); return (true, "Chat opened.") }
            guard let hit = state.chat.summary(matching: want), openChat(hit.id, fromAgent: true) else { return (false, "No chat matches '\(want)'.") }
            return (true, "Opened \u{201C}\(hit.title)\u{201D}.")
        case "chat.new":
            startNewChat(fromAgent: true); return (true, "Started a new chat.")
        case "chat.list":
            let rows = state.chat.chats.prefix(8).map { "\($0.title) (id \($0.id.uuidString.prefix(8).lowercased()), \(ChatListView.ago($0.updated)))" }
            return (true, rows.isEmpty ? "There are no earlier chats." : rows.joined(separator: "\n"))
        case "trace.open":
            guard let m = state.chat.messages.last(where: { $0.role == .assistant && !($0.trace?.isEmpty ?? true) }) else {
                return (false, "My last reply has no details to show.")
            }
            if state.phase == .hidden && state.expand < 0.5 { overlay.setExpanded(true); state.islandBase = 0 }
            state.showChats = false
            withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) { _ = state.expandedDetails.insert(m.id) }
            if state.expand < 0.5 { followUpDeadline = max(followUpDeadline, Date().addingTimeInterval(30)); scheduleDismiss(after: 30) }
            return (true, "Details are open.")
        case "chat.close": overlay.setExpanded(false); return (true, "Chat closed.")
        case "chat.clear": state.chat.clear(); state.islandBase = 0; agent.sessionID = nil; return (true, "This chat was cleared.")
        case "chat.search":
            let q = ((args["query"] as? String) ?? "").lowercased()
            let hits = state.chat.search(q, limit: 5).map { "\($0.chat): \($0.message.role.rawValue): \($0.message.text.prefix(120))" }
            return (true, hits.isEmpty ? "Nothing matches." : hits.joined(separator: "\n"))
        case "screen.capture":
            guard ScreenGrab.hasAccess() else {
                ScreenGrab.requestAccess()
                return (false, "Screen Recording is not allowed for Tandem yet. A permission prompt was shown: allow Tandem in System Settings, Privacy & Security, Screen & System Audio Recording, then try again.")
            }
            let dir = URL(fileURLWithPath: (args["dir"] as? String) ?? (NSHomeDirectory() + "/Library/Application Support/Tandem/shots-tmp"))
            do {
                let paths = try await ScreenGrab.captureAll(to: dir)
                return paths.isEmpty ? (false, "No display could be captured.") : (true, paths.joined(separator: "\n"))
            } catch { return (false, "Capture failed: \(error.localizedDescription)") }
        case "voice.stop": voice.cancel(); return (true, "Stopped talking.")
        case "voice.say":
            let text = (args["text"] as? String) ?? ""
            guard voice.ready, !text.isEmpty else { return (false, "The voice is not ready.") }
            voice.speak(text); return (true, "Speaking.")
        case "voice.speed":
            let v = num("value", 1.3)
            UserDefaults.standard.set(v, forKey: "ttsSpeed")
            for i in speedItems { i.state = abs(((i.representedObject as? Double) ?? 0) - v) < 0.01 ? .on : .off }
            voice.restart()
            return (true, String(format: "Speed set to %.2f.", v))
        default: return (false, "Unknown command \(cmd).")
        }
    }

    func scheduleDismiss(after seconds: Double) {
        dismissWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // do not close the pill while the user is in the middle of typing
            if self.state.inputActive || self.state.expand > 0.5 || self.state.showChats || ScreenshotPreview.shared.isOpen { self.scheduleDismiss(after: 5); return }
            if self.voice.isSpeaking || !self.agentDone { self.scheduleDismiss(after: 1); return }   // stays open while it is talking
            if self.startNextFollowUp(evenIfAsked: true) { return }       // the question went unanswered: on with what is waiting
            self.dismiss(keepQueue: self.turnLive)      // pill.show in mid-turn: the turn, and what waits for it, goes on
        }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// The command could not be made out. If there was a fair amount of sound, say so; if there was
    /// (almost) nothing, just close quietly.
    func giveUp() {
        // a typed question is already being answered: the listening window ending is not "nothing heard"
        if state.phase == .thinking || state.phase == .replying {
            wake.endListening(); mode.set(.idle)
            return
        }
        guard !finishing || state.phase != .notHeard else { return }
        finishing = true
        discardSpec("nothing was heard")
        if holdingAgent { finishing = false; ignoreFollowUp(); return }   // the earlier answer was still on its way: restore it, then let it through
        agentDone = true
        wake.endListening()
        mode.set(.idle)
        let stats = wake.lastStats
        if stats.seemsLikeSpeechOrNoise {
            EventLog.write("did not catch that: \(stats.speechChunks) speech chunks, \(stats.loudChunks) loud chunks")
            state.phase = .notHeard
            overlay.phaseChanged()
            if speakReplies, voice.ready { voice.phrase("catch") }
            lastSpokeAt = Date()
            scheduleDismiss(after: 2.5)
        } else {
            EventLog.write("heard almost nothing (\(stats.speechChunks) speech chunks): closing quietly")
            closeOrContinue()
        }
    }

    /// `keepQueue`: the agent closed the pill in the middle of a turn; what the user asked for next still stands.
    func dismiss(keepQueue: Bool = false) {
        if !keepQueue { followUps.clear() }
        followUpSnapshot = nil; state.notice = nil
        wake.endListening()             // a session left open would keep the microphone from hearing the next wake phrase
        discardSpec("pill closed")
        releaseHold()
        prefire.cancel()
        summoned = false
        state.typingReady = false
        fillerWork?.cancel()
        voice.cancel()
        spoken.reset()
        wake.setFollowUp(false)
        state.typed = ""; state.inputFocused = false
        state.phase = .hidden
        overlay.phaseChanged()
        state.transcript = ""; state.query = ""; state.reply = ""; state.activity = ""
        mode.set(.idle)
        setStatus(wake.hasProfile ? "Listening for \u{201C}hey tandem\u{201D}" : "Listening (not tuned to you yet)")
    }

    // MARK: background tasks started through the toolkit

    func checkFinishedJobs() {
        let jobs = Paths.support.appendingPathComponent("jobs")
        guard let dirs = try? FileManager.default.contentsOfDirectory(at: jobs, includingPropertiesForKeys: nil) else { return }
        var announced = Set(UserDefaults.standard.stringArray(forKey: "announcedJobs") ?? [])
        for d in dirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let id = d.lastPathComponent
            guard !announced.contains(id), FileManager.default.fileExists(atPath: d.appendingPathComponent("done.json").path) else { continue }
            // wait until nothing else is going on, so it never talks over a conversation
            guard state.phase == .hidden, mode.get() == .idle, !voice.isSpeaking else { return }
            let meta = (try? JSONSerialization.jsonObject(with: Data(contentsOf: d.appendingPathComponent("meta.json")))) as? [String: Any]
            let done = (try? JSONSerialization.jsonObject(with: Data(contentsOf: d.appendingPathComponent("done.json")))) as? [String: Any]
            let project = meta?["project"] as? String ?? "a project"
            let ok = ((done?["exit"] as? Int) ?? 1) == 0
            let summary = (done?["summary"] as? String) ?? ""
            announced.insert(id); UserDefaults.standard.set(Array(announced), forKey: "announcedJobs")
            let line = ok ? "Your task in \(project) is done." : "Your task in \(project) stopped with a problem."
            EventLog.write("job finished: \(id) (\(project)) ok=\(ok)")
            beginConversationIfNeeded()
            state.chat.add(.assistant, line + (summary.isEmpty ? "" : " " + summary))
            agentDone = true
            replyText = line; replySaved = true
            state.query = ""; state.reply = line + (summary.isEmpty ? "" : "\n" + String(summary.prefix(240)))
            state.phase = .replying
            overlay.phaseChanged()
            if speakReplies, voice.ready { voice.speak(line) }
            openFollowUpWindow(hold: 20)
            return
        }
    }
}
