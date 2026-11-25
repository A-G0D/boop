import Foundation
import AVFoundation

/// `Tandem --selftest voice [tags|level|render|heard|all]`. tags is pure logic; level/render/heard start their own
/// voice server child (killed at the end) and play through the default output.
enum VoiceChecks {
    final class Tally {
        var pass = 0, fail = 0
        func check(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
            if ok { pass += 1 } else { fail += 1; print("  FAIL \(name) \(detail())") }
        }
        func report(_ title: String) { print("\(title): \(pass) passed, \(fail) failed") }
    }

    static func run(_ a: [String]) async {
        let mode = a.first ?? "all"
        var failed = 0
        if mode == "tags" || mode == "all" { failed += tags() }
        if mode == "level" || mode == "all" { failed += await level() }
        if mode == "render" || mode == "all" { failed += await render() }
        if mode == "heard" || mode == "all" { failed += await heard() }
        print(failed == 0 ? "VOICE CHECKS PASS" : "VOICE CHECKS FAILED (\(failed))")
    }

    // MARK: tags

    static func parse(_ chunks: [String]) -> [VoiceSegment] {
        var p = VoiceTagParser(), out: [VoiceSegment] = []
        func add(_ segs: [VoiceSegment]) {
            for s in segs {
                if let l = out.last, !l.isMarker, !s.isMarker, l.display == s.display, l.speak == s.speak, l.hidden == s.hidden { out[out.count - 1].text += s.text } else { out.append(s) }
            }
        }
        for c in chunks { add(p.feed(c)) }
        add(p.flush())
        return out
    }
    static func seg(_ t: String, _ d: Bool, _ s: Bool) -> VoiceSegment { VoiceSegment(text: t, display: d, speak: s) }
    static func norm(_ s: String) -> String { s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }

