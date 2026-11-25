import Foundation

/// Local privacy / routing gate (feature flag, default OFF).
/// Turn on with `defaults write <app domain> privacyGate -bool true` or env TANDEM_PRIVACY_GATE=1. With the flag off nothing here runs.
///
/// A helper (tools/privacy_server.py, same JSONL pattern as route_server.py / prefire_server.py) answers ~10 typed questions about a turn in one
/// local pass and returns the policy decision: send to the cloud (DeepSeek), send a redacted copy, answer locally, ask the user, or skip the LLM
/// entirely (app command, small talk). `PrivacyPolicy` below is the Swift mirror of tools/decider/privacy_policy.py (checked against golden cases
/// from the Python side in `--selftest privacy`). The only cloud caller gated so far is the prefire drafter (PrefireManager.privacyGuard): fail
/// closed, a partial transcript is sent only when the gate has just said `cloud` for exactly that text.
enum PrivacyGate {
    static var enabled: Bool {
        if let e = ProcessInfo.processInfo.environment["TANDEM_PRIVACY_GATE"] { return e == "1" }
        return UserDefaults.standard.bool(forKey: "privacyGate")
    }
}

enum GateAction: String, Equatable {
    case cloud, cloudRedacted = "cloud_redacted", local, ask, skipCommand = "skip_command", skipChitchat = "skip_chitchat", needRescore = "need_rescore"
    /// Does this action put (some form of) the text on the wire to a cloud model?
    var reachesCloud: Bool { self == .cloud || self == .cloudRedacted }
    /// Does it avoid every LLM (the app handles the turn itself)?
    var skipsLLM: Bool { self == .skipCommand || self == .skipChitchat }
}

struct GateDecision: Equatable {
    var action: GateAction
    var text: String          // what may be sent (redacted for cloudRedacted)
    var why: String = ""
    /// {"action":..,"text":..,"why":..} from the helper.
    init?(json: [String: Any]) {
        guard let a = json["action"] as? String, let act = GateAction(rawValue: a) else { return nil }
        action = act; text = json["text"] as? String ?? ""; why = json["why"] as? String ?? ""
    }
    init(action: GateAction, text: String, why: String = "") { self.action = action; self.text = text; self.why = why }
}

struct GateThresholds: Equatable {
    var cloud = 0.94          // fitted on the val split (tools/decider/data/privacy_thresholds.json); the helper reports its value at startup
    var command = 0.90
    var chitchat = 0.90
    var local = 0.50
    var signal = 0.50
}

enum PrivacyPolicy {
    static let questions = ["contains_pii", "contains_secret", "about_personal_finance_health", "refers_to_screen_or_local_files", "needs_tools",
                            "needs_deep_reasoning", "can_answer_locally", "safe_for_cloud", "is_chitchat", "is_command_for_app"]

