import AppKit
import SwiftUI

/// `Tandem --no-audio --chats-demo`: three sample chats built from fake data in a temp support folder (TANDEM_SUPPORT_DIR),
/// then the pill with Details collapsed, expanded, the chat list and the screenshot preview. Never touches the real chats folder.
/// Env: CHATS_SHOTS=<dir> saves screenshots (chats_*.png). Exits by itself after about 20 s and removes its temp folder.
@MainActor
enum ChatsDemo {
    static var tmp: URL?
    static let ui3 = ProcessInfo.processInfo.environment["UI3_DEMO"] != nil   // scroll-to-expand / sidebar / click-through demo (shots ui3_*.png)
    static let origSidebar = UserDefaults.standard.bool(forKey: "tandem.chatSidebarOpen")
    static let ui2 = ProcessInfo.processInfo.environment["UI2_DEMO"] != nil   // pill / chat view exclusivity demo (shots ui2_*.png)

    /// Called first thing in main.swift, before any ChatStore exists.
    static func prepareEnv() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-chats-demo-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        setenv("TANDEM_SUPPORT_DIR", dir.path, 1)
        tmp = dir
    }

    static func start() {
        guard let c = NSApp.delegate as? AppController else { exit(1) }
        DispatchQueue.main.asyncAfter(deadline: .now() + ((ui2 || ui3) ? 24 : 20)) { cleanup(); exit(0) }   // watchdog: the demo never lingers
        Task { await run(c) }
    }

    private static func cleanup() { UserDefaults.standard.set(origSidebar, forKey: "tandem.chatSidebarOpen"); if let t = tmp { try? FileManager.default.removeItem(at: t) } }

    private static func shot(_ name: String, rect: NSRect? = nil) async {
        try? await Task.sleep(nanoseconds: 700_000_000)
        guard let dir = ProcessInfo.processInfo.environment["CHATS_SHOTS"] else { return }
        guard rect == nil else { return }   // region captures could include other apps; only our own panel window is ever photographed
        DemoShot.save("\(dir)/\(ui3 ? "ui3" : ui2 ? "ui2" : "chats")_\(name).png")
    }

    static func run(_ c: AppController) async {
        let s = c.state
        let chat = s.chat
        guard chat.root.path.hasPrefix(FileManager.default.temporaryDirectory.path) else { exit(2) }   // never the real folder
        OverlayController.demoKeepOpen = true
        ScreenshotPreview.shared.ignoreOutsideClicks = true
        s.onSubmitTyped = { _ in }
        let now = Date()

        // 1. calendar, yesterday
        chat.add(.user, "what's on my calendar today", date: now.addingTimeInterval(-86_400 - 600))
        chat.add(.assistant, "You have a design review at ten and a call with Priya at two.", date: now.addingTimeInterval(-86_400 - 580))
        chat.newChat()
        // 2. a note search, two days ago
        chat.add(.user, "find the thread where Priya mentioned the launch date", date: now.addingTimeInterval(-2 * 86_400))
        chat.add(.assistant, "She said the launch moves to the nineteenth, in the planning notes from last Tuesday.", date: now.addingTimeInterval(-2 * 86_400 + 20))
        chat.newChat()
        // 3. today: the one with Details
        let userAt = now.addingTimeInterval(-300)
        chat.add(.user, "is the build still failing and what does my screen show", date: userAt)
        let dir = chat.shotsDir()
        var shots: [String] = []
        let src = Repo.testData + "/shots"
        for (i, f) in ["island_3_one_exchange.png", "island_7_cap.png"].enumerated() {
            let dst = dir.appendingPathComponent("display\(i + 1)-\(1000 + i).png")
            try? FileManager.default.copyItem(atPath: src + "/" + f, toPath: dst.path)
            if FileManager.default.fileExists(atPath: dst.path) { shots.append(dst.path) }
        }
        var trace = Trace()
        trace.thinking = "They are asking two things: the state of the build and what is on screen. I can read the build status from the project tools, then take a screenshot of each display to see what is open. The last run failed on the signing step according to the project overview, so I should confirm with the changes list before answering."
        trace.steps = [
            TraceStep(id: "t1", tool: "mcp__tandem-tools__project_overview", title: "Checked your projects", input: "tandem-app", output: "tandem-app: branch main, 3 uncommitted files. Last build 21 min ago: failed at step Sign (codesign exit 1). Tests: 214 passed.", startedAt: userAt, ms: 840),
            TraceStep(id: "t2", tool: "mcp__tandem-tools__project_changes", title: "Looked through the code", input: "tandem-app \u{00B7} last 24 h", output: "M Sources/Tandem/AppController.swift\nM tools/build.sh\n?? Sources/Tandem/TraceView.swift", startedAt: userAt, ms: 1210),
            TraceStep(id: "t3", tool: "mcp__tandem-tools__screen_screenshot", title: "Took screenshots", input: "all displays", output: "Captured 2 displays.", startedAt: userAt, ms: 2300),
        ]
        trace.screenshots = shots
        chat.add(.assistant, "Yes. The last run failed on the signing step about twenty minutes ago; the tests passed. On screen you have your terminal and the build log open.", date: userAt.addingTimeInterval(9), trace: trace)
        chat.setSession("demo-session")

        if ui3 { await run3(c); return }
        if ui2 { await run2(c, shots: shots); return }
        // open the pill on today's chat
        c.overlay.setExpanded(true)
        s.islandBase = 0
        await pause(1.2)
        await shot("1_details_collapsed")
        let last = chat.messages.last!.id
        withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) { _ = s.expandedDetails.insert(last) }
        await pause(0.9)
        await shot("2_details_expanded")
        withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) { s.showChats = true }
        await pause(0.6)
        await shot("3_chat_list")
        withAnimation { s.showChats = false }
        await pause(0.4)
        ScreenshotPreview.shared.show(paths: shots, index: 0)
        await pause(1.6)
        print("demo \(ScreenshotPreview.shared.debug)"); print("demo preview open=\(ScreenshotPreview.shared.isOpen) frame=\(String(describing: ScreenshotPreview.shared.frame))")
        if let f = ScreenshotPreview.shared.frame {
            let screen = NSScreen.main ?? NSScreen.screens[0]
            // AppKit frames are bottom-left origin; screencapture wants top-left
            let r = NSRect(x: f.minX - 20, y: screen.frame.height - f.maxY - 20, width: f.width + 40, height: f.height + 40)
            await shot("4_preview", rect: r)
            print("demo after shot: open=\(ScreenshotPreview.shared.isOpen)")
        }
        ScreenshotPreview.shared.step(1)
        await pause(0.5)
        ScreenshotPreview.shared.close()
        c.overlay.collapse()
        await pause(0.8)
        cleanup()
        exit(0)
    }

    /// Pill vs large chat view. All "clicks" are programmatic (OverlayController.outsideClick / escape): nothing touches the display.
    private static func run2(_ c: AppController, shots: [String]) async {
        let s = c.state, chat = s.chat, o = c.overlay
        func state(_ tag: String) { print("ui2 \(tag): phase=\(s.phase) chatOpen=\(s.chatOpen) chatLayer=\(s.chatLayer) islandActive=\(s.islandActive) present=\(s.present) pillH=\(Int(s.islandSize.height))") }
        let todayID = chat.current.id
        // (a) the pill with Details open, no big window behind it
        s.query = "is the build still failing"; s.reply = chat.messages.last?.text ?? ""
        s.phase = .replying; o.phaseChanged()
        await pause(1.0)
        s.islandBase = 0
        withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) { _ = s.expandedDetails.insert(chat.messages.last!.id) }
        await pause(0.8); await shot("a_pill_details"); state("a")
        // (b) the large chat view with the chats sidebar
        o.openChat()
        await pause(0.8); await shot("b_chat_view"); state("b")
        // pick another chat from the sidebar (the same call the sidebar row makes)
        if let other = chat.chats.first(where: { $0.id != todayID }) { s.onOpenChat?(other.id) }
        await pause(0.8); await shot("b2_chat_view_other_chat"); state("b2 (picked another chat)")
        s.onOpenChat?(todayID)
        // (d) click outside, a turn ending, wake window expiring: the chat view stays; Escape closes
        o.outsideClick(); state("d1 after click outside")
        s.phase = .hidden; o.phaseChanged(); await pause(0.5); state("d2 after the turn/follow-up window ended")
        s.phase = .listening; s.transcript = "and what about tomorrow"; o.phaseChanged()
        await pause(0.7); await shot("d3_chat_view_listening"); state("d3 new wake turn appended into the open chat")
        s.phase = .hidden; s.transcript = ""; o.phaseChanged()
        print("ui2 escape: previewOpen=\(ScreenshotPreview.shared.isOpen)"); o.escape(); print("ui2 escape: after sync chatOpen=\(s.chatOpen)"); await pause(0.9); state("d4 after Escape")
        // (c) a long conversation: the pill keeps its max size
        chat.newChat()
        s.query = "q"; s.reply = ""; s.phase = .thinking; o.phaseChanged()   // a live conversation: the pill grows as it fills
        await pause(0.6)
        for i in 1...6 {
            chat.add(.user, "question number \(i) about the project and what changed")
            chat.add(.assistant, "Answer number \(i). The project has three open branches and the last build passed; the changes list shows a few files touched in the app target and in the tools folder.")
            await pause(0.25)
        }
        s.reply = chat.messages.last!.text; s.phase = .replying; o.phaseChanged()
        await pause(1.0); await shot("c1_long_pill"); state("c1")
        s.onOpenChat?(todayID)   // a short chat while the pill is open: it must not shrink
        await pause(0.9); await shot("c2_long_pill_short_chat"); state("c2")
        // a click outside the pill dismisses it
        o.outsideClick(); await pause(0.9); state("c3 after click outside the pill")
        try? await Task.sleep(nanoseconds: 300_000_000)
        if let t = tmp, let log = try? String(contentsOf: t.appendingPathComponent("events.log"), encoding: .utf8) {
            for l in log.split(separator: "\n") where l.contains("chat view") || l.contains("pill:") { print("ui2 log:", l) }
        }
        cleanup(); exit(0)
    }

    /// Scroll-down expands, sidebar closed by default, click-through state. Everything is programmatic: nothing touches the display.
    private static func run3(_ c: AppController) async {
        let s = c.state, chat = s.chat, o = c.overlay
        UserDefaults.standard.set(false, forKey: "tandem.chatSidebarOpen"); s.sidebarOpen = false
        func st(_ t: String) { print("ui3 \(t): chatOpen=\(s.chatOpen) showChats=\(s.showChats) sidebarOpen=\(s.sidebarOpen) chat=\(chat.current.id.uuidString.prefix(4)) ignoresMouse=\(o.debugIgnoresMouse)") }
        let todayID = chat.current.id
        s.query = "is the build still failing"; s.reply = chat.messages.last?.text ?? ""
        s.phase = .replying; o.phaseChanged()
        await pause(1.0); s.islandBase = 0
        await pause(0.5); await shot("a_pill_no_expand"); st("a pill")
        // inner list can still scroll down: a downward gesture must not expand
        s.innerAtBottom = false
        _ = o.scrollStep(dy: -20, fresh: true); _ = o.scrollStep(dy: -20, fresh: false); st("b1 inner list not at bottom, scroll down x2")
        // at the bottom, scrolling UP never expands
        s.innerAtBottom = true
        for i in 0..<6 { _ = o.scrollStep(dy: 15, fresh: i == 0) }; st("b2 at bottom, scroll up x6")
        // inertia without a fresh gesture that started elsewhere is handled by the monitor (momentumPhase), not here
        var consumed = false
        for i in 0..<4 { consumed = o.scrollStep(dy: -12, fresh: i == 0) || consumed }
        print("ui3 b3 at bottom, scroll down x4: consumed=\(consumed)")
        await pause(0.9); await shot("b_expanded_by_scroll_sidebar_closed"); st("b4 after expand")
        withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) { s.sidebarOpen = true }
        await pause(0.9); await shot("c_sidebar_open"); st("c sidebar toggled open")
        withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) { s.sidebarOpen = false }
        await pause(0.5)
        // click-through hysteresis with synthetic screen points
        OverlayController.traceCapture = true
        let scr = NSScreen.main ?? NSScreen.screens[0]
        let cx = scr.frame.midX, top = scr.frame.maxY - s.destTop, hw = s.chatBox.width / 2
        let y = top - 200
        for (tag, x, yy) in [("centre", cx, y), ("1pt outside right edge", cx + hw + 1, y), ("1pt inside right edge", cx + hw - 1, y),
                             ("5pt outside", cx + hw + 5, y), ("1pt outside left edge", cx - hw - 1, y), ("just under bottom", cx, top - s.chatBox.height - 1), ("far away", cx + 500, y - 300)] {
            o.updateMouseCapture(at: NSPoint(x: x, y: yy)); print("ui3 capture \(tag): ignoresMouseEvents=\(o.debugIgnoresMouse)")
        }
        o.escape(); await pause(0.8); st("e after Escape")
        _ = todayID
        cleanup(); exit(0)
    }

    private static func pause(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
}
