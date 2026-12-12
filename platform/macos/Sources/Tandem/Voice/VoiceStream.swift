import AVFoundation

/// Tandem's voice: streams text to the local voice server and plays the audio as it arrives. Playback goes through the
/// same audio engine as the microphone, which has echo cancellation switched on, so Tandem does not hear itself.
///
/// Two kinds of server, picked by the voice id (`ttsVoice` default / TANDEM_VOICE):
///  * batch (`kokoro:*`, `qwen:*`, `clone`): voice/tts_server.py, text goes in as finished pieces (`speak`).
///  * text-streaming (`kyutai:<voice>`): voice/tts_stream_server.py (Kyutai DSM TTS in .venv-kyutai). The reply is fed as
///    it is generated (`beginStream` / `feed` / `endStream`); the model speaks before the sentence is complete, one
///    continuous utterance per answer, no seams between sentences. The server reports when each word starts (WORD
///    frames) so `heardSplit()` is exact; a jitter buffer absorbs slow frames; if the engine falls behind real time
///    (STAT realtime factor > 0.9, or no audio for 400 ms mid-utterance) the rest of the answer goes to a lazily started
///    Kokoro helper (`fallbackVoice`), logged and shown in `status`.
final class VoiceStream {
    static let python = Repo.python()
    static let server = Repo.path("voice/tts_server.py")
    static let kyPython = Repo.python(".venv-kyutai")
    static let kyServer = Repo.path("voice/tts_stream_server.py")
    /// Kokoro voice used when the streaming engine cannot keep up (low-mid male, close to Kyutai developer-1's register).
    static var fallbackVoice: String { ProcessInfo.processInfo.environment["TANDEM_KY_FALLBACK_VOICE"] ?? "kokoro:am_michael" }

    /// Kyutai voices offered in the menu: (title, id).
    static let kyutaiVoices: [(String, String)] = [
        ("Kyutai (streaming)", "kyutai:developer-1"),
        ("Kyutai Alba (streaming)", "kyutai:alba"),
        ("Kyutai Narrator (streaming)", "kyutai:narrator"),
    ]

    let player = AVAudioPlayerNode()
    var format: AVAudioFormat?
    var process: Process?
    var stdin: FileHandle?
    var buffer = Data()
    let lock = NSLock()
    var pendingBuffers = 0
    var playEpoch = 0                    // bumped by cancel(): buffers stopped there report "played" late and must not count for the next speech
    var outstandingJobs = Set<UInt32>()
    var nextJob: UInt32 = 1
    var ready = false
    var attached = false
    var firstAudioMark: [UInt32: Date] = [:]
    var requestMark: [UInt32: Date] = [:]

    /// Fixed voice for this instance (the fallback helper, tests); nil = the user's saved voice.
    let voiceOverride: String?
    /// Tests: run this command instead of the real server (a fake that speaks the same protocol).
    var commandOverride: [String]?
    /// No audio hardware: playback is simulated on a clock (tests). Nothing is ever played.
    var headless = false
    var logName = "voice-server.log"

    var voiceID: String { voiceOverride ?? UserDefaults.standard.string(forKey: "ttsVoice") ?? "kokoro:af_heart" }
    /// The running (or next) server is the text-streaming one.
    var isStreamingEngine = false

    // output level (smoothed RMS of what is actually playing, tapped on the player node)
    var _level: Float = 0
    var onLevel: ((Float) -> Void)?
    /// 0..1, ~30 Hz, normal speech sits around 0.3-0.8; falls to 0 when silent. Safe to read from any thread.
    var level: Float { lock.lock(); defer { lock.unlock() }; return _level }

    // playback bookkeeping for heardSplit()
    final class QItem {
        let id: UInt32
        var text: String
        var buffers: [(start: Int64, count: Int)] = []
        var words: [(word: String, offset: Int)] = []     // streaming server: where each word starts in this job's audio
        var received = 0                                   // samples of speech received
        var handedOff: Int?                                // words from here on went to the fallback voice
        var done = false
        init(id: UInt32, text: String) { self.id = id; self.text = text }
        var total: Int { buffers.reduce(0) { $0 + $1.count } }
    }
    var queue: [QItem] = []
    var scheduledEnd: Int64 = 0
    var cancelSnapshot: (heard: String, unheard: String)?
    var renderedText: [String: String] = [:]
    var renderJobs: [UInt32: String] = [:]
    var renderedKeys = Set<String>()

