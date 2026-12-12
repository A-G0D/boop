import SwiftUI

/// The conversation pill: the same glass pill as before, beneath the notch. After the first message it grows
/// downward in place: mascot left and voice icon right on the top row, the conversation beneath (scrollable),
/// the reply box at the bottom.
struct IslandView: View {
    @ObservedObject var state: AppState
    @ObservedObject var chat: ChatStore
    var field: AnyView

    static let width: CGFloat = 460
    static let cap: CGFloat = 360          // tallest the message area gets before it scrolls
    static let minBody: CGFloat = 84
    static let topPad: CGFloat = 19        // the mascot's canvas overhangs its 44 pt frame by 13 pt; 19 - 3 (raised) leaves it clear of the top edge
    static let rowH: CGFloat = 44
    static let fieldArea: CGFloat = 58

    @State private var morph: CGFloat
    @State private var sessionH: CGFloat = 0
    @State private var bodyAnim: CGFloat = IslandView.minBody
    @State private var startSize: CGSize

    init(state: AppState, chat: ChatStore, field: AnyView) {
        self.state = state; self.chat = chat; self.field = field
        _morph = State(initialValue: state.islandActive ? 1 : 0)
        _startSize = State(initialValue: state.pillSize)
        _stripAnim = State(initialValue: state.showChats ? 0 : QueuedFollowUpsView.height(count: state.queued.count))
    }

    private var show: Bool { state.islandActive }
    /// What the content wants (before the size memory).
    private var wantedBody: CGFloat { max(Self.minBody, (sessionH + 18).rounded()) }
    /// Once the conversation has outgrown the cap, the pill keeps that large size until it dismisses (this view is rebuilt then).
    @State private var grewToCap = false
    private var targetBody: CGFloat {
        if state.showChats || grewToCap { return Self.cap }
        return min(Self.cap, wantedBody)
    }
    private var chrome: CGFloat { Self.topPad + Self.rowH + Self.fieldArea }
    /// Queued follow-up strip between the messages and the field; not shown (nor counted) while the chat list is up.
    private var targetStrip: CGFloat { state.showChats ? 0 : QueuedFollowUpsView.height(count: state.queued.count) }
    private var targetHeight: CGFloat { chrome + targetBody + targetStrip }
    @State private var stripAnim: CGFloat

    private var iconMode: VoiceIconMode {
        if state.speaking { return .speaking }
        switch state.phase {
        case .listening: return .listening
        case .thinking: return .thinking
        default: return .idle
        }
    }

