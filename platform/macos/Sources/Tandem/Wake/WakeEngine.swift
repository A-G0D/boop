import Foundation
import SpeechVAD
import SpeechWakeWord
import Qwen3ASR

/// Always-on wake detector with an "only my voice" gate.
final class WakeEngine {
    static let defaultPhrase = "hey tandem"

    struct Detection { let similarity: Float?; let accepted: Bool; let distance: Float; let followUp: Bool }

    var onWake: ((Detection) -> Void)?
    var onUpdate: ((Transcriber.Update) -> Void)?
    var onListenTimeout: (() -> Void)?
    /// The user started talking over Tandem (see `setBargeIn`). The interrupting utterance is then transcribed like a
    /// follow-up: `onUpdate` partials and a final arrive as usual; `onWake` is NOT fired. Called on the engine's queue.
    var onBargeIn: ((BargeInHit) -> Void)?
    /// The transcript at a short pause (~0.26 s of quiet): raw text and how finished it looks. Called on the engine's queue.
    var onPause: ((String, Turn.Assessment) -> Void)?
    /// The user started talking again after a pause (a speculative start on the pause text should be dropped).
    var onResume: (() -> Void)?
    /// false = the old fixed 0.77 s end-of-turn silence and no pause transcription (before/after measurements).
    /// Lab: replies shorter than ~1.2 s are taken in conversation mode.
    var shortFollowUps = true { didSet { queue.async { self.processor?.shortFollowUps = self.shortFollowUps } } }
    var adaptiveTurn = UserDefaults.standard.bool(forKey: "adaptiveTurn") {  // off by default: adaptive waits cut pauses of 500 ms+ (bench/, results/INDEX.md); `defaults write <app> adaptiveTurn -bool true` to opt in
         didSet { queue.async { self.processor?.adaptiveEnd = self.adaptiveTurn } } }
    /// Lab: called when the end of the turn is decided: (kind of decision, text). Engine queue.
    var traceTurn: ((String, String) -> Void)?
    let bargeDetector = BargeDetector()
    private var pauseCache: (text: String, mark: Int)?
    private var pauseInFlight: Int?          // speech mark of the transcription in flight
    private var endPending = false           // the turn ended while the pause transcription was still running
    private var bargeQuietUntil = 0
    private var session = 0
    /// Lab: called when a hit looked like a backchannel ("mm", "yeah") and was swallowed. Engine queue.
    var onBackchannel: ((String) -> Void)?
    /// false = no backchannel check (before/after measurements).
    var backchannelFilter = ProcessInfo.processInfo.environment["TANDEM_NO_BCFILTER"] == nil
    private var bargeOn = false
    /// Tests only: false makes barge-in mode ignore the wake phrase so barge-in can be measured alone.
    var wakePhraseInBarge = true { didSet { queue.async { self.processor?.wakePhraseInBarge = self.wakePhraseInBarge } } }
    /// Diagnostics: called on every voiceprint-check opportunity while barge-in is on (set `bargeDetector.config.gated = false`).
    var bargeTrace: ((BargeDetector, Int) -> Void)?
    private let asrQueue = DispatchQueue(label: "tandem.asr", qos: .userInitiated)
    private var asrBusy = false
    private var lastPartialCount = 0
    private var extendedOnce = false
    /// Sound heard after the last wake (set just before the final text or the timeout is reported).
    private(set) var lastStats = WakeProcessor.ListenStats()
    private var listeningTrusted = true
    var speakerLock = true

    private let queue = DispatchQueue(label: "tandem.wake", qos: .userInitiated)
    private(set) var vad: SileroVADModel?
    private(set) var detector: WakeWordDetector?
    private(set) var asrModel: Qwen3ASRModel?
    private var transcriber: Transcriber?
    private(set) var speaker: WeSpeakerModel?
    private var processor: WakeProcessor?
    private(set) var profile: VoiceProfile?
    private var suspended = false
    /// A wake whose voice check came out just under the bar, waiting for more audio (see stepLook).
    private var look: (hit: WakeHit, need: Float)?
    // adaptive learning (see confirmWake)
    private var lastHit: WakeHit?
    private var lastEmbedding: [Float]?
    private var missed: (audio: [Float], best: Float, at: Date)?
    private var liveCentroid: [Float]?
    private var liveEmbeddings: [String: [Float]] = [:]
    private var liveTemplateIDs: [String] = []      // parallel to the live templates appended to the bank, in order
    /// Turn off to freeze the matcher (no learning from live phrases).
    var adaptive = true

