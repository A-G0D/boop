import AppKit

/// Dev-only screenshots of Tandem's OWN panel window, never the screen: the window is found by this process's id and
/// captured by window id (`screencapture -l`), so nothing from other apps can end up in a frame. No window found -> no file.
enum DemoShot {
    /// Our largest on-screen window at the status-bar level or above (the pill / chat panel). Returns nil when there is none.
    static func panelWindowID() -> CGWindowID? {
        let me = Int32(ProcessInfo.processInfo.processIdentifier)
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return nil }
        var best: (id: CGWindowID, area: CGFloat)?
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? Int32) == me,
                  (w[kCGWindowLayer as String] as? Int ?? 0) >= Int(CGWindowLevelForKey(.statusWindow)),
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let id = w[kCGWindowNumber as String] as? CGWindowID else { continue }
            let a = (b["Width"] ?? 0) * (b["Height"] ?? 0)
            if best == nil || a > best!.area { best = (id, a) }
        }
        return best?.id
    }

    /// Saves our panel window to `path` (PNG with alpha, no shadow). Returns false (and writes nothing) when it is not on screen.
    @discardableResult
    static func save(_ path: String) -> Bool {
        var found = panelWindowID()
        for _ in 0..<4 where found == nil { Thread.sleep(forTimeInterval: 0.15); found = panelWindowID() }
        guard let id = found else { print("DEMOSHOT skipped (no panel window): \(path)"); return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-o", "-l", String(id), path]
        try? p.run(); p.waitUntilExit()
        return FileManager.default.fileExists(atPath: path)
    }
}
