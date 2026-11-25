import Foundation
import Accelerate
import SpeechVAD
import SpeechWakeWord

/// Decision constants. `accept` is the largest acoustic distance that may become a wake candidate; the voiceprint
/// then has to agree, with a stricter bar the farther the sound is from the templates (see `requiredSimilarity`).
struct WakeTuning {
    var skip: Float = 0.3
    /// The phrase must start within this many encoder frames (40 ms each) of the utterance start (includes the 0.5 s lead-in).
    var maxStart = 37
    /// A match is only final once at least this many frames have been heard after its end (the phrase is over).
    var endGap = 2
    /// Candidate acceptance threshold on the distance, for the original + augmented + live template set.
    var accept: Float = 0.44
    /// Distances below this need only the base voiceprint threshold; between this and `accept` the bar rises linearly.
    var sure: Float = 0.34
    /// At or below this distance the voiceprint bar drops by `relaxBy`.
    var relaxBelow: Float = 0.25
    var relaxBy: Float = 0.067
    /// Extra voiceprint similarity demanded at `accept` on top of the base threshold.
    var extraAtAccept: Float = 0.10
    var minSpeechSamples = 11_200
    /// A voice check this far under the bar gets a second look on the longer utterance instead of an immediate rejection.
    var secondLookBand: Float = 0.10
    /// Between encoder blocks the audio is only re-encoded while the last block's distance was below this.
    var peekGate: Float = 0.62

    func requiredSimilarity(base: Float, distance: Float) -> Float {
        // a very close acoustic match is strong evidence on its own: ask a little less of the voiceprint
        if distance <= relaxBelow { return base - relaxBy }
        if distance <= sure { return base - relaxBy * (sure - distance) / max(0.001, sure - relaxBelow) }
        let t = min(1, max(0, (distance - sure) / max(0.001, accept - sure)))
        return base + extraAtAccept * t
    }
    static var current = WakeTuning()
    /// Threshold while only the 20 original takes are loaded (the augmented copies are still being built).
    static let originalsOnlyAccept: Float = 0.46
}

/// Everything the matcher compares against: the original takes, augmented copies of them, and phrases confirmed live.
final class WakeBank {
    let mean: [Float]
    private(set) var templates: [WakeTemplate]
    var tuning: WakeTuning

    init(mean: [Float], originals: [[[Float]]], tuning: WakeTuning = .current) {
        self.mean = mean
        self.tuning = tuning
        templates = originals.enumerated().map { WakeTemplate(prepared: AcousticModel.prepare($1, mean: mean), source: .take($0)) }
    }

    init(mean: [Float], prepared: [[[Float]]], tuning: WakeTuning = .current) {
        self.mean = mean
        self.tuning = tuning
        templates = prepared.enumerated().map { WakeTemplate(prepared: $1, source: .take($0)) }
    }

    func add(raw frames: [[Float]], source: WakeTemplate.Source) {
        templates.append(WakeTemplate(prepared: AcousticModel.prepare(frames, mean: mean), source: source))
    }
    func removeAll(where pred: (WakeTemplate) -> Bool) { templates.removeAll(where: pred) }
    func noteWin(_ index: Int) { if templates.indices.contains(index) { templates[index].wins += 1 } }
    func replace(at i: Int, with t: WakeTemplate) { templates[i] = t }
    func removeAt(_ i: Int) { templates.remove(at: i) }

    func score(_ frames: WakeFrameBuffer, cost: inout [Float], excludingTake held: Int? = nil) -> (result: WakeDTW.Result, index: Int) {
        let use: [WakeTemplate]
        if let held {
            use = templates.filter { t in
                switch t.source { case .take(let i), .augmented(let i, _): return i != held; case .live: return true }
            }
        } else { use = templates }
        return WakeDTW.best(use, frames: frames, skip: tuning.skip, maxStart: tuning.maxStart, cost: &cost)
    }
}

// MARK: - augmented copies of the enrollment takes

enum WakeAugment {
    static let version = 2
    /// speed factors, noise SNR (dB), reverb time (s)
    static let speeds: [Float] = [0.92, 1.08]
    static let noiseDB: Float = 12
    static let reverbSeconds: Float = 0.35