    private func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }

    var body: some View {
        let m = morph
        let pop = state.pop
        let W = Self.width
        let H = chrome + bodyAnim + stripAnim
        let pw = max(180, startSize.width), ph = max(60, startSize.height)
        let w = lerp(pw, W, m), h = lerp(ph, H, m)
        let shape = RoundedRectangle(cornerRadius: 32, style: .continuous)
        let content = min(1, max(0, (pop - 0.42) / 0.45)) * min(1, max(0, (m - 0.5) / 0.4))
        let sx = lerp(min(1, max(0.3, state.notchWidth / W)), 1, min(1, pop))
        let sy = lerp(min(1, max(0.1, state.notchHeight / max(H, 1))), 1, min(1, pop))

        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                glass(shape).frame(width: w, height: h)
                inner(W: W, H: H)
                    .frame(width: W, height: H, alignment: .top)
                    .frame(width: w, height: h, alignment: .top)
                    .clipShape(shape)
                    .opacity(content)
            }
            .frame(width: w, height: h, alignment: .top)
            .shadow(color: .black.opacity(0.30 * Double(content)), radius: 18, y: 8)
            .scaleEffect(x: sx, y: sy, anchor: .top)
            .offset(y: -state.destTop * (1 - min(1, pop)))
            .padding(.top, state.destTop)
            .opacity(min(1, m * 5))
            Spacer(minLength: 0)
        }
        .allowsHitTesting(show && m > 0.5)
        .onChange(of: show) { _, on in
            withAnimation(.spring(response: 0.55, dampingFraction: 0.80)) { morph = on ? 1 : 0 }
        }
        .onChange(of: sessionH) { _, _ in if wantedBody >= Self.cap && !grewToCap { grewToCap = true; EventLog.write("pill: grew to max size, keeping it") } }
        .onChange(of: targetBody) { _, v in
            withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) { bodyAnim = v }
        }
        .onChange(of: targetStrip) { _, v in
            withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) { stripAnim = v }
        }
        .onChange(of: state.pillSize) { _, v in if !show { startSize = v } }
        .onChange(of: targetHeight) { _, v in state.islandSize = CGSize(width: W, height: v) }
        .onAppear {
            bodyAnim = targetBody
            stripAnim = targetStrip
            state.islandSize = CGSize(width: W, height: targetHeight)
        }
    }

    @ViewBuilder
    private func glass(_ shape: RoundedRectangle) -> some View {
        if #available(macOS 26.0, *) {
            Color.clear.glassEffect(.regular.tint(Theme.glassTint), in: shape)
                .overlay(shape.strokeBorder(Theme.line, lineWidth: 1))
        } else {
            Color.clear.background(.ultraThinMaterial, in: shape).background(shape.fill(Theme.glassTint))
                .overlay(shape.strokeBorder(Theme.lineStrong, lineWidth: 1))
        }
    }

    // MARK: content

    private func inner(W: CGFloat, H: CGFloat) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Mascot(state: state).frame(width: 44, height: 44).offset(y: -3)
                StatusLineView(status: state.liveStatus)
                StopWorkButton(state: state)
                Button(state.showChats ? "Back" : "Chats") {
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) { state.showChats.toggle() }
                }
                .buttonStyle(.plain)
                .font(Theme.ui(12)).foregroundStyle(Theme.fg4)
                .padding(.horizontal, 8).padding(.vertical, 6)
                .contentShape(Rectangle())
                VoiceIcon(mode: iconMode, level: state.level, speakLevel: state.speakLevel, size: 28)
            }
            .padding(.leading, 16).padding(.trailing, 20)
            .frame(height: Self.rowH)
            .padding(.top, Self.topPad)
            if state.showChats { ChatListView(state: state, chat: chat).frame(height: bodyAnim) } else { messages }
            if !state.showChats && (stripAnim > 0 || targetStrip > 0) {
                QueuedFollowUpsView(state: state)
                    .frame(height: stripAnim, alignment: .top).clipped()
            }
            field.padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 16)
                .frame(height: Self.fieldArea, alignment: .top)
        }
    }

    private var base: Int { min(max(0, state.islandBase), chat.messages.count) }

    private var liveUser: String? { state.phase == .listening && !state.transcript.isEmpty ? state.transcript : nil }
    private var liveReply: Bool { state.phase == .replying && !state.reply.isEmpty && state.replyIsLive }
    /// The cut-off words of a reply that is not yet marked in the saved history.
    private var liveUnheard: String? {
        guard let n = state.unheardNote, !n.isEmpty,
              chat.messages.last(where: { $0.role == .assistant })?.interrupted == nil else { return nil }
        return n
    }

    private var messages: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 12) {
                    if base > 0 {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(Array(0..<base), id: \.self) { row($0) }
                        }
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        if chat.messages.isEmpty && !liveReply && liveUser == nil {
                            Text("Nothing here yet. Say \u{201C}hey tandem\u{201D} or type below.")
                                .font(Theme.ui(13)).foregroundStyle(Theme.fg4)
                                .frame(maxWidth: .infinity).padding(.top, 24)
                        }
                        ForEach(Array(base..<chat.messages.count), id: \.self) { row($0) }
                        if let n = liveUnheard { NotHeardNote(unheard: n) }
                        if let u = liveUser { UserBubble(text: u, dim: true).transition(.opacity) }
                        if liveReply {
                            VStack(alignment: .leading, spacing: 6) {
                                assistantText(state.reply)
                                StreamingMark()
                            }
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .animation(.easeOut(duration: 0.2), value: liveUser != nil)
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { sessionH = $0 }
                }
                .padding(.horizontal, 20).padding(.vertical, 8)
            }
            .defaultScrollAnchor(.bottom)
            .onScrollGeometryChange(for: Bool.self) { g in
                g.contentOffset.y + g.containerSize.height >= g.contentSize.height - 6
            } action: { _, atEnd in state.innerAtBottom = atEnd }
            .mask(
                VStack(spacing: 0) {
                    LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black.opacity(0.3), location: 0.5), .init(color: .black, location: 1)], startPoint: .top, endPoint: .bottom).frame(height: 34)
                    Color.black
                }
            )
            .onChange(of: chat.messages.count) { _, _ in
                withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: state.reply) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: state.expandedDetails) { old, new in
                // a freshly opened Details is brought into view once the pill has grown
                guard let id = new.subtracting(old).first else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo(id, anchor: .bottom) } }
            }
            .onChange(of: state.transcript) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: bodyAnim) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: state.expand) { _, v in if v > 0.9 { proxy.scrollTo("bottom", anchor: .bottom) } }
            .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
        }
        .frame(height: bodyAnim)
    }

    @ViewBuilder
    private func row(_ i: Int) -> some View {
        if i < chat.messages.count {
            let msg = chat.messages[i]
            VStack(alignment: .leading, spacing: 6) {
                if i == 0 || msg.date.timeIntervalSince(chat.messages[i - 1].date) > 15 * 60 {
                    Text(Self.stamp(msg.date)).font(Theme.ui(11)).foregroundStyle(Theme.fg4)
                        .frame(maxWidth: .infinity).padding(.vertical, 2)
                }
                if msg.role == .user { UserBubble(text: msg.text) } else { AssistantBlock(msg: msg, state: state).id(msg.id) }
            }
        }
    }

    private func assistantText(_ text: String) -> some View {
        HStack(spacing: 0) {
            RichText(text: text, live: state.replyIsLive)
            Spacer(minLength: 24)
        }
    }

    private static func stamp(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(d) ? "h:mm a" : "EEE h:mm a"
        return f.string(from: d)
    }
}
