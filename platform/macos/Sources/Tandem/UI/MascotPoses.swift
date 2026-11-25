import CoreGraphics
import Foundation

/// Animated channels of the mascot rig. Each one is a damped spring chasing the pose's target.
/// Units: positions in fractions of the mascot's size (y down), angles in degrees, the rest are factors.
enum MCh: Int, CaseIterable {
    case y, x, hop, rot, squash, scale
    case earL, earR, foldL, foldR
    case openL, openR, arcL, arcR, eyeScale, lookX, lookY, lid, lidTilt
    case smile, mouthOpen, mouthWide
    case blush, accent, question, magnifier

    /// (stiffness, damping). Underdamped where we want overshoot (ears, squash), near-critical where we want precision.
    var spring: (k: CGFloat, c: CGFloat) {
        switch self {
        case .y, .x: return (190, 15)
        case .hop: return (1400, 60)
        case .rot: return (170, 12)
        case .squash: return (430, 17)
        case .scale: return (220, 15)
        case .earL, .earR: return (230, 8)
        case .foldL, .foldR: return (240, 14)
        case .openL, .openR: return (700, 42)
        case .arcL, .arcR: return (520, 38)
        case .eyeScale: return (420, 16)
        case .lookX, .lookY: return (650, 40)
        case .lid, .lidTilt: return (380, 32)
        case .smile, .mouthWide: return (520, 34)
        case .mouthOpen: return (900, 44)
        case .blush, .accent, .question, .magnifier: return (110, 20)
        }
    }
}

/// A target pose. Neutral is the calm, awake face.
struct MascotPose {
    static let neutral: [CGFloat] = MCh.allCases.map { c in
        switch c {
        case .squash, .scale, .foldL, .foldR, .openL, .openR, .eyeScale, .mouthWide: return 1
        case .earL: return -6
        case .earR: return 6
        case .smile: return 0.45
        default: return 0
        }
    }
    var v: [CGFloat] = MascotPose.neutral
    var blink = true          // natural blinking allowed
    var saccade = true        // tiny random eye darts allowed
    var breathe: CGFloat = 1  // breathing amplitude (1 = scale 1.00...1.02)
    var breatheHz: Double = 0.33
    subscript(c: MCh) -> CGFloat {
        get { v[c.rawValue] }
        set { v[c.rawValue] = newValue }
    }
}

/// Inputs to a pose: time since the pose began (lt), global time (t), live levels and a per-entry random seed.
struct MascotDrive {
    var lt: Double
    var t: Double
    var mic: CGFloat = 0
    var voice: CGFloat = 0
    var seed: Double = 0
}

// MARK: motion helpers

private func clamp01(_ x: Double) -> Double { min(1, max(0, x)) }
private func smooth(_ x: Double) -> Double { let u = clamp01(x); return u * u * (3 - 2 * u) }
/// 0 before a, 1 after b, smooth in between.
private func ramp(_ x: Double, _ a: Double, _ b: Double) -> CGFloat { CGFloat(smooth((x - a) / (b - a))) }
/// Up a..b, hold, down c..d.
private func pulse(_ x: Double, _ a: Double, _ b: Double, _ c: Double, _ d: Double) -> CGFloat { ramp(x, a, b) * (1 - ramp(x, c, d)) }
/// A gaussian bump centred at `at`.
private func bump(_ x: Double, _ at: Double, _ w: Double) -> CGFloat { CGFloat(exp(-pow((x - at) / w, 2))) }
private func wave(_ t: Double, _ hz: Double, _ ph: Double = 0) -> CGFloat { CGFloat(sin(2 * .pi * hz * t + ph)) }
private func frac(_ x: Double) -> Double { x - floor(x) }
/// A smooth square wave (glances that hold, then switch).
private func hold(_ t: Double, _ hz: Double, _ ph: Double = 0) -> CGFloat { CGFloat(tanh(3.5 * sin(2 * .pi * hz * t + ph))) }

