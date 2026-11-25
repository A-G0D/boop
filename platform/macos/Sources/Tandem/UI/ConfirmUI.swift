import SwiftUI

/// The confirm card (docs/DESIGN.md "Confirm dialog"): fillSubtle, radius 16, hairline. Line 1 the action in a plain sentence, line 2
/// the consequence (text4) and the time left. Secondary "Cancel" left, primary right; danger text only for external sends/calls/deletes.
/// Enter confirms only when the primary is focused; Esc cancels. Not mounted in the pill yet: AppController owns the overlay.
struct ConfirmCard: View {
    typealias T = DesignTokens
    let request: ConfirmRequest
    var now: Date = Date()
    var onAnswer: (Bool) -> Void
    @FocusState private var primaryFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: T.Space.lg) {
            VStack(alignment: .leading, spacing: T.Space.xs) {
                Text(request.description)
                    .font(T.Typography.row.font).foregroundStyle(T.Colors.text1.dynamic)
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(request.consequence)  \u{00B7}  cancels in \(request.secondsLeft(now)) s")
                    .font(T.Typography.small.font).foregroundStyle(T.Colors.text4.dynamic)
            }
            HStack(spacing: T.Space.md) {
                Button { onAnswer(false) } label: {
                    Text("Cancel").font(T.Typography.title.font).foregroundStyle(T.Colors.text1.dynamic)
                        .padding(.horizontal, T.Space.xl).frame(minHeight: T.Size.hitMin)
                        .background(Capsule().fill(T.Colors.fill.dynamic))
                }
                .buttonStyle(.plain).keyboardShortcut(.cancelAction)
                Spacer(minLength: 0)
                Button { onAnswer(true) } label: {
                    Text(request.risk == .external ? "Yes, do it" : "Yes").font(T.Typography.title.font)
                        .foregroundStyle(request.risk == .external ? T.Colors.danger.dynamic : T.Colors.actionFg.dynamic)
                        .padding(.horizontal, T.Space.xl).frame(minHeight: T.Size.hitMin)
                        .background(Capsule().fill(request.risk == .external ? T.Colors.fill.dynamic : T.Colors.action.dynamic))
                        .overlay(Capsule().strokeBorder(T.Colors.accent.dynamic, lineWidth: primaryFocused ? 2 : 0))
                }
                .buttonStyle(.plain).focusable().focused($primaryFocused)
                .onKeyPress(.return) { primaryFocused ? { onAnswer(true); return .handled }() : .ignored }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, T.Space.lg)
        .background(RoundedRectangle(cornerRadius: T.Radius.card, style: .continuous).fill(T.Colors.fillSubtle.dynamic))
        .overlay(RoundedRectangle(cornerRadius: T.Radius.card, style: .continuous).strokeBorder(T.Colors.line.dynamic, lineWidth: T.Size.hairline))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Confirmation needed: \(request.description)")
    }
}
