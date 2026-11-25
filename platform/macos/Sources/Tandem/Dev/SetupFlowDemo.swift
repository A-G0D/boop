import AppKit
import SwiftUI

// MARK: - Fakes for the demo and the selftest (no system call, no prompt)

final class FakePermissionSystem: PermissionSystem {
    var mic: PermState = .notDetermined, ax = false, srPreflight = false, sig: String? = "aaaa"
    var contactsState: PermState = .notDetermined, calendarState: PermState = .notDetermined, remindersState: PermState = .notDetermined
    var automationStates: [AutomationTarget: PermState] = [:]
    var fda = false, notif: PermState = .notDetermined, login: PermState = .notDetermined, key = false
    func microphone() -> PermState { mic }
    func accessibility() -> Bool { ax }
    func screenPreflight() -> Bool { srPreflight }
    func signature() -> String? { sig }
    func contacts() -> PermState { contactsState }
    func calendar() -> PermState { calendarState }
    func reminders() -> PermState { remindersState }
    func automation(_ t: AutomationTarget) -> PermState { automationStates[t] ?? .unavailable }
    func fullDisk() -> Bool { fda }
    func notifications() -> PermState { notif }
    func loginItem() -> PermState { login }
    func hasAPIKey() -> Bool { key }
    func warm() {}
}

final class FakeRequester: PermissionRequester {
    var log: [String] = []
    func requestMicrophone() async -> Bool { log.append("mic"); return true }
    func promptAccessibility() { log.append("ax-prompt") }
    func requestContacts() async -> Bool { log.append("contacts"); return true }
    func requestCalendar() async -> Bool { log.append("calendar"); return true }
    func requestReminders() async -> Bool { log.append("reminders"); return true }
    func requestAutomation(_ t: AutomationTarget) async -> PermState { log.append("automation:\(t.rawValue)"); return .granted }
    func requestNotifications() async -> Bool { log.append("notifications"); return true }
    func setLoginItem(_ on: Bool) -> String? { log.append("login:\(on)"); return nil }
    func promptScreenRecording() { log.append("sr-prompt") }
    func open(_ url: URL) { log.append("open:\(url.absoluteString)") }
}

final class MemorySecret: SecretStore {
    var value: String?
    func exists() -> Bool { value != nil }
    func save(_ secret: String) -> Bool { value = secret; return true }
    func read() -> String? { value }
    func delete() { value = nil }
}

/// `Tandem --setup-demo <dir>`: shows the flow with fake permission states (nothing is requested, no model loads, no mic) and writes
/// one PNG per step of OUR window only. Never reaches the real AppController.
enum SetupFlowDemo {
    static func run(_ args: [String]) -> Never {
        let dir = args.firstIndex(of: "--setup-demo").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? NSTemporaryDirectory()
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        MainActor.assumeIsolated {
            SetupFlowView.demoBackdrop = true
            let sys = FakePermissionSystem()
            sys.mic = .granted; sys.key = false; sys.contactsState = .granted; sys.calendarState = .denied
            sys.automationStates = [.mail: .granted, .notes: .notDetermined, .calendar: .notDetermined]
            sys.srPreflight = false; sys.sig = "bbbb"
            let kv = MemoryKV()
            kv.set("aaaa", "tandem.setup.sr.lastGrantedSignature")      // granted under an older build: shows the stale state
            let model = SetupFlowModel(checker: PermissionsChecker(system: sys, kv: kv), requester: FakeRequester(),
                                       secrets: MemorySecret(), kv: kv, resume: false,
                                       chooser: SetupFlowChecks.fakeChooser(hw: FakeHardware.mac(ramGB: 32), kv: kv).0)
            model.autoAdvanceEnabled = false
            SetupModelStatus.shared.report("Loading speech recognition")
            SetupFlow.show(model: model) { w in
                var i = 0
                @MainActor func nextShot() {
                    if i == model.steps.count {          // extra frame: models step mid-download with the advanced list open
                        model.goto(model.steps.firstIndex { $0.id == "models" } ?? 0)
                        model.chooser.choose("full"); model.chooser.advanced = true; model.chooser.previewPhase(.downloading(0.4))
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { MainActor.assumeIsolated {
                            print(SetupFlow.capture(w, to: "\(dir)/setup-\(String(format: "%02d", i))-models-downloading.png") ? "shot extra" : "shot FAILED")
                            exit(0) } }
                        return
                    }
                    guard i < model.steps.count else { exit(0) }
                    model.goto(i)
                    if model.step.id == "screen" { model.markOpenedSettingsForDemo() }
                    if model.step.id == "test" { SetupModelStatus.shared.finish() }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                        MainActor.assumeIsolated {
                            let path = "\(dir)/setup-\(String(format: "%02d", i))-\(model.step.id).png"
                            print(SetupFlow.capture(w, to: path) ? "shot \(path)" : "shot FAILED \(path)")
                            i += 1; nextShot()
                        }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { MainActor.assumeIsolated { nextShot() } }
            }
        }
        app.run()
        exit(0)
    }
}

extension SetupFlowModel {
    /// Demo only: pretend the Settings pane was opened for the current step so the restart hint renders.
    func markOpenedSettingsForDemo() { openPane(.screenRecording); refresh() }
}
