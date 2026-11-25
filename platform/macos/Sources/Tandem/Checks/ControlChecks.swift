import Foundation

/// `Tandem --selftest control`: runs a ControlBus against a temp dir with a stub handler.
enum ControlChecks {
    final class Box: @unchecked Sendable { var items: [String] = [] }

    static func run(_ args: [String]) async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-control-\(UUID().uuidString)")
        var fails = 0
        func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { fails += 1 } }
        let log = Box()
        let bus = ControlBus(dir: dir)
        bus.onMain = false
        do {
            bus.handler = { cmd, a in
                log.items.append(cmd)
                return (true, "ok:\(cmd):\(a["seconds"] ?? a["text"] ?? "")")
            }
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        func drop(_ offset: Int64, _ body: String, _ tag: String) -> String {
            let name = "\(now + offset)-\(tag).json"
            try? body.data(using: .utf8)!.write(to: dir.appendingPathComponent(name)); return name
        }
        // written out of order on purpose; ordering is by the epoch prefix. Dropped before start so all are seen together.
        let e = drop(5, #"{"cmd":"voice.stop","args":{}}"#, "e")
        let a = drop(1, #"{"cmd":"pill.extend","args":{"seconds":20}}"#, "a")
        let b = drop(2, #"{"cmd":"pill.extend","args":{"seconds":999}}"#, "b")
        let c = drop(3, "this is not json {", "c")
        let d = drop(4, #"{"cmd":"bogus.cmd","args":{}}"#, "d")
        _ = drop(6, #"{"cmd":"pill.show","args":{"text":"hi","seconds":5}}"#, "f")
        _ = drop(7, #"{"cmd":"voice.speed","args":{"value":1.2}}"#, "g")
        let stale = drop(-120_000, #"{"cmd":"chat.close","args":{}}"#, "stale")
        _ = drop(8, #"{"cmd":"chat.open"}"#, "h")
        let i = drop(9, #"{"cmd":"voice.say","args":{"text":""}}"#, "i")
        bus.start()
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        func result(_ n: String) -> (Bool, String)? {
            let u = dir.appendingPathComponent(String(n.dropLast(5)) + ".result.json")
            guard let d = try? Data(contentsOf: u), let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return nil }
            return (o["ok"] as? Bool ?? false, o["message"] as? String ?? "")
        }
        let handled = log.items
        check(handled == ["pill.extend", "voice.stop", "pill.show", "voice.speed", "chat.open"], "handler order \(handled)")
        check(result(a)?.0 == true && result(a)?.1 == "ok:pill.extend:20", "pill.extend result")
        check(result(b)?.0 == false, "out-of-range seconds rejected: \(result(b)?.1 ?? "nil")")
        check(result(c)?.0 == false, "malformed -> ok false")
        check(result(d)?.1.contains("unknown command") == true, "unknown command message")
        check(result(e)?.0 == true, "voice.stop result")
        check(result(i)?.0 == false, "empty voice.say rejected")
        check(result(stale) == nil, "stale dropped, no result")
        let left = (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.filter { !$0.hasSuffix(".result.json") } ?? ["?"]
        check(left.isEmpty, "all command files deleted (left: \(left))")
        bus.stop()
        try? FileManager.default.removeItem(at: dir)
        print(fails == 0 ? "control selftest: ALL PASS" : "control selftest: \(fails) FAILED")
        exit(fails == 0 ? 0 : 1)
    }
}
