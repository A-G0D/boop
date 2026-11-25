import Foundation

/// `Tandem --selftest channels [parse|stream|scrub|rich|think|cues|prompt|all]` (CHANNELS): the output-channel grammar
/// (VoiceTagParser), the spoken copy (SpokenStream + SpokenMarkdown), the markdown-preserving StreamScrubber, the rich
/// display parser (RichMarkdown), mood-cue timing (CueTimer), the thinking tier and the <think-harder/> retry
/// (AgentSession against a stub `claude`, no network), and the prompt section's size. Pure logic, no audio.
enum ChannelChecks {
    static func runOnMainLoop(_ args: [String]) -> Never {
        Task { @MainActor in let f = await run(args); exit(f == 0 ? 0 : 1) }
        RunLoop.main.run()
        exit(0)
    }

    final class Tally {
        var pass = 0, fail = 0
        func check(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
            if ok { pass += 1 } else { fail += 1; print("  FAIL \(name) \(detail())") }
        }
    }

    @MainActor static func run(_ a: [String]) async -> Int {
        let mode = a.first ?? "all"
        let t = Tally()
        func section(_ name: String, _ f: () -> Void) {
            guard mode == name || mode == "all" else { return }
            let p = t.pass, fl = t.fail
            f()
            print("\(name): \(t.pass - p) passed, \(t.fail - fl) failed")
        }
        section("parse") { parse(t) }
        section("stream") { stream(t) }
        section("scrub") { scrub(t) }
        section("rich") { rich(t) }
        section("prompt") { prompt(t) }
        if mode == "cues" || mode == "all" { let p = t.pass, fl = t.fail; await cues(t); print("cues: \(t.pass - p) passed, \(t.fail - fl) failed") }
        if mode == "real" { await real(t) }
        if mode == "think" || mode == "all" { let p = t.pass, fl = t.fail; await think(t); print("think: \(t.pass - p) passed, \(t.fail - fl) failed") }
        print("channels: \(t.pass) passed, \(t.fail) failed")
        print(t.fail == 0 ? "CHANNEL CHECKS PASS" : "CHANNEL CHECKS FAILED")
        return t.fail
    }

    // MARK: parser

    static func seg(_ s: String, _ d: Bool, _ sp: Bool) -> VoiceSegment { VoiceSegment(text: s, display: d, speak: sp) }
    static func note(_ s: String) -> VoiceSegment { VoiceSegment(text: s, display: false, speak: false, hidden: true) }
    static func cue(_ n: String) -> VoiceSegment { .cueMark(n) }
    static let think = VoiceSegment.thinkHarderMark

    static func parseAll(_ chunks: [String]) -> [VoiceSegment] {
        var p = VoiceTagParser(), out: [VoiceSegment] = []
        func add(_ segs: [VoiceSegment]) {
            for s in segs {
                if let l = out.last, !l.isMarker, !s.isMarker, l.display == s.display, l.speak == s.speak, l.hidden == s.hidden { out[out.count - 1].text += s.text }
                else { out.append(s) }
            }
        }
        for c in chunks { add(p.feed(c)) }
        add(p.flush())
        return out
    }

