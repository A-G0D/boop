import SwiftUI

private let ink = Color(red: 0.09, green: 0.09, blue: 0.10)
private let pebble = Color(red: 0.965, green: 0.965, blue: 0.972)

/// Tandem, the mascot: a soft pebble with a pair of ears (the "tandem" pair).
/// Drawn in one Canvas from shapes; every feature is a damped spring (MascotRig) chasing a pose (MascotPoses.swift).
/// `Mascot(state:)` drives itself from the app (phase, levels, activity, model cues); `Mascot(mood:)` shows a fixed mood.
struct Mascot: View {
    var mood: MascotMood
    var level: Float = 0
    var speakLevel: Float = 0
    private var state: AppState?
    @State private var rig = MascotRig()

    init(mood: MascotMood, level: Float = 0, speakLevel: Float = 0) {
        self.mood = mood; self.level = level; self.speakLevel = speakLevel; self.state = nil
    }
    init(state: AppState) {
        self.mood = .awake; self.state = state
    }

    var body: some View {
        GeometryReader { g in
            let s = min(g.size.width, g.size.height)
            let side = s * MascotRig.pad
            TimelineView(.animation(minimumInterval: 1.0 / 60)) { tl in
                let t = tl.date.timeIntervalSinceReferenceDate
                let src = source()
                Canvas { ctx, size in
                    rig.frame(&ctx, size: size, t: t, source: src)
                }
                .frame(width: side, height: side)
            }
            .frame(width: g.size.width, height: g.size.height)
        }
        .accessibilityHidden(true)
    }

    private func source() -> MascotRig.Source {
        guard let state else { return .fixed(mood, level, speakLevel) }
        return MainActor.assumeIsolated {
            .live(MascotInput(phase: state.phase, transcriptEmpty: state.transcript.isEmpty, speaking: state.speaking,
                              level: state.level, speakLevel: state.speakLevel, activity: state.activity,
                              interrupted: state.unheardNote != nil),
                  state.mascotCues)
        }
    }
}

/// Per-view animation state: springs, blink and saccade timers, level followers, the director.
final class MascotRig: @unchecked Sendable {
    enum Source { case fixed(MascotMood, Float, Float), live(MascotInput, MascotCueState) }

    /// The canvas is this much larger than the layout frame so hops, stretches and ears never clip.
    static let pad: CGFloat = 1.6

    private(set) var pos: [CGFloat] = MascotPose.neutral
    private var vel = [CGFloat](repeating: 0, count: MCh.allCases.count)
    private var last: Double = 0
    private var director = MascotDirector()
    private(set) var mood: MascotMood = .awake
    private var moodStart: Double = 0
    private var slotStart: Double = -1
    private var seed: Double = 0
    private var rngState: UInt64 = 0x9E3779B97F4A7C15
    // blinks and saccades
    private var nextBlink: Double = 0
    private var blinkAt: Double = -10
    private var secondBlink: Double = -10
    private var nextSaccade: Double = 0
    private var saccade = CGSize.zero
    // level followers and kicks
    private var micFast: CGFloat = 0, micSlow: CGFloat = 0
    private var voiceFast: CGFloat = 0, voiceSlow: CGFloat = 0
    private var lastKick: Double = 0, lastNod: Double = 0
    private var lastVoiceSeen: Double = 0
    private var hopVelPrev: CGFloat = 0
    /// Frames drawn (the demo uses it to measure the frame rate).
    private(set) var frames = 0

    private func rnd() -> Double {
        rngState &+= 0x9E3779B97F4A7C15
        var z = rngState
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return Double((z ^ (z >> 31)) >> 11) / Double(1 << 53)
    }

    func frame(_ ctx: inout GraphicsContext, size: CGSize, t: Double, source: Source) {
        frames += 1
        let dt = last == 0 ? 1.0 / 60 : min(1.0 / 20, max(1.0 / 400, t - last))
        last = t
        // resolve the mood
        var want: MascotMood
        var mic: Float = 0, voice: Float = 0
        var slot: MascotCueState.Slot?
        switch source {
        case let .fixed(m, l, v): want = m; mic = l; voice = v
        case let .live(input, cues):
            let r = director.update(input, model: cues, now: t)
            want = r.mood; slot = r.cue; mic = input.level; voice = input.speakLevel
        }
        let restart = slot.map { $0.start != slotStart } ?? false
        if want != mood || restart {
            if want != mood { vel[MCh.squash.rawValue] -= 0.7; vel[MCh.y.rawValue] += 0.1 }   // every change reads as a small bounce
            mood = want; moodStart = t; seed = rnd()
        }
        slotStart = slot?.start ?? -1
        step(t: t, dt: dt, mic: CGFloat(min(1, max(0, mic))), voice: CGFloat(min(1, max(0, voice))))
        draw(&ctx, size: size, t: t)
    }