    var hasProfile: Bool { profile != nil }

    func load(progress: @escaping (String) -> Void) async throws {
        progress("Loading voice detector")
        let vad = try await SileroVADModel.fromPretrained(engine: .coreml)
        progress("Loading wake model")
        let det = try await WakeWordDetector.fromPretrained(keywords: [KeywordSpec(phrase: Self.defaultPhrase)])
        progress("Loading speech recognition")
        let asr = try await Transcriber.loadModel()
        progress("Loading voice check")
        let spk = try await WeSpeakerModel.fromPretrained(engine: .coreml)
        queue.sync {
            self.vad = vad; self.detector = det; self.asrModel = asr; self.speaker = spk
            self.transcriber = Transcriber(model: asr)
        }
        apply(profile: VoiceProfile.load())
    }

    func apply(profile: VoiceProfile?) {
        queue.sync {
            self.profile = profile
            guard let vad, let detector else { return }
            let proc = WakeProcessor(vad: vad, detector: detector, model: profile?.acoustic)
            proc.onSegmentEnd = { [weak proc] best, frames in
                // only log speech that came close, to keep the log readable
                let threshold = proc?.bank?.tuning.accept ?? 0
                if best < threshold + 0.2 { EventLog.write(String(format: "near miss: best distance %.3f (needs < %.3f), %d frames", best, threshold, frames)) }
            }
            proc.onMissedSegment = { [weak self] audio, best in
                if best < 0.75, audio.count < 7 * 16000 { self?.missed = (audio, best, Date()) }
            }
            look = nil; lastHit = nil; missed = nil; liveCentroid = nil; liveEmbeddings = [:]; liveTemplateIDs = []
            proc.wakePhraseInBarge = self.wakePhraseInBarge
            proc.adaptiveEnd = self.adaptiveTurn
            proc.shortFollowUps = self.shortFollowUps
            self.processor = proc
            if let profile { attachExtras(profile: profile, proc: proc) }
        }
    }

    func setFollowUp(_ value: Bool) {
        queue.async {
            self.processor?.followUp = value
            // an interruption may have opened a listening session a moment ago (onBargeIn is still on its way to the app): keep it
            if value, !(self.processor?.listening ?? false) { self.processor?.endSession() }
        }
    }

    /// Turn on while Tandem is speaking. Follow-up detection is off in this mode; the wake phrase still works, and
    /// sustained speech that matches the user's voiceprint (Tandem's own leaked voice does not) fires `onBargeIn`.
    /// Needs an enrolled profile; without one it does nothing. Turning it off mid-utterance is safe: a listening
    /// session already started keeps running.
    func setBargeIn(_ on: Bool) {
        queue.async {
            guard on != self.bargeOn else { return }
            self.bargeOn = on && self.profile != nil && self.speaker != nil
            self.bargeDetector.reset()
            self.bargeQuietUntil = 0
            self.processor?.bargeMode = self.bargeOn
            if !(self.processor?.listening ?? false) { self.processor?.endSession() }
        }
    }

    /// Blocks until audio fed so far has been processed (tests).
    func flush() { queue.sync {}; asrQueue.sync {}; queue.sync {} }

    func setSuspended(_ value: Bool) {
        queue.async {
            self.suspended = value
            if !value { self.processor?.endSession() }
        }
    }

    /// `continuing` (the app): a session the engine has just opened collects this audio even though the app has not switched to
    /// `feedListening` yet, so the first words of an interruption are not lost, and a session the app never takes up still ends.
    func feed(_ samples: [Float], continuing: Bool = false) {
        queue.async { [weak self] in
            guard let self, !self.suspended, let processor = self.processor else { return }
            if processor.listening {
                if continuing { self.collect(samples, processor) }
                return
            }
            let hit = processor.process(samples)
            if self.look != nil, hit == nil { self.stepLook(processor); return }
            if let hit {
                if self.bargeOn { self.bargeDetector.reset() }
                self.verify(hit, processor)
                return
            }
            if self.bargeOn { self.bargeStep(samples, processor) }
        }
    }

