import SwiftUI

/// Tokens from Tandem Studio DESIGN.md: white-alpha on dark glass, one muted violet accent, no gradients.
enum Theme {
    static let fg1 = Color.white.opacity(0.93)
    static let fg2 = Color.white.opacity(0.78)
    static let fg3 = Color.white.opacity(0.58)
    static let fg4 = Color.white.opacity(0.48)
    static let fill3 = Color.white.opacity(0.09)
    static let line = Color.white.opacity(0.07)
    static let lineStrong = Color.white.opacity(0.12)
    static let accent = Color(red: 0.545, green: 0.486, blue: 0.941)   // #8B7CF0
    static let glassTint = Color(red: 0.10, green: 0.105, blue: 0.11).opacity(0.80) // mat-float, a touch denser so bright pages behind do not wash it out
    static let send = Color(red: 0.93, green: 0.93, blue: 0.94)
    static let sendFg = Color(red: 0.23, green: 0.23, blue: 0.24)

    static func ui(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .custom("Inter", size: size).weight(weight)
    }
}

extension View {
    /// Dark low-alpha liquid glass with a hairline edge.
    @ViewBuilder
    func tandemGlass(cornerRadius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular.tint(Theme.glassTint), in: shape)
                .overlay(shape.strokeBorder(Theme.line, lineWidth: 1))
        } else {
            self.background(.ultraThinMaterial, in: shape)
                .background(shape.fill(Theme.glassTint))
                .overlay(shape.strokeBorder(Theme.lineStrong, lineWidth: 1))
        }
    }
}
