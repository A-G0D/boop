import SwiftUI
import AppKit
import AVFoundation

extension AppController {
    // MARK: menu

    static let voices: [(String, String)] = [
        ("Heart (Kokoro)", "kokoro:af_heart"), ("Bella (Kokoro)", "kokoro:af_bella"), ("Michael (Kokoro)", "kokoro:am_michael"),
        ("Emma, British (Kokoro)", "kokoro:bf_emma"), ("Aiden, natural (Qwen3)", "flow:aiden"), ("Ryan (Qwen3)", "qwen:ryan"), ("Serena (Qwen3)", "qwen:serena"),
        ("Aiden (Qwen3)", "qwen:aiden"), ("Vivian (Qwen3)", "qwen:vivian"), ("My voice (cloned)", "clone"),
    ]

    func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = Self.menuIcon()
        let menu = NSMenu()
        statusMenuItem = NSMenuItem(title: "Starting", action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)
        menu.addItem(.separator())
        menu.addItem(item("Enroll my voice\u{2026}", #selector(enroll)))
        if SetupFlow.enabled { menu.addItem(item("Model packs\u{2026}", #selector(openModelPacks))) }
        lockItem = item("Only my voice", #selector(toggleLock))
        lockItem.state = .on
        menu.addItem(lockItem)
        speakItem = item("Speak replies", #selector(toggleSpeak))
        speakItem.state = speakReplies ? .on : .off
        menu.addItem(speakItem)
        let voiceMenu = NSMenu()
        let currentVoice = UserDefaults.standard.string(forKey: "ttsVoice") ?? "kokoro:af_heart"
        for (title, id) in Self.voices {
            let i = item(title, #selector(pickVoice(_:)))
            i.representedObject = id
            i.state = id == currentVoice ? .on : .off
            voiceMenu.addItem(i); voiceItems.append(i)
        }
        voiceMenu.addItem(.separator())                     // text-streaming voices (Kyutai DSM, .venv-kyutai)
        for (title, id) in VoiceStream.kyutaiVoices {
            let i = item(title, #selector(pickVoice(_:)))
            i.representedObject = id
            i.state = id == currentVoice ? .on : .off
            voiceMenu.addItem(i); voiceItems.append(i)
        }
        let voiceStatus = NSMenuItem(title: voice.status.isEmpty ? "Streaming voice: off" : voice.status, action: nil, keyEquivalent: "")
        voiceStatus.isEnabled = false
        voiceMenu.addItem(voiceStatus)
        voice.onStatus = { [weak voiceStatus] s in voiceStatus?.title = s.isEmpty ? "Streaming voice: off" : s }
        let voiceParent = NSMenuItem(title: "Voice", action: nil, keyEquivalent: ""); voiceParent.submenu = voiceMenu
        menu.addItem(voiceParent)
        let speedMenu = NSMenu()
        let currentSpeed = UserDefaults.standard.object(forKey: "ttsSpeed") as? Double ?? 1.5
        for (title, v) in [("Natural", 1.0), ("Quick", 1.25), ("Fast", 1.5), ("Faster", 1.65)] {
            let i = item(title, #selector(pickSpeed(_:)))
            i.representedObject = v
            i.state = abs(v - currentSpeed) < 0.01 ? .on : .off
            speedMenu.addItem(i); speedItems.append(i)
        }
        let speedParent = NSMenuItem(title: "Voice speed", action: nil, keyEquivalent: ""); speedParent.submenu = speedMenu
        menu.addItem(speedParent)
        let leadMenu = NSMenu()
        let currentLead = LeadEngine.current
        for (title, id) in [("DeepSeek", "deepseek"), ("Claude Haiku", "haiku"), ("Local model (this Mac only)", LeadEngine.local)] {
            let i = item(title, #selector(pickLead(_:)))
            i.representedObject = id
            i.state = id == currentLead ? .on : .off
            leadMenu.addItem(i); leadItems.append(i)
        }
        let leadParent = NSMenuItem(title: "Answers from", action: nil, keyEquivalent: ""); leadParent.submenu = leadMenu
        menu.addItem(leadParent)
        chatsMenu = NSMenu()
        chatsParent = NSMenuItem(title: "Chats", action: nil, keyEquivalent: ""); chatsParent.submenu = chatsMenu
        menu.addItem(chatsParent)
        menu.addItem(item("Chat history\u{2026}", #selector(openChatWindow)))
        menu.addItem(item("Show the overlay", #selector(demo)))
        menu.addItem(.separator())
        loginItem = item("Launch at login", #selector(toggleLogin))
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(item("Quit Tandem", #selector(quit)))
        menu.delegate = self
        statusMenu = menu
        // left click shows the menu; right click (or control-click) opens the pill
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusClicked(_:))
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = self
        return i
    }

    func setStatus(_ s: String) {
        state.statusLine = s
        statusMenuItem?.title = s
    }

    @objc func statusClicked(_ sender: Any?) {
        let e = NSApp.currentEvent
        if e?.type == .rightMouseUp || (e?.modifierFlags.contains(.control) ?? false) {
            summonPill()
        } else {
            statusItem.menu = statusMenu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        }
    }

    /// Open the pill by hand: listening for a spoken message, with the box ready for typing.
    func summonPill() {
        EventLog.write("pill opened from the menu bar")
        if state.phase == .hidden { interruptAnswer() }      // as in handleWake
        beginConversationIfNeeded()
        judgeGeneration += 1
        bargedIn = false; userSaidAt = nil
        // running work goes on underneath; an answer being spoken stops
        if !holdWork() { interruptAnswer(); followUpSnapshot = nil }
        dismissWork?.cancel()
        specTried = false; earlyJudge = nil
        wake.setFollowUp(false)
        state.query = ""; state.reply = ""; state.activity = ""; state.transcript = ""
        finishing = false
        listeningAfterWake = false
        summoned = true
        wakeStartedAt = Date()
        state.typingReady = true
        state.phase = .listening
        overlay.phaseChanged()
        state.focusRequest += 1
        overlay.grabKeyboardForSummon()
        prefire.begin()
        mode.set(.listening)
        wake.beginManualListening()
        NSSound(named: "Pop")?.play()
        setStatus("Listening")
    }

    @objc func enroll() { enrollment.show() }
    @objc func openModelPacks() { SetupFlow.openModelPacks() }
    @objc func openChatWindow() { overlay.openChat() }
    @objc func newChatMenu() { startNewChat() }
    @objc func openChatMenu(_ sender: NSMenuItem) {
        if let s = sender.representedObject as? String, let id = UUID(uuidString: s) { openChat(id) }
    }
    func refreshChatsMenu() {
        chatsMenu.removeAllItems()
        chatsMenu.addItem(item("New chat", #selector(newChatMenu)))
        let recent = state.chat.chats.prefix(8)
        if !recent.isEmpty { chatsMenu.addItem(.separator()) }
        for c in recent {
            let i = item(c.title, #selector(openChatMenu(_:)))
            i.representedObject = c.id.uuidString
            i.state = c.id == state.chat.current.id ? .on : .off
            chatsMenu.addItem(i)
        }
    }
    @objc func pickVoice(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        UserDefaults.standard.set(id, forKey: "ttsVoice")
        for i in voiceItems { i.state = (i.representedObject as? String) == id ? .on : .off }
        pendingVoiceSample = true
        voice.restart()
    }
    @objc func pickSpeed(_ sender: NSMenuItem) {
        guard let v = sender.representedObject as? Double else { return }
        UserDefaults.standard.set(v, forKey: "ttsSpeed")
        for i in speedItems { i.state = ((i.representedObject as? Double) ?? 0) == v ? .on : .off }
        pendingVoiceSample = true
        voice.restart()
    }
    @objc func pickLead(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        guard !LeadEngine.forcedLocal else { setStatus("Started with TANDEM_LEAD=local: answers stay on this Mac"); return }
        // nothing of the old model keeps running: its turn, its warm process, and what was waiting for it
        if !agentDone || holdingAgent { followUps.clear(); interruptAnswer(); dismiss() }
        UserDefaults.standard.set(id, forKey: "leadEngine")
        LeadEngine.applyEnvironment()
        for i in leadItems { i.state = (i.representedObject as? String) == id ? .on : .off }
        legacyAgent.shutdown()
        legacyAgent.resetSession()
        if VoiceRouter.enabled {
            agentPool.shutdownAll()                              // every chat's warm process was started for the old model
            routerHelper.stop(); routerHelper.start()            // it inherited the old choice
        }
        if LeadEngine.isLocal { prefire.cancel(); prefire.stop() } else { prefire.start() }
        state.chat.setSession(nil)
    }
    @objc func demo() { runDemo() }
    @objc func quit() { legacyAgent.shutdown(); if VoiceRouter.enabled { agentPool.shutdownAll(); routerHelper.stop() }; NSApp.terminate(nil) }
    @objc func toggleLock() {
        wake.speakerLock.toggle()
        lockItem.state = wake.speakerLock ? .on : .off
    }
    @objc func toggleSpeak() {
        speakReplies.toggle()
        UserDefaults.standard.set(speakReplies, forKey: "speakReplies")
        speakItem.state = speakReplies ? .on : .off
    }
    @objc func toggleLogin() {
        if let err = LoginItem.set(!LoginItem.isEnabled) { setStatus("Login item: \(err)") }
        loginItem.state = LoginItem.isEnabled ? .on : .off
    }

    static func menuIcon() -> NSImage {
        let img = NSImage(size: NSSize(width: 20, height: 18), flipped: false) { _ in
            NSColor.black.setFill(); NSColor.black.setStroke()
            let body = NSBezierPath(roundedRect: NSRect(x: 2.5, y: 1.5, width: 15, height: 11.5), xRadius: 5.2, yRadius: 5.2)
            body.lineWidth = 1.6; body.stroke()
            for x in [5.0, 12.2] {
                NSBezierPath(roundedRect: NSRect(x: x, y: 12.0, width: 2.8, height: 4.6), xRadius: 1.4, yRadius: 1.4).fill()
            }
            for x in [6.2, 11.8] { NSBezierPath(ovalIn: NSRect(x: x, y: 6.0, width: 2.0, height: 2.8)).fill() }
            return true
        }
        img.isTemplate = true
        return img
    }
}
