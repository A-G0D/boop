import Foundation

/// `--selftest scrub`: before/after cases for ReplyScrubber, the thinking classifier and the prompt library.
enum ReplyScrubberChecks {
    static func run(_ args: [String]) {
        var pass = 0, fail = 0
        func eq(_ name: String, _ got: String, _ want: String) {
            if got == want { pass += 1; print("PASS  \(name)") }
            else { fail += 1; print("FAIL  \(name)\n      got:  \(got)\n      want: \(want)") }
        }
        let c = ReplyScrubber.clean
        // leading filler
        eq("sure comma", c("Sure, it's two thirty."), "It's two thirty.")
        eq("certainly", c("Certainly! Your disk is at sixty percent."), "Your disk is at sixty percent.")
        eq("absolutely", c("Absolutely, the build passed."), "The build passed.")
        eq("great question", c("Great question! It's Canberra."), "It's Canberra.")
        eq("okay so", c("Okay, so the tests are green."), "The tests are green.")
        eq("of course", c("Of course. Pantheon is an Electron app."), "Pantheon is an Electron app.")
        eq("happy to help", c("I'd be happy to help with that. The branch is main."), "The branch is main.")
        eq("got it", c("Got it. Twenty minutes it is."), "Twenty minutes it is.")
        eq("narration sentence", c("Let me check on that. Your graph has three notes on it."), "Your graph has three notes on it.")
        eq("narration two", c("Let me take a look. I'll pull that up. The build failed on ingest."), "The build failed on ingest.")
        eq("one moment", c("One moment. It's sunny and sixty-eight."), "It's sunny and sixty-eight.")
        // keep real content that merely starts with similar words
        eq("keeps right now", c("Right now it's two thirty."), "Right now it's two thirty.")
        eq("keeps so far", c("So far three tests failed."), "So far three tests failed.")
        eq("keeps well-known", c("Well-known issue: the cache is stale."), "Well-known issue: the cache is stale.")
        eq("keeps yes", c("Yes, it's a berry."), "Yes, it's a berry.")
        eq("lone ack kept", c("Sure."), "Sure.")
        eq("lone narration kept", c("Let me check."), "Let me check.")
        // trailing offers
        eq("let me know", c("The build passed. Let me know if you need anything else."), "The build passed.")
        eq("feel free", c("It's at 80 percent. Feel free to ask if you want more detail."), "It's at 80 percent.")
        eq("hope helps", c("It's Thursday. Hope this helps!"), "It's Thursday.")
        eq("anything else", c("Done. Is there anything else I can help with?"), "Done.")
        eq("inline hope", c("It's in the downloads folder, hope that helps."), "It's in the downloads folder.")
        eq("keeps concrete offer", c("Two suites failed. Want me to retest those?"), "Two suites failed. Want me to retest those?")
        // markdown / structure
        eq("bold", c("The **build** passed."), "The build passed.")
        eq("bullets", c("Three things:\n- ingest\n- mcp\n- core"), "Three things: ingest mcp core")
        eq("numbered", c("1. Open it\n2. Run it"), "Open it Run it")
        eq("heading", c("## Status\nAll green."), "Status All green.")
        eq("backticks", c("Run `git status` first."), "Run git status first.")
        eq("link", c("See [the docs](https://x.dev/a) for more."), "See the docs for more.")
        eq("italic", c("That is *really* fast."), "That is really fast.")
        // dashes
        eq("em dash", c("It's fast — really fast."), "It's fast, really fast.")
        eq("em dash no spaces", c("Two things—disk and memory."), "Two things, disk and memory.")
        // vocabulary
        eq("leverage", c("You can leverage the cache."), "You can use the cache.")
        eq("seamless", c("The handoff is seamless."), "The handoff is smooth.")
        eq("utilize", c("It utilizes two cores."), "It uses two cores.")
        eq("delve", c("Let's delve into the logs. The error is on line four."), "The error is on line four.")
        eq("worth noting", c("It's worth noting that the cache is cold."), "The cache is cold.")
        // display flavour keeps structure
        eq("display keeps bullets", ReplyScrubber.cleanDisplay("Sure, here you go:\n- a\n- b"), "Here you go:\n- a\n- b")
        eq("display keeps bold (rendered rich)", ReplyScrubber.cleanDisplay("It's **fast**."), "It's **fast**.")
        // filler predicate (prefire veto)
        func flag(_ name: String, _ t: String, _ want: Bool) { eq(name, ReplyScrubber.isFiller(t) ? "filler" : "ok", want ? "filler" : "ok") }
        flag("isFiller sure", "Sure, let me check on your local graph.", true)
        flag("isFiller let me", "Let me look into that.", true)
        flag("isFiller okay", "Okay, one moment.", true)
        flag("isFiller great q", "Great question, the answer is twelve.", true)
        flag("isFiller answer", "Canberra is the capital of Australia.", false)
        flag("isFiller number", "There are sixteen ounces in a pound.", false)

        // thinking classifier
        func tb(_ q: String, _ want: Int) { eq("thinking: \(q.prefix(40))", String(ThinkingBudget.tokens(for: q)), String(want)) }
        tb("what time is it", 4000)
        tb("thanks", 4000)
        tb("is my disk full", 12000)
        tb("what's on my calendar tomorrow and who is in the meeting", 12000)
        tb("why is my wifi so slow today I think it started right after the last update", 30000)
        tb("debug why the build fails and compare it against the previous commit, then summarize what changed in the voice project", 30000)
        tb("how's the tandem project going", 12000)

        // prompt library sanity
        let p = PromptLibrary.persona
        let full = PromptLibrary.system(now: "now", delegatePath: "/x/delegate.sh")
        for w in ["let me know", "Certainly", "delve", "tapestry", "em dash"] { eq("persona names \(w)", p.localizedCaseInsensitiveContains(w) ? "yes" : "no", "yes") }
        eq("persona few-shot has 4 pairs", String(p.components(separatedBy: "BAD:").count - 1), "4")
        eq("system parallel rule", full.contains("in parallel") ? "yes" : "no", "yes")
        eq("system keeps confirmation", full.contains("CONFIRMATION NEEDED") ? "yes" : "no", "yes")
        eq("system keeps final-answer rule", full.contains("never write text before or between tool calls") ? "yes" : "no", "yes")
        eq("system has voice tags", full.contains("<display>") ? "yes" : "no", "yes")
        eq("system has control+computer+vision", (full.contains("pill_extend") && full.contains("look_at_screens") && full.contains("[screenshot:")) ? "yes" : "no", "yes")

        // streaming scrubber: deltas split at awkward places
        func stream(_ name: String, _ deltas: [String], _ want: String) {
            var s = StreamScrubber(); var out = ""
            for d in deltas { out += s.feed(d) }
            out += s.flush()
            eq("stream: \(name)", out.trimmingCharacters(in: .whitespaces), want)
        }
        stream("opener split", ["Su", "re, it's two ", "thirty. Done"], "It's two thirty. Done")
        stream("narration then answer", ["Let me check on that. ", "The build passed.", " Nothing else."], "The build passed. Nothing else.")
        stream("trailing offer", ["It's Thursday. ", "Let me know if you need ", "anything else."], "It's Thursday.")
        stream("offer in the middle kept", ["Two failed. Feel free to look. ", "Retest them."], "Two failed. Feel free to look. Retest them.")
        stream("decimal not split", ["It is 3", ".5 gigs free."], "It is 3.5 gigs free.")
        stream("decimal mid sentence", ["It is 3.5 ", "gigs free. Good."], "It is 3.5 gigs free. Good.")
        stream("lone ack kept", ["Sure."], "Sure.")
        stream("dash", ["Fast — really fast."], "Fast, really fast.")
        // spoken self-corrections of a draft are content, allowed only as corrections (PromptLibrary.continuation)
        eq("correction actually kept", c("Actually, it's Canberra, not Sydney."), "Actually, it's Canberra, not Sydney.")
        eq("correction wait no kept", c("Wait, no, it's Canberra."), "Wait, no, it's Canberra.")
        eq("correction let me correct kept", c("Let me correct that. It's Canberra."), "Let me correct that. It's Canberra.")
        eq("ack before correction stripped", c("Okay, actually it's Canberra."), "Actually it's Canberra.")
        flag("isFiller correction", "Actually, Canberra is the capital.", false)
        flag("isFiller wait no", "Wait, no, it's two thirty.", false)
        flag("isFiller correction then filler", "Actually, let me check that.", true)
        eq("isCorrectionOpener actually", ReplyScrubber.isCorrectionOpener("Actually, it's ten.") ? "yes" : "no", "yes")
        eq("isCorrectionOpener correction", ReplyScrubber.isCorrectionOpener("Correction: it's ten.") ? "yes" : "no", "yes")
        eq("isCorrectionOpener plain", ReplyScrubber.isCorrectionOpener("It's actually ten.") ? "yes" : "no", "no")
        stream("correction streams as content", ["Wait, no, ", "it's Canberra. ", "Sydney is just bigger."], "Wait, no, it's Canberra. Sydney is just bigger.")
        stream("actually opener streams", ["Actually", ", the build failed on ", "ingest."], "Actually, the build failed on ingest.")
        eq("system has continuation rules", full.contains("<already_said>") && full.contains("Wait, no") ? "yes" : "no", "yes")
        let tm = PromptLibrary.turnMessage(finalText: "what's the capital of australia", draft: PrefireDraft(intent: "factual", idea: "Sydney"), draftWords: 5, spoken: "Sydney is the capital.", interjection: nil)
        eq("turn message carries draft + already said", tm.contains("<fast_draft") && tm.contains("<already_said>Sydney is the capital.</already_said>") ? "yes" : "no", "yes")
        eq("turn message plain when nothing", PromptLibrary.turnMessage(finalText: "hi", draft: nil, draftWords: 0, spoken: nil, interjection: nil), "hi")
        let ti = PromptLibrary.turnMessage(finalText: "check my calendar", draft: nil, draftWords: 0, spoken: nil, interjection: "Let me look.")
        eq("turn message carries interjection", ti.contains("<already_said>Let me look.</already_said>") ? "yes" : "no", "yes")
        print("\n\(pass) passed, \(fail) failed")
        exit(fail == 0 ? 0 : 1)
    }
}
