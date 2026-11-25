import AppKit
import SwiftUI

/// `Tandem --no-audio --rich-demo` (CHANNELS): a formatted reply (paragraph, list, bold, inline code, a Swift block, a
/// table, a link) streamed into the pill, then saved with a trace that has voice-only text and a hidden note, then the
/// large chat view. Fake chat data in a temp support folder (never the real chats). Env RICH_SHOTS=<dir> saves
/// rich_*.png. Exits by itself in under 20 s.
@MainActor
enum RichDemo {
    static var tmp: URL?

    static func prepareEnv() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-rich-demo-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        setenv("TANDEM_SUPPORT_DIR", dir.path, 1)
        tmp = dir
    }

    static func start() {
        guard let c = NSApp.delegate as? AppController else { exit(1) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { cleanup(); exit(0) }   // watchdog
        Task { await run(c) }
    }

    private static func cleanup() { if let t = tmp { try? FileManager.default.removeItem(at: t) } }

    static let reply = """
    Your build is slow because **package resolution** runs on every build, not the compile itself. Two fixes:

    - Keep `.build` between runs
    - Pin *Package.resolved* in git

    ```swift
    let cache = URL(fileURLWithPath: ".build")
    print("cache at \\(cache.path)")
    ```

    | Step | Before | After |
    |---|---|---|
    | resolve | 41 s | 2 s |
    | compile | 63 s | 15 s |

    More in [the SwiftPM docs](https://www.swift.org/documentation/package-manager/).
    """

    private static func shot(_ name: String) async {
        try? await Task.sleep(nanoseconds: 600_000_000)
        guard let dir = ProcessInfo.processInfo.environment["RICH_SHOTS"] else { return }
        DemoShot.save("\(dir)/rich_\(name).png")
    }

    private static func pause(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

    static func run(_ c: AppController) async {
        let s = c.state, chat = s.chat, o = c.overlay
        guard chat.root.path.hasPrefix(FileManager.default.temporaryDirectory.path) else { exit(2) }
        OverlayController.demoKeepOpen = true
        s.onSubmitTyped = { _ in }
        chat.add(.user, "why is my build so slow")
        s.query = "why is my build so slow"
        s.phase = .thinking; o.phaseChanged()
        await pause(1.0)
        s.islandBase = 0
        // stream it in through the real channel parser: a <say> lead-in (spoken only) and a hidden note
        let raw = "<mood name=\"curious\"/><say>Here's what I found.</say>" + reply + "<hidden>User builds with SwiftPM, not Xcode.</hidden>"
        var stream = SpokenStream()
        var shown = "", spokenOnly = "", notes = ""
        s.replyIsLive = true
        s.phase = .replying; o.phaseChanged()
        let chars = Array(raw)
        var i = 0
        var midShot = false
        while i < chars.count {
            let n = min(chars.count - i, 9)
            let r = stream.feed(String(chars[i..<(i + n)]))
            shown += r.display; spokenOnly += r.spokenOnly; notes += r.notes
            s.reply = AppController.displayClean(shown)
            i += n
            try? await Task.sleep(nanoseconds: 12_000_000)
            if !midShot, shown.contains("print(") {                  // inside the open code fence
                midShot = true
                await shot("1_streaming_open_fence")
            }
        }
        let f = stream.flush(); shown += f.display; spokenOnly += f.spokenOnly; notes += f.notes
        var trace = Trace()
        trace.spoken = spokenOnly
        trace.notes = notes
        trace.steps = [TraceStep(id: "t1", tool: "mcp__tandem-tools__project_overview", title: "Checked your projects", input: "tandem-app",
                                 output: "Last build 104 s: resolve 41 s, compile 63 s.", startedAt: Date(), ms: 820)]
        chat.add(.assistant, AppController.displayClean(shown), trace: trace)
        s.replyIsLive = false
        await pause(0.8)
        await shot("2_pill")
        if let last = chat.messages.last?.id {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) { _ = s.expandedDetails.insert(last) }
        }
        await pause(0.9)
        await shot("3_pill_details")
        o.openChat()
        await pause(1.0)
        await shot("4_chat_view")
        print("rich demo: display \(shown.count) chars, spoken-only \"\(spokenOnly)\", notes \"\(notes)\"")
        cleanup(); exit(0)
    }
}
