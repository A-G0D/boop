import Foundation

/// Voice side of prefire. VoiceStream conforms (the orchestrator adds the extension).
protocol PrefireVoice: AnyObject {
    /// Synthesize `text` in the background under `key`; do not play it.
    func render(key: String, text: String)
    /// Play the rendered audio for `key` now. Returns the playback generation (0 if nothing was played).
    @discardableResult func playRendered(key: String) -> UInt32
    /// true/false when the voice knows whether `key` is fully rendered; nil = unknown (manager estimates).
    func isRendered(key: String) -> Bool?
}
extension PrefireVoice { func isRendered(key: String) -> Bool? { nil } }

struct PrefireChoice { let key: String; let text: String }

/// Feature flag for the strict plan JSON (prefire_plan_system.txt). Default OFF: UserDefaults `prefirePlan` or env TANDEM_PREFIRE_PLAN=1.
enum PrefirePlan {
    static var enabled: Bool {
        if let v = ProcessInfo.processInfo.environment["TANDEM_PREFIRE_PLAN"] { return v == "1" }
        return UserDefaults.standard.bool(forKey: "prefirePlan")
    }
    static let decisions: Set<String> = ["speak", "hold", "backchannel"]
    static let escalations: Set<String> = ["none", "think_harder", "stronger_model"]
    static let acts: Set<String> = Set(DialogueAct.allCases.map(\.rawValue))
}

/// The fast layer's structured idea for the answer (agent/prefire_server.py validates it; this re-checks the shape).
struct PrefireDraft: Equatable {
    var intent: String            // factual | lookup | command | chat | unclear
    var idea: String
    var spoken: String
    var ack: String
    var facts: [String]
    var needsTools: [String]
    var uncertain: [String]
    var confidence: Double
    var complete: Bool
    // Plan-schema extras (nil / empty for a legacy draft): goal is `idea`, speak.text is `spoken`, speak.ack is `ack`.
    var dialogueAct: String? = nil
    var speakDecision: String? = nil              // speak | hold | backchannel
    var steps: [PlanStep] = []                    // ordered, each with a tool hint
    var escalate: String = "none"                 // none | think_harder | stronger_model
    var isPlan: Bool { speakDecision != nil }
    struct PlanStep: Equatable { var step: String; var tool: String }
    static let intents: Set<String> = ["factual", "lookup", "command", "chat", "unclear"]

    init(intent: String, idea: String, spoken: String = "", ack: String = "", facts: [String] = [], needsTools: [String] = [],
         uncertain: [String] = [], confidence: Double = 0.5, complete: Bool = true) {
        self.intent = intent; self.idea = idea; self.spoken = spoken; self.ack = ack; self.facts = facts
        self.needsTools = needsTools; self.uncertain = uncertain; self.confidence = confidence; self.complete = complete
    }

    /// nil unless every field has the right type, the intent is known and the lengths are sane.
    init?(_ o: [String: Any]) {
        func str(_ k: String, _ maxWords: Int) -> String? {
            guard let v = o[k] as? String else { return o[k] == nil ? "" : nil }
            let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.split(separator: " ").count > maxWords || t.contains("**") || t.contains("`") { return nil }
            return t
        }
        func list(_ k: String) -> [String]? {
            guard let v = o[k] else { return [] }
            guard let a = v as? [Any] else { return nil }
            let s = a.compactMap { $0 as? String }.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return s.count == a.count || a.count <= 3 ? Array(s.prefix(3)) : nil
        }
        guard let intent = o["intent"] as? String, Self.intents.contains(intent),
              let idea = str("idea", 30), !idea.isEmpty || intent == "unclear",
              let spoken = str("spoken", 26), let ack = str("ack", 8),
              let facts = list("facts"), let tools = list("needs_tools"), let unc = list("uncertain") else { return nil }
        let conf = (o["confidence"] as? NSNumber)?.doubleValue ?? 0
        self.init(intent: intent, idea: idea, spoken: spoken, ack: ack, facts: facts, needsTools: tools, uncertain: unc,
                  confidence: max(0, min(1, conf)), complete: (o["complete"] as? Bool) ?? false)
    }