    static func tags() -> Int {
        let t = Tally()
        let cases: [(String, String, [VoiceSegment])] = [
            ("plain", "hello there", [seg("hello there", true, true)]),
            ("display", "a <display>x = 1</display> b", [seg("a ", true, true), seg("x = 1", true, false), seg(" b", true, true)]),
            ("voice", "<voice>hi</voice> yo", [seg("hi", false, true), seg(" yo", true, true)]),
            ("case", "<DISPLAY>x</Display><Voice>y</VOICE>", [seg("x", true, false), seg("y", false, true)]),
            ("lt in prose", "if a < b then c", [seg("if a < b then c", true, true)]),
            ("lt no space", "1<2 and x<y", [seg("1<2 and x<y", true, true)]),
            ("trailing lt", "go <", [seg("go <", true, true)]),
            ("unknown tag", "a <b>bold</b> c", [seg("a <b>bold</b> c", true, true)]),
            ("partial at end", "abc <disp", [seg("abc <disp", true, true)]),
            // unclosed (CHANNELS): content streams in its channel; at the end a spoken-only run is also shown, a shown-only run is never spoken late
            ("unclosed display", "pre <display>abc", [seg("pre ", true, true), seg("abc", true, false)]),
            ("unclosed voice", "<voice>abc def", [seg("abc def", false, true), seg("abc def", true, false)]),
            ("empty tag", "a<display></display>b", [seg("ab", true, true)]),
            ("nested", "<display>a <voice>b</voice> c</display>", [seg("a <voice>b</voice> c", true, false)]),
            ("stray close", "a </display> b", [seg("a  b", true, true)]),
            ("two blocks", "<display>1</display><display>2</display>", [seg("12", true, false)]),
            ("unicode", "caf\u{e9} <voice>na\u{ef}ve \u{1F600}</voice>", [seg("caf\u{e9} ", true, true), seg("na\u{ef}ve \u{1F600}", false, true)]),
        ]
        for (name, input, expect) in cases {
            let whole = parse([input])
            t.check(whole == expect, "one-shot \(name)", "\(whole) vs \(expect)")
            let chars = parse(input.map { String($0) })
            t.check(chars == expect, "char-by-char \(name)", "\(chars)")
            for cut in 0...input.count {                       // every two-way split
                let i = input.index(input.startIndex, offsetBy: cut)
                let r = parse([String(input[..<i]), String(input[i...])])
                t.check(r == expect, "split \(name)@\(cut)", "\(r)")
            }
        }
        t.report("parser cases")

        // a full answer through SpokenStream, split at every character boundary (two-way and all three-way)
        let answer = "Sure, here is the function. <display>```swift\nlet x = 1 < 2 ? a : b\n```</display> It sets x to one. "
            + "<voice>That is all there is to it.</voice> Also see <display>~/proj/file.swift</display> for more, and see https://example.com now."
        let expDisplay = "Sure, here is the function. ```swift\nlet x = 1 < 2 ? a : b\n``` It sets x to one.  Also see ~/proj/file.swift for more, and see https://example.com now."
        let expSpeak = "Sure, here is the function. It sets x to one. That is all there is to it. Also see for more, and see a link now."
        func runStream(_ chunks: [String]) -> (String, String) {
            var s = SpokenStream(), d = "", sp: [String] = []
            for c in chunks { let r = s.feed(c); d += r.display; sp += r.speak }
            let r = s.flush(); d += r.display; sp += r.speak
            return (d, sp.joined(separator: " "))
        }
        let a = Array(answer)
        func check(_ chunks: [String], _ name: String) {
            let (d, sp) = runStream(chunks)
            t.check(d == expDisplay, "answer display \(name)", d)
            t.check(norm(sp) == expSpeak, "answer speak \(name)", sp)
            t.check(!sp.contains("swift") && !sp.contains("let x") && !sp.contains("file.swift") && !sp.contains("```"), "no display-only text spoken \(name)")
            t.check(!d.contains("That is all") && !d.contains("<display") && !d.contains("<voice") && !d.contains("</"), "no voice-only/tags shown \(name)")
        }
        check([answer], "one-shot")
        check(a.map { String($0) }, "char-by-char")
        for i in 0...a.count { check([String(a[..<i]), String(a[i...])], "2-way@\(i)") }
        var three = 0
        for i in 0..<a.count { for j in i..<a.count where (i + j) % 3 == 0 || j - i < 2 {
            check([String(a[..<i]), String(a[i..<j]), String(a[j...])], "3-way@\(i),\(j)"); three += 1
        } }
        print("  answer streams checked: \(a.count + 4) two-way/char/one-shot + \(three) three-way splits")

        // pieces are released early: the voice-only sentence before a display block is not held waiting for more text
        var s = SpokenStream()
        let r1 = s.feed("Here is the command.").speak
        let r2 = s.feed(" <display>ls -la</display>")
        t.check(r1.isEmpty && r2.speak == ["Here is the command."] && r2.display == " ls -la", "released at tag boundary", "\(r1) \(r2)")
        // word-sized deltas: pieces come out as sentences end
        var w = SpokenStream(), got: [String] = []
        for d in "Sure, I can do that. It is nine twenty eight in Berlin now.".split(separator: " ", omittingEmptySubsequences: false).map({ String($0) + " " }) { got += w.feed(d).speak }
        got += w.flush().speak
        t.check(got == ["Sure, I can do that.", "It is nine twenty eight in Berlin now."], "word deltas pieces", "\(got)")
        t.check(VoiceTagParser.promptSection.split(whereSeparator: { $0.isWhitespace }).count <= 120, "prompt <= 120 words")
        t.report("voice tags total")
        return t.fail
    }

    // MARK: audio harness

    final class Rig {
        let voice = VoiceStream(); let engine = AVAudioEngine()
        func start() async -> Bool {
            voice.recordsPlayback = true
            voice.attach(to: engine)
            voice.start()
            let t0 = Date()
            while !voice.ready, Date().timeIntervalSince(t0) < 120 { try? await Task.sleep(nanoseconds: 100_000_000) }
            guard voice.ready else { print("voice server did not become ready"); return false }
            engine.prepare()
            do { try engine.start() } catch { print("engine failed: \(error)"); return false }
            voice.engineDidStart()
            print(String(format: "  voice ready after %.1fs", Date().timeIntervalSince(t0)))
            return true
        }
        func stop() { voice.cancel(); voice.stopServer(); engine.stop() }
    }
    static func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

