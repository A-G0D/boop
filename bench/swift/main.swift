// Headless latency bench for Boop's pure Core (no mic, models, network). Prints one JSON object.
// Build: see bench/bench_latency.py. Inputs: bench/utterances.txt, bench/replies.txt (paths in argv).
import Foundation

func lines(_ p: String) -> [String] {
    ((try? String(contentsOfFile: p, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
}
func stats(_ v: [Double]) -> [String: Double] {
    let s = v.sorted(); guard !s.isEmpty else { return [:] }
    return ["n": Double(s.count), "mean": v.reduce(0, +) / Double(s.count), "median": s[s.count / 2], "min": s[0], "max": s[s.count - 1]]
}
func rnd(_ x: Double) -> Double { (x * 10).rounded() / 10 }

// 1. Turn endpoint: silence the engine waits after the last word before it ends the turn.
let utts = lines(CommandLine.arguments[1])
var rows: [[String: Any]] = []
var adaptive: [Double] = [], completeOnly: [Double] = []
let old = Double(Turn.silenceFixedOld) * Turn.chunkSeconds * 1000
for u in utts {
    let a = Turn.assess(u)
    let ms = a.silenceSeconds * 1000
    adaptive.append(ms)
    if a.kind == .complete { completeOnly.append(ms) }
    rows.append(["text": u, "kind": a.kind.rawValue, "wait_ms": rnd(ms)])
}
let turn: [String: Any] = [
    "fixed_old_ms": rnd(old), "adaptive_ms": stats(adaptive).mapValues(rnd),
    "adaptive_complete_only_ms": stats(completeOnly).mapValues(rnd), "per_utterance": rows,
]

// 2. Barge-in: synthetic echo (low noise) for 4 s, then the "user" at a given level. Stub VAD counts speech chunks
//    from onset; stub voiceprint returns 0.6 * (fraction of the window that is user audio). Time = audio time.
struct LCG { var s: UInt64 = 42; mutating func next() -> Float { s = s &* 6364136223846793005 &+ 1442695040888963407; return Float(Int64(bitPattern: s) >> 33) / Float(1 << 30) } }
func bargeRun(userRms: Float, echoRms: Float = 0.004) -> [String: Any] {
    var g = LCG(); let det = BargeDetector()
    let chunk = 512, onsetChunks = 4 * 16000 / chunk
    var userChunks = 0, hitMs: Double? = nil, hitRule = -1
    for c in 0..<(onsetChunks + 200) {
        let user = c >= onsetChunks
        let amp = (user ? userRms : echoRms) * 1.7320508   // uniform[-1,1] has rms 1/sqrt(3)
        let x = (0..<chunk).map { _ in g.next() * amp }
        if user { userChunks += 1 }
        for d in det.push(x, speechRun: user ? userChunks : 0) {
            let frac = Float(min(userChunks * chunk, d.window.count)) / Float(d.window.count)
            if det.decide(rule: d.rule, sim: 0.6 * frac) != nil, hitMs == nil {
                hitMs = Double(userChunks * chunk) / 16.0; hitRule = d.rule
            }
        }
        if hitMs != nil { break }
    }
    return ["user_rms": Double(userRms), "cutoff_ms": hitMs.map(rnd) as Any? ?? NSNull(), "rule": hitRule]
}
let barge = [0.008, 0.02, 0.05, 0.1].map { bargeRun(userRms: Float($0)) }

// 3. First speakable piece: words before the first TTS piece, with the early-comma rule vs first sentence only.
let replies = lines(CommandLine.arguments[2])
var early: [Double] = [], late: [Double] = []
for r in replies {
    var ch = SpeechChunker(); var words: [String] = [], n = 0, got = false
    for w in r.split(separator: " ") {
        words.append(String(w)); n += 1
        if !got, let p = ch.feed(String(w) + " ").first { early.append(Double(p.split(separator: " ").count)); got = true }
    }
    var k = 0; for w in words { k += 1; if let l = w.last, ".!?".contains(l) || k >= 22 { break } }
    late.append(Double(k))
}
let chunker: [String: Any] = ["words_first_piece_early_rule": stats(early).mapValues(rnd), "words_first_piece_sentence_only": stats(late).mapValues(rnd)]


// 4. False end-of-turn: the user pauses P ms in the middle of an utterance (after every proper word prefix). The turn is cut
//    wrongly when the wait chosen for that prefix is <= P. SYNTHETIC: the pause points are my own word-boundary cuts of the
//    same 20 utterances the classifier is tuned on, and real pauses are not uniform, so read it as relative (old vs adaptive).
let pauses: [Double] = [300, 400, 500, 600, 700]
var falseRows: [[String: Any]] = []
for p in pauses {
    var n = 0, fo = 0, fa = 0
    for u in utts {
        let w = u.split(separator: " ").map(String.init)
        if w.count < 2 { continue }
        for k in 1..<w.count {
            n += 1
            if old <= p { fo += 1 }
            if Turn.assess(w[0..<k].joined(separator: " ")).silenceSeconds * 1000 <= p { fa += 1 }
        }
    }
    falseRows.append(["pause_ms": p, "cases": n, "false_cut_fixed_old": fo, "false_cut_adaptive": fa,
                      "rate_fixed_old_pct": rnd(100 * Double(fo) / Double(n)), "rate_adaptive_pct": rnd(100 * Double(fa) / Double(n))])
}

let out: [String: Any] = ["false_end_of_turn": falseRows, "turn_endpoint": turn, "barge_in": barge, "first_piece_words": chunker]
let data = try! JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys])
print(String(data: data, encoding: .utf8)!)