    /// Audio after the phrase was accepted: collects the command, shows live text, and ends on silence.
    /// The quiet needed to end depends on how finished the words sound (see `Turn.assess`): a transcript is made at
    /// the first short pause, and when the turn then ends that transcript is the final one (no second recognizer run).
    func feedListening(_ samples: [Float]) {
        queue.async { [weak self] in
            guard let self, let processor = self.processor else { return }
            guard processor.listening else {
                // the app is listening but the session was already ended (two events crossed): after ~1 s say so instead of waiting forever
                self.strandedSamples += samples.count
                if self.recoverStranded, self.strandedSamples >= 16_000 { self.strandedSamples = 0; self.onListenTimeout?() }
                return
            }
            self.collect(samples, processor)
        }
    }
    /// The app turns this on; recordings replayed through the engine feed both paths at once and must not time out.
    var recoverStranded = false
    private var strandedSamples = 0

    private func collect(_ samples: [Float], _ processor: WakeProcessor) {
        strandedSamples = 0
        guard let transcriber else { return }
        let ev = processor.feedListening(samples)
        if processor.takeResume() { pauseCache = nil; onResume?() }
        if adaptiveTurn, processor.takePause(), pauseInFlight == nil, !processor.holding { startPauseJob(processor, transcriber) }
        handle(ev, processor, transcriber)
    }

    private func handle(_ ev: WakeProcessor.ListenEvent, _ processor: WakeProcessor, _ transcriber: Transcriber) {
        switch ev {
        case .none:
            // refresh the live text about every 0.3 s of new speech, one job at a time
            let count = processor.utterance.count
            // only transcribe once real speech has come in after listening began (silence gets hallucinated), and not during a pause
            if !asrBusy, pauseInFlight == nil, processor.stats.speechChunks >= 4, processor.quietChunks < 4, count - lastPartialCount >= partialEvery {
                asrBusy = true
                lastPartialCount = count
                let snapshot = processor.utterance
                asrQueue.async {
                    let text = transcriber.transcribe(snapshot)
                    self.queue.async {
                        self.asrBusy = false
                        if processor.listening, !text.isEmpty { self.onUpdate?(.init(text: text, isFinal: false)) }
                    }
                }
            }
        case .endOfSpeech:
            processor.holding = true          // keep collecting audio while the recognizer works
            if let c = pauseCache, c.mark == processor.speechMark {
                traceTurn?("end (pause text reused)", c.text)
                completeFinal(c.text, processor)
            } else if let m = pauseInFlight, m == processor.speechMark {
                endPending = true             // the pause transcription already covers this audio: its result is the final text
            } else {
                traceTurn?("end (transcribing)", "")
                let audio = processor.utterance
                asrQueue.async {
                    let text = transcriber.transcribe(audio)
                    self.queue.async { self.completeFinal(text, processor) }
                }
            }
        case .noSpeech:
            lastHit = nil
            extendedOnce = false
            pauseCache = nil
            lastStats = processor.stats
            processor.endSession()
            lastPartialCount = 0
            onListenTimeout?()
        }
    }

    /// Live-text cadence in samples (300 ms).
    var partialEvery = 4800

    private func startPauseJob(_ processor: WakeProcessor, _ transcriber: Transcriber) {
        let mark = processor.speechMark
        pauseInFlight = mark
        let mine = session
        let snapshot = processor.utterance
        asrQueue.async {
            let text = transcriber.transcribe(snapshot)
            self.queue.async {
                guard self.session == mine else { return }
                self.pauseInFlight = nil
                guard processor.listening else { self.endPending = false; return }
                if processor.speechMark != mark {                 // the user spoke again meanwhile: this text is already stale
                    if self.endPending { self.endPending = false; processor.holding = false }
                    return
                }
                self.pauseCache = (text, mark)
                if self.endPending {
                    self.endPending = false
                    self.traceTurn?("end (pause text, was in flight)", text)
                    self.completeFinal(text, processor)
                    return
                }
                let cmd = PhraseMatcher.stripLeadingPhrase(text, trusted: self.listeningTrusted)
                let a = Turn.assess(cmd)
                processor.endSilenceChunks = a.silenceChunks
                self.traceTurn?("pause \(a.kind.rawValue) (\(a.reason)) end after \(Int(a.silenceSeconds * 1000)) ms quiet", text)
                self.onPause?(text, a)
                // the quiet already heard may be enough: decide now instead of at the next audio buffer
                let ev = processor.endCheck()
                if ev != .none { self.handle(ev, processor, transcriber) }
            }
        }
    }

