import Foundation

/// Where the repository lives, so helper scripts and venvs are found without hard-coded home-folder paths.
/// Order: BOOP_ROOT, the app bundle's BoopRoot (written by build_app.sh), then walking up from the executable
/// (dev binary at platform/macos/.build/release/Tandem) to the folder that contains config/models.toml.
enum Repo {
    static let root: String = {
        let fm = FileManager.default
        func isRoot(_ p: String) -> Bool { fm.fileExists(atPath: p + "/config/models.toml") }
        if let e = ProcessInfo.processInfo.environment["BOOP_ROOT"], !e.isEmpty { return NSString(string: e).expandingTildeInPath }
        if let b = Bundle.main.object(forInfoDictionaryKey: "BoopRoot") as? String, isRoot(b) { return b }
        var dir = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<8 { if isRoot(dir.path) { return dir.path }; dir.deleteLastPathComponent() }
        return fm.currentDirectoryPath
    }()
    static func path(_ relative: String) -> String { root + "/" + relative }
    /// Interpreter of a venv under the root: ".venv" (main), ".venv-kyutai", ".venv-decider".
    static func python(_ venv: String = ".venv") -> String { path(venv + "/bin/python") }
    /// Generated, git-ignored state: the agent's working folder and its mcp.json (written by scripts/setup.sh).
    static var agentHome: String { path(".boop/agent-home") }
    /// Optional local recordings for the audio self-tests (never in git). BOOP_TEST_DATA overrides.
    static var testData: String { ProcessInfo.processInfo.environment["BOOP_TEST_DATA"].map { NSString(string: $0).expandingTildeInPath } ?? path("tests/data") }
}

enum Paths {
    static let support: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        // TANDEM_SUPPORT_DIR (dev demos and tests) keeps everything out of the real support folder
        let dir = ProcessInfo.processInfo.environment["TANDEM_SUPPORT_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? base.appendingPathComponent("Tandem", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    static var profile: URL { support.appendingPathComponent("profile.json") }
    static var takes: URL {
        let dir = support.appendingPathComponent("takes", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

enum EventLog {
    private static let queue = DispatchQueue(label: "tandem.log")
    static func write(_ line: String) {
        queue.async {
            let url = Paths.support.appendingPathComponent("events.log")
            let stamp = ISO8601DateFormatter().string(from: Date())
            let data = (stamp + "  " + line + "\n").data(using: .utf8)!
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); h.write(data); try? h.close()
            } else { try? data.write(to: url) }
        }
    }
}
