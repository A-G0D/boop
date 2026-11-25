import Foundation

/// `--selftest plan`: the strict plan JSON (Swift side): re-validation, wire shape, agent message, dialogue-act and escalation hooks.
enum PlanChecks {
    static func runOnMainLoop(_ args: [String]) -> Never {
        Task { @MainActor in exit(run() ? 0 : 1) }
        RunLoop.main.run()
        exit(0)
    }

    @MainActor static func run() -> Bool {
        var pass = 0, fail = 0
        func check(_ name: String, _ ok: Bool) { if ok { pass += 1 } else { fail += 1; print("FAIL \(name)") } }
        let good: [String: Any] = [
            "goal": "Read tomorrow's calendar and summarise the afternoon.", "intent": "lookup", "dialogue_act": "lookup",
            "speak": ["decision": "hold", "text": "", "ack": "Let me check your calendar."],
            "plan": [["step": "Read tomorrow afternoon events", "tool": "calendar"], ["step": "Summarise", "tool": ""]],
            "facts": [], "uncertain": ["which calendar"], "confidence": 0.9, "revisable": true, "escalate": "none"]
        let d = PrefireDraft(plan: good)
        check("plan parses", d != nil && d!.isPlan)
        check("plan flattens: tools from steps", d?.needsTools == ["calendar"] && d?.idea.hasPrefix("Read tomorrow") == true)
        check("plan: hold carries no spoken", d?.spoken == "" && d?.complete == false)
        var m = good; m["dialogue_act"] = "joke"; check("plan: unknown act rejected", PrefireDraft(plan: m) == nil)
        m = good; m["escalate"] = "max"; check("plan: unknown escalate rejected", PrefireDraft(plan: m) == nil)
        m = good; m["speak"] = ["decision": "speak", "text": "", "ack": ""]; check("plan: speak without text rejected", PrefireDraft(plan: m) == nil)
        m = good; m["speak"] = ["decision": "hold", "text": "Sure it is.", "ack": ""]; check("plan: hold with text rejected", PrefireDraft(plan: m) == nil)
        m = good; m["plan"] = "calendar"; check("plan: wrong type rejected", PrefireDraft(plan: m) == nil)
        m = good; m["goal"] = "**bold**"; check("plan: markdown rejected", PrefireDraft(plan: m) == nil)
        m = good; m["plan"] = Array(repeating: ["step": "x", "tool": ""], count: 5); check("plan: over 4 steps rejected", PrefireDraft(plan: m) == nil)
        m = good; m.removeValue(forKey: "speak"); check("plan: missing speak rejected", PrefireDraft(plan: m) == nil)
        // wire round trip: planDict is what goes back to the server as `prev`
        check("plan round trip", d.flatMap { PrefireDraft(plan: $0.planDict) } == d)
        // agent message
        let msg = PromptLibrary.turnMessage(finalText: "what's on my calendar tomorrow afternoon", draft: d, draftWords: 5, spoken: nil, interjection: "Let me check your calendar.")
        print("  agent message:\n" + msg.split(separator: "\n").map { "    " + $0 }.joined(separator: "\n"))
        check("message uses <fast_plan>", msg.contains("<fast_plan from=") && msg.contains("</fast_plan>") && !msg.contains("<fast_draft"))
        check("plan JSON is valid and has the schema keys", {
            guard let r = msg.range(of: "\">"), let e = msg.range(of: "</fast_plan>"),
                  let o = try? JSONSerialization.jsonObject(with: Data(msg[r.upperBound..<e.lowerBound].utf8)) as? [String: Any] else { return false }
            return ["goal", "intent", "dialogue_act", "speak", "plan", "facts", "uncertain", "confidence", "revisable", "escalate"].allSatisfy { o[$0] != nil }
                && o["ack"] == nil && (o["speak"] as? [String: Any])?["ack"] == nil
        }())
        let legacy = PromptLibrary.turnMessage(finalText: "x", draft: PrefireDraft(intent: "factual", idea: "y"), draftWords: 1, spoken: nil, interjection: nil)
        check("legacy draft still <fast_draft>", legacy.contains("<fast_draft") && !legacy.contains("fast_plan"))
        // dialogue act hook (draft act only used when the word rules found nothing stronger)
        var bad = good; bad["dialogue_act"] = "bad_news"; bad["intent"] = "chat"
        check("detector: plan act used when rules are silent", DialogueActDetector.detect("my build is acting weird", draft: PrefireDraft(plan: bad)) == .badNews)
        check("detector: command verb rule still wins", DialogueActDetector.detect("open the calendar", draft: PrefireDraft(plan: bad)) == .command)
        // escalation hook (flag off by default -> no change)
        setenv("TANDEM_PREFIRE_PLAN", "0", 1)
        var esc = good; esc["escalate"] = "think_harder"
        let em = PromptLibrary.turnMessage(finalText: "hello", draft: PrefireDraft(plan: esc), draftWords: 1, spoken: nil, interjection: nil)
        check("flag off: escalate ignored", ThinkingTier.start(for: em) == ThinkingTier.fast && !PrefirePlan.enabled)
        setenv("TANDEM_PREFIRE_PLAN", "1", 1)
        check("flag on: think_harder starts deep", ThinkingTier.start(for: em) == ThinkingTier.deep)
        check("flag on: system prompt carries the plan block", PromptLibrary.planContinuation.contains("CONFIRM") && PrefirePlan.enabled)
        unsetenv("TANDEM_PREFIRE_PLAN")
        check("flag default off", !PrefirePlan.enabled)
        print("\n\(pass) passed, \(fail) failed")
        return fail == 0
    }
}