    // MARK: physics

    private func step(t: Double, dt: Double, mic: CGFloat, voice voiceIn: CGFloat) {
        let fdt = CGFloat(dt)
        func follow(_ v: CGFloat, _ x: CGFloat, _ up: CGFloat, _ down: CGFloat) -> CGFloat {
            v + (x - v) * (1 - exp(-fdt * (x > v ? up : down)))
        }
        // Tandem's voice; when speaking with no level (no audio device), a soft synthetic syllable rhythm keeps the mouth alive
        var voice = voiceIn
        if voice > 0.02 { lastVoiceSeen = t }
        if mood == .speaking, t - lastVoiceSeen > 0.4, t - moodStart > 0.35 {
            voice = max(0, 0.32 + 0.3 * CGFloat(sin(t * 11.3) * sin(t * 3.7)) + 0.12 * CGFloat(sin(t * 23.0)))
        }
        voiceFast = follow(voiceFast, voice, 30, 12); voiceSlow = follow(voiceSlow, voice, 3, 3)
        micFast = follow(micFast, mic, 25, 8); micSlow = follow(micSlow, mic, 2.5, 2.5)

        let lt = t - moodStart
        let pose = MascotPose.make(mood, MascotDrive(lt: lt, t: t, mic: micFast, voice: voiceFast, seed: seed))

        // stressed syllables: ears and head bounce
        if mood == .speaking, voiceFast - voiceSlow > 0.1, t - lastKick > 0.16 {
            lastKick = t
            vel[MCh.y.rawValue] -= 0.32; vel[MCh.earL.rawValue] -= 110; vel[MCh.earR.rawValue] += 110; vel[MCh.squash.rawValue] += 1.2
        }
        // the user's speech energy: nod along
        if (mood == .hearing || mood == .listening), micFast - micSlow > 0.08, t - lastNod > 0.3 {
            lastNod = t
            vel[MCh.y.rawValue] += 0.45; vel[MCh.squash.rawValue] -= 1.1; vel[MCh.earR.rawValue] += 60
        }

        // substeps keep the stiff springs stable at any frame rate
        let n = max(1, Int(ceil(dt / (1.0 / 240))))
        let h = CGFloat(dt / Double(n))
        let target = pose.v
        for _ in 0..<n {
            let ai = { (c: MCh) -> CGFloat in
                let sp = c.spring
                return sp.k * (target[c.rawValue] - self.pos[c.rawValue]) - sp.c * self.vel[c.rawValue]
            }
            let accY = max(-40, min(40, ai(.hop) + ai(.y)))
            let accRot = max(-3000, min(3000, ai(.rot)))
            for c in MCh.allCases {
                var a = ai(c)
                // secondary motion: ears lag behind the body (free fall lifts them, landings flop them out)
                if c == .earL { a += 360 * accY - 0.35 * accRot }
                if c == .earR { a -= 360 * accY + 0.35 * accRot }
                vel[c.rawValue] += a * h
                pos[c.rawValue] += vel[c.rawValue] * h
            }
        }
        pos[MCh.earL.rawValue] = max(-95, min(40, pos[MCh.earL.rawValue]))
        pos[MCh.earR.rawValue] = max(-40, min(95, pos[MCh.earR.rawValue]))

        // blinks on a random timer, sometimes doubled
        if t > nextBlink {
            if pose.blink && pos[MCh.arcL.rawValue] < 0.3 {
                blinkAt = t
                secondBlink = rnd() < 0.22 ? t + 0.24 : -10
            }
            nextBlink = t + 2.2 + rnd() * 3.6
        }
        if !pose.blink { blinkAt = -10; secondBlink = -10 }
        // micro-saccades
        if t > nextSaccade {
            saccade = pose.saccade ? CGSize(width: (rnd() - 0.5) * 0.026, height: (rnd() - 0.5) * 0.016) : .zero
            nextSaccade = t + 0.7 + rnd() * 1.8
        }
        if !pose.saccade { saccade = .zero }
        breath = 1 + 0.01 * pose.breathe * CGFloat(1 + sin(2 * .pi * pose.breatheHz * t))
    }
    private var breath: CGFloat = 1