    /// Strict re-validation of the server's plan object (the server already validated; a bad plan is dropped, never repaired).
    init?(plan o: [String: Any]) {
        guard let sp = o["speak"] as? [String: Any], let decision = sp["decision"] as? String, PrefirePlan.decisions.contains(decision),
              let act = o["dialogue_act"] as? String, PrefirePlan.acts.contains(act),
              let esc = o["escalate"] as? String, PrefirePlan.escalations.contains(esc),
              let intent = o["intent"] as? String, Self.intents.contains(intent),
              let goal = o["goal"] as? String, goal.split(separator: " ").count <= 30, !goal.contains("**"), !goal.contains("`"),
              let text = sp["text"] as? String, let ack = sp["ack"] as? String,
              (decision == "speak") == !text.isEmpty,
              let rawSteps = o["plan"] as? [[String: Any]], rawSteps.count <= 4,
              let facts = o["facts"] as? [String], facts.count <= 3, let unc = o["uncertain"] as? [String], unc.count <= 3,
              let conf = (o["confidence"] as? NSNumber)?.doubleValue else { return nil }
        var steps: [PlanStep] = []
        for r in rawSteps {
            guard let st = r["step"] as? String, !st.isEmpty, let tool = r["tool"] as? String else { return nil }
            steps.append(PlanStep(step: st, tool: tool))
        }
        let tools = steps.map(\.tool).filter { !$0.isEmpty }
        self.init(intent: intent, idea: goal, spoken: decision == "speak" ? text : "", ack: ack, facts: facts,
                  needsTools: Array(tools.prefix(3)), uncertain: unc, confidence: max(0, min(1, conf)), complete: decision == "speak")
        dialogueAct = act; speakDecision = decision; self.steps = steps; escalate = esc
    }

    /// The plan in the server's wire shape (goal, intent, dialogue_act, speak, plan, facts, uncertain, confidence, revisable, escalate).
    var planDict: [String: Any] {
        ["goal": idea, "intent": intent, "dialogue_act": dialogueAct ?? "chat",
         "speak": ["decision": speakDecision ?? "hold", "text": spoken, "ack": ack],
         "plan": steps.map { ["step": $0.step, "tool": $0.tool] }, "facts": facts, "uncertain": uncertain,
         "confidence": confidence, "revisable": true, "escalate": escalate]
    }

    var dict: [String: Any] {
        if isPlan { return planDict }
        return ["intent": intent, "idea": idea, "spoken": spoken, "ack": ack, "facts": facts, "needs_tools": needsTools,
         "uncertain": uncertain, "confidence": confidence, "complete": complete, "revisable": true]
    }
    /// Compact one-line JSON for the agent prompt (keys in a fixed order, no ack: the agent never says it).
    var json: String {
        if isPlan { return planJSON }
        func q(_ s: String) -> String {
            let d = try? JSONSerialization.data(withJSONObject: [s], options: [.withoutEscapingSlashes])
            return d.map { String(decoding: $0, as: UTF8.self).dropFirst().dropLast() }.map(String.init) ?? "\"\""
        }
        func arr(_ a: [String]) -> String { "[" + a.map(q).joined(separator: ", ") + "]" }
        return "{\"intent\": \(q(intent)), \"idea\": \(q(idea)), \"spoken\": \(q(spoken)), \"facts\": \(arr(facts)), " +
            "\"needs_tools\": \(arr(needsTools)), \"uncertain\": \(arr(uncertain)), \"confidence\": \(String(format: "%.2f", confidence)), \"revisable\": true}"
    }
    /// Compact one-line plan JSON for the agent prompt, fixed key order, no ack. `text` is what the user already heard when decision is "speak".
    var planJSON: String {
        func q(_ s: String) -> String {
            let d = try? JSONSerialization.data(withJSONObject: [s], options: [.withoutEscapingSlashes])
            return d.map { String(decoding: $0, as: UTF8.self).dropFirst().dropLast() }.map(String.init) ?? "\"\""
        }
        func arr(_ a: [String]) -> String { "[" + a.map(q).joined(separator: ", ") + "]" }
        let st = "[" + steps.map { "{\"step\": \(q($0.step)), \"tool\": \(q($0.tool))}" }.joined(separator: ", ") + "]"
        return "{\"goal\": \(q(idea)), \"intent\": \(q(intent)), \"dialogue_act\": \(q(dialogueAct ?? "chat")), " +
            "\"speak\": {\"decision\": \(q(speakDecision ?? "hold")), \"text\": \(q(spoken))}, \"plan\": \(st), \"facts\": \(arr(facts)), " +
            "\"uncertain\": \(arr(uncertain)), \"confidence\": \(String(format: "%.2f", confidence)), \"revisable\": true, \"escalate\": \(q(escalate))}"
    }
    /// Did the idea change substantially between two checkpoints (intent flipped, or under half the content words shared)?
    static func changedSubstantially(_ a: PrefireDraft, _ b: PrefireDraft) -> Bool {
        if a.intent != b.intent { return true }
        func w(_ s: String) -> Set<String> { Set(Directedness.words(s).filter { $0.count > 3 }) }
        let x = w(a.idea), y = w(b.idea)
        guard !x.isEmpty || !y.isEmpty else { return false }
        return Double(x.intersection(y).count) / Double(max(1, x.union(y).count)) < 0.34
    }
}

