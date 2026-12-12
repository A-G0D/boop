import SwiftUI

/// Every pose the mascot can take (poses in MascotPoses.swift, app mapping in MascotChoreography.swift).
enum MascotMood: String, CaseIterable, Equatable {
    case sleepy, waking, awake, listening, hearing, thinking, working, searching, reading, typing, speaking
    case happy, proud, celebrating, laughing, excited, love
    case curious, surprised, startled, confused, sorry, sad, shy, bored, annoyed, focused
    case nodding, shaking, shrug, wink, whisper, impatient, hush, drowsy, interrupted
}

@MainActor
final class AppState: ObservableObject {
    enum Phase: Equatable { case hidden, listening, thinking, replying, notHeard }

    @Published var phase: Phase = .hidden {
        didSet {
            if oldValue != phase {
                EventLog.write("pill: \(oldValue) -> \(phase)")
                mascotCues.phaseChanged(now: Date().timeIntervalSinceReferenceDate, toListening: phase == .listening)
            }
        }
    }
    @Published var transcript = ""
    @Published var level: Float = 0
    @Published var statusLine = "Starting"
    @Published var query = ""        // what the user said, kept on screen while the agent works
    @Published var reply = ""
    @Published var activity = ""     // what the agent is doing, e.g. "Asking DeepSeek"
    @Published var routeNote: String?   // voice router (flag voiceRouter): "Switched to X", shown in the status line until the turn ends

    // chat history
    let chat = ChatStore()
    @Published var expandedDetails = Set<UUID>()  // assistant messages whose Details are open
    @Published var showChats = false            // the pill body shows the list of chats
    var onOpenChat: ((UUID?) -> Void)?          // a row in the chat list was picked (nil = new chat)
    @Published var replyIsLive = false          // the current reply is not in the saved history yet
    var onEscape: (() -> Void)?
    @Published var expand: CGFloat = 0          // 0 = small pill, 1 = full chat history
    var expandedWanted: Bool { expand > 0.5 }
    static let chatSize = CGSize(width: 680, height: 640)          // with the chats sidebar open
    static let chatSizeNoSidebar = CGSize(width: 520, height: 640)
    /// The big view's sidebar: closed unless the user opened it last time (never opened by expanding).
    @Published var sidebarOpen: Bool = UserDefaults.standard.bool(forKey: "tandem.chatSidebarOpen") {
        didSet { UserDefaults.standard.set(sidebarOpen, forKey: "tandem.chatSidebarOpen") }
    }
    var chatBox: CGSize { sidebarOpen ? Self.chatSize : Self.chatSizeNoSidebar }
    /// The pill's message list can scroll no further down (or fits entirely): a scroll down then expands the pill.
    var innerAtBottom = true
    /// An agent turn is running (set by the controller): the pill must not be dismissed by a stray click meanwhile.
    @Published var turnRunning = false
    /// The user is talking while a turn keeps working underneath (its output is held until the words are understood).
    @Published var workHeld = false
    /// Follow-ups waiting for the running turn, oldest first.
    @Published var queued: [QueuedFollowUp] = []
    @Published var notice: String?               // one short line in the status area, until the next turn
    var onStopWork: (() -> Void)?                // the Stop control: end the voice, the running turn and the queue
    var onRemoveQueued: ((UUID) -> Void)?
    @Published var chatLayer = false             // the large chat view is drawn (open, or animating out); the pill is not drawn meanwhile
    var onExpand: (() -> Void)?                  // the pill's Expand control: open the large chat view
    var onDismissPill: (() -> Void)?             // a click outside the pill: fold it away
    var chatOpen: Bool { expand > 0.5 }

    // typed follow-ups
    @Published var typed = ""
    @Published var inputFocused = false
    @Published var pillSize = CGSize(width: 300, height: 80)
    var onSubmitTyped: ((String) -> Void)?
    var inputActive: Bool { inputFocused || !typed.isEmpty }
    @Published var typingReady = false          // the pill was opened by hand: show the box and focus it
    @Published var focusRequest = 0
    var inputVisible: Bool { present && (phase == .thinking || phase == .replying || expand > 0.5 || typingReady || islandActive) }

    // notch island (conversation view merged with the notch)
    @Published var speakLevel: Float = 0        // Tandem's output level 0..1 (voice playback RMS)
    @Published var speaking = false             // Tandem is talking right now
    @Published var islandActive = false         // a conversation has started (or history was opened): the pill rises into the notch island
    @Published var voiceOnly = false            // this turn has words that are spoken but not shown (<say>)
    @Published var hasNotes = false             // this turn has hidden notes (<hidden>)
    @Published var unheardNote: String? = nil   // the user spoke over Tandem: the part that was not heard
    var islandSize = CGSize(width: 560, height: 200)   // measured target size, used for the click-through rect
    var islandBase = 0                                 // chat.messages.count when this conversation began

    // notch pop animation
    @Published var present = false
    @Published var pop: CGFloat = 0
    var notchWidth: CGFloat = 150
    var notchHeight: CGFloat = 30
    var destTop: CGFloat = 40

    // mascot cues: temporary emotional overrides named by the model (see MascotCue.swift). Read every frame by the mascot.
    var mascotCues = MascotCueState()
    /// Play a mascot cue by name (case-insensitive, aliases ok: "cheer", "hmm", "oops"). Unknown names are ignored.
    /// `seconds` overrides the cue's default length (clamped 0.3...30). Main thread only.
    func cue(named name: String, seconds: Double? = nil) {
        guard let c = MascotCue(name: name) else { return }
        cue(c, seconds: seconds)
    }
    func cue(_ c: MascotCue, seconds: Double? = nil) {
        if mascotCues.push(c, now: Date().timeIntervalSinceReferenceDate, seconds: seconds) {
            EventLog.write("mascot cue: \(c.rawValue)\(seconds.map { String(format: " %.1fs", $0) } ?? "")")
        }
    }

    var mood: MascotMood {
        if speaking { return .speaking }
        switch phase {
        case .hidden: return .sleepy
        case .listening: return transcript.isEmpty ? .awake : .listening
        case .thinking: return .thinking
        case .replying: return .speaking
        case .notHeard: return .confused
        }
    }
}