    static func parse(_ t: Tally) {
        let cases: [(String, String, [VoiceSegment])] = [
            ("say", "<say>hi</say> yo", [seg("hi", false, true), seg(" yo", true, true)]),
            ("voice alias", "<voice>hi</voice> yo", [seg("hi", false, true), seg(" yo", true, true)]),
            ("show", "a <show>x = 1</show> b", [seg("a ", true, true), seg("x = 1", true, false), seg(" b", true, true)]),
            ("display alias", "a <display>x</display> b", [seg("a ", true, true), seg("x", true, false), seg(" b", true, true)]),
            ("both explicit", "<both>hi</both> there", [seg("hi there", true, true)]),
            ("hidden", "Answer.<hidden>remember x</hidden>", [seg("Answer.", true, true), note("remember x")]),
            ("note alias", "<note>n1</note>ok", [note("n1"), seg("ok", true, true)]),
            ("mixed in one sentence", "It's <show>42.7 GB</show><say>about forty three gigs</say> free.",
             [seg("It's ", true, true), seg("42.7 GB", true, false), seg("about forty three gigs", false, true), seg(" free.", true, true)]),
            ("close by alias", "<say>hi</voice>!", [seg("hi", false, true), seg("!", true, true)]),
            ("other closer inside is literal", "<say>a</show>b</say>", [seg("a</show>b", false, true)]),
            ("say inside show ignored", "<show>a <say>b</say> c</show>", [seg("a <say>b</say> c", true, false)]),
            ("show + code fence with tags", "<show>```html\n<say>x</say>\n```</show> done",
             [seg("```html\n<say>x</say>\n```", true, false), seg(" done", true, true)]),
            ("plain fence keeps tags literal", "```\n<show>x</show>\n```", [seg("```\n<show>x</show>\n```", true, true)]),
            ("inline code keeps tags literal", "Use `<say>` here", [seg("Use `<say>` here", true, true)]),
            ("close works in unclosed fence", "<show>```\ncode</show> after", [seg("```\ncode", true, false), seg(" after", true, true)]),
            ("mood name=", "<mood name=\"curious\"/>Hi", [cue("curious"), seg("Hi", true, true)]),
            ("mood colon", "<mood:happy/>ok", [cue("happy"), seg("ok", true, true)]),
            ("mood bare word", "<mood happy>ok", [cue("happy"), seg("ok", true, true)]),
            ("mood single quotes", "<mood name='sad' />ok", [cue("sad"), seg("ok", true, true)]),
            ("mood mid sentence", "Done <mood:proud/>and shipped.", [seg("Done ", true, true), cue("proud"), seg("and shipped.", true, true)]),
            ("mood inside say", "<say>yes <mood:nodding/>sure</say>", [seg("yes ", false, true), cue("nodding"), seg("sure", false, true)]),
            ("mood in code literal", "`<mood:x/>`", [seg("`<mood:x/>`", true, true)]),
            ("mood bad name dropped", "<mood name=\"1x\"/>a", [seg("a", true, true)]),
            ("mood without name dropped", "<mood>a", [seg("a", true, true)]),
            ("mood case", "<MOOD:Excited/>yo", [cue("excited"), seg("yo", true, true)]),
            ("mood hyphen", "<mood:thumbs-up/>ok", [cue("thumbs-up"), seg("ok", true, true)]),
            ("think-harder at start", "<think-harder/>", [think]),
            ("think-harder no slash", "<think-harder>", [think]),
            ("think-harder after mood and space", "  <mood:curious/><think-harder/>", [seg("  ", true, true), cue("curious"), think]),
            ("think-harder late dropped", "Hi <think-harder/>there", [seg("Hi there", true, true)]),
            ("case insensitive", "<SAY>x</Say><SHOW>y</SHOW>", [seg("x", false, true), seg("y", true, false)]),
            ("unclosed say also shown", "<say>abc", [seg("abc", false, true), seg("abc", true, false)]),
            ("unclosed hidden shown, never spoken", "x<hidden>secret", [seg("x", true, true), seg("secret", true, false)]),
            ("unclosed show stays shown only", "a<show>b", [seg("a", true, true), seg("b", true, false)]),
            ("tolerated space in tag", "<say >x</say>", [seg("x", false, true)]),
            ("malformed self-closing channel", "<show/>x", [seg("<show/>x", true, true)]),
            ("unknown tags literal", "a <b> c <sayx> d", [seg("a <b> c <sayx> d", true, true)]),
            ("double lt", "<<show>x</show>", [seg("<", true, true), seg("x", true, false)]),
            ("stray closers dropped", "a</say>b</mood>c", [seg("abc", true, true)]),
            ("markdown in both", "**bold** and `code`", [seg("**bold** and `code`", true, true)]),
            ("markdown table in show", "<show>| a | b |\n|---|---|\n| 1 | 2 |</show>", [seg("| a | b |\n|---|---|\n| 1 | 2 |", true, false)]),
            ("empty hidden", "a<hidden></hidden>b", [seg("ab", true, true)]),
            ("hidden keeps tags literal", "<hidden>use <show>x</show></hidden>", [note("use <show>x</show>")]),
            ("unicode say", "caf\u{e9} <say>na\u{ef}ve</say>", [seg("caf\u{e9} ", true, true), seg("na\u{ef}ve", false, true)]),
            ("lt in prose", "if a < b and c<d", [seg("if a < b and c<d", true, true)]),
            ("trailing partial tag", "end <sa", [seg("end <sa", true, true)]),
            ("trailing backticks", "run ``", [seg("run ``", true, true)]),
        ]
        for (name, input, expect) in cases {
            let whole = parseAll([input])
            t.check(whole == expect, "parse one-shot \(name)", "\(whole)")
            let chars = parseAll(input.map { String($0) })
            t.check(chars == expect, "parse char-by-char \(name)", "\(chars)")
            var bad = 0
            for cut in 0...input.count {
                let i = input.index(input.startIndex, offsetBy: cut)
                if parseAll([String(input[..<i]), String(input[i...])]) != expect { bad += 1 }
            }
            t.check(bad == 0, "parse every 2-way split \(name)", "\(bad) differ")
        }
        print("  \(cases.count) grammar cases")
    }