    static func speed(_ x: [Float], rate: Float) -> [Float] {
        guard x.count > 2 else { return x }
        let n = Int(Float(x.count - 1) / rate)
        var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let p = Float(i) * rate, k = Int(p), f = p - Float(k)
            out[i] = x[k] * (1 - f) + x[min(k + 1, x.count - 1)] * f
        }
        return out
    }

    /// Room-like noise: pink-ish hiss, mains hum and a few soft clatters, scaled to a speech-to-noise ratio.
    static func addRoomNoise(_ x: [Float], snrDB: Float, seed: UInt64) -> [Float] {
        var g = SeededRandom(seed: seed)
        var noise = [Float](repeating: 0, count: x.count)
        // Paul Kellet's pink filter
        var b0: Float = 0, b1: Float = 0, b2: Float = 0
        for i in 0..<noise.count {
            let w = g.gauss()
            b0 = 0.99765 * b0 + w * 0.0990460
            b1 = 0.96300 * b1 + w * 0.2965164
            b2 = 0.57000 * b2 + w * 1.0526913
            let t = Float(i) / 16000
            noise[i] = b0 + b1 + b2 + w * 0.1848 + 0.5 * sinf(2 * .pi * 120 * t) + 0.25 * sinf(2 * .pi * 240 * t + 1)
        }
        for _ in 0..<max(1, x.count / 16000) {
            let at = Int(g.uniform() * Float(max(1, noise.count - 800)))
            for k in 0..<min(800, noise.count - at) { noise[at + k] += g.gauss() * expf(-Float(k) / 150) * 3 }
        }
        var ps: Float = 0, pn: Float = 0
        vDSP_svesq(x, 1, &ps, vDSP_Length(x.count)); vDSP_svesq(noise, 1, &pn, vDSP_Length(noise.count))
        ps /= Float(max(1, x.count)); pn /= Float(max(1, noise.count))
        let gain = (ps / max(1e-12, pn) / powf(10, snrDB / 10)).squareRoot()
        return zip(x, noise).map { $0 + $1 * gain }
    }

    static func reverb(_ x: [Float], seconds: Float, seed: UInt64) -> [Float] {
        var g = SeededRandom(seed: seed)
        let n = Int(seconds * 16000)
        var h = (0..<n).map { i in g.gauss() * expf(-6.9 * Float(i) / 16000 / seconds) }
        h[0] = 1
        var e: Float = 0
        vDSP_svesq(h, 1, &e, vDSP_Length(n))
        var inv = 1 / e.squareRoot()
        vDSP_vsmul(h, 1, &inv, &h, 1, vDSP_Length(n))
        var out = [Float](repeating: 0, count: x.count)
        let rev = Array(h.reversed())
        let padded = [Float](repeating: 0, count: n - 1) + x
        vDSP_conv(padded, 1, rev, 1, &out, 1, vDSP_Length(x.count), vDSP_Length(n))
        return out
    }

    /// Cut from a take exactly like enrollment does: from the speech onset, 1.2 s plus a short tail.
    static func templateFrames(_ x: [Float], onset: Int, lead: Int = 0, detector: WakeWordDetector) -> [[Float]] {
        let end = min(x.count, onset + Int(AcousticModel.templateSeconds * 16000) + 2400)
        let start = max(0, onset - lead)
        guard start < end else { return [] }
        var f: [[Float]] = []
        autoreleasepool { f = AcousticFeatures.extract(Array(x[start..<end]), detector: detector) }
        return f
    }
    /// The encoder is not shift invariant: the same phrase starting at a different point of its 40 ms / 320 ms grid, or with
    /// a different amount of quiet before it, looks different. Live segments start at arbitrary phases, so templates are cut
    /// with several amounts of lead-in.
    static let leads = [1700, 3500, 5900]

    /// Variants of every take: (take index, label, raw encoder frames).
    static func variants(takes: [[Float]], vad: SileroVADModel, detector: WakeWordDetector) -> [(Int, String, [[Float]])] {
        var out: [(Int, String, [[Float]])] = []
        for (i, x) in takes.enumerated() {
            guard let on = AcousticFeatures.speechOnset(x, vad: vad) else { continue }
            for l in leads {
                let f = templateFrames(x, onset: on, lead: l, detector: detector)
                if f.count > 8 { out.append((i, "p\(l)", f)) }
            }
            for r in speeds {
                let f = templateFrames(speed(x, rate: r), onset: Int(Float(on) / r), detector: detector)
                if f.count > 8 { out.append((i, "s\(r)", f)) }
            }
            let nz = templateFrames(addRoomNoise(x, snrDB: noiseDB, seed: UInt64(100 + i)), onset: on, detector: detector)
            if nz.count > 8 { out.append((i, "n", nz)) }
            let rv = templateFrames(reverb(x, seconds: reverbSeconds, seed: UInt64(200 + i)), onset: on, detector: detector)
            if rv.count > 8 { out.append((i, "r", rv)) }
        }
        return out
    }
}

struct SeededRandom {
    private var s: UInt64
    init(seed: UInt64) { s = seed &* 6364136223846793005 &+ 1442695040888963407 }
    mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s }
    mutating func uniform() -> Float { Float(next() >> 40) / Float(1 << 24) }
    mutating func gauss() -> Float {
        let u1 = max(1e-7, uniform()), u2 = uniform()
        return (-2 * logf(u1)).squareRoot() * cosf(2 * .pi * u2)
    }
}
