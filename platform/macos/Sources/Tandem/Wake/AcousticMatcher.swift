import Foundation
import Accelerate
import SpeechWakeWord
import SpeechVAD

/// Query-by-example matching of the wake phrase against the user's own recordings.
/// Frames come from the wake model's audio encoder (320 numbers per 40 ms), so this matches on
/// what the phrase sounds like in this person's voice, whether or not the recognizer can spell it.
enum AcousticFeatures {
    static func extract(_ audio: [Float], detector: WakeWordDetector) -> [[Float]] {
        guard let session = try? detector.createSession() else { return [] }
        var frames: [[Float]] = []
        session.encoderFrameHandler = { frames.append(contentsOf: $0) }
        _ = try? session.pushAudio(audio)
        _ = try? session.finalize()
        return frames
    }

    /// Start of the first stretch of speech, in samples (nil when there is none).
    static func speechOnset(_ audio: [Float], vad: SileroVADModel) -> Int? {
        vad.resetState()
        var run = 0
        var i = 0
        while i + 512 <= audio.count {
            let p = vad.processChunk(Array(audio[i..<i + 512]))
            if p > 0.5 { run += 1 } else { run = 0 }
            if run >= 3 { return max(0, i - 2 * 512 - 2400) }   // back up past the run and ~150 ms
            i += 512
        }
        return nil
    }

    /// Starts of each separate stretch of speech (preceded by at least 0.7 s of quiet).
    static func utteranceStarts(_ audio: [Float], vad: SileroVADModel) -> [Int] {
        vad.resetState()
        var starts: [Int] = []
        var run = 0, quiet = 1000, quietAtOnset = 1000, i = 0
        while i + 512 <= audio.count {
            let p = vad.processChunk(Array(audio[i..<i + 512]))
            if p > 0.5 {
                if run == 0 { quietAtOnset = quiet }
                run += 1; quiet = 0
                if run == 3 && quietAtOnset >= 22 { starts.append(max(0, i - 2 * 512 - 2400)) }
            } else { run = 0; quiet += 1 }
            i += 512
        }
        return starts
    }
}

struct AcousticModel: Codable {
    var mean: [Float]            // average frame, subtracted before comparing
    var templates: [[[Float]]]   // each template: frames x 320, already centred and unit length
    var threshold: Float

    static let framesPerSecond = 25
    static let templateSeconds = 1.2

    static func prepare(_ frames: [[Float]], mean: [Float]) -> [[Float]] {
        frames.map { f in
            var v = [Float](repeating: 0, count: f.count)
            vDSP_vsub(mean, 1, f, 1, &v, 1, vDSP_Length(f.count))
            var n: Float = 0
            vDSP_svesq(v, 1, &n, vDSP_Length(v.count))
            n = n.squareRoot()
            if n > 1e-6 { var inv = 1 / n; vDSP_vsmul(v, 1, &inv, &v, 1, vDSP_Length(v.count)) }
            return v
        }
    }

    /// Subsequence DTW: best alignment of the whole template anywhere inside `test`.
    /// Returns the mean frame distance (0 = identical direction, 2 = opposite).
    static func distance(template: [[Float]], test: [[Float]]) -> Float {
        alignment(template: template, test: test).distance
    }

    /// Like `distance`, also returning the test frame where the best match ends.
    static func alignment(template: [[Float]], test: [[Float]]) -> (distance: Float, endFrame: Int) {
        let m = template.count, n = test.count
        guard m > 3, n >= m / 2 else { return (2, 0) }
        let dim = vDSP_Length(template[0].count)
        // local cost = 1 - cosine
        var cost = [Float](repeating: 0, count: m * n)
        for i in 0..<m {
            for j in 0..<n {
                var d: Float = 0
                vDSP_dotpr(template[i], 1, test[j], 1, &d, dim)
                cost[i * n + j] = 1 - d
            }
        }
        let skip: Float = 0.15  // small penalty for stretching or squeezing
        var prev = [Float](repeating: 0, count: n)
        var cur = [Float](repeating: 0, count: n)
        for j in 0..<n { prev[j] = cost[j] }
        if m > 1 {
            for i in 1..<m {
                cur[0] = prev[0] + cost[i * n] + skip
                for j in 1..<n {
                    let best = min(prev[j - 1], min(prev[j] + skip, cur[j - 1] + skip))
                    cur[j] = best + cost[i * n + j]
                }
                swap(&prev, &cur)
            }
        }
        var bestD: Float = .greatestFiniteMagnitude
        var bestJ = 0
        for j in 0..<n where prev[j] < bestD { bestD = prev[j]; bestJ = j }
        return (bestD / Float(m), bestJ)
    }

    /// Best (lowest) distance to any template, and where in the test frames that match ends.
    func score(testFrames: [[Float]]) -> (distance: Float, endFrame: Int) {
        let test = Self.prepare(testFrames, mean: mean)
        var best: (distance: Float, endFrame: Int) = (2, 0)
        for t in templates {
            let r = Self.alignment(template: t, test: test)
            if r.distance < best.distance { best = r }
        }
        return best
    }
}