    // MARK: SpokenStream

    static func runStream(_ chunks: [String], streaming: Bool = false) -> (display: String, speak: String, spoken: String, notes: String, cues: [SpokenCue], think: Bool) {
        var s = SpokenStream(); s.streaming = streaming
        var d = "", sp: [String] = [], so = "", n = "", c: [SpokenCue] = [], th = false
        for ch in chunks { let r = s.feed(ch); d += r.display; sp += r.speak; so += r.spokenOnly; n += r.notes; c += r.cues; th = th || r.thinkHarder }
        let r = s.flush(); d += r.display; sp += r.speak; so += r.spokenOnly; n += r.notes; c += r.cues; th = th || r.thinkHarder
        return (d, norm(sp.joined(separator: " ")), so, n, c, th)
    }
    static func norm(_ s: String) -> String { s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }

    static func stream(_ t: Tally) {
        // one answer using every channel, a code fence, a cue; every split must give the same result, both voice modes
        let answer = "Here's the fix. <show>```swift\nlet a = b // <say>\n```</show><say>It swaps two lines.</say> Done <mood:happy/>now.<hidden>user prefers swift</hidden>"
        let expSpeak = "Here's the fix. It swaps two lines. Done now."
        let expDisplay = "Here's the fix. ```swift\nlet a = b // <say>\n``` Done now."
        for streaming in [false, true] {
            let tag = streaming ? "streaming" : "batch"
            let w = runStream([answer], streaming: streaming)
            t.check(w.display == expDisplay, "\(tag): display", w.display)
            t.check(w.speak == expSpeak, "\(tag): speech", w.speak)
            t.check(w.spoken == "It swaps two lines.", "\(tag): spoken-only text for the trace", w.spoken)
            t.check(w.notes == "user prefers swift", "\(tag): hidden note for the trace", w.notes)
            t.check(w.cues == [SpokenCue(name: "happy", words: 8)], "\(tag): cue after 8 spoken words", "\(w.cues)")
            let chars = Array(answer)
            var bad = 0
            for i in 0...chars.count {
                let r = runStream([String(chars[..<i]), String(chars[i...])], streaming: streaming)
                if r.display != expDisplay || r.speak != expSpeak || r.notes != w.notes || r.cues != w.cues { bad += 1; if bad < 3 { print("    split@\(i): \(r.speak) | \(r.display)") } }
            }
            t.check(bad == 0, "\(tag): every 2-way split (\(chars.count + 1))", "\(bad) differ")
            let cc = runStream(chars.map { String($0) }, streaming: streaming)
            t.check(cc.display == expDisplay && cc.speak == expSpeak && cc.cues == w.cues, "\(tag): char by char", "\(cc.speak)")
        }
        // untagged code is shown but never spoken
        let code = runStream(["Run this:\n```bash\nrm -rf build && make\n```\nThen rebuild."])
        t.check(code.speak == "Run this: Then rebuild." && !code.speak.contains("rm"), "untagged fence never spoken", code.speak)
        t.check(code.display.contains("rm -rf build"), "untagged fence shown")
        // untagged table rows and rules are not spoken
        let tab = runStream(["Totals:\n| a | b |\n|---|---|\n| 1 | 2 |\n---\nThat's all."])
        t.check(tab.speak == "Totals: That's all.", "table rows and rule not spoken", tab.speak)
        // markdown symbols, links, URLs and paths never reach the voice
        let md = runStream(["**Bold** and *italic* with `make` and [the docs](https://x.y/z) or https://a.b/c, file ~/a/b/c.swift now."])
        t.check(md.speak == "Bold and italic with make and the docs or a link, file c.swift now.", "inline markdown stripped for speech", md.speak)
        t.check(md.display.contains("**Bold**") && md.display.contains("[the docs](https://x.y/z)"), "display keeps the markdown")
        let lists = runStream(["## Summary\n1. First thing\n2. Second\n- third\n> quoted line"], streaming: true)
        t.check(lists.speak == "Summary, First thing, Second, third, quoted line", "heading/list/quote markers not spoken", lists.speak)
        // <say> text bypasses the markdown pass (the model chose those words)
        let say = runStream(["<say>Version two point one.</say><show>`v2.1`</show>"])
        t.check(say.speak == "Version two point one." && say.display == "`v2.1`", "say vs show", "\(say.speak) | \(say.display)")
        // think-harder flag
        t.check(runStream(["<think-harder/>"]).think, "think-harder reaches SpokenOut")
        t.check(!runStream(["Sure. <think-harder/>"]).think, "late think-harder ignored")
        // mood at the very start: cue at 0 words (plays at once)
        t.check(runStream(["<mood:curious/>Why is that?"]).cues == [SpokenCue(name: "curious", words: 0)], "leading cue at 0 words")
        // the old release-at-boundary behaviour with the new tags
        var s = SpokenStream()
        let r1 = s.feed("Here is the command.").speak
        let r2 = s.feed(" <show>ls -la</show>")
        t.check(r1.isEmpty && r2.speak == ["Here is the command."] && r2.display == " ls -la", "released at a show boundary", "\(r1) \(r2.speak)")
    }

