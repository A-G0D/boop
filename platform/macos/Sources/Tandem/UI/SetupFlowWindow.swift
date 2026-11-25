import AppKit
import SwiftUI

// Setup flow, part 4: window, launcher (behind TANDEM_SETUP) and the dev demo that screenshots only our own window.

extension Notification.Name {
    /// Posted by AppController when the wake phrase is accepted; the final setup step listens for it.
    static let tandemSetupWake = Notification.Name("tandem.setup.wake")
}

@MainActor
enum SetupFlow {
    /// Default off. `TANDEM_SETUP=1` in the environment, or `defaults write com.abhay.tandem TANDEM_SETUP -bool true`
    /// (the defaults route survives the relaunch macOS may force after Screen Recording is granted).
    static var enabled: Bool {
        ProcessInfo.processInfo.environment["TANDEM_SETUP"] == "1" || UserDefaults.standard.bool(forKey: "TANDEM_SETUP")
    }
    static var forced: Bool { ProcessInfo.processInfo.environment["TANDEM_SETUP_FORCE"] == "1" }
    /// Flag on and setup not finished yet. AppController uses this to hold back its own launch-time prompts.
    static var isActive: Bool { enabled && (forced || !SetupProgress.load(DefaultsKV()).completed) }

    private static var window: NSWindow?
    private static var model: SetupFlowModel?
    private static var wakeObserver: NSObjectProtocol?

    static func startIfEnabled() {
        guard isActive else { return }
        show(model: SetupFlowModel(checker: PermissionsChecker(system: LivePermissionSystem(), kv: DefaultsKV()),
                                   requester: LivePermissionRequester(), secrets: SetupKeychain.live, kv: DefaultsKV(), resume: !forced))
    }

    /// Holds AppController.boot until the microphone is granted (or setup is closed), so the launch never raises its own mic prompt
    /// ahead of the setup step that explains it. Reads only; no prompt.
    static func gateBoot() async {
        guard isActive else { return }
        let checker = PermissionsChecker(system: LivePermissionSystem(), kv: DefaultsKV())
        // Holds until the mic is granted AND the chosen model pack is on disk (or the window is closed), so nothing downloads unapproved.
        while window?.isVisible == true, !(checker.state(.microphone).isGranted && (model?.chooser.isReady ?? true)) {
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
    }

    /// Settings entry: re-profile the machine and reopen the model step (swap packs or models later). Needs TANDEM_SETUP on.
    static func openModelPacks() {
        guard enabled else { return }
        if let w = window, w.isVisible, let m = model { m.goto(m.steps.firstIndex { $0.id == "models" } ?? 0); m.chooser.rerun(); w.makeKeyAndOrderFront(nil); return }
        let m = SetupFlowModel(checker: PermissionsChecker(system: LivePermissionSystem(), kv: DefaultsKV()), requester: LivePermissionRequester(),
                               secrets: SetupKeychain.live, kv: DefaultsKV(), resume: false)
        m.chooser.rerun()
        m.goto(m.steps.firstIndex { $0.id == "models" } ?? 0)
        show(model: m)
    }

    /// AppController calls this once `wake.load` has finished: time the loaded engines and fall back if they miss real time.
    static func modelsLoaded() { guard isActive || enabled, let c = model?.chooser else { return }; Task { @MainActor in await c.runBenchmark() } }

    static func show(model m: SetupFlowModel, builder: ((NSWindow) -> Void)? = nil) {
        model = m
        let w = KeyableWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        w.isOpaque = false; w.backgroundColor = .clear; w.hasShadow = true
        w.isMovableByWindowBackground = true; w.level = .floating; w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: SetupFlowView(model: m))
        w.center()
        window = w
        m.onClose = { [weak w] in w?.orderOut(nil) }
        m.onRestart = { relaunch() }
        m.startPolling()
        wakeObserver = NotificationCenter.default.addObserver(forName: .tandemSetupWake, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { model?.heard() }
        }
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        builder?(w)
    }

    /// Reopen the app as a fresh process (the Screen Recording grant only applies to a new launch), then quit this one.
    /// Only meaningful from an installed .app; a dev binary just reports.
    static func relaunch() {
        guard LiveNotificationCache.isBundled else { print("setup: relaunch skipped (not running from an .app)"); return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        cfg.environment = ["TANDEM_SETUP": "1"]
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: cfg) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    /// Snapshot of exactly this window's own view tree (no screen capture API, so no Screen Recording permission and nothing of other apps can appear).
    /// Window-server effects such as the live blur behind the glass are not part of it; the layout, type and colours are.
    static func capture(_ w: NSWindow, to path: String) -> Bool {
        guard let v = w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return false }
        v.cacheDisplay(in: v.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: URL(fileURLWithPath: path))) != nil
    }
}