/// One hop: anticipation squash, stretch on take-off, parabolic arc, squash on landing. Writes hop + squash.
private func hop(_ p: inout MascotPose, _ lt: Double, at: Double, dur: Double, h: CGFloat, antic: Bool = true) {
    if antic, lt >= at - 0.11, lt < at { p[.squash] = min(p[.squash], 0.87); p[.hop] = max(p[.hop], 0.012) }
    if lt >= at, lt < at + dur {
        let u = (lt - at) / dur
        p[.hop] = -h * CGFloat(4 * u * (1 - u))
        p[.squash] = u < 0.45 ? 1.13 : 1.02
    }
    if lt >= at + dur, lt < at + dur + 0.08 { p[.squash] = 0.88 }
}
/// Repeating hops (period seconds, airborne for `duty` of it).
private func hops(_ p: inout MascotPose, _ t: Double, period: Double, h: CGFloat, duty: Double = 0.55) {
    let u = frac(t / period)
    if u < duty {
        let v = u / duty
        p[.hop] = -h * CGFloat(4 * v * (1 - v))
        if v < 0.35 { p[.squash] = max(p[.squash], 1.06) }
    } else if u < duty + 0.14 { p[.squash] = min(p[.squash], 0.9) }
}
/// Sleepy head nod: a slow droop, then a quick catch.
private func nodCycle(_ t: Double, period: Double) -> CGFloat {
    let u = frac(t / period)
    if u < 0.72 { let a = smooth(u / 0.72); return CGFloat(a * a) }
    if u < 0.82 { return CGFloat(1 - smooth((u - 0.72) / 0.10)) }
    return 0
}