    var onReady: (() -> Void)?
    var onSpeakingChanged: ((Bool) -> Void)?
    var wasSpeaking = false

    /// Everything played, kept for checking what was said and when (debug).
    var recordsPlayback = false
    var playedSamples: [Float] = []
    var sampleRate: Double = 24000

    // MARK: streaming state
    var streamJob: UInt32 = 0            // the open answer (0 = none)
    var feedHold = ""                    // trailing partial word, waits for its space
    var holdFlush: DispatchWorkItem?
    var chunking = false                 // batch engine (or fallback): fed text is cut into pieces here
    var chunker = SpeechChunker()
    var idleJobs = Set<UInt32>()         // server said IDLE: waiting for text, nothing to play
    var lastPCMAt: [UInt32: Date] = [:]
    var streamOpenedAt: Date?
    // jitter buffer
    var held: [(Data, UInt32, Bool)] = []
    var heldSamples = 0
    var holding = false
    var holdGen = 0
    var jitterMs: Double
    let jitterBaseMs: Double
    var lastUnderrunAt = Date()
    var underruns = 0
    // engine health and fallback
    var lastRTF: Double = 0
    var lastFirstAudioMs: Double = 0
    var rtfHigh = 0
    var fbActive = false                 // the rest of this answer goes to the helper
    var fbQueue: [String] = []
    var fbPumping = false
    var fbCooldownUntil = Date.distantPast
    var fbLastUse = Date.distantPast
    var fallbackCount = 0
    var helper: VoiceStream?
    let fallbackRTF: Double
    let stallMs: Double

    /// One line for the menu: engine, last first-audio time, realtime factor, fallbacks.
    var status = ""
    var onStatus: ((String) -> Void)?

    static func envD(_ k: String, _ d: Double) -> Double { Double(ProcessInfo.processInfo.environment[k] ?? "") ?? d }

    init(voiceOverride: String? = nil, jitterMs: Double? = nil) {
        self.voiceOverride = voiceOverride
        let j = jitterMs ?? (UserDefaults.standard.object(forKey: "kyJitterMs") as? Double) ?? Self.envD("TANDEM_KY_JITTER_MS", 160)
        self.jitterMs = j; self.jitterBaseMs = j
        fallbackRTF = Self.envD("TANDEM_KY_FALLBACK_RTF", 0.9)
        stallMs = Self.envD("TANDEM_KY_STALL_MS", 400)
    }

    var isSpeaking: Bool {
        lock.lock(); let own = pendingBuffers > 0 || !held.isEmpty || outstandingJobs.contains { !idleJobs.contains($0) } || !fbQueue.isEmpty
        let h = helper; lock.unlock()
        return own || (h?.isSpeaking ?? false)
    }

    /// An answer is open for feed().
    var isStreaming: Bool { lock.lock(); defer { lock.unlock() }; return streamJob != 0 || chunking }

    func attach(to engine: AVAudioEngine) {
        guard !attached else { return }
        engine.attach(player)
        attached = true
        self.engine = engine
        // the server may already have reported its sample rate before the engine existed
        if let rate = pendingRate { connect(rate: rate) }
    }
    var pendingRate: Double?
    var engine: AVAudioEngine?
    var ownsEngine = false
    var ownObserver: NSObjectProtocol?

