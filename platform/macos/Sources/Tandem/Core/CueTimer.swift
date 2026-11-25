import Foundation

/// Plays the model's mood cues in time with the voice. A cue found after N spoken words of the reply fires once the
/// voice has played N of this reply's words: `handed` counts the words given to the voice, the unheard remainder comes
/// from VoiceStream.heardSplit (per-word timings on the streaming voice, proportional on the batch voice), so
/// heard-of-ours = handed - unheard. A silent reply fires at once. Cues are dropped when the turn is cancelled
/// (barge-in, new question: the agent token changes) or after 30 s.
@MainActor
final class CueTimer {
    var heard: () -> (heard: String, unheard: String) = { ("", "") }
    var token: () -> Int = { 0 }
    var fire: (String) -> Void = { _ in }

    private struct Pending { let name: String; let words: Int; let token: Int; let added: Date }
    private var pending: [Pending] = []
    private(set) var handedWords = 0
    private var timer: Timer?
    private(set) var fired: [String] = []          // for tests

    static func words(_ s: String) -> Int { s.split(whereSeparator: { $0.isWhitespace }).count }

    func reset() { pending = []; handedWords = 0; timer?.invalidate(); timer = nil }

    func handed(_ pieces: [String]) { for p in pieces { handedWords += Self.words(p) } }

    func add(_ cues: [SpokenCue], silent: Bool) {
        if silent { for c in cues { play(c.name) }; return }
        let t = token()
        pending += cues.map { Pending(name: $0.name, words: $0.words, token: t, added: Date()) }
        tick()
        if !pending.isEmpty, timer == nil {
            let tm = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
            RunLoop.main.add(tm, forMode: .common)
            timer = tm
        }
    }

    private func play(_ name: String) { fired.append(name); fire(name) }

    func tick() {
        let now = Date(), tok = token()
        pending.removeAll { $0.token != tok || now.timeIntervalSince($0.added) > 30 }
        if !pending.isEmpty {
            let unheard = Self.words(heard().unheard)
            let heardOurs = handedWords - unheard
            while let c = pending.first, c.words <= heardOurs { pending.removeFirst(); play(c.name) }
        }
        if pending.isEmpty { timer?.invalidate(); timer = nil }
    }
}
