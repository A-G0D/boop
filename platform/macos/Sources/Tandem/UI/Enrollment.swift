import SwiftUI
import AppKit
import SpeechWakeWord

/// Guides the user through recording many variations of the wake phrase, then calibrates to them.
@MainActor
final class EnrollmentController: ObservableObject {
    enum Stage: Equatable { case intro, recording, negatives, tuning(String), result, failed(String) }

    static let totalTakes = 20
    static let totalNegatives = 3
    static let takeSeconds = 2.8
    static let negativeSeconds = 16.0

    static let hints: [String] = [
        "Normal voice",
        "Quietly",
        "A little louder",
        "Quickly",
        "Slowly, drawn out",
        "Just woke up",
        "Casual, almost mumbled",
        "Excited",
        "Flat and tired",
        "Arm's length from the Mac",
        "Leaning back in your chair",
        "Close to the mic",
        "Smiling",
        "Like calling across the room",
        "Whispered",
        "Followed by a question: \u{201C}hey tandem, what\u{2019}s on my calendar?\u{201D}",
        "Followed by a task: \u{201C}hey tandem, check the build\u{201D}",
        "Rushed, mid-sentence",
        "Clear and crisp",
        "Your everyday way",
    ]
    static let negativePrompts: [String] = [
        "Say a few short sentences, with a pause between each:\n\u{201C}Hey there, how is your day going.\u{201D}  \u{201C}Can you check the build.\u{201D}  \u{201C}The tandem bike rental opens at nine.\u{201D}",
        "Keep going, anything you like:\n\u{201C}Okay, let\u{2019}s grab lunch.\u{201D}  \u{201C}Hey Siri, what time is it.\u{201D}  \u{201C}Pass me the computer charger.\u{201D}",
        "One more round, your normal voice:\n\u{201C}I need to finish this report.\u{201D}  \u{201C}Hey, did you see that.\u{201D}  \u{201C}Remind me to call later.\u{201D}",
    ]

    @Published var stage: Stage = .intro
    @Published var completed = 0
    @Published var capturing = false
    @Published var prompt = ""
    @Published var note = ""
    @Published var level: Float = 0
    @Published var report: TuneReport?

    var onClose: (() -> Void)?
    var setEnrolling: ((Bool) -> Void)?
    var engine: WakeEngine?

    private var buffer: [Float] = []
    private var takes: [[Float]] = []
    private var negatives: [[Float]] = []
    private var task: Task<Void, Never>?
    @Published var levelTip = ""

    func ingest(_ samples: [Float], level: Float) {
        self.level = level
        if capturing { buffer.append(contentsOf: samples) }
    }

    func start() {
        guard task == nil else { return }
        takes.removeAll(); negatives.removeAll(); completed = 0
        setEnrolling?(true)
        task = Task { [weak self] in await self?.run() }
    }

    func cancel() {
        task?.cancel(); task = nil
        capturing = false
        setEnrolling?(false)
        onClose?()
    }

    private func capture(seconds: Double) async -> [Float] {
        buffer.removeAll(keepingCapacity: true)
        capturing = true
        NSSound(named: "Tink")?.play()
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        capturing = false
        return buffer
    }

    private static func peakRMS(_ x: [Float]) -> Float {
        let win = 1600
        var peak: Float = 0
        var i = 0
        while i + win <= x.count {
            var s: Float = 0
            for v in x[i..<i + win] { s += v * v }
            peak = max(peak, sqrt(s / Float(win)))
            i += win / 2
        }
        return peak
    }

