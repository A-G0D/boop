import AppKit
import ApplicationServices
import AVFoundation
import Contacts
import CoreGraphics
import EventKit
import Security
import ServiceManagement
import UserNotifications

// Setup flow, part 1: what Boop may need from macOS, how each permission is READ (never prompts), how each is REQUESTED
// (explicit user action only), and where it deep-links. Behind TANDEM_SETUP=1; see docs/SETUP_STUDY.md.

/// Apps Boop may script with Apple Events (one Automation grant per target app).
enum AutomationTarget: String, CaseIterable, Hashable {
    case messages = "com.apple.MobileSMS"
    case mail = "com.apple.mail"
    case notes = "com.apple.Notes"
    case calendar = "com.apple.iCal"
    case finder = "com.apple.finder"
    case safari = "com.apple.Safari"

    var title: String {
        switch self {
        case .messages: return "Messages"
        case .mail: return "Mail"
        case .notes: return "Notes"
        case .calendar: return "Calendar"
        case .finder: return "Finder"
        case .safari: return "Safari"
        }
    }
}

enum PermissionKind: Hashable {
    case microphone, accessibility, screenRecording
    case contacts, calendar, reminders
    case automation(AutomationTarget)
    case fullDisk, notifications, loginItem
    case apiKey

    var title: String {
        switch self {
        case .microphone: return "Microphone"
        case .accessibility: return "Accessibility"
        case .screenRecording: return "Screen Recording"
        case .contacts: return "Contacts"
        case .calendar: return "Calendar"
        case .reminders: return "Reminders"
        case .automation(let t): return t.title
        case .fullDisk: return "Files and folders"
        case .notifications: return "Notifications"
        case .loginItem: return "Open at login"
        case .apiKey: return "DeepSeek key"
        }
    }
}

enum PermState: Equatable {
    case granted
    case notDetermined          // never asked: a request will show the system prompt
    case denied                 // asked and refused (or revoked): only System Settings can change it
    case restricted             // blocked by policy
    case stale                  // Screen Recording: toggle may be on for an earlier build (code signature changed)
    case unavailable            // cannot be checked right now (target app not running, no bundle)
    var isGranted: Bool { self == .granted }
}

/// System Settings deep links (Privacy & Security panes use the anchor form; Notifications and Login Items have their own extensions).
enum SetupPane {
    static func url(for kind: PermissionKind) -> URL? {
        let privacy = "x-apple.systempreferences:com.apple.preference.security?"
        switch kind {
        case .microphone: return URL(string: privacy + "Privacy_Microphone")
        case .accessibility: return URL(string: privacy + "Privacy_Accessibility")
        case .screenRecording: return URL(string: privacy + "Privacy_ScreenCapture")
        case .contacts: return URL(string: privacy + "Privacy_Contacts")
        case .calendar: return URL(string: privacy + "Privacy_Calendars")
        case .reminders: return URL(string: privacy + "Privacy_Reminders")
        case .automation: return URL(string: privacy + "Privacy_Automation")
        case .fullDisk: return URL(string: privacy + "Privacy_AllFiles")
        case .notifications: return URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
        case .loginItem: return URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")
        case .apiKey: return nil
        }
    }
}

/// Tiny string store (UserDefaults in the app, memory in tests).
protocol SetupKV: AnyObject {
    func string(_ key: String) -> String?
    func set(_ value: String?, _ key: String)
}
final class DefaultsKV: SetupKV {
    func string(_ key: String) -> String? { UserDefaults.standard.string(forKey: key) }
    func set(_ value: String?, _ key: String) { UserDefaults.standard.set(value, forKey: key) }
}
final class MemoryKV: SetupKV {
    var values: [String: String] = [:]
    func string(_ key: String) -> String? { values[key] }
    func set(_ value: String?, _ key: String) { values[key] = value }
}

/// Everything the checker reads. Every member must be side-effect free (no prompt, no window).
protocol PermissionSystem {
    func microphone() -> PermState
    func accessibility() -> Bool
    func screenPreflight() -> Bool
    func signature() -> String?
    func contacts() -> PermState
    func calendar() -> PermState
    func reminders() -> PermState
    func automation(_ target: AutomationTarget) -> PermState
    func fullDisk() -> Bool
    func notifications() -> PermState
    func loginItem() -> PermState
    func hasAPIKey() -> Bool
    /// Starts an async refresh of values that have no synchronous read (notifications). Never prompts.
    func warm()
}