    /// The turn is over and `text` is what was said: the same steps as before the adaptive end.
    private func completeFinal(_ text: String, _ processor: WakeProcessor) {
        pauseCache = nil
        // saying "hey tandem" during the follow-up window is a wake, not a message
        if !listeningTrusted, PhraseMatcher.containsPhrase(text) { listeningTrusted = true }
        let command = PhraseMatcher.stripLeadingPhrase(text, trusted: listeningTrusted)
        EventLog.write("transcript: \"\(text)\" -> command \"\(command)\"")
        confirmWake(text: text)
        if command.isEmpty, listeningTrusted, !extendedOnce, processor.listening {
            // just "hey tandem" so far: give the user time to say the command
            extendedOnce = true
            processor.extendWait()
            return
        }
        extendedOnce = false
        lastStats = processor.stats
        processor.endSession()
        lastPartialCount = 0
        onUpdate?(.init(text: text, isFinal: true, quietMs: Int(Double(processor.quietChunks) * 32)))
    }

    /// Start listening without a wake phrase (the pill was opened from the menu bar).
    func beginManualListening() {
        queue.async {
            guard let processor = self.processor else { return }
            self.lastPartialCount = 0
            self.asrBusy = false
            self.extendedOnce = true
            self.newSession()
            self.listeningTrusted = false
            processor.beginManual()
        }
    }

    private func newSession() { session += 1; pauseCache = nil; pauseInFlight = nil; endPending = false }

    func endListening() {
        queue.async { self.newSession(); self.processor?.endSession() }
    }

    /// Lab only: start listening as if a follow-up had just been accepted (no wake phrase, no voice check).
    func debugBeginListening() {
        queue.sync {
            guard let processor else { return }
            lastPartialCount = 0; asrBusy = false; extendedOnce = false
            newSession()
            listeningTrusted = false
            processor.beginListening(WakeHit(window: [], segment: [], phraseEnd: 0, distance: -1, followUp: true))
        }
    }

    private func bargeStep(_ samples: [Float], _ processor: WakeProcessor) {
        guard let profile, let speaker else { return }
        let run = processor.speechRunChunks
        let due = bargeDetector.push(samples, speechRun: run)
        if bargeDetector.samplesSeen < bargeQuietUntil { return }
        if !bargeDetector.config.gated, !due.isEmpty { bargeTrace?(bargeDetector, run) }
        var found: BargeInHit?
        for (rule, window) in due {
            let emb = VectorMath.normalize(speaker.embed(audio: window, sampleRate: 16000))
            let sim = VectorMath.cosine(emb, profile.speakerCentroid)
            if let h = bargeDetector.decide(rule: rule, sim: sim), found == nil { found = h }
        }
        guard var hit = found else { return }
        let audio = bargeDetector.utterance(msSinceOnset: hit.msSinceOnset)
        // A short sound could be a listener's "mm" or "yeah": read it before deciding. Longer speech is an interruption.
        if backchannelFilter, hit.msSinceOnset <= 900, let transcriber {
            let t = transcriber.transcribe(audio)
            hit.text = t
            if Turn.isBackchannel(t) {
                EventLog.write("backchannel \"\(t)\" while speaking: not an interruption")
                bargeDetector.reset()
                bargeQuietUntil = 12_800                 // ignore the tail of the same sound for ~0.8 s
                onBackchannel?(t)
                return
            }
        }
        bargeOn = false
        bargeDetector.reset()
        processor.bargeMode = false
        lastPartialCount = 0
        asrBusy = false
        extendedOnce = false
        newSession()
        listeningTrusted = false
        processor.beginListening(WakeHit(window: Array(audio.suffix(WakeProcessor.windowSamples)), segment: audio,
                                         phraseEnd: 0, distance: -1, followUp: true))
        EventLog.write(String(format: "barge-in: voice similarity %.2f, speech began %d ms ago, heard \"%@\"", hit.similarity, hit.msSinceOnset, hit.text))
        onBargeIn?(hit)
    }

    private func verify(_ hit: WakeHit, _ processor: WakeProcessor) {
        var similarity: Float?
        var accepted = true
        var need: Float?
        var emb: [Float]?
        if speakerLock, let profile, let speaker {
            let e = VectorMath.normalize(speaker.embed(audio: hit.window, sampleRate: 16000))
            emb = e
            let sim = similarityToUser(e, profile)
            similarity = sim
            // a ~1 s follow-up is a weaker sample than the enrolled phrase, so allow a little more room
            let base = hit.followUp ? max(0.15, profile.speakerThreshold - 0.08) : profile.speakerThreshold
            // a sound farther from the templates has to be more clearly the user's voice (and a very clear match needs a little less)
            let threshold = hit.followUp ? base : (processor.bank?.tuning.requiredSimilarity(base: base, distance: hit.distance) ?? base)
            need = threshold
            accepted = sim >= threshold
            // Just under the bar on a clear acoustic match: a ~1 s sample is a weak voiceprint. Keep listening and judge
            // again on the longer audio (the command that follows) before giving up.
            if !accepted, !hit.followUp, hit.distance < (processor.bank?.tuning.accept ?? 0), sim >= threshold - WakeTuning.current.secondLookBand {
                look = (hit, threshold)
                processor.matchLocked = true
                EventLog.write(String(format: "wake match: distance %.3f, voice similarity %.2f (needs %.2f), taking a second look", hit.distance, sim, threshold))
                return
            }
        }
        conclude(hit, accepted: accepted, similarity: similarity, need: need, embedding: emb, processor, label: nil)
    }

