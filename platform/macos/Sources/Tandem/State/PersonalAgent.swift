import Foundation

/// Personal-agent slice (flag TANDEM_PERSONAL_AGENT=1, default off): the app side of the confirm-before-act gate in tools/safety.py.
/// The Python gate writes <support>/confirm/pending.json when a write/external tool asks; this watches it, shows ConfirmCard, and
/// writes <support>/confirm/response.json on a click. A spoken yes/no is NOT handled here: it travels as the user's next message to the
/// chat that asked, and the gate checks it against last_user.json. Which chat may take a spoken yes is decided by RouterBrain
/// (ChatRouter.swift), not by anything in this file.
enum PersonalAgent {
    static var enabled: Bool { ProcessInfo.processInfo.environment["TANDEM_PERSONAL_AGENT"] == "1" }
    static func dir(_ support: URL = Paths.support) -> URL {
        let d = support.appendingPathComponent("confirm", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    private static var seq = 0
    /// Monotonic counter for last_user.json "seq" (seeded from the file so it survives a restart).
    static func nextUserSeq() -> Int {
        if seq == 0, let d = try? Data(contentsOf: Paths.support.appendingPathComponent("last_user.json")),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let n = o["seq"] as? Int { seq = n }
        seq += 1
        return seq
    }
}

enum ConfirmRisk: String, Equatable { case write, external }

struct ConfirmRequest: Equatable, Identifiable {
    var id: String
    var tool: String
    var risk: ConfirmRisk
    var description: String      // the exact sentence: "Call Mom at the number ending 4321?"
    var chat: String             // chat id the tool ran in ("" when unknown)
    var issued: Date
    var expires: Date

    /// Second line of the card: scope in plain words.
    var consequence: String { risk == .external ? "This leaves your Mac and can't be undone." : "This changes something on your Mac." }
    func secondsLeft(_ now: Date) -> Int { max(0, Int(expires.timeIntervalSince(now).rounded(.up))) }
}

enum ConfirmFiles {
    /// Open requests (not expired), oldest first. Malformed entries are skipped.
    static func parsePending(_ data: Data, now: Date) -> [ConfirmRequest] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        var out: [ConfirmRequest] = []
        for (_, v) in obj {
            guard let d = v as? [String: Any], let id = d["id"] as? String, let desc = d["description"] as? String,
                  let issued = d["issued"] as? Double, let exp = d["expires"] as? Double else { continue }
            let r = ConfirmRequest(id: id, tool: d["tool"] as? String ?? "", risk: ConfirmRisk(rawValue: d["risk"] as? String ?? "") ?? .external,
                                   description: desc, chat: d["chat"] as? String ?? "",
                                   issued: Date(timeIntervalSince1970: issued), expires: Date(timeIntervalSince1970: exp))
            if r.expires > now { out.append(r) }
        }
        return out.sorted { $0.issued < $1.issued }
    }

    static func writeResponse(id: String, yes: Bool, now: Date, dir: URL) {
        let url = dir.appendingPathComponent("response.json")
        var cur = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any] ?? [:]
        cur[id] = ["decision": yes ? "yes" : "no", "time": now.timeIntervalSince1970]
        if let data = try? JSONSerialization.data(withJSONObject: cur) { try? data.write(to: url, options: .atomic) }
    }
}

/// What the card shows. Polls the pending file once a second while enabled; one question at a time.
@MainActor final class ConfirmStore: ObservableObject {
    @Published private(set) var current: ConfirmRequest?
    let dir: URL
    private var timer: Timer?
    private var announced: Set<String> = []

    init(dir: URL = PersonalAgent.dir()) { self.dir = dir }

    func start() {
        guard PersonalAgent.enabled, timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in Task { @MainActor in self?.refresh() } }
    }
    func stop() { timer?.invalidate(); timer = nil }

    @discardableResult
    func refresh(now: Date = Date()) -> ConfirmRequest? {
        let data = (try? Data(contentsOf: dir.appendingPathComponent("pending.json"))) ?? Data()
        current = ConfirmFiles.parsePending(data, now: now).last      // the newest question is the live one
        return current
    }

    /// A click on Cancel / the primary button.
    func answer(yes: Bool, now: Date = Date()) {
        guard let c = current else { return }
        ConfirmFiles.writeResponse(id: c.id, yes: yes, now: now, dir: dir)
        current = nil
    }

    /// Tell the router a chat's agent has asked for a confirmation, so a spoken yes is only accepted in that chat. This reuses
    /// RouterBrain.noteAssistantReply / awaiting (ChatRouter.swift); the question text carries the phrases RouteSafety.asksConfirmation looks for.
    func noteAsked(_ r: ConfirmRequest, in chat: UUID, brain: inout RouterBrain, now: Date = Date()) {
        brain.noteAssistantReply(chat: chat, text: r.description + " Go ahead?", now: now)
        announced.insert(r.id)
    }
}