/// Reads live status and derives the Screen Recording "stale" state. All reads are non-prompting.
final class PermissionsChecker {
    let system: PermissionSystem
    private let kv: SetupKV
    private static let lastSigKey = "tandem.setup.sr.lastGrantedSignature"
    private static let promptedKey = "tandem.setup.sr.prompted"

    init(system: PermissionSystem, kv: SetupKV) { self.system = system; self.kv = kv }

    func state(_ kind: PermissionKind) -> PermState {
        switch kind {
        case .microphone: return system.microphone()
        case .accessibility: return system.accessibility() ? .granted : .notDetermined
        case .screenRecording: return screenRecording()
        case .contacts: return system.contacts()
        case .calendar: return system.calendar()
        case .reminders: return system.reminders()
        case .automation(let t): return system.automation(t)
        case .fullDisk: return system.fullDisk() ? .granted : .notDetermined
        case .notifications: return system.notifications()
        case .loginItem: return system.loginItem()
        case .apiKey: return system.hasAPIKey() ? .granted : .notDetermined
        }
    }

    func snapshot(_ kinds: [PermissionKind]) -> [PermissionKind: PermState] {
        var out: [PermissionKind: PermState] = [:]
        for k in kinds { out[k] = state(k) }
        return out
    }

    /// Granted if preflight says so (and remember which signature held it). Otherwise: held before under another signature
    /// means the System Settings toggle belongs to an older build (stale); same signature means revoked; never asked means notDetermined.
    func screenRecording() -> PermState {
        let sig = system.signature()
        if system.screenPreflight() {
            if let sig, kv.string(Self.lastSigKey) != sig { kv.set(sig, Self.lastSigKey) }
            return .granted
        }
        if let last = kv.string(Self.lastSigKey) { return last == sig ? .denied : .stale }
        return kv.string(Self.promptedKey) == "1" ? .denied : .notDetermined
    }

    func notePromptedScreenRecording() { kv.set("1", Self.promptedKey) }
}

/// Everything that may show a system prompt or open System Settings. Called only from a button the user pressed.
protocol PermissionRequester {
    func requestMicrophone() async -> Bool
    func promptAccessibility()
    func requestContacts() async -> Bool
    func requestCalendar() async -> Bool
    func requestReminders() async -> Bool
    func requestAutomation(_ target: AutomationTarget) async -> PermState
    func requestNotifications() async -> Bool
    func setLoginItem(_ on: Bool) -> String?
    func promptScreenRecording()
    func open(_ url: URL)
}

// MARK: - Live implementations

struct LivePermissionSystem: PermissionSystem {
    func microphone() -> PermState {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .notDetermined: return .notDetermined
        case .restricted: return .restricted
        default: return .denied
        }
    }
    func accessibility() -> Bool { AXIsProcessTrusted() }
    func screenPreflight() -> Bool { CGPreflightScreenCaptureAccess() }

    /// cdhash of the running binary: ad-hoc builds get a new one on every rebuild, which is what orphans the Screen Recording grant.
    func signature() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var info: CFDictionary?
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any], let unique = dict[kSecCodeInfoUnique as String] as? Data else { return nil }
        return unique.map { String(format: "%02x", $0) }.joined()
    }

    func contacts() -> PermState {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized: return .granted
        case .notDetermined: return .notDetermined
        case .restricted: return .restricted
        case .denied: return .denied
        default: return .granted          // .limited
        }
    }
    func calendar() -> PermState { Self.ek(EKEventStore.authorizationStatus(for: .event)) }
    func reminders() -> PermState { Self.ek(EKEventStore.authorizationStatus(for: .reminder)) }
    private static func ek(_ s: EKAuthorizationStatus) -> PermState {
        switch s {
        case .fullAccess: return .granted
        case .notDetermined: return .notDetermined
        case .restricted: return .restricted
        default: return .denied           // denied, or write-only (not enough to read)
        }
    }

    /// `AEDeterminePermissionToAutomateTarget` with askUserIfNeeded = false never prompts. The target must be running to be checked.
    func automation(_ target: AutomationTarget) -> PermState {
        var desc = AEAddressDesc()
        let id = target.rawValue
        guard id.withCString({ AECreateDesc(typeApplicationBundleID, $0, id.utf8.count, &desc) }) == noErr else { return .unavailable }
        defer { AEDisposeDesc(&desc) }
        switch AEDeterminePermissionToAutomateTarget(&desc, typeWildCard, typeWildCard, false) {
        case noErr: return .granted
        case OSStatus(errAEEventNotPermitted): return .denied
        case OSStatus(errAEEventWouldRequireUserConsent): return .notDetermined
        default: return .unavailable
        }
    }

    /// Full Disk Access has no API and never prompts. Listing a directory it gates succeeds only when granted.
    func fullDisk() -> Bool {
        let home = NSHomeDirectory()
        return ["Library/Safari", "Library/Mail", "Library/Messages", "Library/Cookies"].contains {
            (try? FileManager.default.contentsOfDirectory(atPath: (home as NSString).appendingPathComponent($0))) != nil
        }
    }

    func notifications() -> PermState { LiveNotificationCache.shared.state }
    func warm() { LiveNotificationCache.shared.refresh() }

    func loginItem() -> PermState {
        switch SMAppService.mainApp.status {
        case .enabled: return .granted
        case .requiresApproval: return .denied
        case .notRegistered: return .notDetermined
        default: return .unavailable
        }
    }
    func hasAPIKey() -> Bool { SetupKeychain.live.exists() }
}