extension MascotPose {
    // swiftlint:disable:next function_body_length cyclomatic_complexity
    static func make(_ m: MascotMood, _ d: MascotDrive) -> MascotPose {
        var p = MascotPose()
        let lt = d.lt, t = d.t, mic = d.mic, voice = d.voice
        switch m {
        case .sleepy:
            let nod = nodCycle(t, period: 4.6)
            p[.earL] = -40 + 3 * wave(t, 0.23); p[.earR] = 38 - 3 * wave(t, 0.19, 1)
            p[.foldL] = 0.78; p[.foldR] = 0.8
            p[.arcL] = -1; p[.arcR] = -1
            p[.smile] = 0.12; p[.mouthWide] = 0.55; p[.mouthOpen] = 0.05 + 0.05 * (0.5 + 0.5 * wave(t, 0.2))
            p[.y] = 0.03 + 0.035 * nod; p[.rot] = -3 + 8 * nod; p[.squash] = 0.96
            p.breathe = 1.6; p.breatheHz = 0.2; p.blink = false; p.saccade = false

        case .waking:
            let open = ramp(lt, 0.34, 0.46)
            p[.squash] = lt < 0.34 ? 1.14 : 1; p[.scale] = lt < 0.34 ? 1.03 : 1
            p[.arcL] = -(1 - open); p[.arcR] = -(1 - open)
            p[.eyeScale] = 1 + 0.22 * open * (1 - ramp(lt, 0.8, 1.2))
            p[.earL] = -36 + 34 * open; p[.earR] = 36 - 34 * open; p[.foldL] = 0.8 + 0.3 * open; p[.foldR] = p[.foldL]
            p[.mouthOpen] = 0.7 * pulse(lt, 0.02, 0.12, 0.28, 0.38); p[.smile] = 0.05 + 0.55 * open; p[.mouthWide] = 0.85
            p[.accent] = open
            hop(&p, lt, at: 0.46, dur: 0.26, h: 0.07)
            p.blink = lt > 1.2

        case .awake:
            let k = Int(floor(t / 4.7)), ph = frac(t / 4.7)
            let flick = ph < 0.12 ? CGFloat(sin(.pi * ph / 0.12)) : 0
            if k % 2 == 0 { p[.earL] -= 16 * flick } else { p[.earR] += 16 * flick }
            p[.smile] = 0.5; p[.mouthOpen] = 0.04

        case .listening:
            p[.earL] = -2 + 5 * mic; p[.earR] = 16 - 10 * mic + 5 * wave(t, 0.8)
            p[.foldL] = 1.06; p[.foldR] = 1.04
            p[.rot] = 5 + 5 * mic; p[.scale] = 1 + 0.08 * mic; p[.y] = 0.012 * mic; p[.x] = 0.012 * mic
            p[.eyeScale] = 1.07 + 0.22 * mic; p[.openL] = 1.05; p[.openR] = 1.05; p[.lookX] = 0.012
            p[.smile] = 0.32; p[.mouthOpen] = 0.04; p[.accent] = 1
            if lt < 0.3 { p[.foldL] = 1.14; p[.foldR] = 1.14 }

        case .hearing:
            let energy = min(1, mic * 2.5)
            p[.earL] = -1 + 4 * mic; p[.earR] = 12 - 8 * mic; p[.foldL] = 1.06; p[.foldR] = 1.06
            p[.rot] = 4 + 3 * mic; p[.scale] = 1 + 0.06 * mic
            p[.y] = 0.01 + 0.026 * max(0, wave(t, 2.1)) * energy
            p[.lookY] = 0.012 * max(0, wave(t, 2.1)) * energy
            p[.eyeScale] = 1.08 + 0.18 * mic; p[.smile] = 0.45; p[.accent] = 1

        case .thinking:
            let g = hold(t, 0.21)
            p[.lookX] = 0.045 * g; p[.lookY] = -0.045
            p[.rot] = 4 * g + 3 * wave(t, 0.33); p[.x] = 0.008 * g
            p[.lid] = 0.16; p[.smile] = 0.04; p[.mouthWide] = 0.6
            let tw = bump(frac(t / 2.8), 0.5, 0.05)
            p[.earL] = -18 + 14 * tw * (g > 0 ? 1 : 0); p[.earR] = 10 + 14 * tw * (g < 0 ? 1 : 0)
            p[.foldL] = 0.94; p.saccade = false

        case .working:
            hops(&p, t, period: 0.42, h: 0.03)
            p[.lid] = 0.42; p[.lidTilt] = -16; p[.lookY] = 0.012
            let k = frac(t / 1.3)
            p[.earL] = -24 - 18 * bump(k, 0.1, 0.05); p[.earR] = 24 + 18 * bump(k, 0.6, 0.05)
            p[.smile] = -0.08; p[.mouthWide] = 0.5
            p[.rot] = 3 * wave(t, 2.38); p.breathe = 0; p.saccade = false

        case .searching:
            let scan = wave(t, 0.55)
            p[.lookX] = 0.055 * scan; p[.x] = 0.022 * wave(t, 0.55, -0.6); p[.rot] = 7 * wave(t, 0.275)
            p[.magnifier] = 1; p[.eyeScale] = 1.04
            p[.earL] = -4 + 8 * scan; p[.earR] = 4 + 8 * scan; p[.foldL] = 1.04; p[.foldR] = 1.04
            p[.smile] = 0.2; p[.mouthWide] = 0.55; p[.mouthOpen] = 0.12; p.saccade = false

        case .reading:
            let u = frac(t / 1.25)
            let sweep: CGFloat = u < 0.82 ? CGFloat(-1 + 2 * u / 0.82) : CGFloat(1 - 2 * (u - 0.82) / 0.18)
            let line = Int(floor(t / 1.25)) % 3
            p[.lookX] = 0.045 * sweep; p[.lookY] = 0.008 + 0.014 * CGFloat(line)
            p[.rot] = -2 + 4 * sweep; p[.lid] = 0.24
            p[.earL] = -12 + 4 * sweep; p[.earR] = 12 + 4 * sweep
            p[.smile] = 0.2; p[.mouthWide] = 0.65; p.saccade = false

        case .typing:
            hops(&p, t, period: 0.3, h: 0.016, duty: 0.45)
            p[.earL] = -8 + 16 * max(0, wave(t, 3.3)); p[.earR] = 8 - 16 * max(0, -wave(t, 3.3))
            p[.lookY] = 0.04; p[.lookX] = 0.012 * wave(t, 0.7); p[.lid] = 0.2
            p[.smile] = 0.16; p[.mouthWide] = 0.62; p[.rot] = 2.5 * wave(t, 1.65); p.saccade = false

        case .speaking:
            let pop = pulse(lt, 0, 0.06, 0.2, 0.4)
            p[.mouthOpen] = 0.06 + 0.95 * voice + 0.35 * pop
            p[.smile] = 0.5 - 0.12 * voice
            p[.y] = -0.03 * voice - 0.02 * pop; p[.rot] = 4 * wave(t, 0.45)
            p[.eyeScale] = 1 + 0.07 * voice + 0.12 * pop
            p[.earL] = -8; p[.earR] = 8; p.breathe = 0.5

        case .happy:
            hop(&p, lt, at: 0.12, dur: 0.34, h: 0.105)
            let a = ramp(lt, 0.1, 0.22)
            p[.arcL] = a; p[.arcR] = a; p[.smile] = 1; p[.mouthOpen] = 0.38; p[.blush] = 0.6
            p[.earL] = -3; p[.earR] = 3; p[.foldL] = 1.06; p[.foldR] = 1.06
            p[.rot] = 4 * wave(t, 0.8) * ramp(lt, 0.7, 1.0); p.blink = false

        case .proud:
            p[.scale] = 1.05; p[.squash] = 1.06; p[.y] = -0.018; p[.rot] = -5
            p[.lid] = 0.4; p[.lidTilt] = 7; p[.lookY] = -0.03; p[.lookX] = 0.015
            p[.smile] = 0.85; p[.mouthWide] = 0.95; p[.blush] = 0.35
            p[.earL] = -2; p[.earR] = 2; p[.foldL] = 1.1; p[.foldR] = 1.1
            if lt < 0.18 { p[.scale] = 0.96 }   // breath in before puffing up

        case .celebrating:
            hop(&p, lt, at: 0.1, dur: 0.3, h: 0.11)
            hop(&p, lt, at: 0.5, dur: 0.3, h: 0.095, antic: false)
            hop(&p, lt, at: 0.9, dur: 0.24, h: 0.06, antic: false)
            let side: CGFloat = lt < 0.45 ? 1 : (lt < 0.85 ? -1 : 0.5)
            p[.rot] = 9 * side * ramp(lt, 0.05, 0.15)
            p[.arcL] = 1; p[.arcR] = 1; p[.mouthOpen] = 0.62; p[.smile] = 1; p[.blush] = 0.5; p[.scale] = 1.03
            p[.earL] = -12 + 16 * wave(t, 3); p[.earR] = 12 + 16 * wave(t, 3, .pi); p.blink = false

        case .laughing:
            p[.squash] = 1 + 0.07 * wave(t, 7.5); p[.y] = 0.012 + 0.012 * wave(t, 7.5, 1.2)
            p[.rot] = 5 * wave(t, 3.75)
            p[.arcL] = 1; p[.arcR] = 1; p[.mouthOpen] = 0.5 + 0.18 * max(0, wave(t, 7.5)); p[.smile] = 1; p[.blush] = 0.45
            p[.earL] = -10 + 8 * wave(t, 7.5, 0.6); p[.earR] = 10 - 8 * wave(t, 7.5, 0.6)
            p.blink = false; p.breathe = 0

        case .excited:
            hops(&p, max(0, lt - 0.05), period: 0.34, h: 0.065)
            p[.eyeScale] = 1.24; p[.mouthOpen] = 0.45; p[.smile] = 0.95
            p[.earL] = -1 + 7 * wave(t, 5.9); p[.earR] = 1 + 7 * wave(t, 5.9, 1); p[.foldL] = 1.12; p[.foldR] = 1.12
            p.saccade = false

        case .love:
            p[.squash] = (lt < 0.3 ? 0.86 : 0.95) + 0.03 * wave(t, 1.4); p[.scale] = 1.03
            p[.arcL] = 1; p[.arcR] = 1; p[.blush] = 1; p[.smile] = 0.9; p[.mouthOpen] = 0.08; p[.mouthWide] = 0.8
            p[.earL] = 12; p[.earR] = -12; p[.rot] = 6 * wave(t, 0.7); p.blink = false

        case .curious:
            p[.rot] = 14 + 2 * wave(t, 0.5)
            p[.earR] = -2; p[.foldR] = 1.1; p[.earL] = -36; p[.foldL] = 0.88
            p[.eyeScale] = 1.16; p[.lookX] = 0.02; p[.lookY] = -0.012
            p[.smile] = 0.06; p[.mouthOpen] = 0.18; p[.mouthWide] = 0.48

        case .surprised:
            hop(&p, lt, at: 0, dur: 0.22, h: 0.08, antic: false)
            p[.x] = -0.025; p[.rot] = -4; p[.scale] = 1.05
            p[.eyeScale] = 1.4; p[.openL] = 1.1; p[.openR] = 1.1
            p[.earL] = 0; p[.earR] = 0; p[.foldL] = 1.14; p[.foldR] = 1.14
            p[.smile] = 0; p[.mouthOpen] = 0.62; p[.mouthWide] = 0.5
            p.blink = lt > 1.2; p.saccade = false

        case .startled:
            p[.squash] = lt < 0.12 ? 0.88 : 1.07
            p[.x] = 0.014 * wave(t, 14) * CGFloat(exp(-lt * 4))
            p[.earL] = 0; p[.earR] = 0; p[.foldL] = 1.16; p[.foldR] = 1.16
            p[.eyeScale] = 1.32; p[.openL] = 1.1; p[.openR] = 1.1
            p[.smile] = -0.15; p[.mouthOpen] = 0.14; p[.mouthWide] = 0.55
            p.blink = false; p.saccade = false; p.breathe = 0

        case .confused:
            p[.rot] = -12 + 4 * wave(t, 0.45)
            p[.earL] = -48; p[.foldL] = 0.84; p[.earR] = 28; p[.foldR] = 0.96
            p[.openL] = 0.68; p[.openR] = 1.14; p[.lookX] = -0.02; p[.lookY] = -0.02
            p[.smile] = -0.38; p[.mouthWide] = 0.7
            p[.question] = ramp(lt, 0.12, 0.36)

        case .sorry:
            p[.earL] = -46; p[.earR] = 46; p[.foldL] = 0.7; p[.foldR] = 0.7
            p[.y] = 0.035 + 0.015 * pulse(lt, 0, 0.15, 0.3, 0.6); p[.squash] = 0.94; p[.rot] = -3
            p[.lookY] = 0.042; p[.lookX] = -0.012; p[.lid] = 0.3; p[.lidTilt] = 22
            p[.smile] = -0.25; p[.mouthWide] = 0.6; p[.blush] = 0.5

        case .sad:
            p[.earL] = -64; p[.earR] = 64; p[.foldL] = 0.7; p[.foldR] = 0.7
            p[.y] = 0.045; p[.squash] = 0.92; p[.scale] = 0.97; p[.rot] = 2 * wave(t, 0.25)
            p[.lid] = 0.38; p[.lidTilt] = 26; p[.lookY] = 0.045
            p[.smile] = -0.7; p[.mouthWide] = 0.75
            p.breathe = 1.5; p.breatheHz = 0.2

        case .shy:
            let peek = bump(frac(t / 2.2), 0.5, 0.08)
            p[.scale] = 0.9; p[.y] = 0.025; p[.rot] = -10; p[.x] = -0.015
            p[.lookX] = -0.045 + 0.04 * peek; p[.lookY] = 0.03 - 0.02 * peek
            p[.blush] = 1; p[.earL] = 12; p[.earR] = -6; p[.foldL] = 0.9; p[.foldR] = 0.9
            p[.lid] = 0.22; p[.smile] = 0.3; p[.mouthWide] = 0.5; p.saccade = false

        case .bored:
            let flick = bump(frac(t / 3.1), 0.5, 0.04)
            p[.earL] = -36; p[.earR] = 18 + 16 * flick; p[.foldL] = 0.86; p[.foldR] = 0.9
            p[.lookX] = 0.05; p[.lookY] = 0.012; p[.lid] = 0.5; p[.lidTilt] = -2
            p[.smile] = -0.12; p[.mouthWide] = 0.55; p[.y] = 0.02; p[.rot] = 3 * wave(t, 0.18)
            p.breatheHz = 0.22; p.saccade = false

        case .annoyed:
            p[.lid] = 0.44; p[.lidTilt] = -16; p[.lookX] = 0.038; p[.lookY] = -0.005
            p[.smile] = -0.32; p[.mouthWide] = 0.55; p[.rot] = -4
            p[.earL] = -10; p[.earR] = 8 + 34 * (bump(lt, 0.25, 0.07) + bump(lt, 1.05, 0.07))
            p.saccade = false

        case .focused:
            p[.lid] = 0.34; p[.lidTilt] = -7; p[.eyeScale] = 0.95
            p[.earL] = -2; p[.earR] = 2; p[.foldL] = 1.05; p[.foldR] = 1.05
            p[.smile] = 0.02; p[.mouthWide] = 0.5; p.breathe = 0.3; p.saccade = false

        case .nodding:
            let n = CGFloat(max(0, sin(2 * .pi * 2.4 * lt)) * exp(-lt * 0.7)) * (lt < 1.3 ? 1 : 0)
            p[.y] = 0.045 * n; p[.squash] = 1 - 0.07 * n; p[.lookY] = 0.025 * n
            p[.smile] = 0.6; p[.lid] = 0.1 * n

        case .shaking:
            let s = CGFloat(sin(2 * .pi * 2.2 * lt) * exp(-lt * 1.0))
            p[.x] = 0.05 * s; p[.rot] = -11 * s; p[.lookX] = -0.04 * s
            p[.smile] = -0.18; p[.mouthWide] = 0.7; p[.lid] = 0.12

        case .shrug:
            let r = pulse(lt, 0.06, 0.28, 1.15, 1.45)
            p[.earL] = -8 - 64 * r; p[.earR] = 8 + 64 * r
            p[.y] = -0.03 * r; p[.rot] = 8 * r; p[.lookY] = -0.016 * r; p[.lookX] = 0.022 * r
            p[.lid] = 0.22 * r; p[.lidTilt] = 9 * r
            p[.smile] = -0.12 - 0.12 * r; p[.mouthWide] = 0.95

        case .wink:
            let w = pulse(lt, 0.06, 0.14, 0.75, 0.9)
            p[.arcR] = w; p[.openR] = 1 - 0.9 * w; p[.openL] = 1.08
            p[.smile] = 0.85; p[.mouthWide] = 0.95; p[.mouthOpen] = 0.1; p[.rot] = 10 * ramp(lt, 0, 0.15)
            p[.earR] = 6 + 26 * bump(lt, 0.12, 0.08); p[.blush] = 0.3
            p.blink = false

        case .whisper:
            p[.scale] = 0.9; p[.y] = 0.028; p[.rot] = -9; p[.x] = -0.02
            p[.earL] = -2; p[.earR] = -16
            p[.mouthWide] = 0.42; p[.mouthOpen] = 0.14; p[.smile] = 0.05
            p[.lookX] = -0.035; p[.lid] = 0.14

        case .impatient:
            let sh = hold(t, 0.32)
            p[.x] = 0.024 * sh; p[.rot] = 6 * sh
            hops(&p, t, period: 0.46, h: 0.014, duty: 0.4)
            p[.lookX] = -0.03 * sh; p[.lid] = 0.26; p[.lidTilt] = -6
            p[.smile] = -0.16; p[.mouthWide] = 0.6
            p[.earL] = -10 - 14 * max(0, wave(t, 1.1)); p[.earR] = 10 + 14 * max(0, -wave(t, 1.1))
            p.saccade = false

        case .hush:
            p[.squash] = lt < 0.14 ? 0.92 : 1; p[.scale] = 0.96
            p[.earL] = -16; p[.earR] = 16; p[.foldL] = 0.95; p[.foldR] = 0.95
            p[.eyeScale] = 1.1; p[.mouthWide] = 0.42; p[.smile] = 0; p[.mouthOpen] = 0
            p.breathe = 0; p.saccade = false; p.blink = lt > 1

        case .drowsy:
            let c = bump(frac(t / 2.6), 0.5, 0.09)
            let o = 0.5 * (1 - c)
            p[.openL] = o; p[.openR] = o; p[.lid] = 0.3
            p[.earL] = -18 - 20 * ramp(lt, 0, 2); p[.earR] = 18 + 20 * ramp(lt, 0, 2); p[.foldL] = 0.88; p[.foldR] = 0.88
            let yawn = pulse(lt, 0.2, 0.5, 0.95, 1.3)
            p[.mouthOpen] = 0.7 * yawn; p[.squash] = 1 + 0.08 * yawn; p[.smile] = 0.1; p[.mouthWide] = 0.7 + 0.1 * yawn
            p[.rot] = 4 * wave(t, 0.3); p[.y] = 0.015
            p.blink = false; p.saccade = false; p.breatheHz = 0.22

        case .interrupted:
            let flinch = lt < 0.22
            p[.squash] = flinch ? 0.9 : 1; p[.rot] = flinch ? -9 : -3; p[.x] = flinch ? -0.025 : -0.008
            p[.eyeScale] = flinch ? 1.28 : 1.1
            p[.earL] = flinch ? -20 : -2; p[.earR] = flinch ? 20 : 15; p[.foldL] = flinch ? 0.85 : 1.06; p[.foldR] = p[.foldL]
            p[.accent] = flinch ? 0 : 1; p[.smile] = 0.1; p[.mouthOpen] = flinch ? 0.12 : 0.04
            p.saccade = false; p.blink = !flinch
        }
        return p
    }
}
