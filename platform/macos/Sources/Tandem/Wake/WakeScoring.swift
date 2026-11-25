import Foundation
import Accelerate

/// One template of the wake phrase: encoder frames, centred and unit length, stored flat (frames x 320).
struct WakeTemplate {
    enum Source: Equatable { case take(Int), augmented(Int, String), live(String) }
    let frames: Int
    let dim: Int
    let data: [Float]
    var source: Source
    /// Times this template was the closest match of a confirmed wake (used to decide what to drop when the live set is full).
    var wins = 0

    init(prepared: [[Float]], source: Source) {
        frames = prepared.count
        dim = prepared.first?.count ?? 320
        data = prepared.flatMap { $0 }
        self.source = source
    }
}

/// Frames of the utterance so far, centred and normalised once on arrival (flat, frames x 320).
struct WakeFrameBuffer {
    let mean: [Float]
    private(set) var count = 0
    private(set) var data: [Float] = []
    /// Unprepared copies, kept so a confirmed phrase can become a template.
    private(set) var raw: [[Float]] = []
    init(mean: [Float]) { self.mean = mean }

    mutating func append(_ f: [Float]) {
        raw.append(f)
        var v = [Float](repeating: 0, count: f.count)
        vDSP_vsub(mean, 1, f, 1, &v, 1, vDSP_Length(f.count))
        var n: Float = 0
        vDSP_svesq(v, 1, &n, vDSP_Length(v.count))
        n = n.squareRoot()
        if n > 1e-6 { var inv = 1 / n; vDSP_vsmul(v, 1, &inv, &v, 1, vDSP_Length(v.count)) }
        data.append(contentsOf: v)
        count += 1
    }
    mutating func removeAll() { count = 0; data.removeAll(keepingCapacity: true); raw.removeAll(keepingCapacity: true) }
}

/// Subsequence DTW with a start window (the phrase must begin near the start of the utterance) and start/end tracking.
enum WakeDTW {
    struct Result { var distance: Float; var start: Int; var end: Int }

    /// `maxStart`: the match may begin at test frame 0...maxStart only. `skip`: penalty for stretching/squeezing one step.
    static func align(_ t: WakeTemplate, test: UnsafePointer<Float>, n: Int, skip: Float, maxStart: Int, cost: inout [Float]) -> Result {
        let m = t.frames, d = t.dim
        guard m > 3, n >= m / 2 else { return Result(distance: 2, start: 0, end: 0) }
        if cost.count < m * n { cost = [Float](repeating: 0, count: m * n) }
        // cost = 1 - T * X^T
        t.data.withUnsafeBufferPointer { tp in
            cost.withUnsafeMutableBufferPointer { cp in
                cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, Int32(m), Int32(n), Int32(d), -1, tp.baseAddress!, Int32(d), test, Int32(d), 0, cp.baseAddress!, Int32(n))
            }
        }
        return cost.withUnsafeBufferPointer { c in
            var prev = [Float](repeating: 0, count: n), cur = [Float](repeating: 0, count: n)
            var ps = [Int32](repeating: 0, count: n), cs = [Int32](repeating: 0, count: n)
            let big: Float = 1e9
            for j in 0..<n { prev[j] = j <= maxStart ? 1 + c[j] : big; ps[j] = Int32(j) }
            if m > 1 {
                for i in 1..<m {
                    let row = i * n
                    cur[0] = prev[0] + 1 + c[row] + skip; cs[0] = ps[0]
                    for j in 1..<n {
                        var b = prev[j - 1], s = ps[j - 1]
                        let up = prev[j] + skip
                        if up < b { b = up; s = ps[j] }
                        let left = cur[j - 1] + skip
                        if left < b { b = left; s = cs[j - 1] }
                        cur[j] = b + 1 + c[row + j]; cs[j] = s
                    }
                    swap(&prev, &cur); swap(&ps, &cs)
                }
            }
            var bd = Float.greatestFiniteMagnitude, bj = 0
            for j in 0..<n where prev[j] < bd { bd = prev[j]; bj = j }
            return Result(distance: bd / Float(m), start: Int(ps[bj]), end: bj)
        }
    }

    static func best(_ templates: [WakeTemplate], frames: WakeFrameBuffer, skip: Float, maxStart: Int, cost: inout [Float]) -> (result: Result, index: Int) {
        var best = Result(distance: 2, start: 0, end: 0), idx = -1
        frames.data.withUnsafeBufferPointer { xp in
            guard let base = xp.baseAddress else { return }
            for (i, t) in templates.enumerated() {
                let r = align(t, test: base, n: frames.count, skip: skip, maxStart: maxStart, cost: &cost)
                if r.distance < best.distance { best = r; idx = i }
            }
        }
        return (best, idx)
    }
}
