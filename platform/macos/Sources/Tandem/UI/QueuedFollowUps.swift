import SwiftUI

/// Follow-ups heard while the agent is still working. Each waits its turn; the x drops one.
/// Drawn only when something is queued: up to three rows, "Next" then "Then". Reads State, calls closures.
struct QueuedFollowUpsView: View {
    @ObservedObject var state: AppState
    var inset: CGFloat = 20

    static let rowH: CGFloat = 24
    static let vPad: CGFloat = 4
    static let maxRows = 3

    /// Height the strip needs for `count` queued items (0 when empty). The island adds this to its own height maths.
    static func height(count: Int) -> CGFloat {
        count == 0 ? 0 : CGFloat(min(count, maxRows)) * rowH + vPad * 2
    }

    var body: some View {
        let items = Array(state.queued.prefix(Self.maxRows).enumerated())
        if !items.isEmpty {
            VStack(spacing: 0) {
                ForEach(items, id: \.element.id) { i, q in
                    HStack(spacing: 8) {
                        Text(i == 0 ? "Next" : "Then")
                            .font(Theme.ui(11, .medium)).foregroundStyle(Theme.fg4)
                            .frame(width: 32, alignment: .leading)
                            .accessibilityHidden(true)
                        Text(q.text)
                            .font(Theme.ui(12)).foregroundStyle(Theme.fg3)
                            .lineLimit(1).truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityLabel("\(i == 0 ? "Next" : "Then"): \(q.text)")
                        Button { state.onRemoveQueued?(q.id) } label: {
                            Image(systemName: "xmark").font(.system(size: 9, weight: .medium))
                                .foregroundStyle(Theme.fg4)
                                .frame(width: Self.rowH, height: Self.rowH)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Remove")
                        .accessibilityLabel("Remove queued follow-up: \(q.text)")
                    }
                    .frame(height: Self.rowH)
                }
            }
            .padding(.horizontal, inset).padding(.vertical, Self.vPad)
        }
    }
}

/// Quiet stop control for the pill and chat header: shown while a turn is running or Tandem is speaking.
struct StopWorkButton: View {
    @ObservedObject var state: AppState

    var body: some View {
        if state.turnRunning || state.speaking {
            Button { state.onStopWork?() } label: {
                Image(systemName: "stop.fill").font(.system(size: 11))
                    .foregroundStyle(Theme.fg3)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Stop")
            .accessibilityLabel("Stop Tandem")
        }
    }
}