    private func similarityToUser(_ e: [Float], _ profile: VoiceProfile) -> Float {
        var sim = VectorMath.cosine(e, profile.speakerCentroid)
        // phrases confirmed in real use sit closer to how the microphone hears the user today
        if let lc = liveCentroid { sim = max(sim, VectorMath.cosine(e, lc)) }
        return sim
    }

    private func conclude(_ hit: WakeHit, accepted: Bool, similarity: Float?, need: Float?, embedding emb: [Float]?, _ processor: WakeProcessor, label: String?) {
        if accepted {
            lastHit = hit.followUp ? nil : hit
            lastEmbedding = emb
            lastPartialCount = 0
            asrBusy = false
            extendedOnce = false
            newSession()
            listeningTrusted = !hit.followUp
            processor.beginListening(hit)
        } else {
            processor.reject()
        }
        let kind = hit.followUp ? "follow-up speech" : (label ?? "wake match")
        EventLog.write(String(format: "%@: distance %.3f, voice similarity %@%@, %@", kind, hit.distance, similarity.map { String(format: "%.2f", $0) } ?? "n/a", need.map { String(format: " (needs %.2f)", $0) } ?? "", accepted ? "ACCEPTED" : "rejected (not your voice)"))
        onWake?(Detection(similarity: similarity, accepted: accepted, distance: hit.distance, followUp: hit.followUp))
    }

    /// Second look at a borderline voice check, once ~1.2 s more of the utterance (or its end) is available.
    private func stepLook(_ processor: WakeProcessor) {
        guard let l = look else { return }
        guard !suspended, !processor.listening, let profile, let speaker else { look = nil; processor.matchLocked = false; return }
        let ended = !processor.segmentOpen
        guard ended || processor.segmentAudio.count - l.hit.segment.count >= 19_200 else { return }
        look = nil
        let audio = ended ? processor.lockedAudio : processor.segmentAudio
        let window = Array(audio.suffix(WakeProcessor.windowSamples + 16_000))
        let e = VectorMath.normalize(speaker.embed(audio: window, sampleRate: 16000))
        let sim = similarityToUser(e, profile)
        let ok = sim >= l.need
        let h = l.hit
        let merged = WakeHit(window: window, segment: audio, phraseEnd: h.phraseEnd, distance: h.distance, followUp: false,
                             onsetSample: h.onsetSample, frames: h.frames, alignStart: h.alignStart, alignEnd: h.alignEnd, template: h.template)
        conclude(merged, accepted: ok, similarity: sim, need: l.need, embedding: e, processor, label: "wake match (second look)")
    }

    // MARK: adaptive templates

    /// Number of phrases learned from real use so far.
    var learnedCount: Int { queue.sync { liveTemplateIDs.count } }

    /// Forget everything learned from real use (for example after changing microphones). The enrollment takes stay untouched.
    func resetLearned() {
        queue.async {
            WakeStore.clearLive()
            self.processor?.bank?.removeAll { t in if case .live = t.source { return true }; return false }
            self.liveTemplateIDs = []; self.liveEmbeddings = [:]; self.liveCentroid = nil
            EventLog.write("forgot the phrases learned from real use")
        }
    }