    private func blinkFactor(_ t: Double) -> CGFloat {
        func one(_ at: Double) -> CGFloat {
            let p = (t - at) / 0.15
            return p >= 0 && p < 1 ? CGFloat(sin(.pi * p)) : 0
        }
        return 1 - 0.94 * max(one(blinkAt), one(secondBlink))
    }

    // MARK: drawing (unit coordinates: the mascot's layout square is 0...1)

    private func p(_ c: MCh) -> CGFloat { pos[c.rawValue] }

    private func draw(_ ctx: inout GraphicsContext, size: CGSize, t: Double) {
        let S = min(size.width, size.height)
        let s = S / Self.pad
        let ox = (size.width - s) / 2, oy = (size.height - s) / 2
        let squash = max(0.8, min(1.2, p(.squash)))
        let sc = p(.scale) * breath
        let sy = squash * sc
        let sx = sc * (1 + (1 - squash) * 0.6)

        var g = ctx
        g.translateBy(x: ox + p(.x) * s, y: oy + (p(.y) + p(.hop)) * s)
        g.translateBy(x: 0.5 * s, y: 0.96 * s)
        g.rotate(by: .degrees(Double(p(.rot))))
        g.scaleBy(x: sx, y: sy)
        g.translateBy(x: -0.5 * s, y: -0.96 * s)

        // silhouette with one soft shadow
        g.drawLayer { l in
            l.addFilter(.shadow(color: .black.opacity(0.28), radius: s * 0.045, x: 0, y: s * 0.03))
            l.scaleBy(x: s, y: s)
            for (cx, ang, fold) in [(0.265, p(.earL), p(.foldL)), (0.735, p(.earR), p(.foldR))] {
                var e = l
                e.translateBy(x: cx, y: 0.3226)
                e.rotate(by: .degrees(Double(ang)))
                let fh = max(0.5, min(1.25, fold))
                let h = 0.28 * fh, w: CGFloat = 0.17
                e.fill(Path(roundedRect: CGRect(x: -w / 2, y: -0.92 * h, width: w, height: h), cornerRadius: w / 2, style: .continuous),
                       with: .color(pebble))
                let inner = CGRect(x: -w / 2 + 0.045, y: -0.92 * h + 0.045 * fh, width: w - 0.09, height: max(0.02, h - 0.145 * fh))
                let innerPath = Path(roundedRect: inner, cornerRadius: (w - 0.09) / 2, style: .continuous)
                e.fill(innerPath, with: .color(ink.opacity(0.10)))
                let acc = max(0, min(1, p(.accent)))
                if acc > 0.01 { e.fill(innerPath, with: .color(Theme.accent.opacity(0.85 * acc))) }
            }
            l.fill(Path(roundedRect: CGRect(x: 0.08, y: 0.27, width: 0.84, height: 0.70), cornerRadius: 0.33, style: .continuous),
                   with: .color(pebble))
        }

        g.scaleBy(x: s, y: s)
        // cheeks
        let blush = max(0, min(1, p(.blush)))
        for cx in [0.23, 0.77] as [CGFloat] {
            g.fill(Path(ellipseIn: CGRect(x: cx - 0.05 - 0.01 * blush, y: 0.69 - 0.0325, width: 0.10 + 0.02 * blush, height: 0.065)),
                   with: .color(ink.opacity(0.07 + 0.11 * blush)))
        }
        // eyes
        let lookX = p(.lookX) + saccade.width, lookY = p(.lookY) + saccade.height
        let blinkF = blinkFactor(t)
        let mag = max(0, min(1, p(.magnifier)))
        for (i, ex) in [0.325, 0.675].enumerated() {
            let left = i == 0
            let c = CGPoint(x: ex + lookX, y: 0.585 + lookY)
            let eScale = max(0.6, p(.eyeScale)) * (left ? 1 : 1 + 0.32 * mag)
            let open = max(0, (left ? p(.openL) : p(.openR))) * blinkF
            let arc = left ? p(.arcL) : p(.arcR)
            let arcMix = min(1, abs(arc))
            let w = 0.085 * eScale, hFull = 0.125 * eScale
            // arcs replace the eye by squeezing it shut first (no half-transparent grey eyes mid-change)
            let squeeze = max(0, 1 - arcMix * 1.6)
            let h = max(0.008, hFull * min(1.3, open) * squeeze)
            if squeeze > 0.01 {
                g.fill(Path(ellipseIn: CGRect(x: c.x - w / 2, y: c.y - h / 2, width: w, height: h)), with: .color(ink))
                // lids: pebble-coloured, slanted (positive tilt = sad outer corners, negative = determined inner corners)
                let lid = max(0, min(0.9, p(.lid)))
                if lid > 0.02 {
                    var lg = g
                    let edgeY = c.y - h / 2 + lid * h
                    lg.translateBy(x: c.x, y: edgeY)
                    lg.rotate(by: .degrees(Double(left ? -p(.lidTilt) : p(.lidTilt))))
                    lg.fill(Path(CGRect(x: -0.075, y: -0.16, width: 0.15, height: 0.16)), with: .color(pebble))
                }
            }
            let arcAlpha = Double(max(0, min(1, (arcMix - 0.35) / 0.4)))
            if arcAlpha > 0.01 {
                var a = Path()
                if arc > 0 {   // happy ^
                    a.move(to: CGPoint(x: c.x - 0.047, y: c.y + 0.014))
                    a.addQuadCurve(to: CGPoint(x: c.x + 0.047, y: c.y + 0.014), control: CGPoint(x: c.x, y: c.y - 0.05))
                } else {       // closed, sleeping
                    a.move(to: CGPoint(x: c.x - 0.045, y: c.y - 0.004))
                    a.addQuadCurve(to: CGPoint(x: c.x + 0.045, y: c.y - 0.004), control: CGPoint(x: c.x, y: c.y + 0.04))
                }
                g.stroke(a, with: .color(ink.opacity(arcAlpha)), style: StrokeStyle(lineWidth: 0.034, lineCap: .round))
            }
        }
        // magnifier held over the right eye
        if mag > 0.01 {
            let c = CGPoint(x: 0.675 + lookX, y: 0.585 + lookY)
            let r: CGFloat = 0.088 * (0.7 + 0.3 * mag)
            var lens = Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
            let a0 = CGPoint(x: c.x + r * 0.72, y: c.y + r * 0.72)
            lens.move(to: a0); lens.addLine(to: CGPoint(x: a0.x + 0.07, y: a0.y + 0.07))
            g.stroke(lens, with: .color(ink.opacity(Double(mag))), style: StrokeStyle(lineWidth: 0.026, lineCap: .round))
        }
        // mouth
        let mw = 0.13 * max(0.3, p(.mouthWide)), mh: CGFloat = 0.09
        let rect = CGRect(x: 0.5 - mw / 2, y: 0.715 - mh / 2, width: mw, height: mh)
        let open = max(0, p(.mouthOpen))
        let mouth = MascotMouth.path(in: rect, smile: max(-1, min(1.1, p(.smile))), open: open)
        if open > 0.04 { g.fill(mouth, with: .color(ink.opacity(Double(min(1, open * 3))))) }
        g.stroke(mouth, with: .color(ink), style: StrokeStyle(lineWidth: 0.032, lineCap: .round, lineJoin: .round))

        // a question mark beside the head, made of an arc and a dot (outside the body transform's tilt, but moves with it)
        let q = max(0, min(1, p(.question)))
        if q > 0.02 {
            var qg = ctx
            qg.translateBy(x: ox + (p(.x) + 0.97) * s, y: oy + (p(.y) + p(.hop) + 0.16 + 0.012 * CGFloat(sin(t * 3))) * s)
            qg.scaleBy(x: s * (0.6 + 0.4 * q), y: s * (0.6 + 0.4 * q))
            var path = Path()
            path.move(to: CGPoint(x: -0.045, y: -0.035))
            path.addCurve(to: CGPoint(x: 0.0, y: 0.03), control1: CGPoint(x: -0.045, y: -0.1), control2: CGPoint(x: 0.07, y: -0.09))
            path.addLine(to: CGPoint(x: 0.0, y: 0.045))
            qg.stroke(path, with: .color(.white.opacity(0.78 * Double(q))), style: StrokeStyle(lineWidth: 0.034, lineCap: .round, lineJoin: .round))
            qg.fill(Path(ellipseIn: CGRect(x: -0.02, y: 0.075, width: 0.04, height: 0.04)), with: .color(.white.opacity(0.78 * Double(q))))
        }
    }
}

enum MascotMouth {
    static func path(in r: CGRect, smile: CGFloat, open: CGFloat) -> Path {
        var p = Path()
        let y = r.midY - r.height * 0.15
        let left = CGPoint(x: r.minX, y: y)
        let right = CGPoint(x: r.maxX, y: y)
        let dip = smile * r.height * 0.55
        p.move(to: left)
        p.addQuadCurve(to: right, control: CGPoint(x: r.midX, y: y + dip * 1.6))
        if open > 0.04 {
            p.addQuadCurve(to: left, control: CGPoint(x: r.midX, y: y + dip * 1.6 + open * r.height * 1.4))
            p.closeSubpath()
        }
        return p
    }
}