/// What the fast layer knows at the moment the turn is handed to the main agent.
struct PrefireSnapshot {
    var choice: PrefireChoice?           // a spoken sentence that is valid for the final words and already rendered
    var draft: PrefireDraft?             // the newest draft whose words still match the final words' topic
    var draftWords: Int = 0              // how many words the draft was written from
    var ack: PrefireChoice?              // the draft's acknowledgement, rendered (key) and still fitting
}

/// Runs rolling checkpoints while the user speaks: each asks DeepSeek (through agent/prefire_server.py) for the
/// opening sentence of the reply, renders it silently, and on resolve() hands back the newest one that still fits.
@MainActor final class PrefireManager {
    static let python = Repo.python()
    static let script = Repo.path("agent/prefire_server.py")

    private struct Checkpoint {
        let k: Int, words: [String], sentAt: Date
        var text: String? = nil          // nil while the helper is working
        var dead = false                 // helper returned nothing / failed
        var renderedAt: Date? = nil      // when render() was called
        var helperMs = 0
        var draft: PrefireDraft? = nil
        var ackKey: String? = nil        // rendered acknowledgement for this checkpoint
    }

    private let voice: PrefireVoice
    var onEvent: ((String) -> Void)?
    /// Tunables (the selftest tightens them).
    /// A prefire is only played when the final transcript is the checkpoint plus at most two trailing words, so
    /// checkpoints must land close to where the user stops: early (short questions end within ~2 s), frequent, cheap.
    var firstCheckpointAfter: TimeInterval = 1.2
    var checkpointEvery: TimeInterval = 1.0
    var minNewWords = 2
    var maxCheckpoints = 8
    var readyWait: TimeInterval = 0.4
    var requestTimeout: TimeInterval = 4
    var estimatedRenderTime: TimeInterval = 0.5
    var pythonPath = PrefireManager.python
    var scriptPath = PrefireManager.script
    /// Test hook (`--sim-draft '<json>'`): every helper answer is replaced by this draft (its `spoken` is played as is).
    var forcedDraft: PrefireDraft?
    /// Render the draft's acknowledgement while the user is still talking (used by LiveInterjection).
    var renderAcks = true

    private var utterance = 0
    private var cps: [Checkpoint] = []
    private var speechStart: Date?
    private var lastCheckpointAt: Date?
    private var lastCheckpointWords = 0
    private var inFlight: (id: Int, since: Date)?
    private var nextId = 1
    private var requestToCP: [Int: (utt: Int, k: Int)] = [:]
    private var renderedKeys: Set<String> = []
    private var lastTranscript = ""
    private var active = false
    private var lastReply: (text: String, at: Date)?
    /// Set by the app when the privacy gate flag is on; nil = no gating (the default).
    var privacyGuard: PrivacyGuard?
    /// The draft / acknowledgement that went with the last resolve() (read it right after resolve returns).
    private(set) var lastSnapshot = PrefireSnapshot()