    static func level() async -> Int {
        let t = Tally(); let rig = Rig()
        guard await rig.start() else { return 1 }
        defer { rig.stop() }
        let v = rig.voice
        t.check(v.level == 0, "level 0 when idle", "\(v.level)")
        v.speak("The quick brown fox jumps over the lazy dog, and then it takes a long nap in the sun.")
        let t0 = Date(); var series: [(Double, Float)] = []; var spoke = false; var silentSince: Double?
        while Date().timeIntervalSince(t0) < 20 {
            let now = Date().timeIntervalSince(t0), l = v.level
            series.append((now, l))
            if v.isSpeaking { spoke = true; silentSince = nil } else if spoke, silentSince == nil { silentSince = now }
            if let s = silentSince, now - s > 1.0 { break }
            await sleep(0.033)
        }
        let maxL = series.map { $0.1 }.max() ?? 0
        let active = series.filter { $0.1 > 0.05 }
        let rise = series.first(where: { $0.1 > 0.1 })?.0 ?? -1
        let peakIdx = series.firstIndex(where: { $0.1 == maxL }) ?? 0
        // dips between words/phrases while still speaking
        var dips = 0, wasHigh = false
        for (_, l) in series { if l > 0.3 { wasHigh = true } else if l < 0.15 && wasHigh && l > -1 { dips += 1; wasHigh = false } }
        let tail = series.last?.1 ?? 1
        print(String(format: "  level: max %.2f, first >0.1 at %.2fs, %d samples >0.05 (of %d), %d dips, final %.3f", maxL, rise, active.count, series.count, dips, tail))
        print("  level trace (every 6th): " + stride(from: 0, to: series.count, by: 6).map { String(format: "%.2f", series[$0].1) }.joined(separator: " "))
        t.check(maxL > 0.3 && maxL <= 1.0, "level peak in speech range", "\(maxL)")
        t.check(rise >= 0 && peakIdx > 0, "level rises after speak starts")
        t.check(dips >= 1, "level falls between words/phrases", "\(dips)")
        t.check(tail == 0, "level decays to 0 when silent", "\(tail)")
        v.speak("This phrase is interrupted right away, so the level must drop to zero.")
        await sleep(1.2); let during = v.level
        v.cancel()
        t.check(v.level == 0 && during > 0.05, "cancel zeroes level", "during \(during) after \(v.level)")
        t.report("level")
        return t.fail
    }

    static func render() async -> Int {
        let t = Tally(); let rig = Rig()
        guard await rig.start() else { return 1 }
        defer { rig.stop() }
        let v = rig.voice
        v.render(key: "t1", text: "This sentence was rendered ahead of time, so it should start instantly.")
        await sleep(5)
        t.check(v.playedSamples.isEmpty, "render does not play", "\(v.playedSamples.count)")
        var firstMs: [Double] = []
        for k in 0..<3 {
            let before = v.playedSamples.count
            let t0 = Date()
            let id = v.playRendered(key: "t1")
            t.check(id != 0, "playRendered returns id")
            var ms = -1.0
            while Date().timeIntervalSince(t0) < 3 {
                if v.playedSamples.count > before { ms = Date().timeIntervalSince(t0) * 1000; break }
                await sleep(0.002)
            }
            firstMs.append(ms)
            while v.isSpeaking { await sleep(0.1) }
            if k == 0 {
                let secs = Double(v.playedSamples.count - before) / v.sampleRate
                print(String(format: "  rendered audio length %.1fs", secs))
                t.check(secs > 2.5, "rendered audio has the full sentence", "\(secs)")
            }
        }
        print("  first audio after playRendered (ms): " + firstMs.map { String(format: "%.0f", $0) }.joined(separator: ", "))
        t.check(firstMs.allSatisfy { $0 >= 0 && $0 < 100 }, "first audio within ~100 ms", "\(firstMs)")
        // an unknown key plays nothing and does not hang
        v.playRendered(key: "nope"); await sleep(0.5)
        t.check(!v.isSpeaking, "unknown key ends")
        t.report("render")
        return t.fail
    }