    /// Adds the augmented copies of the takes (cached; built once in the background) and the phrases confirmed in real use.
    /// Called on the engine queue. Never touches profile.json or the takes.
    private func attachExtras(profile: VoiceProfile, proc: WakeProcessor) {
        guard let bank = proc.bank else { return }
        bank.tuning.accept = WakeTuning.originalsOnlyAccept            // until the augmented copies are in
        for e in WakeStore.loadLiveIndex() {
            guard let raw = WakeStore.read(WakeStore.liveDir.appendingPathComponent(e.id + ".f32")) else { continue }
            bank.add(raw: raw, source: .live(e.id))
            liveTemplateIDs.append(e.id)
            if let emb = e.embedding { liveEmbeddings[e.id] = emb }
        }
        updateLiveCentroid()
        let finish: ([(Int, String, [[Float]])]) -> Void = { [weak self, weak proc] aug in
            guard let self, let proc, self.processor === proc, let bank = proc.bank, !aug.isEmpty else { return }
            // augmented copies go before the live ones so the template index order stays: originals, augmented, live
            for (i, name, f) in aug { bank.add(raw: f, source: .augmented(i, name)) }
            bank.tuning.accept = WakeTuning.current.accept
            EventLog.write("wake matcher ready: \(bank.templates.count) templates (\(aug.count) augmented, \(self.liveTemplateIDs.count) learned)")
        }
        if let cached = WakeStore.loadAugmented(signature: WakeStore.signature(profile)) { finish(cached); return }
        guard let det = detector else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let vad2 = try? await SileroVADModel.fromPretrained(engine: .coreml) else { return }
            let aug = WakeStore.augmented(profile: profile, takesDir: Paths.takes, vad: vad2, detector: det)
            self?.queue.async { finish(aug) }
        }
    }

    private func updateLiveCentroid() {
        let embs = Array(liveEmbeddings.values)
        liveCentroid = embs.count >= 3 ? VectorMath.normalize(VectorMath.mean(embs)) : nil
    }

    /// The recognizer heard the phrase in what was just accepted: keep it as a template (and the voiceprint with it).
    /// If a short utterance a few seconds earlier did not match but also contains the phrase, that was a retry: learn it too.
    private func confirmWake(text: String) {
        let pendingHit = lastHit
        lastHit = nil
        guard adaptive, let hit = pendingHit, PhraseMatcher.confirmsPhrase(text), let proc = processor, let bank = proc.bank else { return }
        if hit.template >= 0, bank.templates.indices.contains(hit.template), case .live(let id) = bank.templates[hit.template].source { WakeStore.noteWin(id: id) }
        let emb = lastEmbedding
        let from = hit.alignStart, to = min(hit.frames.count, hit.alignEnd + 1)
        if hit.distance > 0.10, to - from >= 16 {
            let raw = Array(hit.frames[from..<min(to, from + 40)])
            let id = WakeStore.addLive(frames: raw, audio: Array(hit.segment.prefix(hit.phraseEnd + 8000)), kind: "confirmed", distance: hit.distance, embedding: emb)
            bank.add(raw: raw, source: .live(id))
            liveTemplateIDs.append(id)
            if let emb { liveEmbeddings[id] = emb }
            trimLive(bank)
            EventLog.write(String(format: "learned this phrase (distance %.3f), %d learned templates", hit.distance, liveTemplateIDs.count))
        }
        if let m = missed, Date().timeIntervalSince(m.at) < 12, let transcriber {
            missed = nil
            let audio = m.audio
            asrQueue.async { [weak self] in
                let t = transcriber.transcribe(audio)
                // only a bare attempt (the phrase and at most a word or two), not a longer sentence that happened to contain it
                guard PhraseMatcher.confirmsPhrase(t), PhraseMatcher.words(t).count <= 4 else { return }
                self?.queue.async {
                    guard let self, let bank = self.processor?.bank, let det = self.detector else { return }
                    let start = 2400, end = min(audio.count, start + 24_000)
                    guard end - start > 16_000 else { return }
                    var f: [[Float]] = []
                    autoreleasepool { f = AcousticFeatures.extract(Array(audio[start..<end]), detector: det) }
                    guard f.count >= 24 else { return }
                    let id = WakeStore.addLive(frames: f, audio: audio, kind: "retry", distance: m.best, embedding: nil)
                    bank.add(raw: f, source: .live(id))
                    self.liveTemplateIDs.append(id)
                    self.trimLive(bank)
                    EventLog.write(String(format: "learned a missed attempt (distance %.3f was above the threshold), %d learned templates", m.best, self.liveTemplateIDs.count))
                }
            }
        }
    }

    /// Keeps the in-memory live templates in step with the store, which drops the least useful ones past its cap.
    private func trimLive(_ bank: WakeBank) {
        let keep = Set(WakeStore.loadLiveIndex().map(\.id))
        bank.removeAll { t in if case .live(let id) = t.source { return !keep.contains(id) }; return false }
        liveTemplateIDs.removeAll { !keep.contains($0) }
        liveEmbeddings = liveEmbeddings.filter { keep.contains($0.key) }
        updateLiveCentroid()
    }
}
