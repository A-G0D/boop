import Foundation

/// Something the user said (or typed) while the agent was still working: it waits its turn.
struct QueuedFollowUp: Identifiable, Equatable {
    let id: UUID
    let text: String
    /// When the user said it, not when it is sent: a "yes" said before a question was asked must never answer that question.
    let heardAt: Date
    init(text: String, heardAt: Date) { id = UUID(); self.text = text; self.heardAt = heardAt }
}

/// Follow-ups waiting for the running turn, oldest first. Small on purpose: a long backlog of speech is never what the user wants.
struct FollowUpQueue: Equatable {
    static let limit = 3
    enum Added: Equatable { case queued, duplicate, full }
    private(set) var items: [QueuedFollowUp] = []

    mutating func add(_ text: String, heardAt: Date) -> Added {
        if items.contains(where: { Turn.sameRequest($0.text, text) }) { return .duplicate }
        guard items.count < Self.limit else { return .full }
        items.append(QueuedFollowUp(text: text, heardAt: heardAt))
        return .queued
    }
    mutating func next() -> QueuedFollowUp? { items.isEmpty ? nil : items.removeFirst() }
    mutating func remove(_ id: UUID) { items.removeAll { $0.id == id } }
    mutating func clear() { items.removeAll() }
}

/// What speech means for a turn that is still being worked on.
enum FollowUpRule {
    enum Action: Equatable {
        case queue          // one more request: the running work finishes first
        case replace        // a correction: the running work is wrong, drop it and start on this
        case stop           // stop everything
        case ignore         // "yeah", "go on", a bare yes: nothing to do, keep working
    }

    private static let bareYes: Set<String> = ["yes", "yeah", "yep", "yup", "sure", "ok", "okay", "please", "confirm", "confirmed", "proceed",
                                               "go", "ahead", "do", "it", "that", "that's", "right", "correct", "fine", "thanks", "thank", "you"]
    private static let bareNo: Set<String> = ["no", "nope", "nah", "don't", "dont"]
    private static let relaxed: Set<String> = ["problem", "worries", "rush", "hurry"]
    private static let replaceLeads = ["i meant", "i mean the", "i mean", "not that", "not the", "make it", "make that", "change it", "change that", "the other one",
                                       "scratch that", "forget that", "forget it", "forget about", "never mind", "nevermind", "cancel that", "cancel this",
                                       "stop that", "stop it", "stop doing", "stop and", "sorry i meant", "actually"]

    static func decide(_ text: String) -> Action {
        switch Turn.intent(text) {
        case .stop, .hold: return .stop
        case .resume, .backchannel: return .ignore
        case .none: break
        }
        if Turn.isBackchannel(text) { return .ignore }
        var w = Turn.core(text).split(separator: " ").map(String.init)
        // "wait, I meant ...", "hold on, also ...": what follows decides
        if w.first == "wait", w.count > 2 { w.removeFirst() }
        else if w.count > 3, ["hold", "hang"].contains(w[0]), w[1] == "on" { w.removeFirst(2) }
        guard let first = w.first else { return .ignore }
        if w.count <= 4, w.allSatisfy(bareYes.contains) { return .ignore }
        if bareNo.contains(first) {
            if w.count > 2, w[1] == "forget" { return .queue }           // "don't forget to ..." asks for more
            if w.count > 1, relaxed.contains(w[1]) { return .ignore }
            return w.allSatisfy(bareNo.contains) ? .stop : .replace
        }
        if w.dropFirst().first == "also" || first == "also" { return .queue }
        let s = w.joined(separator: " ") + " "
        if w.contains("instead") || replaceLeads.contains(where: { s.hasPrefix($0 + " ") }) { return .replace }
        return .queue
    }
}
