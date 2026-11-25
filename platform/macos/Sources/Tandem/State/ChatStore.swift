import Foundation
import SwiftUI

struct ChatMessage: Codable, Identifiable, Equatable {
    enum Role: String, Codable { case user, assistant }
    var id = UUID()
    var role: Role
    var text: String
    var date = Date()
    var interrupted: String? = nil   // the unheard remainder when the user spoke over this reply
    var trace: Trace? = nil          // thinking, tool calls and screenshots behind an assistant reply
}

/// One conversation with its own history and its own agent session.
struct Chat: Codable, Identifiable, Equatable {
    static let defaultTitle = "New chat"
    var id = UUID()
    var title = Chat.defaultTitle
    var created = Date()
    var updated = Date()
    var messages: [ChatMessage] = []
    var sessionID: String? = nil      // the agent session to --resume when this chat is continued
}

/// The small row kept in the index so the chat list loads without reading every chat.
struct ChatSummary: Codable, Identifiable, Equatable {
    var id: UUID
    var title: String
    var updated: Date
    var preview: String
    var count: Int
}

/// When a conversation begins a new chat: the first turn after the pill has fully gone away, never while it stays open.
struct ChatLifecycle {
    private(set) var open = false
    /// Call when a conversation (or a turn) begins. True if it should start a new chat.
    mutating func begin() -> Bool { if open { return false }; open = true; return true }
    /// An existing chat was opened by hand: follow-ups continue it.
    mutating func opened() { open = true }
    /// The pill finished dismissing.
    mutating func pillHidden() { open = false }
}

/// All chats, saved on this Mac as `<support>/chats/<id>.json` plus `index.json`. Screenshots live in `chats/<id>/shots/`.
@MainActor
final class ChatStore: ObservableObject {
    @Published private(set) var current: Chat
    @Published private(set) var chats: [ChatSummary] = []
    var messages: [ChatMessage] { current.messages }
    var sessionID: String? { current.sessionID }

    let root: URL
    private let legacy: URL
    static let limit = 500
    static let shotDays = 14
    /// Dev demos switch this off so scripted messages never touch the saved chats.
    var persist = true

    init(root: URL? = nil, legacyHistory: URL? = nil) {
        self.root = root ?? Paths.support.appendingPathComponent("chats", isDirectory: true)
        self.legacy = legacyHistory ?? Paths.support.appendingPathComponent("history.json")
        current = Chat()
        try? FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        migrateLegacy()
        loadIndex()
        if let first = chats.first, let c = load(first.id) { current = c }
        pruneShots()
    }

