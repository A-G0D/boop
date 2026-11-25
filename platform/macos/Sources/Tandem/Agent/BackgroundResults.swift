import Foundation

/// Watches the background-job folder (agent/mcp/async_tools.py writes it) and reports each finished job exactly once.
/// Folder: $TANDEM_JOBS_DIR, else <Application Support>/Tandem/bgjobs. A job is `<id>/meta.json` + `<id>/done.json`
/// with `"kind": "background"`; after reporting, an empty `<id>/announced` file is written so it never repeats (survives restarts).
/// Jobs finished more than a day ago are marked announced silently.
@MainActor
final class BackgroundResults {
    /// (job title, answer). Called on the main actor, once per finished job.
    var onResult: ((String, String) -> Void)?
    /// Optional gate: return false to hold results back (e.g. the user is mid-conversation); they are retried on the next tick.
    var canAnnounce: (() -> Bool)?
    private var timer: Timer?

    static var jobsDir: URL {
        if let p = ProcessInfo.processInfo.environment["TANDEM_JOBS_DIR"], !p.isEmpty { return URL(fileURLWithPath: p, isDirectory: true) }
        return Paths.support.appendingPathComponent("bgjobs", isDirectory: true)
    }

    func start(interval: TimeInterval = 2) {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        poll()
    }

    func stop() { timer?.invalidate(); timer = nil }

    /// One scan. Public so tests (and AppController) can force a check.
    func poll() {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: Self.jobsDir, includingPropertiesForKeys: nil) else { return }
        for d in dirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let done = d.appendingPathComponent("done.json"), marker = d.appendingPathComponent("announced")
            guard fm.fileExists(atPath: done.path), !fm.fileExists(atPath: marker.path),
                  let data = try? Data(contentsOf: done),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  (obj["kind"] as? String) == "background" else { continue }
            if let attrs = try? fm.attributesOfItem(atPath: done.path), let m = attrs[.modificationDate] as? Date, Date().timeIntervalSince(m) > 86_400 {
                fm.createFile(atPath: marker.path, contents: nil); continue
            }
            if let gate = canAnnounce, !gate() { return }
            fm.createFile(atPath: marker.path, contents: nil)
            let title = (obj["title"] as? String) ?? "background job"
            var answer = (obj["answer"] as? String) ?? (obj["summary"] as? String) ?? ""
            if (obj["exit"] as? Int ?? 0) != 0 { answer = "The job did not finish properly. " + answer }
            EventLog.write("background result: \(d.lastPathComponent)")
            onResult?(title, answer)
        }
    }
}

enum BackgroundChecks {
    static func runOnMainLoop(_ args: [String]) -> Never {
        Task { @MainActor in await run(args); exit(0) }
        RunLoop.main.run()
        exit(0)
    }

    /// usage: --selftest background   (fake job in a temp TANDEM_JOBS_DIR; onResult must fire exactly once)
    @MainActor static func run(_ args: [String]) async {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("bg-selftest-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        setenv("TANDEM_JOBS_DIR", tmp.path, 1)
        defer { try? FileManager.default.removeItem(at: tmp) }
        var got: [(String, String)] = []
        var failures = 0
        func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failures += 1 } }

        let br = BackgroundResults()
        br.onResult = { got.append(($0, $1)) }
        br.start(interval: 0.2)

        let job = tmp.appendingPathComponent("0101-000000-fake")
        try? FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
        try? #"{"id":"0101-000000-fake","project":"background","kind":"background","title":"Fake lookup","task":"q"}"#.write(to: job.appendingPathComponent("meta.json"), atomically: true, encoding: .utf8)
        try? await Task.sleep(nanoseconds: 600_000_000)
        check(got.isEmpty, "nothing announced while the job is still running")

        try? #"{"kind":"background","title":"Fake lookup","answer":"It is 42.","summary":"It is 42.","exit":0}"#.write(to: job.appendingPathComponent("done.json"), atomically: true, encoding: .utf8)
        // a project-task job must be ignored
        let other = tmp.appendingPathComponent("0101-000001-task")
        try? FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try? #"{"summary":"x","exit":0}"#.write(to: other.appendingPathComponent("done.json"), atomically: true, encoding: .utf8)
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        check(got.count == 1, "result fired exactly once (got \(got.count))")
        check(got.first?.0 == "Fake lookup" && got.first?.1 == "It is 42.", "title and answer passed through")
        check(FileManager.default.fileExists(atPath: job.appendingPathComponent("announced").path), "announced marker written")

        // gate: a held result is delivered later, once
        br.canAnnounce = { false }
        let job2 = tmp.appendingPathComponent("0101-000002-held")
        try? FileManager.default.createDirectory(at: job2, withIntermediateDirectories: true)
        try? #"{"kind":"background","title":"Held","answer":"later","exit":0}"#.write(to: job2.appendingPathComponent("done.json"), atomically: true, encoding: .utf8)
        try? await Task.sleep(nanoseconds: 700_000_000)
        check(got.count == 1, "gate holds results back")
        br.canAnnounce = nil
        try? await Task.sleep(nanoseconds: 700_000_000)
        check(got.count == 2 && got.last?.0 == "Held", "held result delivered after the gate opens")

        // a second watcher (app restart) must not repeat anything
        let br2 = BackgroundResults(); var again = 0
        br2.onResult = { _, _ in again += 1 }
        br2.poll()
        check(again == 0, "restart does not repeat announced jobs")
        br.stop()
        print(failures == 0 ? "background selftest OK" : "background selftest FAILED (\(failures))")
        if failures != 0 { exit(1) }
    }
}