/// UNUserNotificationCenter throws unless the process is a real app bundle, so it is only touched then.
final class LiveNotificationCache: @unchecked Sendable {
    static let shared = LiveNotificationCache()
    private let lock = NSLock()
    private var cached: PermState = .unavailable
    var state: PermState { lock.withLock { cached } }
    static var isBundled: Bool { Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil }
    func refresh() {
        guard Self.isBundled else { return }
        UNUserNotificationCenter.current().getNotificationSettings { s in
            let v: PermState
            switch s.authorizationStatus {
            case .authorized, .provisional, .ephemeral: v = .granted
            case .notDetermined: v = .notDetermined
            default: v = .denied
            }
            self.lock.withLock { self.cached = v }
        }
    }
}

struct LivePermissionRequester: PermissionRequester {
    func requestMicrophone() async -> Bool { await AVCaptureDevice.requestAccess(for: .audio) }
    func promptAccessibility() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }
    func requestContacts() async -> Bool { (try? await CNContactStore().requestAccess(for: .contacts)) ?? false }
    func requestCalendar() async -> Bool { (try? await EKEventStore().requestFullAccessToEvents()) ?? false }
    func requestReminders() async -> Bool { (try? await EKEventStore().requestFullAccessToReminders()) ?? false }
    func requestAutomation(_ target: AutomationTarget) async -> PermState {
        await Task.detached { () -> PermState in      // blocks while the system dialog is up
            var desc = AEAddressDesc()
            let id = target.rawValue
            guard id.withCString({ AECreateDesc(typeApplicationBundleID, $0, id.utf8.count, &desc) }) == noErr else { return .unavailable }
            defer { AEDisposeDesc(&desc) }
            switch AEDeterminePermissionToAutomateTarget(&desc, typeWildCard, typeWildCard, true) {
            case noErr: return .granted
            case OSStatus(errAEEventNotPermitted): return .denied
            default: return .unavailable
            }
        }.value
    }
    func requestNotifications() async -> Bool {
        guard LiveNotificationCache.isBundled else { return false }
        return (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }
    func setLoginItem(_ on: Bool) -> String? { LoginItem.set(on) }
    func promptScreenRecording() { _ = CGRequestScreenCaptureAccess() }
    func open(_ url: URL) { NSWorkspace.shared.open(url) }
}

// MARK: - Keychain (DeepSeek key)

protocol SecretStore {
    func exists() -> Bool
    func save(_ secret: String) -> Bool
    func read() -> String?
    func delete()
}

/// Generic-password item in the login keychain. `exists()` asks for attributes only, so it never needs the secret and never prompts.
struct SetupKeychain: SecretStore {
    static let live = SetupKeychain(service: "com.abhay.tandem", account: "deepseek-api-key")
    let service: String
    let account: String
    private var base: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }
    func exists() -> Bool {
        var q = base; q[kSecReturnAttributes as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }
    func save(_ secret: String) -> Bool {
        delete()
        var q = base
        q[kSecValueData as String] = Data(secret.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
    func read() -> String? {
        var q = base; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    func delete() { SecItemDelete(base as CFDictionary) }
}

enum DeepSeekKey {
    /// Cheap shape check before anything is stored or sent: `sk-` prefix, no whitespace, plausible length.
    static func clean(_ raw: String) -> String? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("sk-"), t.count >= 20, t.count <= 200, t.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }
        return t
    }
}