    /// Re-enrolling replaces the take files, so the previous set is copied aside first (original recordings are never lost).
    private static func archiveCurrentTakes() {
        let fm = FileManager.default
        let files = ((try? fm.contentsOfDirectory(atPath: Paths.takes.path)) ?? []).filter { $0.hasPrefix("take-") && $0.hasSuffix(".wav") }
        guard !files.isEmpty else { return }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let dir = Paths.support.appendingPathComponent("takes-archive/\(stamp)", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for f in files { try? fm.copyItem(at: Paths.takes.appendingPathComponent(f), to: dir.appendingPathComponent(f)) }
        if fm.fileExists(atPath: Paths.profile.path) { try? fm.copyItem(at: Paths.profile, to: dir.appendingPathComponent("profile.json")) }
    }

    private func run() async {
        Self.archiveCurrentTakes()
        stage = .recording
        var index = 0
        while index < Self.totalTakes {
            if Task.isCancelled { return }
            prompt = Self.hints[index]
            note = ""
            try? await Task.sleep(nanoseconds: 700_000_000)
            let audio = await capture(seconds: Self.takeSeconds)
            if Task.isCancelled { return }
            if Self.peakRMS(audio) < 0.012 {
                note = "I barely heard that. Try again, a little closer."
                try? await Task.sleep(nanoseconds: 900_000_000)
                continue
            }
            takes.append(audio)
            WavFile.write(audio, to: Paths.takes.appendingPathComponent(String(format: "take-%02d.wav", index + 1)))
            index += 1
            completed = index
        }

        stage = .negatives
        completed = 0
        var n = 0
        while n < Self.totalNegatives {
            if Task.isCancelled { return }
            prompt = Self.negativePrompts[n]
            note = ""
            try? await Task.sleep(nanoseconds: 900_000_000)
            let audio = await capture(seconds: Self.negativeSeconds)
            if Task.isCancelled { return }
            if Self.peakRMS(audio) < 0.012 {
                note = "I barely heard that. Try again."
                try? await Task.sleep(nanoseconds: 800_000_000)
                continue
            }
            negatives.append(audio)
            WavFile.write(audio, to: Paths.takes.appendingPathComponent(String(format: "negative-%02d.wav", n + 1)))
            n += 1
            completed = n
        }

        stage = .tuning("Getting started")
        guard let vad = engine?.vad, let detector = engine?.detector, let speaker = engine?.speaker else {
            stage = .failed("The speech models are not loaded yet.")
            return
        }
        let peaks = takes.map { Self.peakRMS($0) }.sorted()
        if let median = peaks.isEmpty ? nil : peaks[peaks.count / 2], median < 0.04 {
            levelTip = "Your microphone is quiet (typical level \(String(format: "%.3f", median))). Raising the input volume in System Settings, Sound, Input will help."
        } else { levelTip = "" }
        let takesCopy = takes, negCopy = negatives
        let result: Result<TuneReport, Error> = await Task.detached(priority: .userInitiated) { [weak self] in
            guard let report = EnrollmentTuner.tune(
                takes: takesCopy, negatives: negCopy, vad: vad, detector: detector,
                speaker: speaker,
                phrase: WakeEngine.defaultPhrase,
                progress: { msg in Task { @MainActor in self?.stage = .tuning(msg) } })
            else { return .failure(NSError(domain: "Tandem", code: 3, userInfo: [NSLocalizedDescriptionKey: "Not enough clear takes to learn from. Try again a little closer to the Mac."])) }
            return .success(report)
        }.value

        switch result {
        case .success(let r):
            do { try r.profile.save() } catch { stage = .failed("Could not save your profile: \(error.localizedDescription)"); return }
            engine?.apply(profile: r.profile)
            report = r
            stage = .result
        case .failure(let e):
            stage = .failed(e.localizedDescription)
        }
        setEnrolling?(false)
        task = nil
    }

    func finish() {
        setEnrolling?(false)
        onClose?()
    }
}

struct EnrollmentView: View {
    @ObservedObject var model: EnrollmentController

    private var mood: MascotMood {
        switch model.stage {
        case .intro: return .awake
        case .recording, .negatives: return model.capturing ? .listening : .awake
        case .tuning: return .thinking
        case .result:
            if let r = model.report, r.profile.detectedTakes == r.profile.takeCount, r.falseTriggers == 0 { return .happy }
            return .awake
        case .failed: return .confused
        }
    }

    var body: some View {
        VStack(spacing: 18) {
            Mascot(mood: mood, level: model.level)
                .frame(width: 104, height: 104)
                .padding(.top, 26)

            switch model.stage {
            case .intro: intro
            case .recording: recording(title: "Say \u{201C}hey tandem\u{201D}", total: EnrollmentController.totalTakes)
            case .negatives: recording(title: "Now just talk", total: EnrollmentController.totalNegatives)
            case .tuning(let msg): tuning(msg)
            case .result: result
            case .failed(let msg): failed(msg)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 28)
        .padding(.bottom, 24)
        .frame(width: 420, height: 470)
        .environment(\.colorScheme, .dark)
        .tandemGlass(cornerRadius: 22)
    }

    private var intro: some View {
        VStack(spacing: 14) {
            Text("Teach Tandem your voice")
                .font(Theme.ui(18, .medium)).foregroundStyle(Theme.fg1)
            Text("You will say \u{201C}hey tandem\u{201D} 20 times in different ways, then a few normal sentences. Tandem learns how it hears you say it and what your voice sounds like, so it only answers to you.")
                .font(Theme.ui(13)).foregroundStyle(Theme.fg3)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            Text("Everything stays on this Mac. It takes about two minutes.")
                .font(Theme.ui(12)).foregroundStyle(Theme.fg4)
            Spacer().frame(height: 6)
            HStack(spacing: 10) {
                Button("Not now") { model.cancel() }.buttonStyle(GhostButton())
                Button("Start") { model.start() }.buttonStyle(PrimaryButton())
            }
        }
    }

    private func recording(title: String, total: Int) -> some View {
        VStack(spacing: 14) {
            Text(title).font(Theme.ui(18, .medium)).foregroundStyle(Theme.fg1)
            Text(model.prompt)
                .font(Theme.ui(14)).foregroundStyle(model.capturing ? Theme.fg1 : Theme.fg3)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 40)
            LevelBar(level: model.level, active: model.capturing)
                .frame(height: 4).padding(.horizontal, 30)
            Text(model.note.isEmpty ? (model.capturing ? "Listening" : "Get ready") : model.note)
                .font(Theme.ui(12)).foregroundStyle(Theme.fg4)
            Dots(done: model.completed, total: total)
            Text("\(model.completed) of \(total)").font(Theme.ui(12)).foregroundStyle(Theme.fg4)
            Button("Cancel") { model.cancel() }.buttonStyle(GhostButton())
        }
    }

