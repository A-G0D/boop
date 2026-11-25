import AppKit
import ScreenCaptureKit

/// Screenshots taken by Tandem itself. The permission then belongs to Tandem.app (a stable identity with a proper
/// prompt) instead of whatever `claude` or a Python tool happens to be: command-line `screencapture` deep inside the
/// agent's process chain is refused even when Tandem has been allowed.
enum ScreenGrab {
    static func hasAccess() -> Bool { CGPreflightScreenCaptureAccess() }
    static func requestAccess() { _ = CGRequestScreenCaptureAccess() }

    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    /// One PNG per display (main display first), long side at most `maxDim`, Tandem's own windows left out.
    static func captureAll(to dir: URL, maxDim: Int = 1800) async throws -> [String] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mine = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
        let main = CGMainDisplayID()
        let displays = content.displays.sorted { a, b in
            if a.displayID == main { return true }
            if b.displayID == main { return false }
            return a.frame.minX < b.frame.minX
        }
        let stamp = Int(Date().timeIntervalSince1970)
        var paths: [String] = []
        for (i, d) in displays.enumerated() {
            let filter = SCContentFilter(display: d, excludingApplications: mine, exceptingWindows: [])
            let cfg = SCStreamConfiguration()
            let longSide = Double(max(d.width, d.height))
            let scale = min(1.0, Double(maxDim) / (longSide * 2))      // points x 2 is the native pixel size
            cfg.width = max(2, Int(Double(d.width) * 2 * scale))
            cfg.height = max(2, Int(Double(d.height) * 2 * scale))
            cfg.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            let rep = NSBitmapImageRep(cgImage: image)
            guard let png = rep.representation(using: .png, properties: [:]) else { continue }
            let url = dir.appendingPathComponent("\(stamp)-display\(i + 1).png")
            try png.write(to: url)
            paths.append(url.path)
        }
        return paths
    }
}