    private var indexURL: URL { root.appendingPathComponent("index.json") }
    private func fileURL(_ id: UUID) -> URL { root.appendingPathComponent("\(id.uuidString).json") }
    private static func encoder() -> JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }
    private static func decoder() -> JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }

    // MARK: lifecycle

    /// Starts a new chat. An empty current chat is reused, so opening and closing never piles up blanks.
    @discardableResult
    func newChat() -> Chat {
        if current.messages.isEmpty { current.sessionID = nil; return current }
        current = Chat()
        return current
    }

    @discardableResult
    func open(_ id: UUID) -> Bool {
        if id == current.id { return true }
        guard let c = load(id) else { return false }
        current = c
        return true
    }

    func summary(matching q: String) -> ChatSummary? {
        let s = q.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !s.isEmpty else { return nil }
        if let id = UUID(uuidString: q.trimmingCharacters(in: .whitespaces)), let hit = chats.first(where: { $0.id == id }) { return hit }
        if let hit = chats.first(where: { $0.id.uuidString.lowercased().hasPrefix(s) }) { return hit }
        return chats.first(where: { $0.title.lowercased().contains(s) })
    }

    // MARK: messages

    /// Marks the last assistant message as cut off by the user; `unheard` is the part that was not heard.
    func markInterrupted(_ unheard: String) {
        guard let i = current.messages.lastIndex(where: { $0.role == .assistant }) else { return }
        current.messages[i].interrupted = unheard
        save()
    }

    @discardableResult
    func add(_ role: ChatMessage.Role, _ text: String, interrupted: String? = nil, date: Date? = nil, trace: Trace? = nil) -> UUID? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        var m = ChatMessage(role: role, text: t, interrupted: interrupted, trace: (trace?.isEmpty ?? true) ? nil : trace)
        if let date { m.date = date }
        current.messages.append(m)
        if current.messages.count > Self.limit { current.messages.removeFirst(current.messages.count - Self.limit) }
        if current.title == Chat.defaultTitle {
            current.title = Self.title(from: (current.messages.first(where: { $0.role == .user }) ?? current.messages[0]).text)
        }
        save()
        if role == .assistant, persist { MemoryHook.learn(chat: current.id) }   // TANDEM_MEMORY=1 only; no-op otherwise
        return m.id
    }

    func attach(_ trace: Trace, to messageID: UUID) {
        guard !trace.isEmpty, let i = current.messages.firstIndex(where: { $0.id == messageID }) else { return }
        current.messages[i].trace = trace
        save()
    }

    /// Delete this chat's messages (and its screenshots); the chat itself starts over.
    func clear() {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(current.id.uuidString, isDirectory: true))
        current.messages = []; current.sessionID = nil; current.title = Chat.defaultTitle
        save()
    }

    /// Remember the agent session of a chat (the current one when `chatID` is nil).
    func setSession(_ sid: String?, chatID: UUID? = nil) {
        guard let chatID, chatID != current.id else { current.sessionID = sid; save(); return }
        guard var c = load(chatID) else { return }
        c.sessionID = sid
        write(c)
    }

    /// The first user message, trimmed to about 48 characters.
    static func title(from text: String) -> String {
        let s = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !s.isEmpty else { return Chat.defaultTitle }
        guard s.count > 48 else { return s }
        let cut = String(s.prefix(48))
        let base = (cut.lastIndex(of: " ").map { String(cut[..<$0]) }).flatMap { $0.count >= 24 ? $0 : nil } ?? cut
        return base.trimmingCharacters(in: .whitespaces) + "\u{2026}"
    }

    // MARK: files

    /// Where the agent's tools save screenshots for this chat (TANDEM_SHOTS_DIR).
    func shotsDir(create: Bool = true) -> URL {
        let d = root.appendingPathComponent(current.id.uuidString, isDirectory: true).appendingPathComponent("shots", isDirectory: true)
        if create { try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        return d
    }

    private func save() {
        guard persist else { return }
        current.updated = current.messages.last?.date ?? current.updated
        write(current)
    }

    private func write(_ c: Chat) {
        let fm = FileManager.default
        if c.messages.isEmpty {
            try? fm.removeItem(at: fileURL(c.id))
            chats.removeAll { $0.id == c.id }
        } else {
            if let data = try? Self.encoder().encode(c) { try? data.write(to: fileURL(c.id), options: .atomic) }
            let last = c.messages.last(where: { $0.role == .assistant }) ?? c.messages.last!
            let preview = String(last.text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").prefix(110))
            let s = ChatSummary(id: c.id, title: c.title, updated: c.updated, preview: preview, count: c.messages.count)
            if let i = chats.firstIndex(where: { $0.id == c.id }) { chats[i] = s } else { chats.append(s) }
            chats.sort { $0.updated > $1.updated }
        }
        if let data = try? Self.encoder().encode(chats) { try? data.write(to: indexURL, options: .atomic) }
    }

    private func load(_ id: UUID) -> Chat? {
        guard let data = try? Data(contentsOf: fileURL(id)) else { return nil }
        return try? Self.decoder().decode(Chat.self, from: data)
    }

    private func loadIndex() {
        if let data = try? Data(contentsOf: indexURL), let idx = try? Self.decoder().decode([ChatSummary].self, from: data) {
            chats = idx.filter { FileManager.default.fileExists(atPath: fileURL($0.id).path) }.sorted { $0.updated > $1.updated }
            return
        }
        // no index (first run, or it was lost): rebuild it from the chat files
        let files = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        chats = []
        for f in files where f.hasSuffix(".json") && f != "index.json" {
            guard let id = UUID(uuidString: String(f.dropLast(5))), let c = load(id), !c.messages.isEmpty else { continue }
            let last = c.messages.last(where: { $0.role == .assistant }) ?? c.messages.last!
            chats.append(ChatSummary(id: id, title: c.title, updated: c.updated, preview: String(last.text.prefix(110)), count: c.messages.count))
        }
        chats.sort { $0.updated > $1.updated }
    }

    /// The old single history.json becomes one chat called "Earlier", once. history.json itself is left alone, never written again.
    private func migrateLegacy() {
        let marker = root.appendingPathComponent(".migrated")
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }
        defer { try? Data().write(to: marker) }
        guard let data = try? Data(contentsOf: legacy), let old = try? Self.decoder().decode([ChatMessage].self, from: data), !old.isEmpty else { return }
        var c = Chat()
        c.title = "Earlier"
        c.messages = old
        c.created = old.first?.date ?? Date()
        c.updated = old.last?.date ?? Date()
        write(c)
    }

    /// Screenshots older than 14 days are deleted; the chats stay.
    @discardableResult
    func pruneShots(now: Date = Date(), days: Int = ChatStore.shotDays) -> Int {
        let fm = FileManager.default
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        var removed = 0
        for dir in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] where dir.hasDirectoryPath {
            let shots = dir.appendingPathComponent("shots", isDirectory: true)
            for f in (try? fm.contentsOfDirectory(at: shots, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
                let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
                if m < cutoff { try? fm.removeItem(at: f); removed += 1 }
            }
            if (try? fm.contentsOfDirectory(atPath: shots.path))?.isEmpty == true, dir.lastPathComponent != current.id.uuidString { try? fm.removeItem(at: shots) }
            if (try? fm.contentsOfDirectory(atPath: dir.path))?.isEmpty == true, dir.lastPathComponent != current.id.uuidString { try? fm.removeItem(at: dir) }
        }
        return removed
    }

    /// Messages matching `q` across the newest chats, newest chat first.
    func search(_ q: String, limit: Int = 6) -> [(chat: String, message: ChatMessage)] {
        let s = q.lowercased()
        var hits: [(String, ChatMessage)] = []
        for sm in chats.prefix(60) {
            let c = sm.id == current.id ? current : load(sm.id)
            for m in (c?.messages ?? []).reversed() where m.text.lowercased().contains(s) { hits.append((sm.title, m)); if hits.count >= limit { return hits } }
        }
        return hits
    }

    /// Dev demos: scripted messages never reach disk.
    func demoReset() { persist = false; current = Chat() }
}