    // MARK: StreamScrubber

    static func scrubbed(_ deltas: [String]) -> (String, [String]) {
        var s = StreamScrubber(); var out = "", parts: [String] = []
        for d in deltas { let o = s.feed(d); out += o; parts.append(o) }
        let f = s.flush(); out += f; parts.append(f)
        return (out, parts)
    }

    static func scrub(_ t: Tally) {
        let codeIn = "Here's the code:\n```swift\nlet robust = a \u{2014} b // feel free to edit\n```\nDone."
        let one = scrubbed([codeIn]).0
        t.check(one == codeIn, "code passes through verbatim (no vocab/dash/offer edits)", one)
        let chars = scrubbed(codeIn.map { String($0) }).0
        t.check(chars == codeIn, "code verbatim char by char", chars)
        var bad = 0
        for i in 0...codeIn.count { let c = Array(codeIn); if scrubbed([String(c[..<i]), String(c[i...])]).0 != codeIn { bad += 1 } }
        t.check(bad == 0, "code verbatim at every split", "\(bad)")
        t.check(scrubbed(["It's **fast** now."]).0 == "It's **fast** now.", "bold kept for the rich display")
        t.check(scrubbed(["<mood:happy/>Sure, it's ten."]).0 == "<mood:happy/>It's ten.", "ack stripped after a leading mood tag", scrubbed(["<mood:happy/>Sure, it's ten."]).0)
        t.check(scrubbed(["<say>Sure, it's ten.</say>"]).0 == "<say>It's ten.</say>", "ack stripped inside a leading say", scrubbed(["<say>Sure, it's ten.</say>"]).0)
        let (lst, parts) = scrubbed(["Three things matter here.\n- one\n", "- two\n", "- three"])
        t.check(lst == "Three things matter here.\n- one\n- two\n- three", "list kept", lst)
        t.check(parts.count >= 2 && parts[1].contains("- two"), "a finished list line is released at its line break", "\(parts)")
        let inline = "Run `utilize --robust` now. Done."
        t.check(scrubbed([inline]).0 == inline, "inline code not polished", scrubbed([inline]).0)
        t.check(ReplyScrubber.cleanDisplay("Sure, here:\n```\nx  =  1 \u{2014} robust\n```") == "Here:\n```\nx  =  1 \u{2014} robust\n```", "cleanDisplay keeps code exact", ReplyScrubber.cleanDisplay("Sure, here:\n```\nx  =  1 \u{2014} robust\n```"))
        let fn = "Here's one.\n\n<show>\n```swift\nfunc reverse(_ s: String) -> String {\n    String(s.reversed())\n}\n```\n</show>\n\nThat's it."
        t.check(ReplyScrubber.cleanDisplay(fn) == fn, "cleanDisplay keeps a closing brace line", ReplyScrubber.cleanDisplay(fn))
        t.check(scrubbed([fn]).0 == fn && scrubbed(fn.map { String($0) }).0 == fn, "stream scrubber keeps a closing brace line", scrubbed(fn.map { String($0) }).0)
        t.check(scrubbed(["Let me check. ", "It's **ten**."]).0 == "It's **ten**.", "narration still dropped")
        t.check(scrubbed(["<think-harder/>"]).0 == "<think-harder/>", "a lone think-harder tag passes to the app")
    }

    // MARK: rich display