    static func heard() async -> Int {
        let t = Tally(); let rig = Rig()
        guard await rig.start() else { return 1 }
        defer { rig.stop() }
        let v = rig.voice
        let text = "Here is a fairly long answer about the weather. Tomorrow morning it will be cloudy with a light breeze from the west, and temperatures near fifteen degrees. "
            + "By the afternoon the clouds should break up, giving way to long sunny spells, although a few showers are still possible in the hills. "
            + "Overnight it will cool down quickly, so you may want a jacket if you head out after dinner. On Thursday a new front arrives from the Atlantic and brings steady rain."
        var ch = SpeechChunker(), pieces: [String] = []
        for w in text.split(separator: " ", omittingEmptySubsequences: false) { pieces += ch.feed(String(w) + " ") }
        if let r = ch.flush() { pieces.append(r) }
        pieces = pieces.map { SpeechChunker.speakable($0) }
        let allWords = pieces.joined(separator: " ").split(separator: " ").count
        var split = (heard: "", unheard: "")
        for cut in [2.0, 5.0] {
            for p in pieces { v.speak(p) }
            let t0 = Date(); var tFirst: Date?
            while Date().timeIntervalSince(t0) < 10, tFirst == nil {
                if !v.playedSamples.isEmpty { tFirst = Date() }
                await sleep(0.005)
            }
            guard let first = tFirst else { t.check(false, "audio started"); return t.fail }
            await sleep(cut - Date().timeIntervalSince(first))
            let elapsed = Date().timeIntervalSince(first)
            v.cancel()
            split = v.heardSplit()
            print("  [cut \(cut)] pieces: \(pieces.count), words: \(allWords), cancelled \(String(format: "%.2f", elapsed)) s after first audio")
            print("  HEARD:   \(split.heard)")
            print("  UNHEARD: \(split.unheard.prefix(80))...")
            let hw = split.heard.split(separator: " ").count, uw = split.unheard.split(separator: " ").count
            t.check(hw + uw == allWords, "heard + unheard = all words", "\(hw)+\(uw) vs \(allWords)")
            t.check(norm(split.heard + " " + split.unheard) == norm(pieces.joined(separator: " ")), "heard + unheard = full text")
            t.check(hw > 0 && uw > 0, "heard is a partial prefix", "\(hw)")
            // expected from rendered audio durations and wall-clock elapsed time (assuming gapless playback)
            let q = v.debugQueue(); var remain = elapsed * v.sampleRate; var expected = 0.0
            for item in q {
                let words = Double(item.text.split(separator: " ").count), n = Double(item.samples)
                if n == 0 { break }
                if remain >= n { expected += words; remain -= n } else { expected += words * remain / n; break }
            }
            print(String(format: "  heard words %d, expected from audio durations %.1f (queued pieces with audio: %d)", hw, expected, q.filter { $0.samples > 0 }.count))
            t.check(abs(Double(hw) - expected) <= 2.0, "heard within +-2 words of duration estimate", "\(hw) vs \(expected)")
            v.cancel(); await sleep(0.3)
        }
        // snapshot survives until the next speak, and a second cancel does not wipe it
        v.cancel(); await sleep(0.2)
        t.check(v.heardSplit().heard == split.heard, "snapshot kept after second cancel")
        v.speak("A new short answer."); await sleep(0.05)
        t.check(v.heardSplit().heard != split.heard, "new speak starts a fresh queue")
        while v.isSpeaking { await sleep(0.1) }
        await sleep(0.3)
        let done = v.heardSplit()
        t.check(done.heard == "A new short answer." && done.unheard.isEmpty, "finished playback is all heard", "\(done)")
        t.report("heard")
        return t.fail
    }
}
