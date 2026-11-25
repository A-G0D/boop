import Foundation
import SwiftUI

/// `Tandem --selftest personal`: the app side of the confirm gate without a window or a model: pending-file parsing and expiry, the
/// click response file, the one-question-at-a-time card state, the "answer in the chat that asked" rule (it must come from RouterBrain,
/// not from this code), the flag default, and an offscreen render of ConfirmCard. The Python half is tools/personal_selftest.py.
enum PersonalChecks {
    static func runOnMainLoop(_ args: [String]) -> Never {
        Task { @MainActor in let ok = await run(args); exit(ok ? 0 : 1) }
        RunLoop.main.run()
        exit(0)
    }

    @MainActor static func run(_ args: [String]) async -> Bool {
        var pass = 0, fail = 0
        func check(_ name: String, _ ok: Bool) { if ok { pass += 1 } else { fail += 1; print("FAIL \(name)") } }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-personal-check-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let now = Date(timeIntervalSince1970: 2_000_000)

        unsetenv("TANDEM_PERSONAL_AGENT")
        check("flag default off", !PersonalAgent.enabled)

        func entry(_ id: String, _ desc: String, risk: String = "external", issued: Double, expires: Double) -> [String: Any] {
            ["id": id, "key": "k", "tool": "call_contact", "risk": risk, "description": desc, "chat": "", "issued": issued, "expires": expires]
        }
        let pend: [String: Any] = [
            "a": entry("a", "Call Mom at the number ending 4321?", issued: now.timeIntervalSince1970 - 5, expires: now.timeIntervalSince1970 + 25),
            "b": entry("b", "Old question?", issued: now.timeIntervalSince1970 - 90, expires: now.timeIntervalSince1970 - 60),
            "c": ["id": "c"],
        ]
        let data = try! JSONSerialization.data(withJSONObject: pend)
        let reqs = ConfirmFiles.parsePending(data, now: now)
        check("expired and malformed entries are dropped", reqs.count == 1 && reqs[0].id == "a")
        check("risk and sentence parsed", reqs[0].risk == .external && reqs[0].description == "Call Mom at the number ending 4321?")
        check("seconds left", reqs[0].secondsLeft(now) == 25)
        check("external says it can't be undone", reqs[0].consequence.contains("can't be undone"))

        // store: shows the live question, a click writes the response file the gate reads, then clears
        try? data.write(to: tmp.appendingPathComponent("pending.json"))
        let store = ConfirmStore(dir: tmp)
        check("store shows the open question", store.refresh(now: now)?.id == "a")
        store.answer(yes: true, now: now)
        let resp = (try? JSONSerialization.jsonObject(with: Data(contentsOf: tmp.appendingPathComponent("response.json")))) as? [String: Any]
        let r = resp?["a"] as? [String: Any]
        check("click writes decision and time", r?["decision"] as? String == "yes" && (r?["time"] as? Double) == now.timeIntervalSince1970 && store.current == nil)
        store.refresh(now: now); store.answer(yes: false, now: now.addingTimeInterval(1))
        let resp2 = (try? JSONSerialization.jsonObject(with: Data(contentsOf: tmp.appendingPathComponent("response.json")))) as? [String: Any]
        check("a no is recorded too and keeps earlier entries", (resp2?["a"] as? [String: Any])?["decision"] as? String == "no")
        try? Data("{}".utf8).write(to: tmp.appendingPathComponent("pending.json"))
        check("empty pending clears the card", store.refresh(now: now) == nil)
        try? Data("not json".utf8).write(to: tmp.appendingPathComponent("pending.json"))
        check("garbage pending file is ignored", store.refresh(now: now) == nil)

        // confirmation requested in one chat, yes spoken in another: the router's pending-question rule decides, not this file
        let chatA = UUID(), chatB = UUID()
        let chats = [RouteChat(id: chatA, title: "calls to family", summary: "", updated: now), RouteChat(id: chatB, title: "tomato garden plan", summary: "", updated: now)]
        var brain = RouterBrain()
        let q = reqs[0]
        store.noteAsked(q, in: chatA, brain: &brain, now: now)
        check("router now expects an answer", brain.expectsAnswer(now: now))
        let wrong = brain.plan("yes", chats: chats, current: chatB, probs: nil, now: now.addingTimeInterval(3))
        if case .say(let s) = wrong { check("yes in another chat is not accepted; user is sent back", s.contains("calls to family")) } else { check("yes in another chat is not accepted", false) }
        let right = brain.plan("yes", chats: chats, current: chatA, probs: nil, now: now.addingTimeInterval(4))
        check("yes in the asking chat goes to that chat's agent", right == .run(.chat(chatA), text: "yes", note: nil))
        var brain2 = RouterBrain()
        store.noteAsked(q, in: chatA, brain: &brain2, now: now)
        check("the question expires with the router's TTL", !brain2.expectsAnswer(now: now.addingTimeInterval(brain2.awaitingTTL + 1)))

        // card renders offscreen in both risks
        for risk in [ConfirmRisk.write, .external] {
            var rq = q; rq.risk = risk
            let view = ConfirmCard(request: rq, now: now, onAnswer: { _ in }).frame(width: DesignTokens.Size.pillWidth - 2 * DesignTokens.Space.gutter).environment(\.colorScheme, .dark).padding(8).background(Color.black)
            let img = ImageRenderer(content: view)
            img.scale = 1
            check("ConfirmCard renders (\(risk))", (img.cgImage?.height ?? 0) > 40)
            if args.contains("--shot"), let cg = img.cgImage {
                let url = URL(fileURLWithPath: "/tmp/confirm-card-\(risk.rawValue).png")
                if let d = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) { CGImageDestinationAddImage(d, cg, nil); CGImageDestinationFinalize(d); print("wrote \(url.path)") }
            }
        }

        print(fail == 0 ? "personal selftest OK (\(pass))" : "personal selftest FAILED (\(fail) of \(pass + fail))")
        return fail == 0
    }
}
