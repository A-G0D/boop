import Foundation

/// Which model answers: "deepseek" (default), "haiku", or "local" (opt-in: a server on this Mac that speaks the Anthropic Messages API).
/// Set from the menu (UserDefaults `leadEngine`) or forced for one run with TANDEM_LEAD=local.
///
/// Local means no cloud model at all: every child process gets TANDEM_LEAD=local, under which agent/lead.sh, delegate.sh and the Python
/// helpers refuse cloud endpoints and keys. Nothing falls back: if the local server is down the turn fails and says so.
enum LeadEngine {
    static let local = "local"
    /// The launch environment, read once before `applyEnvironment` changes it.
    static let forcedLocal = ProcessInfo.processInfo.environment["TANDEM_LEAD"] == local
    static var current: String { forcedLocal ? local : UserDefaults.standard.string(forKey: "leadEngine") ?? "deepseek" }
    static var isLocal: Bool { current == local }

    /// Puts the choice where every helper process inherits it. Call at launch and after the menu changes it.
    static func applyEnvironment() {
        if isLocal { setenv("TANDEM_LEAD", local, 1) } else { unsetenv("TANDEM_LEAD") }
    }

    /// What the user hears when a turn could not be answered.
    static var unreachable: String {
        isLocal ? "My local model isn't answering. Check that its server is running and that BOOP_LOCAL_MODEL is set. I didn't use a cloud model."
                : "I couldn't reach my agent just now."
    }

    /// Claude Code's own web tools call Anthropic's servers, so they are off in local mode.
    static let cloudTools: Set<Substring> = ["WebSearch", "WebFetch"]
    static func withoutCloudTools(_ list: String) -> String {
        isLocal ? list.split(separator: ",").filter { !cloudTools.contains($0) }.joined(separator: ",") : list
    }
}