    static let demoReply = """
    Your build is fast again, and the **cache** is the reason. The slow step was `swift build` resolving packages each run.

    - Pin the *resolved* file
    - Keep `.build` between runs
      - nested detail
    1. Then rerun the bench

    ```swift
    let cache = URL(fileURLWithPath: ".build")
    print(cache.path)
    ```

    | Step | Before | After |
    |---|---|---|
    | resolve | 41 s | 2 s |
    | compile | 63 s | 15 s |

    > Quoted note.

    ---
    Details are in [the Swift docs](https://swift.org/documentation/).
    """

    static func rich(_ t: Tally) {
        let b = RichMarkdown.parse(demoReply)
        let kinds = b.map { blk -> String in
            switch blk { case .paragraph: return "p"; case .heading: return "h"; case .list: return "list"; case .quote: return "quote"
            case .code: return "code"; case .table: return "table"; case .rule: return "rule" }
        }
        t.check(kinds == ["p", "list", "code", "table", "quote", "rule", "p"], "block kinds", "\(kinds)")
        if case .list(let items) = b[1] {
            t.check(items.map(\.indent) == [0, 0, 1, 0] && items[3].marker == "1." && items[0].marker == "\u{2022}", "list items, nesting, markers", "\(items)")
        } else { t.check(false, "list block") }
        if case .code(let lang, let code, let closed) = b[2] { t.check(lang == "swift" && code.hasPrefix("let cache") && closed, "code block") } else { t.check(false, "code block") }
        if case .table(let h, let rows) = b[3] { t.check(h == ["Step", "Before", "After"] && rows.count == 2 && rows[1][2] == "15 s", "table", "\(String(describing: h)) \(rows)") } else { t.check(false, "table") }
        // inline fence (from a <show> inside a sentence) becomes a block
        let inl = RichMarkdown.parse("Here is the function. ```swift\nlet x = 1\n``` It sets x.")
        t.check(inl.count == 3, "inline fence split into blocks", "\(inl)")
        if inl.count == 3, case .code(let l, let c, _) = inl[1] { t.check(l == "swift" && c == "let x = 1", "inline fence content") }
        let one = RichMarkdown.parse("Use ```ls -la``` now")
        t.check(one.contains { if case .code(_, "ls -la", true) = $0 { return true }; return false }, "one-line triple backticks", "\(one)")
        // streaming: an open fence grows as a code block; half-typed markers are hidden
        let open = RichMarkdown.parse("Here:\n```py\nprint(1)\nprint(", streaming: true)
        t.check(open.last == .code(lang: "py", text: "print(1)\nprint(", closed: false), "open fence renders as a growing code block", "\(open)")
        t.check(RichMarkdown.parse("It is **fa", streaming: true) == [.paragraph("It is fa")], "open bold hidden while streaming")
        t.check(RichMarkdown.parse("Run `make", streaming: true) == [.paragraph("Run make")], "open inline code hidden while streaming")
        t.check(RichMarkdown.parse("See [the docs](https://sw", streaming: true) == [.paragraph("See the docs")], "half link shows its text")
        t.check(RichMarkdown.parse("Done.\n``", streaming: true) == [.paragraph("Done.")], "a possible fence start is held back")
        t.check(RichMarkdown.parse("Done.\n##", streaming: true) == [.paragraph("Done.")], "a possible heading is held back")
        t.check(RichMarkdown.parse("It is **fast**") == [.paragraph("It is **fast**")], "closed bold kept for AttributedString")
        t.check(RichMarkdown.parse("## Title\ntext") == [.heading(2, "Title"), .paragraph("text")], "heading")
        t.check(RichMarkdown.plainText("It is **fast**, see [docs](https://x.y).\n- `a`") == "It is fast, see docs.\n\u{2022} a", "plain text for one-line contexts", RichMarkdown.plainText("It is **fast**, see [docs](https://x.y).\n- `a`"))
        // every prefix of the demo parses without crashing and never shows a lone fence line as text
        var leaks = 0
        let chars = Array(demoReply)
        for i in stride(from: 0, through: chars.count, by: 1) {
            let blocks = RichMarkdown.parse(String(chars[..<i]), streaming: true)
            for blk in blocks { if case .paragraph(let p) = blk, p.contains("```") || (p.components(separatedBy: "**").count - 1) % 2 == 1 || p.filter({ $0 == "`" }).count % 2 == 1 { leaks += 1; if leaks < 4 { print("    leak@\(i): \(p.suffix(40))") } } }
        }
        t.check(leaks == 0, "no raw fence/bold markers in any streaming prefix", "\(leaks)")
        let a = RichInline.attributed("A **b** `c` [d](https://e.f) https://g.h", size: 14, color: Theme.fg1)
        let links = a.runs.compactMap { $0.link?.absoluteString }
        t.check(links == ["https://e.f", "https://g.h"], "links (markdown and bare)", "\(links)")
        t.check(String(a.characters) == "A b c d https://g.h", "inline markers consumed", String(a.characters))
    }

