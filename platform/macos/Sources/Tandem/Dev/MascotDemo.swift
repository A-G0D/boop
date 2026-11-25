import AppKit
import SwiftUI

/// `Tandem --no-audio --mascot-demo [all|0|1|2|3|live|idle|speak|icon]`: a small glass panel near the top centre that steps
/// through mascot moods (captions go to stdout only, as `MASCOTDEMO <epoch> <name>`), then exits. Never longer than 25 s.
///   all (default): every mood for 0.6 s.  0...3: a quarter of the moods, 1.4 s each.  live: a scripted conversation through
///   a private AppState (automatic beats + model cues).  idle / speak: 12 s of one state, for CPU measurement.  icon: VoiceIcon modes.
/// The panel is 520 x 200 pt at the top centre, 40 pt below the top edge.
@MainActor
enum MascotDemo {
    static let panelSize = CGSize(width: 520, height: 200)
    private static var panel: NSPanel?

    final class Model: ObservableObject {
        @Published var mood: MascotMood = .sleepy
        @Published var mic: Float = 0
        @Published var voice: Float = 0
        @Published var icon: VoiceIconMode = .idle
        @Published var live: AppState?
    }

    static func start(_ args: [String]) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 24.5) { exit(0) }   // watchdog
        let i = args.firstIndex(of: "--mascot-demo") ?? 0
        let mode = i + 1 < args.count && !args[i + 1].hasPrefix("--") ? args[i + 1] : "all"
        let model = Model()
        show(model)
        Task { await run(mode, model); try? await Task.sleep(nanoseconds: 600_000_000); panel?.orderOut(nil); exit(0) }
    }

    private static func show(_ model: Model) {
        let screen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens[0]   // the primary display (screencapture's origin)
        let f = screen.frame
        let rect = NSRect(x: f.midX - panelSize.width / 2, y: f.maxY - 40 - panelSize.height, width: panelSize.width, height: panelSize.height)
        let p = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .statusBar
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .stationary]
        p.contentView = NSHostingView(rootView: DemoView(model: model))
        p.orderFrontRegardless()
        panel = p
    }

    private struct DemoView: View {
        @ObservedObject var model: Model
        var body: some View {
            HStack(spacing: 36) {
                big.frame(width: 120, height: 120)
                small.frame(width: 46, height: 46)
                VoiceIcon(mode: model.icon, level: model.mic, speakLevel: model.voice, size: 28)
            }
            .frame(width: 520, height: 200)
            .background(RoundedRectangle(cornerRadius: 32, style: .continuous).fill(Color(white: 0.11)))
            .environment(\.colorScheme, .dark)
        }
        @ViewBuilder private var big: some View {
            if let s = model.live { Mascot(state: s) } else { Mascot(mood: model.mood, level: model.mic, speakLevel: model.voice) }
        }
        @ViewBuilder private var small: some View {
            if let s = model.live { Mascot(state: s) } else { Mascot(mood: model.mood, level: model.mic, speakLevel: model.voice) }
        }
    }

    private static func log(_ s: String) {
        print(String(format: "MASCOTDEMO %.3f ", Date().timeIntervalSince1970) + s)
        fflush(stdout)
    }

    private static func iconMode(for m: MascotMood) -> VoiceIconMode {
        switch m {
        case .listening, .hearing, .interrupted: return .listening
        case .thinking, .working, .searching, .reading, .typing, .impatient: return .thinking
        case .speaking: return .speaking
        default: return .idle
        }
    }

    /// Plays one mood for `seconds`, feeding speech-like levels when the mood listens or speaks.
    private static func play(_ m: MascotMood, _ seconds: Double, _ model: Model) async {
        model.mood = m
        model.icon = iconMode(for: m)
        log(m.rawValue)
        let t0 = Date()
        while Date().timeIntervalSince(t0) < seconds {
            let t = Date().timeIntervalSince(t0)
            let speech = Float(max(0, 0.45 + 0.4 * sin(t * 7.3) * sin(t * 2.1 + 1) + Double.random(in: -0.08...0.08)))
            switch m {
            case .listening: model.mic = Float(0.08 + 0.1 * max(0, sin(t * 3))); model.voice = 0
            case .hearing, .interrupted: model.mic = speech; model.voice = 0
            case .speaking: model.voice = speech; model.mic = 0
            default: model.mic = 0; model.voice = 0
            }
            try? await Task.sleep(nanoseconds: 33_000_000)
        }
    }

    private static func run(_ mode: String, _ model: Model) async {
        try? await Task.sleep(nanoseconds: 500_000_000)
        let moods = MascotMood.allCases
        switch mode {
        case "0", "1", "2", "3":
            let g = Int(mode)!
            let per = (moods.count + 3) / 4
            for m in moods.dropFirst(g * per).prefix(per) { await play(m, 1.4, model) }
        case "idle":
            await play(.sleepy, 6, model); await play(.awake, 6, model)
        case "speak":
            await play(.speaking, 12, model)
        case "icon":
            for (m, mood) in [(VoiceIconMode.idle, MascotMood.awake), (.listening, .hearing), (.thinking, .thinking), (.speaking, .speaking), (.idle, .awake)] {
                await play(mood, 2.2, model); model.icon = m
            }
        case "live":
            await live(model)
        default:
            for m in moods { await play(m, 0.6, model) }
        }
        log("end")
    }

    /// A scripted turn through a private AppState: the same path the app uses (director, beats, cues).
    private static func live(_ model: Model) async {
        let s = AppState()
        s.chat.persist = false
        model.live = s
        func step(_ name: String, _ seconds: Double, mic: Bool = false, voice: Bool = false) async {
            log(name)
            let t0 = Date()
            while Date().timeIntervalSince(t0) < seconds {
                let t = Date().timeIntervalSince(t0)
                let speech = Float(max(0, 0.45 + 0.4 * sin(t * 7.3) * sin(t * 2.1 + 1) + Double.random(in: -0.08...0.08)))
                s.level = mic ? speech : 0.02
                s.speakLevel = voice ? speech : 0
                model.mic = s.level; model.voice = s.speakLevel
                try? await Task.sleep(nanoseconds: 33_000_000)
            }
        }
        model.icon = .idle
        await step("hidden-sleeping", 1.2)
        s.phase = .listening; model.icon = .listening
        await step("wake-beat", 1.1)
        s.transcript = "what did we decide about"
        await step("hearing", 1.5, mic: true)
        s.phase = .thinking; s.activity = "Thinking"; model.icon = .thinking
        await step("user-finished-nod-then-thinking", 1.3)
        s.activity = "Searching the graph"
        await step("searching", 1.4)
        s.activity = "Reading notes.md"
        await step("reading", 1.1)
        s.activity = ""
        await step("tool-success-hop", 0.9)
        s.phase = .replying; s.speaking = true; model.icon = .speaking
        await step("speaking", 2.0, voice: true)
        s.speaking = false; model.icon = .idle
        await step("reply-finished-proud", 1.3)
        s.cue(named: "cheer"); await step("cue cheer", 1.5)
        s.cue(named: "hmm"); await step("cue hmm", 1.2)
        s.cue(named: "oops"); await step("cue oops", 1.4)
        s.cue(named: "no-such-cue"); await step("cue unknown (ignored)", 0.4)
        s.unheardNote = "the rest"
        await step("barge-in", 1.3)
        s.unheardNote = nil
        s.phase = .thinking; s.activity = "Search failed"
        await step("failure-shrug-sad", 1.9)
    }
}
