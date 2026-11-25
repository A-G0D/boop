import SwiftUI

enum VoiceIconMode: Equatable { case idle, listening, thinking, speaking }

/// Lucide `audio-lines` and `loader` (ISC licence, lucide.dev), drawn from the real 24x24 geometry with a 2pt round stroke.
/// Every bar is a damped spring, so heights ease and overshoot a little instead of jumping.
/// Idle: bars at rest with a slow shimmer travelling across them. Listening: the bars collapse to dots that rise from the
/// centre out with the mic (a slow breathing pulse while it is quiet). Speaking: full bars follow Tandem's voice, with a
/// kick on stressed syllables. Thinking: the loader turns with an eased, breathing speed.
struct VoiceIcon: View {
    var mode: VoiceIconMode
    var level: Float = 0        // mic level 0..1
    var speakLevel: Float = 0   // Tandem output level 0..1
    var size: CGFloat = 26

    @State private var model = VoiceIconModel()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            Canvas { ctx, sz in
                model.draw(&ctx, size: sz, t: t, mode: mode, mic: CGFloat(level), voice: CGFloat(speakLevel))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

final class VoiceIconModel: @unchecked Sendable {
    // audio-lines: x, centre y, half height (from the SVG: M2 10v3, M6 6v11, M10 3v18, M14 8v7, M18 5v13, M22 10v3)
    private static let bars: [(x: CGFloat, cy: CGFloat, half: CGFloat)] = [
        (2, 11.5, 1.5), (6, 11.5, 5.5), (10, 12, 9), (14, 11.5, 3.5), (18, 11.5, 6.5), (22, 11.5, 1.5)
    ]
    /// Listening: how much each bar reacts (centre first).
    private static let listenGain: [CGFloat] = [0.35, 0.75, 1.0, 1.0, 0.75, 0.35]
    // loader spokes, from the SVG
    private static let spokes: [(CGPoint, CGPoint)] = [
        (CGPoint(x: 12, y: 2), CGPoint(x: 12, y: 6)), (CGPoint(x: 16.2, y: 7.8), CGPoint(x: 19.1, y: 4.9)),
        (CGPoint(x: 18, y: 12), CGPoint(x: 22, y: 12)), (CGPoint(x: 16.2, y: 16.2), CGPoint(x: 19.1, y: 19.1)),
        (CGPoint(x: 12, y: 18), CGPoint(x: 12, y: 22)), (CGPoint(x: 4.9, y: 19.1), CGPoint(x: 7.8, y: 16.2)),
        (CGPoint(x: 2, y: 12), CGPoint(x: 6, y: 12)), (CGPoint(x: 4.9, y: 4.9), CGPoint(x: 7.8, y: 7.8))
    ]

    private var halfs: [CGFloat] = VoiceIconModel.bars.map(\.half)
    private var halfVel = [CGFloat](repeating: 0, count: 6)
    private var wThink: CGFloat = 0, wThinkV: CGFloat = 0
    private var mic: CGFloat = 0, micSlow: CGFloat = 0
    private var voice: CGFloat = 0, voiceSlow: CGFloat = 0
    private var spin: CGFloat = 0          // loader head position (spokes)
    private var kick: CGFloat = 0
    private var last: Double = 0

    private func follow(_ v: CGFloat, to target: CGFloat, attack: CGFloat, release: CGFloat, dt: CGFloat) -> CGFloat {
        v + (target - v) * (1 - exp(-dt * (target > v ? attack : release)))
    }

    func draw(_ ctx: inout GraphicsContext, size: CGSize, t: Double, mode: VoiceIconMode, mic micIn: CGFloat, voice voiceIn: CGFloat) {
        let dt = CGFloat(min(0.05, max(0.001, last == 0 ? 0.016 : t - last)))
        last = t
        let tt = CGFloat(t)
        mic = follow(mic, to: min(1, max(0, micIn)), attack: 22, release: 7, dt: dt)
        micSlow = follow(micSlow, to: mic, attack: 2.5, release: 2.5, dt: dt)
        voice = follow(voice, to: min(1, max(0, voiceIn)), attack: 18, release: 6, dt: dt)
        voiceSlow = follow(voiceSlow, to: voice, attack: 3, release: 3, dt: dt)
        if mode == .speaking, voice - voiceSlow > 0.1 { kick = max(kick, 1) }
        kick = follow(kick, to: 0, attack: 0, release: 7, dt: dt)

        // the crossfade bars <-> loader is a spring too (a slight overshoot reads as a soft pop)
        let aT = 160 * ((mode == .thinking ? 1 : 0) - wThink) - 20 * wThinkV
        wThinkV += aT * dt; wThink += wThinkV * dt
        let w = min(1, max(0, wThink))

        // bar targets per mode, then springs
        for (i, b) in Self.bars.enumerated() {
            let fi = CGFloat(i)
            var target: CGFloat
            switch mode {
            case .idle, .thinking:
                target = b.half * (0.82 + 0.18 * sin(tt * 1.4 - fi * 0.75))
            case .listening:
                let breath = 0.12 + 0.1 * (0.5 + 0.5 * sin(tt * 2.2 - abs(fi - 2.5) * 0.9))
                let n = 0.75 + 0.25 * sin(tt * 8.3 + fi * 1.9)
                target = 0.01 + 9 * Self.listenGain[i] * (breath * (1 - min(1, mic * 3)) + mic * n * 0.9)
            case .speaking:
                let n = (0.8 + 0.4 * sin(tt * 9.1 + fi * 1.7)) * (0.75 + 0.25 * sin(tt * 4.3 + fi * 2.3))
                target = b.half * (0.28 + voice * 1.05 * n + 0.25 * kick)
            }
            target = min(10, max(0.01, target))
            let a = 520 * (target - halfs[i]) - 24 * halfVel[i]
            halfVel[i] += a * dt
            halfs[i] = max(0.01, halfs[i] + halfVel[i] * dt)
        }

        let k = min(size.width, size.height) / 24
        let ox = (size.width - 24 * k) / 2, oy = (size.height - 24 * k) / 2
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * k, y: oy + y * k) }
        let style = StrokeStyle(lineWidth: 2 * k, lineCap: .round, lineJoin: .round)

        // a very faint disc keeps the glyph from floating
        ctx.fill(Path(ellipseIn: CGRect(x: 0, y: 0, width: size.width, height: size.height)), with: .color(.white.opacity(0.05)))

        let wBars = 1 - w
        if wBars > 0.01 {
            for (i, b) in Self.bars.enumerated() {
                let fi = CGFloat(i)
                // idle shimmer: a soft brightness wave travels left to right
                let shimmer: CGFloat = mode == .idle ? 0.1 * max(0, sin(tt * 1.6 - fi * 0.9)) : 0
                let alpha = (0.8 + shimmer) * wBars
                var p = Path()
                let h = halfs[i] * (0.6 + 0.4 * wBars)
                p.move(to: pt(b.x, 11.75 - h)); p.addLine(to: pt(b.x, 11.75 + h))
                ctx.stroke(p, with: .color(.white.opacity(Double(min(0.95, alpha)))), style: style)
            }
        }
        if w > 0.01 {
            // eased speed: the loader breathes between quicker and slower turns
            spin += dt * (5.5 + 2.5 * CGFloat(sin(t * 1.3)))
            let head = spin.truncatingRemainder(dividingBy: 8)
            var g = ctx
            let c = pt(12, 12)
            g.translateBy(x: c.x, y: c.y); g.scaleBy(x: 0.7 + 0.3 * w, y: 0.7 + 0.3 * w); g.translateBy(x: -c.x, y: -c.y)
            for (i, s) in Self.spokes.enumerated() {
                var d = head - CGFloat(i); if d < 0 { d += 8 }
                let a = 0.22 + 0.68 * pow(max(0, 1 - d / 5), 1.6)
                var p = Path(); p.move(to: pt(s.0.x, s.0.y)); p.addLine(to: pt(s.1.x, s.1.y))
                g.stroke(p, with: .color(.white.opacity(Double(a * w))), style: style)
            }
        }
    }
}