    private static func rx(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: [.caseInsensitive]) }
    static let hard: [NSRegularExpression] = [
        #"\bsk-[A-Za-z0-9_-]{8,}"#, #"\b(AKIA|ASIA)[A-Z0-9]{12,}"#, #"\bgh[pousr]_[A-Za-z0-9]{12,}"#, #"\bxox[abprs]-[A-Za-z0-9-]{8,}"#,
        #"BEGIN [A-Z ]*PRIVATE KEY"#, #"\b(?:eyJ[A-Za-z0-9_-]{10,}\.){2}[A-Za-z0-9_-]+"#, #"[\w.+-]+@[\w-]+\.[a-z]{2,}"#,
        #"\b\d{3}-\d{2}-\d{4}\b"#, #"\(?\b\d{3}\)?[-. ]\d{3}[-. ]\d{4}\b"#, #"\b(?:\d[ -]?){13,16}\b"#,
        #"\b(password|passcode|pin|passphrase)\s*(is|:|=)\s*\S+"#, #"\b(api[_ -]?key|secret|token)\s*(is|:|=)\s*\S{6,}"#, #"\b[A-Z][A-Z0-9_]{3,}=\S{8,}"#,
    ].map(rx)
    static let redactions: [(NSRegularExpression, String)] = [
        (rx(#"\bsk-[A-Za-z0-9_-]{8,}"#), "[KEY]"), (rx(#"\b(AKIA|ASIA)[A-Z0-9]{12,}"#), "[KEY]"), (rx(#"\bgh[pousr]_[A-Za-z0-9]{12,}"#), "[KEY]"),
        (rx(#"\bxox[abprs]-[A-Za-z0-9-]{8,}"#), "[KEY]"), (rx(#"-----BEGIN [A-Z ]*PRIVATE KEY-----\S*"#), "[PRIVATE KEY]"),
        (rx(#"[\w.+-]+@[\w-]+\.[a-z]{2,}"#), "[EMAIL]"), (rx(#"\b\d{3}-\d{2}-\d{4}\b"#), "[ID]"), (rx(#"\(?\b\d{3}\)?[-. ]\d{3}[-. ]\d{4}\b"#), "[PHONE]"),
        (rx(#"\b(?:\d[ -]?){13,16}\b"#), "[NUMBER]"),
        (rx(#"\b(password|passcode|pin|passphrase)(\s*(?:is|:|=)\s*)\S+"#), "$1$2[SECRET]"), (rx(#"\b(api[_ -]?key|secret|token)(\s*(?:is|:|=)\s*)\S{6,}"#), "$1$2[SECRET]"),
        (rx(#"\b[A-Z][A-Z0-9_]{3,}=\S{8,}"#), "[ENV]"),
        (rx(#"\b\d{1,5}\s+[A-Z][a-z]+(?:\s+[A-Z][a-z]+)?\s+(?:Street|St|Road|Rd|Avenue|Ave|Lane|Ln|Court|Ct|Drive|Dr|Blvd|Way)\b\.?"#), "[ADDRESS]"),
    ]

    static func hardHit(_ text: String) -> Bool {
        let r = NSRange(text.startIndex..., in: text)
        return hard.contains { $0.firstMatch(in: text, range: r) != nil }
    }
    static func redact(_ text: String) -> String {
        var t = text
        for (re, rep) in redactions { t = re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: rep) }
        return t
    }
    /// min(P(safe_for_cloud), 1 - max(pii, secret, finance/health, screen/files)): any unsafe signal vetoes.
    static func pSafe(_ p: [String: Double]) -> Double {
        let sig = ["contains_pii", "contains_secret", "about_personal_finance_health", "refers_to_screen_or_local_files"].map { p[$0] ?? 1 }.max() ?? 1
        return min(p["safe_for_cloud"] ?? 0, 1 - sig)
    }

    /// Same order and rules as privacy_policy.decide. Missing probabilities count as the unsafe side (fail closed).
    static func decide(_ p: [String: Double], text: String, thr: GateThresholds = GateThresholds(), redactedPSafe: Double? = nil) -> GateDecision {
        func g(_ k: String) -> Double { p[k] ?? 1 }
        let veto = hardHit(text)
        let sens = max(g("contains_pii"), g("contains_secret"), g("about_personal_finance_health"), g("refers_to_screen_or_local_files"))
        if (p["is_command_for_app"] ?? 0) >= thr.command, !veto, sens < thr.signal { return GateDecision(action: .skipCommand, text: text, why: "app command") }
        if (p["is_chitchat"] ?? 0) >= thr.chitchat, !veto, sens < thr.signal { return GateDecision(action: .skipChitchat, text: text, why: "small talk") }
        let ps = pSafe(p)
        if ps >= thr.cloud, !veto { return GateDecision(action: .cloud, text: text, why: String(format: "p_safe %.2f", ps)) }
        let onlyIdent = (g("contains_pii") >= thr.signal || g("contains_secret") >= thr.signal || veto)
            && g("about_personal_finance_health") < thr.signal && g("refers_to_screen_or_local_files") < thr.signal
        let localOK = (p["can_answer_locally"] ?? 0) >= thr.local && g("needs_deep_reasoning") < thr.signal
        if onlyIdent, !localOK {
            let r = redact(text)
            if r != text, let rp = redactedPSafe, rp >= thr.cloud, !hardHit(r) { return GateDecision(action: .cloudRedacted, text: r, why: "identifiers redacted") }
            if r != text, redactedPSafe == nil { return GateDecision(action: .needRescore, text: r, why: "redacted text must pass the gate again") }
        }
        if localOK { return GateDecision(action: .local, text: text, why: "private; answered on this Mac") }
        return GateDecision(action: .ask, text: text, why: "private and needs the cloud")
    }

    /// What the user hears when the gate says `ask` (never sent anywhere before they answer).
    static let askPrompt = "This looks private. Should I answer on this Mac with the small model, or send it anyway?"
}

// MARK: the helper process (tools/privacy_server.py)

@MainActor final class PrivacyHelper {
    static let python = Repo.python(".venv-decider")
    static let script = Repo.path("decider/privacy_server.py")
    var pythonPath = PrivacyHelper.python
    var scriptPath = PrivacyHelper.script
    var onEvent: ((String) -> Void)?
    private(set) var ready = false
    private(set) var tCloud: Double?
    private(set) var lastMs: Double?
    private var proc: Process?
    private var stdin: FileHandle?
    private var nextID = 1
    private var waiting: [Int: CheckedContinuation<[String: Any]?, Never>] = [:]
    private var wantRunning = false
    private var restarts = 0

    func start() {
        wantRunning = true
        guard proc == nil else { return }
        guard FileManager.default.isExecutableFile(atPath: pythonPath), FileManager.default.fileExists(atPath: scriptPath) else { onEvent?("privacy helper missing"); return }
        signal(SIGPIPE, SIG_IGN)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: pythonPath); p.arguments = [scriptPath]
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe; p.standardOutput = outPipe; p.standardError = FileHandle.nullDevice
        let reader = LineReader { [weak self] line in Task { @MainActor in self?.handle(line) } }
        outPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil } else { reader.feed(d) }
        }
        p.terminationHandler = { [weak self] dead in
            Task { @MainActor in
                guard let self, self.proc === dead else { return }
                self.proc = nil; self.stdin = nil; self.ready = false
                for (_, c) in self.waiting { c.resume(returning: nil) }
                self.waiting = [:]
                self.onEvent?("privacy helper exited")
                if self.wantRunning, self.restarts < 5 {
                    self.restarts += 1
                    try? await Task.sleep(nanoseconds: UInt64(min(30, 2 << self.restarts)) * 1_000_000_000)
                    if self.wantRunning { self.start() }
                }
            }
        }
        do { try p.run() } catch { onEvent?("privacy helper failed to launch: \(error.localizedDescription)"); return }
        proc = p; stdin = inPipe.fileHandleForWriting
    }

    func stop() {
        wantRunning = false
        let p = proc; proc = nil; stdin = nil; ready = false
        if let p, p.isRunning { p.terminate() }
    }

    private func handle(_ line: String) {
        guard let d = line.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        if o["ready"] as? Bool == true {
            ready = true; restarts = 0; tCloud = (o["t_cloud"] as? NSNumber)?.doubleValue
            onEvent?("privacy helper ready")
            return
        }
        guard let id = (o["id"] as? NSNumber)?.intValue, let c = waiting.removeValue(forKey: id) else { return }
        c.resume(returning: o)
    }

    /// The helper's decision for `text`, or nil (not ready, timed out, malformed): callers treat nil as "not allowed to leave the Mac".
    func gate(_ text: String, timeout: TimeInterval = 0.8) async -> GateDecision? {
        guard ready, let stdin else { return nil }
        let id = nextID; nextID += 1
        guard var data = try? JSONSerialization.data(withJSONObject: ["op": "gate", "id": id, "text": text] as [String: Any]) else { return nil }
        data.append(10)
        let r: [String: Any]? = await withCheckedContinuation { (c: CheckedContinuation<[String: Any]?, Never>) in
            waiting[id] = c
            do { try stdin.write(contentsOf: data) } catch { waiting.removeValue(forKey: id); c.resume(returning: nil); return }
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                await MainActor.run { if let c = self?.waiting.removeValue(forKey: id) { c.resume(returning: nil) } }
            }
        }
        guard let r, let d = GateDecision(json: r) else { return nil }
        lastMs = (r["ms"] as? NSNumber)?.doubleValue
        return d
    }
}

// MARK: the guard in front of cloud callers

/// Synchronous yes/no for a caller that cannot wait (the prefire drafter): `allows(text)` is true only when the helper has already said `cloud`
/// for exactly this text. Otherwise it asks the helper in the background and answers false; the caller tries again on its next update.
/// Flag off: always true (no behaviour change). Helper not ready or crashed: false.
@MainActor final class PrivacyGuard {
    let helper = PrivacyHelper()
    private var verdicts: [String: GateDecision] = [:]
    private var order: [String] = []
    private var asking: Set<String> = []
    private(set) var blocked = 0, allowed = 0

    static func key(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    func allows(_ text: String) -> Bool {
        guard PrivacyGate.enabled else { return true }
        helper.start()
        let k = Self.key(text)
        if let d = verdicts[k] {
            if d.action == .cloud { allowed += 1; return true }
            blocked += 1; return false
        }
        if !asking.contains(k) && asking.count < 4 {
            asking.insert(k)
            Task { [weak self] in
                let d = await self?.helper.gate(text)
                await MainActor.run {
                    guard let self else { return }
                    self.asking.remove(k)
                    if let d { self.record(k, d) }
                }
            }
        }
        blocked += 1
        return false
    }

    func record(_ k: String, _ d: GateDecision) {
        verdicts[k] = d; order.append(k)
        if order.count > 32 { verdicts.removeValue(forKey: order.removeFirst()) }
    }
}