    // MARK: prompt

    static func prompt(_ t: Tally) {
        let words = PromptOutput.core.split(whereSeparator: { $0.isWhitespace }).count
        print("  PromptOutput.core: \(words) words")
        t.check(words <= 220, "channels prompt <= 220 words", "\(words)")
        let sys = PromptLibrary.systemWarm(delegatePath: "/x/delegate.sh")
        for tag in ["<say>", "<show>", "<hidden>", "<mood name=", "<think-harder/>", "deep_think", "<display>"] {
            t.check(sys.contains(tag), "system prompt mentions \(tag)")
        }
        t.check(sys.contains(MascotCue.promptList), "system prompt has the mascot cue list")
        t.check(!sys.contains(VoiceTagParser.promptSection), "old voice-tag section replaced")
        // thinking tier
        t.check(ThinkingTier.start(for: "what time is it") == 0, "easy question starts with thinking off")
        t.check(ThinkingTier.start(for: "is my disk getting full") == 0, "normal question starts with thinking off")
        t.check(ThinkingTier.start(for: "why did the build fail, compare it with last week") > 0, "hard question starts deep")
        let wrapped = PromptLibrary.turnMessage(finalText: "what's the weather", draft: PrefireDraft(intent: "factual", idea: "a long draft idea that goes on and on and on with many many words to make the message long enough"), draftWords: 4, spoken: "It's sunny.", interjection: nil)
        t.check(ThinkingTier.start(for: wrapped) == 0, "the continuation wrapper does not make a turn deep")
        typealias H = ThinkingTier.Head
        t.check(ThinkingTier.headCheck("  ") == H.wait && ThinkingTier.headCheck("<thi") == H.wait && ThinkingTier.headCheck("<think-har") == H.wait, "head: wait while it could be the tag")
        t.check(ThinkingTier.headCheck("<think-harder/>Hi") == H.tag(rest: "Hi") && ThinkingTier.headCheck("\n<Think-Harder />") == H.tag(rest: ""), "head: tag")
        t.check(ThinkingTier.headCheck("Hi") == H.text && ThinkingTier.headCheck("<thinking about") == H.text && ThinkingTier.headCheck("<show>x") == H.text, "head: text")
    }

    // MARK: cue timing

    @MainActor static func cues(_ t: Tally) async {
        let c = CueTimer()
        var unheard = ""
        var tok = 1
        var fired: [String] = []
        c.heard = { ("", unheard) }
        c.token = { tok }
        c.fire = { fired.append($0) }
        c.add([SpokenCue(name: "now", words: 0)], silent: true)
        t.check(fired == ["now"], "silent reply fires at once")
        c.handed(["one two three four five six"])          // 6 words queued
        unheard = "three four five six"                     // 2 heard
        c.add([SpokenCue(name: "a", words: 2), SpokenCue(name: "b", words: 5)], silent: false)
        t.check(fired == ["now", "a"], "cue after 2 words fires when 2 are heard", "\(fired)")
        unheard = "six"
        try? await Task.sleep(nanoseconds: 150_000_000)
        t.check(fired == ["now", "a", "b"], "cue after 5 words fires once 5 are heard (timer)", "\(fired)")
        c.handed(["seven eight"])
        unheard = "seven eight"
        c.add([SpokenCue(name: "late", words: 8)], silent: false)
        tok = 2                                               // barge-in / new question
        try? await Task.sleep(nanoseconds: 150_000_000)
        unheard = ""
        try? await Task.sleep(nanoseconds: 150_000_000)
        t.check(!fired.contains("late"), "a cancelled turn's cue is dropped", "\(fired)")
        c.reset()
        c.handed(["x y"]); unheard = "x y"
        c.add([SpokenCue(name: "z", words: 1)], silent: false)
        t.check(!fired.contains("z"), "not before the word is heard")
        unheard = "y"
        try? await Task.sleep(nanoseconds: 150_000_000)
        t.check(fired.last == "z", "fires when it is heard")
    }