    /// Playback on its own output-only engine. Used with headphones: sharing the microphone's engine makes
    /// CoreAudio build one combined device for input and output, and on Bluetooth that sounds thin and fuzzy.
    func attachOwnEngine() {
        guard !attached else { return }
        let e = AVAudioEngine()
        e.attach(player)
        attached = true
        ownsEngine = true
        engine = e
        ownObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: e, queue: .main) { [weak self] _ in
            guard let self, let e = self.engine else { return }
            if !e.isRunning { try? e.start() }
            if self.format != nil { self.player.play() }
        }
        EventLog.write("voice playback: own output engine")
        if let rate = pendingRate { connect(rate: rate) }
    }

    func start() {
        guard process == nil else { return }
        let voice = voiceID
        isStreamingEngine = voice.hasPrefix("kyutai:")
        let p = Process()
        if let cmd = commandOverride, let exe = cmd.first {
            p.executableURL = URL(fileURLWithPath: exe); p.arguments = Array(cmd.dropFirst())
        } else {
            p.executableURL = URL(fileURLWithPath: isStreamingEngine ? Self.kyPython : Self.python)
            p.arguments = ["-u", isStreamingEngine ? Self.kyServer : Self.server]
        }
        p.currentDirectoryURL = URL(fileURLWithPath: Repo.root)
        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        env["TANDEM_VOICE"] = voice
        env["TANDEM_TTS_SPEED"] = String(UserDefaults.standard.object(forKey: "ttsSpeed") as? Double ?? 1.25)
        // streaming engine settings (menu-free; defaults live in the server): UserDefaults key -> env
        for (k, e) in [("kyCfg", "TANDEM_KY_CFG"), ("kyTemp", "TANDEM_KY_TEMP"), ("kyPadBonus", "TANDEM_KY_PAD_BONUS"),
                       ("kyLead", "TANDEM_KY_LEAD"), ("kyQuant", "TANDEM_KY_Q"), ("kyHold", "TANDEM_KY_HOLD")] {
            if let v = UserDefaults.standard.object(forKey: k) { env[e] = "\(v)" }
        }
        p.environment = env
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        let logURL = Paths.support.appendingPathComponent(logName)
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        p.standardError = try? FileHandle(forWritingTo: logURL)
        stdin = inPipe.fileHandleForWriting
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { return }
            self?.consume(d)
        }
        p.terminationHandler = { [weak self] _ in
            guard let self else { return }
            self.ready = false
            // jobs that will never get their END must not keep "speaking" forever
            self.lock.lock(); self.outstandingJobs.removeAll(); self.streamJob = 0; self.lock.unlock()
            self.notifyIfChanged()
            EventLog.write("voice server stopped")
        }
        setStatus(isStreamingEngine ? "Streaming voice: starting" : "")
        do { try p.run(); process = p } catch { EventLog.write("voice server failed to start: \(error.localizedDescription)") }
    }

    /// Switch voices: restarts the voice server with the new one.
    func restart() {
        stopServer()
        ready = false
        if format != nil, let engine { engine.disconnectNodeOutput(player); format = nil }
        pendingRate = nil
        helper?.stopServer(); helper = nil
        lock.lock(); fbActive = false; fbQueue.removeAll(); fbCooldownUntil = .distantPast; lock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.start() }
    }

    func stopServer() {
        stdin?.closeFile()
        process?.terminate()
        process = nil
    }

    /// Queue a piece of text to be spoken, in order. (Streaming engine: one short utterance, played after any open answer.)
    @discardableResult
    func speak(_ text: String) -> UInt32 {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, ready else { return 0 }
        if isStreamingEngine, Date() < cooldown, let h = helper, h.ready { return h.speak(clean) }
        let id = register(text: clean)
        requestMark[id] = Date()
        send(["op": "speak", "id": id, "text": clean])
        notifyIfChanged()
        return id
    }


    // stored properties declared in sections that moved to extension files (extensions cannot hold them)
    var headlessT0 = Date()
    var cooldown: Date { lock.lock(); defer { lock.unlock() }; return fbCooldownUntil }
    /// Stall watchdog for the open answer: no audio for `stallMs` mid-utterance, or no first audio after 2.5 s.
    var watching = Set<UInt32>()
    var e2eRunning: Bool { engine?.isRunning == true }
    /// Tests: command for the fallback helper's server.
    var fallbackCommand: [String]?
}

extension SpeechChunker {
    /// Text held back for the next piece (not yet released).
    var pendingText: String {
        var c = self
        return c.flush() ?? ""
    }
}

extension VoiceStream {
    /// Debug view of the playback queue (text, samples received, buffer start times, finished).
    func debugQueue() -> [(text: String, samples: Int, starts: [Int64], done: Bool)] {
        lock.lock(); defer { lock.unlock() }
        return queue.map { ($0.text, $0.total, $0.buffers.map { $0.start }, $0.done) }
    }
    /// Debug: word timings of the streamed jobs (word, sample offset).
    func debugWords() -> [[(word: String, offset: Int)]] {
        lock.lock(); defer { lock.unlock() }
        return queue.map { $0.words }
    }
}
