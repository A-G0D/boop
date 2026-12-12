import SwiftUI

/// The large chat view: an optional chats sidebar (closed by default) beside the open conversation.
/// Opened by hand (scroll down on the pill, the menu, "open the chat"). It never closes by itself: only Escape or Close.
struct ChatView: View {
    @ObservedObject var state: AppState
    @ObservedObject var chat: ChatStore
    var field: AnyView

    static let sidebarWidth: CGFloat = 196

    private var liveUser: String? { state.phase == .listening && !state.transcript.isEmpty ? state.transcript : nil }
    /// While a reply is streaming it is not in the saved history yet, so it is shown as a live message.
    private var liveUnheard: String? {
        guard let n = state.unheardNote, !n.isEmpty,
              chat.messages.last(where: { $0.role == .assistant })?.interrupted == nil else { return nil }
        return n
    }
    private var showLiveReply: Bool { state.phase == .replying && !state.reply.isEmpty && state.replyIsLive }

    var body: some View {
        let pop = state.pop
        let W = state.chatBox.width, H = state.chatBox.height
        let shape = RoundedRectangle(cornerRadius: 32, style: .continuous)
        let content = min(1, max(0, (pop - 0.42) / 0.45))
        let sx = min(1, max(0.3, state.notchWidth / W)) + (1 - min(1, max(0.3, state.notchWidth / W))) * min(1, pop)
        let sy = min(1, max(0.1, state.notchHeight / H)) + (1 - min(1, max(0.1, state.notchHeight / H))) * min(1, pop)
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if state.sidebarOpen {
                    VStack(spacing: 0) {
                        Text("Chats").font(Theme.ui(12)).foregroundStyle(Theme.fg4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 24).padding(.top, 22).padding(.bottom, 6)
                        ChatListView(state: state, chat: chat, compact: true)
                    }
                    .frame(width: Self.sidebarWidth)
                    Rectangle().fill(Theme.line).frame(width: 1).padding(.vertical, 18)
                }
                main
            }
            .frame(width: W, height: H)
            .tandemGlass(cornerRadius: 32)
            .opacity(content)
            .shadow(color: .black.opacity(0.30 * Double(content)), radius: 18, y: 8)
            .scaleEffect(x: sx, y: sy, anchor: .top)
            .offset(y: -state.destTop * (1 - min(1, pop)))
            .padding(.top, state.destTop)
            Spacer(minLength: 0)
        }
    }

    private var main: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Mascot(state: state).frame(width: 38, height: 38).offset(y: -2)
                StatusLineView(status: state.liveStatus)
                StopWorkButton(state: state)
                Button(state.sidebarOpen ? "Hide chats" : "Chats") {
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) { state.sidebarOpen.toggle() }
                }
                .buttonStyle(.plain)
                .font(Theme.ui(12)).foregroundStyle(Theme.fg4)
                .padding(.horizontal, 6).padding(.vertical, 6).contentShape(Rectangle())
                if !chat.messages.isEmpty {
                    Button("Clear") { chat.clear() }.buttonStyle(.plain)
                        .font(Theme.ui(12)).foregroundStyle(Theme.fg4)
                        .padding(.horizontal, 6).padding(.vertical, 6).contentShape(Rectangle())
                }
                Button("Close") { state.onEscape?() }.buttonStyle(.plain)
                    .font(Theme.ui(12)).foregroundStyle(Theme.fg4)
                    .padding(.horizontal, 6).padding(.vertical, 6).contentShape(Rectangle())
            }
            .padding(.leading, 16).padding(.trailing, 18).padding(.top, 16).padding(.bottom, 4)

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 12) {
                        if chat.messages.isEmpty && !showLiveReply && liveUser == nil {
                            Text("Nothing here yet. Say \u{201C}hey tandem\u{201D} or type below.")
                                .font(Theme.ui(13)).foregroundStyle(Theme.fg4)
                                .frame(maxWidth: .infinity).padding(.top, 60)
                        }
                        ForEach(Array(chat.messages.enumerated()), id: \.element.id) { i, m in
                            VStack(alignment: .leading, spacing: 6) {
                                if i == 0 || m.date.timeIntervalSince(chat.messages[i - 1].date) > 15 * 60 {
                                    Text(Self.stamp(m.date)).font(Theme.ui(11)).foregroundStyle(Theme.fg4)
                                        .frame(maxWidth: .infinity).padding(.vertical, 2)
                                }
                                if m.role == .user { UserBubble(text: m.text) } else { AssistantBlock(msg: m, state: state).id(m.id) }
                            }
                        }
                        if let n = liveUnheard { NotHeardNote(unheard: n) }
                        if let u = liveUser { UserBubble(text: u, dim: true).transition(.opacity) }
                        if showLiveReply {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 0) {
                                    RichText(text: state.reply, live: state.replyIsLive)
                                    Spacer(minLength: 24)
                                }
                                StreamingMark()
                            }
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(.horizontal, 18).padding(.vertical, 8)
                    .animation(.easeOut(duration: 0.2), value: liveUser != nil)
                }
                .defaultScrollAnchor(.bottom)
                .mask(VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 18)
                    Color.black
                })
                .onChange(of: chat.messages.count) { _, _ in withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) } }
                .onChange(of: chat.current.id) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
                .onChange(of: state.reply) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
                .onChange(of: state.transcript) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
                .onChange(of: state.expandedDetails) { old, new in
                    guard let id = new.subtracting(old).first else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo(id, anchor: .bottom) } }
                }
                .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
            }

            QueuedFollowUpsView(state: state, inset: 18)
                .animation(.spring(response: 0.5, dampingFraction: 0.8), value: state.queued)
            field.padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 16)
        }
    }

    private static func stamp(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(d) ? "h:mm a" : "EEE h:mm a"
        return f.string(from: d)
    }
}