    // MARK: the real warm lead through lead.sh (network, a few cents): thinking off by default, deep tier for hard questions

    static func real(_ t: Tally) async {
        let s = AgentSession(), r = Rec()
        var thinking = 0
        var first: Date?
        s.warmOverride = true; s.autoPrewarm = false
        s.onTextDelta = { d in r.locked { if first == nil, d != "\u{0001}" { first = Date() }; r.deltas.append(d) } }
        s.onReply = { x in r.locked { r.replies.append(x) } }
        s.onFailure = { x in r.locked { r.failures.append(x) } }
        s.onTrace = { e in if case .thinking = e { r.locked { thinking += 1 } } }
        s.prewarm(); try? await Task.sleep(nanoseconds: 4_000_000_000)
        for (q, deep) in [("Which is larger, 9.11 or 9.9? One sentence.", false), ("Why is the sky blue? One sentence.", true),
                          ("Which is larger, 9.11 or 9.9? One sentence.", false)] {
            r.locked { r.replies = []; r.failures = []; thinking = 0; first = nil }
            let asked = Date()
            s.ask(q)
            let end = Date().addingTimeInterval(90)
            while Date() < end, r.locked({ r.replies.isEmpty && r.failures.isEmpty }) { try? await Task.sleep(nanoseconds: 20_000_000) }
            let (rep, th, ft) = r.locked { (r.replies.first ?? r.failures.first ?? "-", thinking, first) }
            print(String(format: "  [%@] first token %.2fs, done %.2fs, thinking blocks %d: %@", deep ? "deep" : "fast",
                         ft.map { $0.timeIntervalSince(asked) } ?? -1, Date().timeIntervalSince(asked), th, String(rep.prefix(90))))
            t.check(!r.locked { r.replies.isEmpty }, "real: answered (\(q.prefix(20)))")
            if !deep { t.check(th == 0, "real fast tier: no thinking", "\(th)") } else { t.check(th > 0, "real deep tier: thinking on", "\(th)") }
        }
        s.shutdown()
    }

    // MARK: <think-harder/> against a stub claude