    private var proc: Process?
    private var stdin: FileHandle?
    private var wantRunning = false
    private var restarts = 0
    private var lastStartAt = Date.distantPast
    private var latencies: [Int] = []
    private(set) var earlyLatencies: [Int] = []

    init(voice: PrefireVoice) { self.voice = voice }

    func key(_ k: Int) -> String { "pf\(utterance)-\(k)" }
    func ackKey(_ k: Int) -> String { "pa\(utterance)-\(k)" }
    /// Every draft that arrived for the current utterance, oldest first (evaluation and the --sim timeline).
    private(set) var draftLog: [(k: Int, ms: Int, words: Int, draft: PrefireDraft)] = []

    // MARK: helper process

    func start() {
        wantRunning = true
        guard proc == nil, Date().timeIntervalSince(lastStartAt) > 2 else { return }
        lastStartAt = Date()
        signal(SIGPIPE, SIG_IGN)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: pythonPath)
        p.arguments = [scriptPath]
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe; p.standardOutput = outPipe; p.standardError = FileHandle.nullDevice
        let reader = LineReader { [weak self] line in Task { @MainActor in self?.handle(line: line) } }
        outPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil } else { reader.feed(d) }
        }
        p.terminationHandler = { [weak self] dead in
            Task { @MainActor in
                guard let self, self.proc === dead else { return }
                self.proc = nil; self.stdin = nil; self.inFlight = nil
                self.onEvent?("helper exited")
                if self.wantRunning, self.restarts < 20 {
                    self.restarts += 1
                    try? await Task.sleep(nanoseconds: UInt64(min(30, 1 << min(self.restarts, 5))) * 1_000_000_000)
                    if self.wantRunning { self.start() }
                }
            }
        }
        do { try p.run() } catch { onEvent?("helper failed to launch: \(error.localizedDescription)"); return }
        proc = p; stdin = inPipe.fileHandleForWriting
    }

    func stop() {
        wantRunning = false
        let p = proc; proc = nil; stdin = nil
        if let p, p.isRunning { p.terminate() }
    }

    /// Optional context for follow-ups (what Tandem last said).
    func noteReply(_ text: String) { lastReply = (text, Date()) }

    private func send(_ obj: [String: Any]) -> Bool {
        guard let stdin, let proc, proc.isRunning,
              var data = try? JSONSerialization.data(withJSONObject: obj) else { return false }
        data.append(10)
        return (try? stdin.write(contentsOf: data)) != nil
    }

    private func handle(line: String) {
        guard let d = line.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let id = o["id"] as? Int, let map = requestToCP[id] else { return }
        let early = (o["early"] as? Bool) == true      // the leading fields of a draft that is still streaming
        if !early { requestToCP.removeValue(forKey: id); if inFlight?.id == id { inFlight = nil } }
        var text = ((o["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let ms = (o["ms"] as? Int) ?? 0
        if ms > 0, !early { latencies.append(ms); restarts = 0 }
        if ms > 0, early { earlyLatencies.append(ms) }
        guard map.utt == utterance, active, let idx = cps.firstIndex(where: { $0.k == map.k }) else { return }
        // plan schema (flag on): the strict plan object wins; if it fails re-validation fall back to the flattened legacy draft
        var draft = early ? nil : ((o["plan"] as? [String: Any]).flatMap { PrefireDraft(plan: $0) } ?? (o["draft"] as? [String: Any]).flatMap { PrefireDraft($0) })
        var ack = ((o["ack"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let f = forcedDraft { draft = early ? nil : f; text = f.spoken; ack = f.ack }
        if let d = draft {
            cps[idx].draft = d
            let since = speechStart.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0
            draftLog.append((map.k, since, cps[idx].words.count, d))
            onEvent?("checkpoint \(map.k): draft \(d.intent) \(String(format: "%.2f", d.confidence)) \"\(d.idea.prefix(80))\"\(ack.isEmpty ? "" : " ack \"\(ack)\"")")
        }
        if renderAcks, !ack.isEmpty, cps[idx].ackKey == nil, LiveInterjection.isAcceptableAck(ack) {
            cps[idx].ackKey = ackKey(map.k)
            voice.render(key: ackKey(map.k), text: ack)
        }
        // second line of defence behind the server's denylist: never play filler, narration or an acknowledgement
        if !text.isEmpty, ReplyScrubber.isFiller(text) { onEvent?("checkpoint \(map.k): filler rejected \"\(text)\""); text = "" }
        if text.isEmpty {
            if early { return }                                    // wait for the whole draft
            if cps[idx].text != nil { onEvent?("checkpoint \(map.k): early sentence retracted by the full draft") }
            cps[idx].text = nil
            cps[idx].dead = true
            onEvent?("checkpoint \(map.k): no prefire (\((o["reason"] as? String) ?? (o["error"] as? String) ?? "empty"), \(ms) ms)")
            return
        }
        if cps[idx].text == text { return }                        // the early line already rendered it
        cps[idx].text = text; cps[idx].helperMs = ms
        cps[idx].renderedAt = Date()
        voice.render(key: key(map.k), text: text)
        onEvent?("checkpoint \(map.k): prefire \"\(text)\" (helper \(ms) ms\(early ? ", early" : ""))")
    }

    // MARK: utterance flow

    func begin() {
        utterance += 1
        cps = []; speechStart = nil; lastCheckpointAt = nil; lastCheckpointWords = 0
        inFlight = nil; lastTranscript = ""; active = true; renderedKeys = []; draftLog = []; paused = false
        requestToCP = requestToCP.filter { $0.value.utt == utterance }
        if wantRunning, proc == nil { start() }
    }

    func cancel() { active = false; cps = []; inFlight = nil; paused = false }

    /// A speculative turn started at a pause: no new checkpoints, but answers already in flight still land (the end of the
    /// turn may still play one). Cleared by begin(), cancel() or resume().
    private(set) var paused = false
    func pause() { paused = true }
    func resume() { paused = false }

    /// A checkpoint valid for `finalText` is still waiting for its answer (or its render), and the newest draft does not
    /// already say it is a lookup or a command (those never get a spoken sentence).
    func mayStillSpeak(finalText: String) -> Bool {
        guard active else { return false }
        let final = Directedness.words(finalText)
        if let d = cps.last(where: { $0.draft != nil })?.draft, d.intent == "lookup" || d.intent == "command" { return false }
        return cps.contains { c in
            guard !c.dead, Self.rejection(checkpoint: c.words, final: final) == nil else { return false }
            if c.text == nil { return inFlight != nil && requestToCP.values.contains { $0.utt == utterance && $0.k == c.k } }
            return !isReady(c)
        }
    }

    /// A spoken sentence valid for `finalText` is rendered and can play now.
    func hasReadyCandidate(finalText: String) -> Bool {
        guard active else { return false }
        let final = Directedness.words(finalText)
        return cps.contains { !$0.dead && $0.text != nil && Self.rejection(checkpoint: $0.words, final: final) == nil && isReady($0) }
    }

    /// A spoken sentence exists (or is rendering) that is valid for `finalText`.
    func hasCandidate(finalText: String) -> Bool {
        guard active else { return false }
        let final = Directedness.words(finalText)
        return cps.contains { !$0.dead && $0.text != nil && Self.rejection(checkpoint: $0.words, final: final) == nil }
    }

    /// The voice calls this when a render has finished (optional; otherwise isRendered(key:) or an estimate is used).
    func markRendered(key: String) { renderedKeys.insert(key) }

    func update(transcript: String, at: Date = Date()) {
        guard active, !paused else { return }
        lastTranscript = transcript
        let words = Directedness.words(transcript)
        if speechStart == nil { speechStart = at }
        if let f = inFlight, at.timeIntervalSince(f.since) > requestTimeout { inFlight = nil }
        guard inFlight == nil, cps.count < maxCheckpoints, !words.isEmpty else { return }
        let elapsed = at.timeIntervalSince(speechStart!)
        let due: Bool
        if let last = lastCheckpointAt { due = at.timeIntervalSince(last) >= checkpointEvery }
        else { due = elapsed >= firstCheckpointAfter }
        guard due, words.count - lastCheckpointWords >= minNewWords else { return }
        if PrivacyGate.enabled, let pg = privacyGuard, !pg.allows(transcript) { return }   // privacy gate (flag, default off): fail closed
        guard proc?.isRunning == true else { if wantRunning { start() }; return }
        let k = cps.count + 1
        let id = nextId; nextId += 1
        var req: [String: Any] = ["op": "prefire", "id": id, "text": transcript]
        if PrefirePlan.enabled { req["schema"] = "plan" }
        if let prev = cps.last(where: { $0.draft != nil })?.draft { req["prev"] = prev.dict }
        if let lr = lastReply { req["last_reply"] = lr.text; req["age"] = Date().timeIntervalSince(lr.at) }
        guard send(req) else { return }
        cps.append(Checkpoint(k: k, words: words, sentAt: at))
        requestToCP[id] = (utterance, k)
        inFlight = (id, at); lastCheckpointAt = at; lastCheckpointWords = words.count
        onEvent?("checkpoint \(k) fired at \(String(format: "%.1f", elapsed))s with \(words.count) words")
    }

    // MARK: validity

    /// How many checkpoint words appear in order at the start of `final` (mid-word cuts count), and where the match ended.
    nonisolated static func match(_ cp: [String], in final: [String]) -> (matched: Int, end: Int) {
        var p = 0, matched = 0, end = 0
        for w in cp {
            var j = p
            while j < min(final.count, p + 3) {
                let f = final[j]
                if f == w || (min(f.count, w.count) >= 2 && (f.hasPrefix(w) || w.hasPrefix(f))) {
                    matched += 1; p = j + 1; end = p; break
                }
                j += 1
            }
        }
        return (matched, end)
    }

    private static let contradiction: Set<String> = ["no", "nope", "actually", "instead", "wait", "nevermind", "scratch", "forget", "cancel", "stop", "sorry", "rather", "whoops", "oops"]

    /// Words the user may add after the checkpoint without changing what a direct answer means.
    private static let trailer: Set<String> = ["please", "now", "right", "thanks", "thank", "you", "tandem", "for", "me", "today", "again", "quickly", "real", "quick", "just", "tell", "that", "this", "it", "is", "there", "okay", "ok"]

    /// nil = valid, otherwise the reason it is rejected. A prefire is a real answer (not an opening), so the final
    /// transcript may add at most two words, and only harmless trailing ones: "what's the capital of australia" +
    /// "please" is fine, + "and its population" is not.
    nonisolated static func rejection(checkpoint cp: [String], final: [String]) -> String? {
        guard !cp.isEmpty, !final.isEmpty else { return "empty" }
        let m = match(cp, in: final)
        if Double(m.matched) < 0.85 * Double(cp.count) { return "topic changed (\(m.matched)/\(cp.count) words match)" }
        let added = Array(final[min(m.end, final.count)...])
        if added.count > 2 { return "user added \(added.count) more words" }
        if let w = added.first(where: { !trailer.contains($0) }) { return "user added \"\(w)\"" }
        var a = added
        if let i = a.firstIndex(of: "never"), i + 1 < a.count, a[i + 1] == "mind" { a[i] = "nevermind" }
        if let w = a.first(where: contradiction.contains) { return "contradicted by \"\(w)\"" }
        return nil
    }

    private func isReady(_ c: Checkpoint) -> Bool {
        guard c.text != nil else { return false }
        let k = key(c.k)
        if renderedKeys.contains(k) { return true }
        if let r = voice.isRendered(key: k) { return r }
        if let at = c.renderedAt { return Date().timeIntervalSince(at) >= estimatedRenderTime }
        return false
    }

    /// The topic still matches: most of the checkpoint's words open the final transcript (the user may have added more).
    nonisolated static func sameTopic(checkpoint cp: [String], final: [String]) -> Bool {
        guard !cp.isEmpty, !final.isEmpty else { return false }
        return Double(match(cp, in: final).matched) >= 0.85 * Double(cp.count)
    }

    /// What the fast layer has for `finalText` right now, without waiting: the newest valid rendered spoken sentence, the
    /// newest draft on the same topic, and its acknowledgement if rendered. Does not end the utterance.
    func peek(finalText: String) -> PrefireSnapshot {
        var snap = PrefireSnapshot()
        let final = Directedness.words(finalText)
        for c in cps.reversed() {
            guard let d = c.draft, Self.sameTopic(checkpoint: c.words, final: final) else { continue }
            if snap.draft == nil { snap.draft = d; snap.draftWords = c.words.count }
            if snap.ack == nil, let k = c.ackKey, !d.ack.isEmpty, voice.isRendered(key: k) != false {
                snap.ack = PrefireChoice(key: k, text: LiveInterjection.normalizeAck(d.ack))
            }
            if snap.choice == nil, !c.dead, let t = c.text, Self.rejection(checkpoint: c.words, final: final) == nil, isReady(c) {
                snap.choice = PrefireChoice(key: key(c.k), text: t)
            }
            if snap.draft != nil, snap.ack != nil, snap.choice != nil { break }
        }
        return snap
    }

    /// Pick the newest valid checkpoint whose audio is ready (waiting up to `readyWait`). The caller then runs play(_:).
    func resolve(finalText: String) async -> PrefireChoice? {
        guard active else { return nil }
        defer { active = false; lastSnapshot = peek(finalText: finalText) }
        let final = Directedness.words(finalText)
        var valid: [Int] = []          // checkpoint ks, newest first
        // the newest draft says lookup / command: those never carry a spoken sentence, so do not wait for one in flight
        let noSpeech = cps.last(where: { $0.draft != nil }).map { $0.draft!.intent == "lookup" || $0.draft!.intent == "command" } ?? false
        for c in cps.reversed() where !c.dead && !(noSpeech && c.text == nil) {
            if let why = Self.rejection(checkpoint: c.words, final: final) { onEvent?("checkpoint \(c.k) discarded: \(why)") }
            else { valid.append(c.k) }
        }
        guard !valid.isEmpty else { onEvent?("no valid prefire"); return nil }
        let deadline = Date().addingTimeInterval(readyWait)
        let t0 = Date()
        while true {
            // instant: the newest valid checkpoint whose audio is ready; wait (up to readyWait) only when none is
            for k in valid {
                guard let c = cps.first(where: { $0.k == k }), !c.dead, isReady(c), let text = c.text else { continue }
                onEvent?("chose checkpoint \(k): \"\(text)\" (waited \(Int(Date().timeIntervalSince(t0) * 1000)) ms)")
                return PrefireChoice(key: key(k), text: text)
            }
            if Date() >= deadline {
                onEvent?("no valid prefire ready within \(Int(readyWait * 1000)) ms; discarded")
                return nil
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    @discardableResult func play(_ choice: PrefireChoice) -> UInt32 { voice.playRendered(key: choice.key) }

    func percentiles() -> (p50: Int, p95: Int, n: Int)? {
        guard !latencies.isEmpty else { return nil }
        let s = latencies.sorted()
        return (s[s.count / 2], s[min(s.count - 1, Int(Double(s.count) * 0.95))], s.count)
    }

    /// Text for the agent when a prefire was already spoken (kept for callers of the old API).
    func continuationPrompt(finalText: String, prefire: String) -> String {
        PromptLibrary.turnMessage(finalText: finalText, draft: nil, draftWords: 0, spoken: prefire, interjection: nil)
    }
}

/// Splits a byte stream into lines; thread-safe.
final class LineReader: @unchecked Sendable {
    private var buf = Data()
    private let lock = NSLock()
    private let onLine: @Sendable (String) -> Void
    init(_ onLine: @escaping @Sendable (String) -> Void) { self.onLine = onLine }
    func feed(_ d: Data) {
        lock.lock(); buf.append(d)
        var lines: [String] = []
        while let i = buf.firstIndex(of: 10) {
            lines.append(String(decoding: buf[buf.startIndex..<i], as: UTF8.self))
            buf.removeSubrange(buf.startIndex...i)
        }
        lock.unlock()
        lines.forEach(onLine)
    }
}
