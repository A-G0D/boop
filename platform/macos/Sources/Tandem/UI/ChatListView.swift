import SwiftUI

/// The pill body while "Chats" is open: a New chat row, then recent chats, newest first.
struct ChatListView: View {
    @ObservedObject var state: AppState
    @ObservedObject var chat: ChatStore
    @State private var hover: UUID?
    @State private var hoverNew = false
    var compact = false          // sidebar of the large chat view: title and age only

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 2) {
                Button { state.onOpenChat?(nil) } label: {
                    HStack {
                        Text("New chat").font(Theme.ui(14, .medium)).foregroundStyle(Theme.fg1)
                        Spacer()
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(hoverNew ? Theme.fill3 : .clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hoverNew = $0 }

                if chat.chats.isEmpty {
                    Text("No earlier chats yet.").font(Theme.ui(13)).foregroundStyle(Theme.fg4)
                        .frame(maxWidth: .infinity).padding(.top, 18)
                }
                ForEach(chat.chats) { c in
                    Button { state.onOpenChat?(c.id) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text(c.title).font(Theme.ui(14, c.id == chat.current.id ? .medium : .regular)).foregroundStyle(Theme.fg1).lineLimit(1)
                                if !compact {
                                    Spacer(minLength: 8)
                                    Text(Self.ago(c.updated)).font(Theme.ui(11)).foregroundStyle(Theme.fg4).lineLimit(1)
                                }
                            }
                            if compact { Text(Self.ago(c.updated)).font(Theme.ui(11)).foregroundStyle(Theme.fg4).lineLimit(1) }
                            if !c.preview.isEmpty && !compact {
                                Text(c.preview).font(Theme.ui(12)).foregroundStyle(Theme.fg4).lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(c.id == chat.current.id ? Theme.fill3 : (hover == c.id ? Color.white.opacity(0.05) : .clear)))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hover = $0 ? c.id : (hover == c.id ? nil : hover) }
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 4)
            .animation(.easeOut(duration: 0.12), value: hover)
            .animation(.easeOut(duration: 0.12), value: hoverNew)
        }
        .mask(
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 10)
                Color.black
            }
        )
    }

    static func ago(_ d: Date, now: Date = Date()) -> String {
        let s = max(0, now.timeIntervalSince(d))
        if s < 90 { return "just now" }
        if s < 3600 { return "\(Int(s / 60)) min ago" }
        if s < 86_400 { return "\(Int(s / 3600)) h ago" }
        let days = Int(s / 86_400)
        if days == 1 { return "yesterday" }
        if days < 7 { return "\(days) days ago" }
        let f = DateFormatter(); f.dateFormat = "MMM d"
        return f.string(from: d)
    }
}