    static let stubSource = #"""
import sys, os, json, time, threading, queue
argv = sys.argv[1:]
LOG = os.environ.get("STUB_LOG", "/dev/null")
def L(s): open(LOG, "a").write(s + "\n")
resume = argv[argv.index("--resume") + 1] if "--resume" in argv else None
sid = resume or "think-" + str(os.getpid())
think = os.environ.get("TANDEM_THINKING", "?")
L(f"spawn pid={os.getpid()} thinking={think} max={os.environ.get('MAX_THINKING_TOKENS')} resume={resume}")
def out(o): sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def delta(t): out({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": t}}})
def answer(text, interrupted):
    out({"type": "system", "subtype": "init", "session_id": sid})
    out({"type": "stream_event", "event": {"type": "message_start", "message": {}}})
    if "ALWAYS" in text and think == "on":
        final = "Deep again."
        delta("<think-harder/>"); delta(" Deep again.")
    elif ("HARD" in text and think == "off") or "ALWAYS" in text:
        for d in ["<thi", "nk-har", "der/>", " LEAK one. ", "LEAK two. "]:
            delta(d); time.sleep(0.05)
        for _ in range(40):
            if interrupted is not None and interrupted.is_set(): break
            time.sleep(0.05)
        out({"type": "stream_event", "event": {"type": "message_stop"}})
        out({"type": "result", "subtype": "success", "is_error": False, "session_id": sid, "result": "<think-harder/> LEAK one. LEAK two."})
        return
    elif "TRICK" in text:
        final = "<thinking aloud> is just text."
        delta("<thin"); delta("king aloud> is just text.")
    else:
        final = f"Deep answer ({think})." if "HARD" in text else f"Plain answer ({think})."
        delta(final)
    out({"type": "stream_event", "event": {"type": "message_stop"}})
    out({"type": "result", "subtype": "success", "is_error": False, "session_id": sid, "result": final})
if "--input-format" not in argv:
    t = argv[argv.index("-p") + 1]; L(f"oneshot text={t!r}"); answer(t, None); sys.exit(0)
inq = queue.Queue(); ev = threading.Event()
def reader():
    for line in sys.stdin:
        try: o = json.loads(line)
        except Exception: continue
        if o.get("type") == "control_request":
            L("control " + o["request"]["subtype"])
            if o["request"]["subtype"] == "interrupt": ev.set()
            out({"type": "control_response", "response": {"subtype": "success", "request_id": o.get("request_id")}})
        else: inq.put(o)
    inq.put(None)
threading.Thread(target=reader, daemon=True).start()
while True:
    o = inq.get()
    if o is None: break
    text = o["message"]["content"][0]["text"]; ev.clear()
    L(f"recv pid={os.getpid()} thinking={think}")
    answer(text, ev)
"""#

    final class Rec: @unchecked Sendable {
        let lock = NSLock()
        var deltas: [String] = [], replies: [String] = [], failures: [String] = [], activity: [String] = []
        func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }
    }

    static func think(_ t: Tally) async {
        let tmp = NSTemporaryDirectory() + "channelchecks-\(getpid())"
        try? FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let stub = tmp + "/stub.py", logPath = tmp + "/stub.log"
        try? stubSource.write(toFile: stub, atomically: true, encoding: .utf8)
        func log() -> [String] { ((try? String(contentsOfFile: logPath, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
        func wait(_ s: Double = 10, _ cond: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(s)
            while Date() < end { if cond() { return true }; try? await Task.sleep(nanoseconds: 20_000_000) }
            return cond()
        }
        for warm in [true, false] {
            let tag = warm ? "warm" : "one-shot"
            try? FileManager.default.removeItem(atPath: logPath)
            let s = AgentSession(), r = Rec()
            s.warmOverride = warm; s.autoPrewarm = false
            s.launcher = ("/usr/bin/python3", [stub])
            s.extraEnv = ["STUB_LOG": logPath]
            s.onTextDelta = { d in r.locked { r.deltas.append(d) } }
            s.onReply = { x in r.locked { r.replies.append(x) } }
            s.onFailure = { x in r.locked { r.failures.append(x) } }
            s.onActivity = { x in r.locked { r.activity.append(x) } }
            s.ask("a plain question")
            t.check(await wait { r.locked { r.replies.count == 1 } }, "\(tag): plain turn answered")
            t.check(r.locked { r.replies.first ?? "" } == "Plain answer (off).", "\(tag): plain turn ran with thinking off", r.locked { r.replies.first ?? "" })
            s.ask("a HARD one that is short")
            t.check(await wait { r.locked { r.replies.count == 2 } }, "\(tag): think-harder turn answered")
            let text = r.locked { r.deltas.joined() + r.replies.joined() }
            t.check(!text.contains("LEAK") && !text.contains("<think"), "\(tag): nothing from the aborted attempt leaks", text)
            t.check(r.locked { r.replies.last ?? "" } == "Deep answer (on).", "\(tag): re-asked with thinking on", r.locked { r.replies.last ?? "" })
            t.check(r.locked { r.failures.isEmpty }, "\(tag): no failure shown")
            t.check(r.locked { r.activity.contains("Thinking harder") }, "\(tag): activity says it is thinking harder")
            if warm {
                let spawns = log().filter { $0.hasPrefix("spawn") }
                t.check(spawns.count == 2 && spawns[0].contains("thinking=off") && spawns[1].contains("thinking=on") && spawns[1].contains("resume=think-"),
                        "warm: respawned on the deep tier with --resume", "\(spawns)")
                let firstPid = spawns.first?.components(separatedBy: " ").first { $0.hasPrefix("pid=") }.flatMap { Int32($0.dropFirst(4)) } ?? 0
                t.check(firstPid > 0 && kill(firstPid, 0) != 0, "warm: the fast attempt's process was stopped")
            }
            // once per turn: a deep attempt that asks again is not re-asked
            r.locked { r.deltas = []; r.replies = [] }
            s.ask("ALWAYS hard")
            t.check(await wait { r.locked { r.replies.count == 1 } }, "\(tag): loop guard answered")
            t.check(r.locked { r.replies.first ?? "" } == "Deep again.", "\(tag): loop guard, one retry only", r.locked { r.replies.first ?? "" })
            t.check(!r.locked { r.deltas.joined() }.contains("think") && !r.locked { r.deltas.joined() }.contains("LEAK"), "\(tag): loop guard, tag dropped", r.locked { r.deltas.joined() })
            // text that only looks like the tag at first is passed through
            r.locked { r.deltas = []; r.replies = [] }
            s.ask("TRICK")
            t.check(await wait { r.locked { r.replies.count == 1 } }, "\(tag): look-alike answered")
            t.check(r.locked { r.deltas.joined() }.contains("<thinking aloud> is just text."), "\(tag): look-alike text not swallowed", r.locked { r.deltas.joined() })
            s.shutdown()
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }
}
