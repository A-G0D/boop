import SwiftUI
import AppKit

/// The glass pill. It grows out of the notch (or out of the top edge on Macs without one) and settles
/// just below the menu bar, then folds back into the notch when it is done.
private struct PillSizeKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) { value = nextValue() }
}

struct OverlayView: View {
    @ObservedObject var state: AppState
    @FocusState private var fieldFocused: Bool

    private var primary: String {
        switch state.phase {
        case .hidden: return ""
        case .listening: return state.transcript.isEmpty ? "Listening" : state.transcript
        case .thinking: return state.query
        case .replying: return RichMarkdown.plainText(state.reply)   // the legacy pill is one plain Text: no raw ** or ` markers
        case .notHeard: return "I didn\u{2019}t quite catch that"
        }
    }

    /// The small line: what the agent is doing while it works, or what you asked once it has replied.
    private var secondary: String {
        switch state.phase {
        case .thinking: return state.activity
        case .replying: return state.query
        default: return ""
        }
    }

    private var textWidth: CGFloat {
        func width(_ s: String, _ size: CGFloat) -> CGFloat {
            let font = NSFont(name: "Inter", size: size) ?? NSFont.systemFont(ofSize: size)
            return ceil((s as NSString).boundingRect(with: CGSize(width: 360, height: 2000),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font]).width)
        }
        return min(360, max(130, max(width(primary, 15), width(secondary, 12)) + 4))
    }

    /// Opened by hand and nothing said yet: just the mascot and the box.
    private var bareSummon: Bool { state.typingReady && state.phase == .listening && state.transcript.isEmpty && state.expand < 0.5 && !state.islandActive }

    private var pillWidth: CGFloat { bareSummon ? 12 + 58 + 12 + 250 + 22 : max(state.inputVisible ? 320 : 0, 12 + 58 + 14 + textWidth + 22) }

    var body: some View {
        let pop = state.pop
        let startX = min(1, max(0.3, state.notchWidth / pillWidth))
        let startY = min(1, max(0.2, state.notchHeight / 78))
        let content = min(1, max(0, (pop - 0.42) / 0.45))
        let chatLayer = state.chatLayer
        let island = state.islandActive || chatLayer
        VStack(spacing: 0) {
            if state.present {
                ZStack(alignment: .top) {
                    pill(content: content, bubble: max(0, 1 - pop * 1.5))
                        .scaleEffect(x: startX + (1 - startX) * pop, y: startY + (1 - startY) * pop, anchor: .top)
                        .offset(y: -state.destTop * (1 - min(1, pop)))
                        .padding(.top, state.destTop)
                        .opacity(island ? 0 : 1)
                        .animation(chatLayer ? nil : .easeOut(duration: 0.16), value: island)
                        .allowsHitTesting(!island)
                    // the pill (island) and the large chat view are never drawn together; only one owns the text box
                    IslandView(state: state, chat: state.chat, field: chatLayer ? AnyView(Color.clear) : AnyView(inputField.frame(maxWidth: .infinity)))
                        .opacity(chatLayer ? 0 : 1)
                        .animation(nil, value: chatLayer)
                        .allowsHitTesting(!chatLayer)
                    ChatView(state: state, chat: state.chat, field: chatLayer ? AnyView(inputField.frame(maxWidth: .infinity)) : AnyView(Color.clear))
                        .opacity(chatLayer ? 1 : 0)
                        .animation(.easeOut(duration: 0.16), value: chatLayer)
                        .allowsHitTesting(chatLayer)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(width: 700, height: 780, alignment: .top)
        .environment(\.colorScheme, .dark)
    }

    private func pill(content: CGFloat, bubble: CGFloat) -> some View {
        Group {
            if bareSummon {
                HStack(spacing: 12) {
                    Mascot(state: state).frame(width: 58, height: 58).opacity(content)
                    inputField.frame(width: 250).opacity(content)
                }
            } else {
                regularContent(content: content)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 22)
        .padding(.vertical, 10)
        .padding(.bottom, (state.inputVisible && !bareSummon) ? 2 : 0)
        .background(GeometryReader { g in Color.clear.preference(key: PillSizeKey.self, value: g.size) })
        .tandemGlass(cornerRadius: 32)
        .overlay(
            RoundedRectangle(cornerRadius: 32, style: .continuous)
                .fill(Color(white: 0.30))
                .opacity(bubble)
        )
        .shadow(color: .black.opacity(0.30 * Double(content)), radius: 18, y: 8)
        .animation(.spring(response: 0.38, dampingFraction: 0.82), value: textWidth)
        .animation(.spring(response: 0.38, dampingFraction: 0.82), value: state.inputVisible)
        .animation(.spring(response: 0.38, dampingFraction: 0.82), value: bareSummon)
        .onPreferenceChange(PillSizeKey.self) { size in
            if size != .zero { DispatchQueue.main.async { state.pillSize = size } }
        }
    }

    private func regularContent(content: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 14) {
                Mascot(state: state)
                    .frame(width: 58, height: 58)
                    .opacity(content)
                VStack(alignment: .leading, spacing: 3) {
                    if state.phase == .replying, !secondary.isEmpty {
                        Text(secondary).font(Theme.ui(12)).foregroundStyle(Theme.fg4).lineLimit(1)
                    }
                    Text(primary)
                        .font(Theme.ui(15))
                        .foregroundStyle(state.phase == .listening && state.transcript.isEmpty ? Theme.fg2 : Theme.fg1)
                        .lineLimit(state.phase == .replying ? 8 : 3)
                        .fixedSize(horizontal: false, vertical: true)
                    if state.phase == .thinking, !secondary.isEmpty {
                        Text(secondary).font(Theme.ui(12)).foregroundStyle(Theme.fg4)
                    }
                }
                .frame(width: max(textWidth, pillWidth - 12 - 58 - 14 - 22), alignment: .leading)
                .opacity(content)
                .animation(.easeOut(duration: 0.16), value: primary)
            }
            if state.inputVisible && state.expand < 0.5 && !state.islandActive {
                inputField.frame(width: pillWidth - 12 - 22).opacity(content)
            }
        }
    }

    /// The reply box under the answer. Click it to type, Enter to send, Esc to close.
    private var inputField: some View {
        HStack(spacing: 8) {
            TextField("", text: $state.typed, prompt: Text(state.typingReady ? "Speak, or type here" : "Reply").foregroundStyle(Color.white.opacity(0.7)))
                .textFieldStyle(.plain)
                .font(Theme.ui(14))
                .foregroundStyle(Theme.fg1)
                .focused($fieldFocused)
                .onSubmit { state.onSubmitTyped?(state.typed) }
                .onExitCommand { state.onEscape?() }
                .onChange(of: fieldFocused) { _, f in state.inputFocused = f }
                .onChange(of: state.focusRequest) { _, _ in fieldFocused = true }
                .onChange(of: state.islandActive) { _, on in
                    // the box moved from the pill into the island: keep the caret if the user was typing
                    if on && state.inputFocused { DispatchQueue.main.async { state.focusRequest += 1 } }
                }
            if !state.typed.isEmpty {
                Text("\u{21A9}").font(Theme.ui(12)).foregroundStyle(Theme.fg3)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Capsule(style: .continuous).fill(Color.white.opacity(0.08)))
        .overlay(Capsule(style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
    }
}

final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    var onCancel: (() -> Void)?
    /// Escape, wherever the focus is inside the panel.
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

@MainActor
final class OverlayController {
    private let panel: KeyablePanel
    private var mouseTimer: Timer?
    private let state: AppState
    private var hideWork: DispatchWorkItem?
    private static let size = NSSize(width: 700, height: 780)
    private var scrollMonitor: Any?
    private var clickMonitor: Any?
    private var keyMonitor: Any?
    private var scrollAccum: CGFloat = 0
    private var lastScrollAt = Date.distantPast
    private var gestureAtEnd = false
    private var lastExpandStepAt = Date.distantPast
    private var moveMonitors: [Any] = []

    init(state: AppState) {
        self.state = state
        panel = KeyablePanel(contentRect: NSRect(origin: .zero, size: Self.size),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.ignoresMouseEvents = true   // flipped on only while the cursor is over the pill and the reply box is showing
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        let host = NSHostingView(rootView: OverlayView(state: state))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: Self.size)
        panel.contentView = host
        installMonitors()
        mouseTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateMouseCapture() }
        }
    }

    nonisolated(unsafe) static var demoKeepOpen = false   // the island demo ignores outside clicks
    /// The pill finished going away (a conversation is over, so the next one is a new chat).
    var onHidden: (() -> Void)?
    /// The large chat view opened / closed (the controller keeps the conversation open and arms the pill timer).
    var onChatViewOpened: (() -> Void)?
    var onChatViewClosed: (() -> Void)?
    private var hiding = false
    private var collapsedManually = false

    /// The area that should receive the mouse: the small pill, or the large chat when it is open.
    private var interactiveRect: NSRect {
        let frame = panel.frame
        if state.chatOpen {
            let size = state.chatBox
            return NSRect(x: frame.midX - size.width / 2, y: frame.maxY - state.destTop - size.height, width: size.width, height: size.height)
        }
        if state.islandActive {
            let size = state.islandSize
            return NSRect(x: frame.midX - size.width / 2, y: frame.maxY - state.destTop - size.height, width: size.width, height: size.height)
        }
        let size = state.pillSize
        return NSRect(x: frame.midX - size.width / 2, y: frame.maxY - state.destTop - size.height, width: size.width, height: size.height)
    }

    /// Clicks pass straight through the transparent panel, except over the pill or chat.
    /// Called from the 30 Hz timer and synchronously from every mouse-move / mouse-down monitor, so the panel never swallows
    /// a click that lands just outside the visible glass. `point` is in screen coordinates (tests pass synthetic points).
    func updateMouseCapture(at point: NSPoint = NSEvent.mouseLocation) {
        guard state.present else {
            if !panel.ignoresMouseEvents { panel.ignoresMouseEvents = true }
            return
        }
        // hysteresis: start capturing 2 pt before the edge, but let go exactly at the edge (clicks just outside always pass through)
        let rect = interactiveRect
        let inside = panel.ignoresMouseEvents ? rect.insetBy(dx: -2, dy: -2).contains(point) : rect.contains(point)
        let wantIgnore = !inside
        if panel.ignoresMouseEvents != wantIgnore {
            panel.ignoresMouseEvents = wantIgnore
            if Self.traceCapture { EventLog.write("capture: ignoresMouseEvents=\(wantIgnore) at (\(Int(point.x)),\(Int(point.y)))") }
        }
        trackFocusFollowsPointer(inside: rect.insetBy(dx: -6, dy: -6).contains(point))
    }
    nonisolated(unsafe) static var traceCapture = false
    var debugIgnoresMouse: Bool { panel.ignoresMouseEvents }

    // MARK: handing the keyboard back (the two-click bug)
    // The big chat view makes the non-activating panel the key window while another app stays frontmost. That app's window is
    // then not key, so its FIRST click only makes it key and Cocoa views drop that click (acceptsFirstMouse is false by default).
    // Fix: once the pointer has been in the chat view and then rests outside it, give the key window back to the app underneath
    // before the click happens (unless a message is half typed), so that one click acts.
    private var pointerSeenInside = false
    private var outsideSince: Date?
    private var gaveKeyBack = false

    private func trackFocusFollowsPointer(inside: Bool) {
        guard state.chatOpen else { pointerSeenInside = false; outsideSince = nil; gaveKeyBack = false; return }
        if inside {
            pointerSeenInside = true; outsideSince = nil; gaveKeyBack = false
            return
        }
        guard pointerSeenInside, !gaveKeyBack, panel.isKeyWindow, state.typed.isEmpty else { return }
        if outsideSince == nil { outsideSince = Date(); return }
        if Date().timeIntervalSince(outsideSince!) >= 0.3 { giveKeyBack(reason: "pointer left the chat view") }
    }

    func giveKeyBack(reason: String) {
        gaveKeyBack = true
        state.inputFocused = false
        let me = ProcessInfo.processInfo.processIdentifier
        var target = previousApp
        if target == nil || target!.isTerminated || target!.processIdentifier == me {
            target = NSWorkspace.shared.runningApplications.first { $0.isActive && $0.processIdentifier != me }
                ?? NSWorkspace.shared.frontmostApplication.flatMap { $0.processIdentifier == me ? nil : $0 }
        }
        EventLog.write("chat view: giving the keyboard back to \(target?.localizedName ?? "none") (\(reason)) key=\(panel.isKeyWindow) active=\(NSApp.isActive)")
        panel.makeFirstResponder(nil)
        if NSApp.isActive, let t = target { NSApp.yieldActivation(to: t) }
        target?.activate()
        if !(target?.isActive ?? false) && !NSApp.isActive { panel.resignKey() }
    }

    // MARK: expanding into the chat history

    /// One scroll event over the pill. Returns true when it was consumed because the pill expanded.
    func scrollStep(dy: CGFloat, fresh: Bool) -> Bool {
        if fresh { scrollAccum = 0; gestureAtEnd = state.innerAtBottom }
        guard gestureAtEnd else { return false }
        if !fresh, Date().timeIntervalSince(lastExpandStepAt) > 0.6 { scrollAccum = 0 }   // a pause inside one gesture starts the count again
        lastExpandStepAt = Date()
        if dy < 0 { scrollAccum += -dy } else { scrollAccum = max(0, scrollAccum - dy) }
        guard scrollAccum > 30 else { return false }
        scrollAccum = 0; gestureAtEnd = false
        EventLog.write("chat view: expanded by scrolling down")
        setExpanded(true)
        return true
    }

    private func installMonitors() {
        guard scrollMonitor == nil else { return }
        // scroll DOWN over the pill (the pill's own list first): once nothing is left to scroll below, it grows into the big chat view.
        // scrollingDeltaY < 0 always means "reveal what is below" (AppKit already applied natural-scrolling inversion).
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
            guard let self, e.window === self.panel, self.state.present, !self.state.chatOpen, !self.state.showChats else { return e }
            if e.momentumPhase != [] { return e }                      // inertia of a gesture that started earlier never expands
            let fresh = e.phase == .began || e.phase == .mayBegin || (e.phase == [] && Date().timeIntervalSince(self.lastScrollAt) > 0.35)
            self.lastScrollAt = Date()
            if abs(e.scrollingDeltaX) > abs(e.scrollingDeltaY) { return e }   // sideways swipes (code blocks, tables) never expand
            // a wheel notch is ~1 line, a trackpad delta is in points: bring the wheel to the same scale
            let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY : e.scrollingDeltaY * 8
            return self.scrollStep(dy: dy, fresh: fresh) ? nil : e
        }
        // keep the click-through state in step with the cursor, synchronously (not only every 33 ms)
        moveMonitors = [
            NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .leftMouseDragged]) { [weak self] _ in
                Task { @MainActor in self?.updateMouseCapture() }
            },
            NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown]) { [weak self] e in
                self?.updateMouseCapture(); return e
            },
        ].compactMap { $0 }
        // a click anywhere else: the pill folds away, the large chat view stays
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                guard let self, !Self.demoKeepOpen else { return }
                self.updateMouseCapture()
                if !self.interactiveRect.insetBy(dx: -6, dy: -6).contains(NSEvent.mouseLocation) {
                    if self.state.chatOpen, self.panel.isKeyWindow, !self.gaveKeyBack { self.giveKeyBack(reason: "click outside") }
                    self.outsideClick()
                }
            }
        }
        // Escape while the panel has the keyboard (the box may or may not have the caret)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, e.keyCode == 53, e.window === self.panel else { return e }
            self.state.onEscape?()
            return nil
        }
        panel.onCancel = { [weak self] in self?.state.onEscape?() }
    }

    /// A click landed outside the pill / chat view (the click went to another app).
    private var keyedThisSummon = false

    /// Right-click summon: make Tandem the active app so the text box can take the keyboard (a menu-bar app is not
    /// active by default, and an inactive app's window never gets keystrokes), then focus the box.
    private var previousApp: NSRunningApplication?

    func grabKeyboardForSummon() {
        keyedThisSummon = true
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != ProcessInfo.processInfo.processIdentifier { previousApp = front }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        state.focusRequest += 1
        for delay in [0.25, 0.7] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                if !self.panel.isKeyWindow { self.panel.makeKeyAndOrderFront(nil) }
                if self.state.typingReady, !self.state.inputFocused { self.state.focusRequest += 1 }
                EventLog.write("summon focus check: key=\(self.panel.isKeyWindow) active=\(NSApp.isActive) responder=\(String(describing: type(of: self.panel.firstResponder as Any))) inputFocused=\(self.state.inputFocused)")
            }
        }
    }

    func outsideClick() {
        keyedThisSummon = true                       // never take the keyboard back after the user clicked elsewhere
        state.inputFocused = false
        // a freshly opened empty pill has nothing to keep: clicking away just closes it
        if !state.chatOpen, state.typingReady, state.phase == .listening, state.transcript.isEmpty, state.typed.isEmpty, state.present {
            EventLog.write("pill: click outside an empty pill, dismissing")
            state.onDismissPill?()
            return
        }
        if state.chatOpen { EventLog.write("chat view: click outside ignored, stays open"); return }
        guard state.islandActive, state.present else { return }
        // keep the pill while the agent is working or a message is half typed
        if state.phase == .thinking || state.phase == .listening || !state.typed.isEmpty || ScreenshotPreview.shared.isOpen { return }
        // a reply is still streaming in or being spoken: closing now would make the pill vanish and then pop back up
        if state.turnRunning || state.speaking { EventLog.write("pill: click outside ignored, a reply is still coming"); return }
        EventLog.write("pill: click outside, dismissing")
        state.onDismissPill?()
    }

    func setExpanded(_ on: Bool) {
        if on {
            place()
            panel.orderFrontRegardless()
            if !state.present { state.pop = 0; state.present = true; withAnimation(.spring(response: 0.5, dampingFraction: 0.75)) { state.pop = 1 } }
            guard !state.chatOpen else { return }
            hideWork?.cancel(); hiding = false
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { state.chatLayer = true; state.expand = 1; state.showChats = false }
            EventLog.write("chat view: opened")
            let front = NSWorkspace.shared.frontmostApplication
            if let f = front, f.processIdentifier != ProcessInfo.processInfo.processIdentifier { previousApp = f }
            pointerSeenInside = false; outsideSince = nil; gaveKeyBack = false
            panel.ignoresMouseEvents = false
            panel.makeKey()
            onChatViewOpened?()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.state.focusRequest += 1 }
        } else {
            closeChatView()
        }
    }

    /// Large chat view -> away, or back to the pill when a turn is still going on.
    func closeChatView() {
        guard state.chatOpen else { return }
        EventLog.write("chat view: closed")
        state.expand = 0
        state.showChats = false
        if state.phase == .hidden {
            hide()                      // chatLayer is cleared once the fold-away has finished
        } else {
            let msgs = state.chat.messages
            state.islandBase = max(0, msgs.count - (msgs.last?.role == .user ? 1 : 0))
            state.islandActive = true
            state.chatLayer = false
            onChatViewClosed?()
        }
    }

    func collapse() { closeChatView() }

    /// The first message was sent: the pill rises into the notch island.
    private func activateIsland() {
        guard !state.islandActive, !collapsedManually, !state.chatOpen else { return }
        let msgs = state.chat.messages
        state.islandBase = max(0, msgs.count - (msgs.last?.role == .user ? 1 : 0))
        withAnimation(.spring(response: 0.55, dampingFraction: 0.78)) { state.islandActive = true }
    }

    func openChat() { setExpanded(true) }

    /// Esc: close the screenshot preview, then the large chat view, or close the pill.
    func escape() {
        if ScreenshotPreview.shared.isOpen { ScreenshotPreview.shared.close(); return }
        if state.chatOpen { closeChatView(); return }
        if state.showChats { withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) { state.showChats = false }; return }
        state.onSubmitTyped?("")
    }

    /// Anchors the panel to the very top of the screen so the pill can start inside the notch.
    private func place() {
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let notchHeight = screen.safeAreaInsets.top
        var notchWidth: CGFloat = 0
        if notchHeight > 0, let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            notchWidth = screen.frame.width - left.width - right.width
        }
        state.notchWidth = notchWidth > 0 ? notchWidth : 150
        state.notchHeight = notchHeight > 0 ? notchHeight : 28
        state.destTop = (screen.frame.maxY - screen.visibleFrame.maxY) + 6
        panel.setFrameOrigin(NSPoint(x: screen.frame.midX - Self.size.width / 2,
                                     y: screen.frame.maxY - Self.size.height))
    }

    /// Call whenever `state.phase` changes.
    func phaseChanged() {
        hideWork?.cancel()
        if hiding && state.phase != .hidden { hiding = false; var t = Transaction(); t.disablesAnimations = true; withTransaction(t) { state.islandActive = false } }
        switch state.phase {
        case .hidden: collapsedManually = false
        case .listening:
            collapsedManually = false
            if !state.islandActive { state.islandBase = state.chat.messages.count }
        case .thinking, .replying: activateIsland()
        case .notHeard: break
        }
        (state.phase == .hidden && state.expand < 0.5) ? hide() : show()
    }

    private func show() {
        place()
        panel.orderFrontRegardless()
        if state.typingReady {
            // take the keyboard once per summon: re-grabbing on every update steals keystrokes from the app being typed in
            if !keyedThisSummon { keyedThisSummon = true; panel.makeKey() }
        } else { keyedThisSummon = false }
        if !state.present {
            state.pop = 0
            state.present = true
            DispatchQueue.main.async {
                withAnimation(.spring(response: 0.52, dampingFraction: 0.70)) { self.state.pop = 1 }
            }
        } else if state.pop < 1 {
            withAnimation(.spring(response: 0.52, dampingFraction: 0.70)) { state.pop = 1 }
        }
    }

    private func hide() {
        keyedThisSummon = false
        // give the keyboard back to the app the user was in before the summon
        if NSApp.isActive, let prev = previousApp, !prev.isTerminated { prev.activate() }
        previousApp = nil
        hiding = true
        withAnimation(.easeIn(duration: 0.30)) { state.pop = 0 }
        let work = DispatchWorkItem { [weak self] in
            self?.hiding = false
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { self?.state.islandActive = false; self?.state.speaking = false }
            self?.state.present = false
            self?.state.chatLayer = false
            self?.state.showChats = false
            self?.panel.orderOut(nil)
            ScreenshotPreview.shared.close()
            self?.onHidden?()
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.36, execute: work)
    }
}