    private func tuning(_ msg: String) -> some View {
        VStack(spacing: 12) {
            Text("Tuning to your voice").font(Theme.ui(18, .medium)).foregroundStyle(Theme.fg1)
            Text(msg).font(Theme.ui(13)).foregroundStyle(Theme.fg3)
            ProgressView().controlSize(.small).padding(.top, 6)
        }
    }

    private var result: some View {
        let r = model.report
        let own = r?.profile.detectedTakes ?? 0
        let held = r?.profile.heldOutDetected ?? 0
        let total = r?.profile.takeCount ?? 0
        let falses = r?.falseTriggers ?? 0
        return VStack(spacing: 12) {
            Text(own == total ? "Tandem knows your voice" : "Mostly there")
                .font(Theme.ui(18, .medium)).foregroundStyle(Theme.fg1)
            Text("It recognised \(own) of \(total) of your takes. Checking each take against only the other \(max(0, total - 1)), it still caught \(held) of \(total). \(falses) false triggers on your normal speech.")
                .font(Theme.ui(13)).foregroundStyle(Theme.fg3)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            if !model.levelTip.isEmpty {
                Text(model.levelTip).font(Theme.ui(12)).foregroundStyle(Theme.fg4)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
            Spacer().frame(height: 6)
            HStack(spacing: 10) {
                Button("Redo") { model.start() }.buttonStyle(GhostButton())
                Button("Done") { model.finish() }.buttonStyle(PrimaryButton())
            }
        }
    }

    private func failed(_ msg: String) -> some View {
        VStack(spacing: 12) {
            Text("That did not work").font(Theme.ui(18, .medium)).foregroundStyle(Theme.fg1)
            Text(msg).font(Theme.ui(13)).foregroundStyle(Theme.fg3).multilineTextAlignment(.center)
            Button("Close") { model.cancel() }.buttonStyle(PrimaryButton())
        }
    }
}

struct LevelBar: View {
    var level: Float
    var active: Bool
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.fill3)
                Capsule().fill(Theme.fg1.opacity(active ? 0.9 : 0.25))
                    .frame(width: max(4, g.size.width * CGFloat(min(1, level * 7))))
                    .animation(.easeOut(duration: 0.08), value: level)
            }
        }
    }
}

struct Dots: View {
    var done: Int
    var total: Int
    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<total, id: \.self) { i in
                Capsule().fill(i < done ? Theme.fg1 : Theme.fill3)
                    .frame(width: 8, height: 4)
            }
        }
        .animation(.easeOut(duration: 0.2), value: done)
    }
}

struct PrimaryButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.ui(13, .medium)).foregroundStyle(Theme.sendFg)
            .padding(.horizontal, 18).padding(.vertical, 8)
            .background(Capsule().fill(Theme.send.opacity(configuration.isPressed ? 0.8 : 1)))
    }
}

struct GhostButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.ui(13)).foregroundStyle(Theme.fg2)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(Capsule().strokeBorder(Theme.lineStrong, lineWidth: 1))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

@MainActor
final class EnrollmentWindowController {
    private var window: NSWindow?
    let model = EnrollmentController()

    func show() {
        if window == nil {
            let w = KeyableWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 470),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.hasShadow = true
            w.isMovableByWindowBackground = true
            w.level = .floating
            w.contentView = NSHostingView(rootView: EnrollmentView(model: model))
            w.center()
            window = w
            model.onClose = { [weak self] in self?.window?.orderOut(nil) }
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

final class KeyableWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
