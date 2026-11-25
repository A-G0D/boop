import Foundation

/// `Tandem --selftest chats [--keep]`: chat storage, lifecycle rules, per-chat sessions, trace parsing and screenshot retention,
/// all in a temp folder (never the real chats). `--keep` leaves the folder and prints its path (used to test agent/mcp/pill_tools.py).
enum ChatsChecks {
    static func runOnMainLoop(_ args: [String]) -> Never {
        Task { @MainActor in await run(args); exit(0) }
        RunLoop.main.run()
        exit(0)
    }

    /// A recorded-style stream-json turn: thinking, a graph search, a screenshot tool with two displays, then the answer.
    static func sampleStream(shotA: String, shotB: String) -> [String] {
        let missing = "/nonexistent/display3-0000.png"
        let lines: [[String: Any]] = [
            ["type": "system", "subtype": "init", "session_id": "sess-123"],
            ["type": "assistant", "message": ["role": "assistant", "content": [
                ["type": "thinking", "thinking": "The user wants to know about the pricing page. I should search the graph first, then look at the screen.", "signature": "x"]]]],
            ["type": "assistant", "message": ["role": "assistant", "content": [
                ["type": "tool_use", "id": "toolu_1", "name": "mcp__local-graph__graph_search",
                 "input": ["query": "pricing page decision", "api_key": "sk-" + "abcdef1234567890abcdef", "limit": 5]]]]],
            ["type": "assistant", "message": ["role": "assistant", "content": [   // the same block again (partial-message replay): must not duplicate
                ["type": "tool_use", "id": "toolu_1", "name": "mcp__local-graph__graph_search", "input": ["query": "pricing page decision"]]]]],
            ["type": "user", "message": ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": "toolu_1", "content": "3 notes found. Token: ghp_" + "abcdefghijklmnopqrstuvwxyz0123456789 " + String(repeating: "lorem ipsum ", count: 120)]]]],
            ["type": "assistant", "message": ["role": "assistant", "content": [
                ["type": "thinking", "thinking": "Now a look at both displays."],
                ["type": "tool_use", "id": "toolu_2", "name": "mcp__tandem-tools__screen_screenshot", "input": ["displays": "all"]]]]],
            ["type": "user", "message": ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": "toolu_2", "content": [
                    ["type": "text", "text": "Captured 2 displays.\n[screenshot: \(shotA)]\n[screenshot: \(shotB)] display 2\n[screenshot: \(missing)]"]]]]]],
            ["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": "You settled on three tiers."]]]],
            ["type": "result", "subtype": "success", "session_id": "sess-123", "result": "You settled on three tiers.", "is_error": false],
        ]
        return lines.compactMap { try? JSONSerialization.data(withJSONObject: $0) }.compactMap { String(data: $0, encoding: .utf8) }
    }

    @MainActor static func run(_ args: [String]) async {
        var fails = 0
        func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { fails += 1 } }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("tandem-chats-test-\(UUID().uuidString)")
        let root = tmp.appendingPathComponent("chats")
        let legacy = tmp.appendingPathComponent("history.json")
        try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { if args.contains("--keep") { print("kept: \(tmp.path)") } else { try? fm.removeItem(at: tmp) } }

        // 1. migration of an old history.json (messages without a trace)
        let old = #"[{"text":"what is 17 plus 17","id":"35891C49-6CED-419F-A01A-AFCFCC654A81","role":"user","date":"2026-09-01T18:48:40Z"},{"text":"Thirty-four.","id":"240992A5-CD11-4641-9EAC-95FD2547963E","role":"assistant","date":"2026-09-01T18:48:42Z"},{"text":"thanks","id":"7EBA1320-28B8-4D24-8AD0-3E9CE7666A42","role":"user","date":"2026-09-01T18:50:30Z","interrupted":"x"}]"#
        try? old.data(using: .utf8)!.write(to: legacy)
        var store = ChatStore(root: root, legacyHistory: legacy)
        check(store.chats.count == 1 && store.chats[0].title == "Earlier" && store.chats[0].count == 3, "migration: one chat titled Earlier with 3 messages")
        check(store.current.title == "Earlier" && store.messages.count == 3 && store.messages[2].interrupted == "x", "migration: current chat is the migrated one, fields kept")
        let legacyBytes = try? Data(contentsOf: legacy)
        store = ChatStore(root: root, legacyHistory: legacy)
        check(store.chats.count == 1, "migration: runs once (no duplicate on second launch)")
        check((try? Data(contentsOf: legacy)) == legacyBytes, "migration: history.json is never written again")

        // 2. new-chat rules
        var life = ChatLifecycle()
        check(life.begin() == true, "rule: first conversation after launch is a new chat")
        check(life.begin() == false && life.begin() == false, "rule: follow-ups and typed replies continue the same chat")
        life.pillHidden()
        check(life.begin() == true, "rule: a conversation after the pill fully dismissed is a new chat")
        life.pillHidden(); life.opened()
        check(life.begin() == false, "rule: after opening an old chat, follow-ups continue it")
        let earlierID = store.current.id
        let blank = store.newChat().id
        check(blank != earlierID && store.messages.isEmpty, "new chat is empty and different")
        check(store.newChat().id == blank, "an empty chat is reused, not piled up")
        check(store.chats.count == 1, "empty chats are not listed")
        _ = store.add(.user, "   what's the   state of the pricing page and did we decide the annual discount or not yet please   ")
        check(store.current.title.count <= 49 && store.current.title.hasSuffix("\u{2026}") && !store.current.title.contains("  "), "title: first user message trimmed to ~48 chars: \(store.current.title)")
        check(ChatStore.title(from: "short one") == "short one", "title: short messages kept whole")
        let chatA = store.current.id
        store.setSession("sess-A")
        _ = store.add(.assistant, "You decided on three tiers.")
        check(store.chats.first?.id == chatA && store.chats.count == 2, "list: newest first, 2 chats")

        // 3. per-chat session ids
        store.newChat()
        check(store.sessionID == nil, "session: a new chat starts with no agent session")
        _ = store.add(.user, "second chat about the build")
        let chatB = store.current.id
        store.setSession("sess-B")
        check(store.open(chatA) && store.sessionID == "sess-A", "session: opening chat A resumes sess-A")
        check(store.open(chatB) && store.sessionID == "sess-B", "session: chat B keeps sess-B")
        store.setSession("sess-A2", chatID: chatA)   // a turn of A finishing while B is on screen
        check(store.sessionID == "sess-B" && store.open(chatA) && store.sessionID == "sess-A2", "session: late session id lands on the chat the turn belonged to")
        let reloaded = ChatStore(root: root, legacyHistory: legacy)
        check(reloaded.chats.count == 3 && reloaded.open(chatB) && reloaded.sessionID == "sess-B", "session: survives a restart")
        check(reloaded.summary(matching: "build")?.id == chatB && reloaded.summary(matching: chatA.uuidString.prefix(8).lowercased())?.id == chatA, "lookup by title words and by id prefix")

        // 4. trace parsing from a recorded stream-json turn
        let shots = store.shotsDir()
        let a = shots.appendingPathComponent("display1-1.png"), b = shots.appendingPathComponent("display2-1.png")
        try? Data([0x89, 0x50]).write(to: a); try? Data([0x89, 0x50]).write(to: b)
        var parser = TraceParser()
        var builder = TraceBuilder()
        var t = Date()
        var kinds: [String] = []
        for line in sampleStream(shotA: a.path, shotB: b.path) {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
            t = t.addingTimeInterval(0.4)
            for e in parser.feed(obj, now: t) {
                builder.apply(e)
                switch e { case .thinking: kinds.append("thinking"); case .toolStarted: kinds.append("start"); case .toolFinished: kinds.append("finish"); case .screenshot: kinds.append("shot") }
            }
        }
        let tr = builder.trace
        check(kinds == ["thinking", "start", "finish", "thinking", "start", "finish", "shot", "shot"], "trace: event order \(kinds.joined(separator: ","))")
        check(tr.thinking.contains("pricing page") && tr.thinking.contains("both displays"), "trace: thinking text kept")
        check(tr.steps.count == 2, "trace: two steps, repeated tool_use not duplicated")
        check(tr.steps.first?.title == "Searched your graph" && tr.steps.last?.title == "Took screenshots", "trace: humanised titles (\(tr.steps.map(\.title)))")
        check(tr.steps.first?.input.contains("pricing page decision") == true && tr.steps.first?.input.contains("sk-abcdef") == false, "trace: input summarised, key not shown (\(tr.steps.first?.input ?? ""))")
        check((tr.steps.first?.output ?? "").contains("[hidden]") && !(tr.steps.first?.output ?? "").contains("ghp_abc"), "trace: token in the result redacted")
        check((tr.steps.first?.output?.count ?? 9999) <= 601, "trace: output excerpt capped at ~600 chars")
        check((tr.steps.first?.ms ?? 0) >= 750 && (tr.steps.first?.ms ?? 0) <= 850, "trace: duration matched by tool_use id (\(tr.steps.first?.ms ?? -1) ms)")
        check(tr.screenshots == [a.path, b.path], "trace: both existing screenshots attached, the missing one dropped")
        check(ShotInfo.caption(path: b.path, index: 1).hasPrefix("Display 2"), "trace: caption names the display (\(ShotInfo.caption(path: b.path, index: 1)))")
        check(Trace().isEmpty && !tr.isEmpty, "trace: a turn with nothing in it is empty (no Details control)")
        // attach to a message, survive a restart
        let mid = store.add(.assistant, "You settled on three tiers.", trace: tr)
        let again = ChatStore(root: root, legacyHistory: legacy)
        check(again.open(store.current.id) && again.messages.last(where: { $0.id == mid })?.trace.map { $0.thinking == tr.thinking && $0.screenshots == tr.screenshots && $0.steps.map(\.id) == tr.steps.map(\.id) && $0.steps.map(\.output) == tr.steps.map(\.output) && $0.steps.map(\.ms) == tr.steps.map(\.ms) } == true, "trace: saved with the message and reloaded intact")

        // 5. screenshot retention: 14 days
        let oldShot = shots.appendingPathComponent("old.png")
        try? Data([1]).write(to: oldShot)
        try? fm.setAttributes([.modificationDate: Date().addingTimeInterval(-15 * 86_400)], ofItemAtPath: oldShot.path)
        let otherDir = root.appendingPathComponent(UUID().uuidString).appendingPathComponent("shots")
        try? fm.createDirectory(at: otherDir, withIntermediateDirectories: true)
        let otherOld = otherDir.appendingPathComponent("o.png"); try? Data([1]).write(to: otherOld)
        try? fm.setAttributes([.modificationDate: Date().addingTimeInterval(-40 * 86_400)], ofItemAtPath: otherOld.path)
        let removed = store.pruneShots()
        check(removed == 2 && !fm.fileExists(atPath: oldShot.path) && !fm.fileExists(atPath: otherOld.path), "retention: files older than 14 days deleted (\(removed))")
        check(fm.fileExists(atPath: a.path) && fm.fileExists(atPath: b.path), "retention: recent screenshots kept")
        check(!fm.fileExists(atPath: otherDir.path), "retention: empty screenshot folders removed")
        check(store.chats.count == 3, "retention: chats stay")
        check(fm.fileExists(atPath: root.appendingPathComponent("\(chatA.uuidString).json").path), "retention: the chat file is still there")

        // 6. clear = delete this chat's messages
        store.clear()
        check(store.messages.isEmpty && !fm.fileExists(atPath: root.appendingPathComponent("\(chatA.uuidString).json").path) && store.chats.count == 2 && fm.fileExists(atPath: root.appendingPathComponent("\(chatB.uuidString).json").path), "clear: removes the current chat's messages and file, others stay")
        check(!fm.fileExists(atPath: a.path), "clear: its screenshots go too")

        print(fails == 0 ? "ALL PASS" : "\(fails) FAILED")
        if fails > 0 { exit(1) }
    }
}
