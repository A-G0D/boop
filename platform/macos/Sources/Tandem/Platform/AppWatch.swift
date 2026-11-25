import AppKit

/// Writes app quits, launches and focus changes to the event log, next to what Tandem was doing at the time.
/// Added to find out why a window or app "closes from time to time": the log shows whether the app really
/// terminated, who was in front just before, and whether Tandem's pill had taken focus.
enum AppWatch {
    private static var started = false
    private static var front = ""

    static func start() {
        guard !started else { return }
        started = true
        let nc = NSWorkspace.shared.notificationCenter
        func name(_ n: Notification) -> (String, pid_t) {
            let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            return (app?.localizedName ?? app?.bundleIdentifier ?? "?", app?.processIdentifier ?? 0)
        }
        nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { n in
            let (nm, pid) = name(n)
            EventLog.write("app quit: \(nm) (pid \(pid)), was in front before: \(front)")
        }
        nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { n in
            let (nm, pid) = name(n)
            if nm != "?" { EventLog.write("app launched: \(nm) (pid \(pid))") }
        }
        nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { n in
            let (nm, _) = name(n)
            if nm != front {
                EventLog.write("focus: \(front.isEmpty ? "-" : front) -> \(nm)")
                front = nm
            }
        }
        front = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
    }
}
