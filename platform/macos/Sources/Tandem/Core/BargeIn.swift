import Foundation

/// The user started talking while Tandem was speaking.
struct BargeInHit {
    /// Voiceprint similarity of the window that triggered (cosine against the enrolled centroid).
    let similarity: Float
    /// How long ago the user's speech began (estimated from the level rise), in milliseconds.
    let msSinceOnset: Int
    /// Quick transcript of the first part of the interruption (only for short ones, where it decides backchannel vs. interruption).
    var text = ""
}

enum BargeIn {
    /// Text appended to the user's NEXT message to the agent after they spoke over Tandem.
    /// Empty when there is nothing they missed.
    static func unheardNote(heard: String, unheard: String) -> String {
        let un = words(unheard)
        guard !un.isEmpty else { return "" }
        let h = words(heard)
        var heardPart = h.suffix(25).joined(separator: " ")
        if h.count > 25 { heardPart = "... " + heardPart }
        var unheardPart = un.prefix(60).joined(separator: " ")
        if un.count > 60 { unheardPart += " ..." }
        let heardText = heardPart.isEmpty ? "nothing of it." : "\"\(heardPart)\""
        return "(Note: the user spoke over you. They heard: \(heardText) They did NOT hear: \"\(unheardPart)\" Don't repeat the whole thing; if what they didn't hear still matters, give just that.)"
    }

    private static func words(_ s: String) -> [String] {
        s.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }
}

/// One way to recognise the user talking over Tandem. Two rules run side by side (see `BargeConfig.rules`).
struct BargeRule {
    /// Length of the audio checked against the voiceprint.
    var windowSec: Double
    /// Consecutive VAD speech chunks (32 ms each) required before a check.
    var minSpeechChunks: Int
    /// Level of the last 0.3 s (RMS, full scale 1.0) must reach this ...
    var minRms: Float
    /// ... and be this many times the echo floor measured just before.
    var floorRatio: Float
    /// A check at or above `strong` fires at once.
    var strong: Float
    /// Checks at or above `sim` must repeat `confirm` times in a row.
    var sim: Float
    var confirm: Int
}

struct BargeConfig {
    /// Samples between checks (200 ms).
    var evalEvery = 3200
    /// Tuned offline on synthetic echo + the user's recordings (see BargeInChecks):
    /// fast = clearly louder than the echo, weak voiceprint evidence is enough (median ~0.5 s);
    /// slow = any level above the echo floor, needs a solid voiceprint on a full second (~1 s, catches quieter speech).
    var rules = [
        BargeRule(windowSec: 0.8, minSpeechChunks: 8, minRms: 0.015, floorRatio: 4.0, strong: 0.30, sim: 0.15, confirm: 2),
        BargeRule(windowSec: 1.0, minSpeechChunks: 12, minRms: 0.006, floorRatio: 1.0, strong: 9, sim: 0.40, confirm: 1),
    ]
    /// Turn off the cheap gates (diagnostic traces only).
    var gated = true
    /// Diagnostics: never fire (traces only).
    var neverFire = false
}

/// Decides whether the audio coming in while Tandem speaks contains the USER talking over it.
/// Tandem's own voice leaks into the (echo-cancelled) mic at a low level and looks like speech to the VAD, so the VAD
/// only says "somebody is talking"; the voiceprint (WeSpeaker, run by the engine) says whose voice, and a level
/// guard keeps far-field residue from triggering.
final class BargeDetector {
    var config = BargeConfig()
    private(set) var ring: [Float] = []
    private var total = 0                 // samples ever pushed
    private var sinceEval = 0
    private var streaks: [Int] = [0, 0]
    /// RMS per pushed chunk with the sample index where the chunk ended.
    private var levels: [(end: Int, rms: Float, len: Int)] = []
    private static let ringMax = 6 * 16000

    var samplesSeen: Int { total }

    func reset() {
        ring.removeAll(keepingCapacity: true)
        levels.removeAll(keepingCapacity: true)
        total = 0; sinceEval = 0; streaks = [Int](repeating: 0, count: config.rules.count)
    }

    func tail(_ n: Int) -> [Float] { Array(ring.suffix(n)) }

    static func rms(_ x: ArraySlice<Float>) -> Float {
        guard !x.isEmpty else { return 0 }
        var e: Float = 0
        for v in x { e += v * v }
        return (e / Float(x.count)).squareRoot()
    }

    /// RMS of the most recent `n` samples.
    func recentRms(_ n: Int = 4800) -> Float { Self.rms(ring.suffix(n)) }

    /// Echo floor: the typical (75th percentile) chunk level from 3.5 s to 0.6 s ago, i.e. before the current words.
    func echoFloor() -> Float {
        let lo = total - 56_000, hi = total - 9600
        let v = levels.filter { $0.end - $0.len >= lo && $0.end <= hi }.map(\.rms).sorted()
        guard v.count >= 3 else { return 0 }
        return v[Int(Float(v.count - 1) * 0.75)]
    }

    /// Feed a chunk of mic audio and the processor's current run of VAD speech chunks.
    /// Returns the checks due: (rule index, audio to run the voiceprint on).
    func push(_ chunk: [Float], speechRun: Int) -> [(rule: Int, window: [Float])] {
        ring.append(contentsOf: chunk)
        if ring.count > Self.ringMax { ring.removeFirst(ring.count - Self.ringMax) }
        total += chunk.count
        sinceEval += chunk.count
        levels.append((total, Self.rms(chunk[...]), chunk.count))
        if levels.count > 400 { levels.removeFirst(levels.count - 400) }
        if streaks.count != config.rules.count { streaks = [Int](repeating: 0, count: config.rules.count) }

        guard sinceEval >= config.evalEvery else { return [] }
        let now = recentRms()
        let floor = echoFloor()
        var due: [(Int, [Float])] = []
        for (i, r) in config.rules.enumerated() {
            let win = Int(r.windowSec * 16000)
            guard ring.count >= win else { continue }
            if config.gated, !(speechRun >= r.minSpeechChunks && now >= r.minRms && now >= r.floorRatio * floor) {
                streaks[i] = 0
                continue
            }
            due.append((i, Array(ring.suffix(win))))
        }
        sinceEval = 0
        return due
    }

    /// Feed the voiceprint result for a window `push` returned. Non-nil when the user is talking over Tandem.
    func decide(rule i: Int, sim: Float) -> BargeInHit? {
        guard !config.neverFire, i < config.rules.count else { return nil }
        let r = config.rules[i]
        if sim >= r.strong { return makeHit(sim) }
        if sim >= r.sim { streaks[i] += 1 } else { streaks[i] = 0 }
        return streaks[i] >= r.confirm ? makeHit(sim) : nil
    }

    /// Audio of the interrupting utterance so far: from a little before its onset to now.
    func utterance(msSinceOnset ms: Int) -> [Float] {
        let n = min(ring.count, (ms + 400) * 16)
        return Array(ring.suffix(max(n, 16000)))
    }

    private func makeHit(_ sim: Float) -> BargeInHit {
        // walk back over chunks that are clearly above the echo floor before them
        let floor = max((config.rules.map(\.minRms).min() ?? 0.006) * 0.6, echoFloor() * 1.4)
        var i = levels.count - 1
        var gap = 0
        var start = total
        while i >= 0 {
            if levels[i].rms >= floor { start = levels[i].end - levels[i].len; gap = 0 } else { gap += 1; if gap > 2 { break } }
            i -= 1
        }
        let ms = max(0, (total - start) * 1000 / 16000)
        return BargeInHit(similarity: sim, msSinceOnset: min(ms, 5000))
    }
}
