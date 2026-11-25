import Foundation
import SpeechVAD
import SpeechWakeWord

struct WakeHit {
    /// The last ~2 s of audio when the phrase was matched. Used for the speaker check.
    let window: [Float]
    /// Audio of this utterance from its start to now.
    let segment: [Float]
    /// Where in `segment` the phrase ends, in samples.
    let phraseEnd: Int
    let distance: Float
    var followUp = false
    /// Where in `segment` the first speech sample is (the segment starts with ~0.5 s of lead-in).
    var onsetSample = 0
    /// Raw encoder frames of the utterance so far, and where the matched phrase sits in them (for adaptive templates).
    var frames: [[Float]] = []
    var alignStart = 0
    var alignEnd = 0
    /// Index into the bank of the closest template.
    var template = -1
    /// Quiet chunks (32 ms) already heard after the speech when this hit fired (short follow-ups fire after ~0.3 s of quiet).
    var trailingSilence = 0
}

/// Voice-activity gate + sound-matching of the wake phrase against the user's own takes.
/// Nothing heavy runs unless someone is speaking; the speech recognizer starts only after a match.
final class WakeProcessor {
    static let sampleRate = 16000
    static let windowSamples = 2 * 16000
    private static let vadChunk = 512
    private static let hangoverChunks = 30       // ~1 s of quiet ends an utterance
    private static let framesPerStep = 5
    private static let maxFrames = 100            // look at the first ~4 s of an utterance
    private static let shortReplyQuiet = 10       // ~0.32 s of quiet after a short reply
    private static let shortReplySpeech = 7       // at least ~0.22 s of speech in it
    /// Take replies shorter than ~1.2 s in conversation mode (they used to be dropped unless the wake phrase was said).
    var shortFollowUps = true
    static let pauseChunks = 8                    // ~0.26 s of quiet: time to look at what has been said

    private let vad: SileroVADModel
    private let detector: WakeWordDetector
    var model: AcousticModel? { didSet { rebuildBank() } }
    /// Originals + augmented + live templates and the decision constants. Built from `model`; the engine adds the rest.
    var bank: WakeBank?
    private var costBuf: [Float] = []
    /// Called when an utterance ended without a wake match: its audio (lead-in included) and the best distance reached.
    var onMissedSegment: (([Float], Float) -> Void)?
    /// Lab hook: called after every scoring round (frames so far, samples so far, distance, match start/end, closest template, voice sample).
    var trace: ((Int, Int, Float, Int, Int, Int, [Float]) -> Void)?
    /// Total samples given to `process` since creation (lab timing).
    private(set) var samplesFed = 0
    /// `samplesFed` when the last hit was returned.
    private(set) var samplesFedAtHit = 0
    private var segmentFired = false
    /// After a reply: any speech starts a follow-up, no wake phrase needed (still voice-checked by the engine).
    var followUp = false
    /// Tandem is speaking: follow-up detection is off (its own voice would trigger it); the wake phrase still works.
    var bargeMode = false
    /// Whether the wake phrase can still fire while `bargeMode` is on (tests turn it off to measure barge-in alone).
    var wakePhraseInBarge = true
    private var followUpActive: Bool { followUp && !bargeMode }
    /// Current run of VAD speech chunks (512 samples each); reset after a few quiet chunks.
    var speechRunChunks: Int { speechRun }

    private var kws: WakeWordSession?
    private var fb = WakeFrameBuffer(mean: [])
    private var segment: [Float] = []
    private var inSegment = false
    private var lastScored = 0
    private var ring: [Float] = []
    private var vadBuffer: [Float] = []
    private var speechRun = 0
    private var silenceRun = 0
    private var segSpeech = 0               // VAD speech chunks in the current idle-mode segment
    private var cooldownChunks = 0
    private(set) var listening = false
    private(set) var lastDistance: Float = 2
    private var bestInSegment: Float = 2
    var onSegmentEnd: ((Float, Int) -> Void)?
    private var segmentFramesSeen = 0

    init(vad: SileroVADModel, detector: WakeWordDetector, model: AcousticModel?) {
        self.vad = vad
        self.detector = detector
        self.model = model
        rebuildBank()
    }

    private func rebuildBank() {
        guard let model else { bank = nil; return }
        let b = WakeBank(mean: model.mean, prepared: model.templates)
        bank = b
        fb = WakeFrameBuffer(mean: model.mean)
    }

    private func startSegment() {
        segment = Array(ring.suffix(Int(0.5 * Double(Self.sampleRate))))
        fb.removeAll()
        lastScored = 0
        bestInSegment = 2
        segmentFired = false
        segSpeech = 0
        peekOpen = true
        lastEvalSamples = 0
        pending = nil
        inSegment = true
        if !followUpActive {
            let options = WakeWordDecodingOptions(beam: 1, numTrailingBlanks: 1, autoResetSeconds: 600)
            kws = try? detector.createSession(options: options)
            kws?.encoderFrameHandler = { [weak self] f in for fr in f { self?.fb.append(fr) } }
            _ = try? kws?.pushAudio(segment)
        }
    }

    private func endSegment() {
        if matchLocked { lockedAudio = segment }
        if inSegment {
            onSegmentEnd?(bestInSegment, fb.count)
            if !segmentFired, !followUpActive, bestInSegment < 0.9 { onMissedSegment?(segment, bestInSegment) }
        }
        inSegment = false
        kws?.encoderFrameHandler = nil
        kws = nil
        fb.removeAll()
        segment.removeAll(keepingCapacity: true)
    }

    /// Idle-mode processing. Returns a hit when an utterance begins with the wake phrase.
    func process(_ chunk: [Float]) -> WakeHit? {
        samplesFed += chunk.count
        ring.append(contentsOf: chunk)
        if ring.count > 4 * Self.sampleRate { ring.removeFirst(ring.count - 4 * Self.sampleRate) }
        vadBuffer.append(contentsOf: chunk)
        while vadBuffer.count >= Self.vadChunk {
            let p = vad.processChunk(Array(vadBuffer.prefix(Self.vadChunk)))
            vadBuffer.removeFirst(Self.vadChunk)
            if cooldownChunks > 0 { cooldownChunks -= 1 }
            if p > vadThreshold { speechRun += 1; silenceRun = 0; if inSegment { segSpeech += 1 } } else { silenceRun += 1; if silenceRun > 3 { speechRun = 0 } }
        }

        if !inSegment {
            if speechRun >= 3 { startSegment() }
            return nil
        }
        if silenceRun >= Self.hangoverChunks {
            let late = (followUpActive || cooldownChunks > 0) ? nil : evaluate(final: true)
            if late == nil { endSegment() }
            return late
        }

        segment.append(contentsOf: chunk)
        if followUpActive {
            // about 1.2 s of speech is enough to check the voice and start transcribing
            // Conversation mode: about 1.2 s of speech is enough to check the voice and start transcribing; a short reply
            // ("yes", "thanks", "wait", "go on") is taken as soon as it has been quiet for ~0.3 s.
            guard cooldownChunks == 0 else { return nil }
            let longEnough = segment.count >= Int(1.7 * Double(Self.sampleRate))
            let shortReply = shortFollowUps && silenceRun >= Self.shortReplyQuiet && segSpeech >= Self.shortReplySpeech
            guard longEnough || shortReply else { return nil }
            var hit = WakeHit(window: Array(ring.suffix(Self.windowSamples)), segment: segment, phraseEnd: 0, distance: -1, followUp: true)
            hit.trailingSilence = silenceRun
            return hit
        }
        _ = try? kws?.pushAudio(chunk)
        guard cooldownChunks == 0, wakePhraseInBarge || !bargeMode else { return nil }
        return evaluate(final: false)
    }

    /// Scores the utterance so far when enough new frames have arrived. `final`: the utterance just ended; flush the encoder
    /// so the last partial block counts (whispered or very short phrases end before another block arrives).
    private func evaluate(final: Bool) -> WakeHit? {
        if matchLocked { return nil }
        if final { _ = try? kws?.finalize() }
        if legacy { return final ? nil : evaluateLegacy() }
        guard let bank else { return nil }
        let tuning = bank.tuning
        var frames = fb
        var idxFrames = fb.count
        let newBlock = fb.count >= 14 && (final || fb.count - lastScored >= 4) && fb.count <= Self.maxFrames
        if !newBlock {
            // Between the encoder's 320 ms blocks: encode what has been heard so far (including the unfinished block) and
            // score that, so a finished phrase is noticed within ~100 ms instead of waiting for the next block.
            guard peekEnabled, !final, peekOpen, segment.count >= 9600, segment.count <= 56_000,
                  segment.count - lastEvalSamples >= 1600 else { return nil }
            var f: [[Float]] = []
            autoreleasepool { f = AcousticFeatures.extract(segment, detector: detector) }
            guard f.count >= 14 else { return nil }
            frames = WakeFrameBuffer(mean: fb.mean)
            for fr in f { frames.append(fr) }
            idxFrames = frames.count
            peeks += 1
        } else {
            if final, fb.count == lastScored { return nil }
            lastScored = fb.count
        }
        lastEvalSamples = segment.count
        let (cur, curIdx) = bank.score(frames, cost: &costBuf)
        lastDistance = cur.distance
        bestInSegment = min(bestInSegment, cur.distance)
        if newBlock { peekOpen = cur.distance < tuning.peekGate }
        let voice = Array(segment.suffix(Self.windowSamples + 8000))
        trace?(idxFrames, segment.count, cur.distance, cur.start, cur.end, curIdx, voice)
        if cur.distance < tuning.accept {
            if pending == nil || cur.distance < pending!.0.distance { pending = (cur, curIdx) }
        } else if pending == nil { return nil }
        guard let (cand, candIdx) = pending else { return nil }
        // Wait until there is enough speech for a usable voiceprint sample (firing on "hey tan" gave a weak sample and
        // false rejections); a short whispered phrase fires when the utterance ends.
        if !final, segment.count - 8000 < tuning.minSpeechSamples { return nil }
        let r = cand, idx = candIdx
        segmentFired = true
        samplesFedAtHit = samplesFed
        bank.noteWin(idx)
        // frames are 40 ms each and include the 0.5 s lead-in we added at the start of the segment
        let phraseEnd = min(segment.count, (r.end + 1) * 640)
        return WakeHit(window: voice, segment: segment, phraseEnd: phraseEnd, distance: r.distance, followUp: false,
                       onsetSample: 8000, frames: frames.raw, alignStart: r.start, alignEnd: r.end, template: idx)
    }

    /// Encode-and-score between encoder blocks (see `evaluate`). Counted for CPU reports.
    var peekEnabled = true
    private(set) var peeks = 0
    private var peekOpen = true
    private var pending: (WakeDTW.Result, Int)?
    private var lastEvalSamples = 0

    /// The matcher as it was before the 2024-10 rework (one distance per 5 frames against the 20 takes, fires on the first
    /// partial match under the profile threshold, voice sample = the last 2 s of the ring). Kept for before/after checks only.
    var legacy = false
    /// While true the matcher stays silent but the utterance keeps being collected (a borderline voice check gets a second look).
    var matchLocked = false
    var segmentOpen: Bool { inSegment }
    var segmentAudio: [Float] { segment }
    /// The utterance as it was when it ended while `matchLocked` was on.
    private(set) var lockedAudio: [Float] = []
    /// Silero speech probability needed to open (and keep open) an utterance. Whispers sit below 0.5.
    static let defaultVAD: Float = 0.4
    var vadThreshold: Float = WakeProcessor.defaultVAD
    private func evaluateLegacy() -> WakeHit? {
        guard let model, fb.count >= 14, fb.count - lastScored >= 5, fb.count <= Self.maxFrames else { return nil }
        lastScored = fb.count
        let r = model.score(testFrames: fb.raw)
        lastDistance = r.distance
        bestInSegment = min(bestInSegment, r.distance)
        trace?(fb.count, segment.count, r.distance, 0, r.endFrame, -1, [])
        guard r.distance < model.threshold else { return nil }
        segmentFired = true
        samplesFedAtHit = samplesFed
        return WakeHit(window: Array(ring.suffix(Self.windowSamples)), segment: segment, phraseEnd: min(segment.count, r.endFrame * 640), distance: r.distance)
    }

    // MARK: listening to the command

    enum ListenEvent { case none, endOfSpeech, noSpeech }
    /// How much sound came in after the wake: lets Tandem tell "heard noise, couldn't make out words"
    /// from "heard (almost) nothing".
    struct ListenStats { var speechChunks = 0; var loudChunks = 0; var chunks = 0
        var speechSeconds: Double { Double(speechChunks) * 0.032 }
        var seemsLikeSpeechOrNoise: Bool { speechChunks >= 18 || loudChunks >= 28 }
    }
    private(set) var stats = ListenStats()
    private(set) var utterance: [Float] = []
    private var listenVadBuffer: [Float] = []
    private var listenSpeechChunks = 0
    private var listenSilenceChunks = 0
    private var listenChunks = 0
    private var extended = false
    var holding = false
    private var speechAtExtend = 0
    /// Quiet needed to end the turn, in chunks. The engine sets it from how finished the transcript looks (see Turn).
    var endSilenceChunks = Turn.silenceAmbivalent
    /// false = the old fixed ~0.77 s (before/after measurements).
    var adaptiveEnd = true
    private var pauseMark = -1
    private var pauseFlag = false
    private var resumeFlag = false
    private var resumeCount = 0
    private var resumePending = false
    /// Speech chunks heard so far in this listening session (changes only when the user says more).
    var speechMark: Int { listenSpeechChunks }
    var quietChunks: Int { listenSilenceChunks }
    /// true once per pause (a quiet stretch of ~0.26 s after new speech).
    func takePause() -> Bool { defer { pauseFlag = false }; return pauseFlag }
    /// true once when the user starts talking again after such a pause.
    func takeResume() -> Bool { defer { resumeFlag = false }; return resumeFlag }
    private func resetTurnState() {
        endSilenceChunks = Turn.silenceAmbivalent
        pauseMark = -1; pauseFlag = false; resumeFlag = false; resumePending = false; resumeCount = 0
    }

    /// The match was accepted: collect the command that follows the phrase.
    func beginListening(_ hit: WakeHit) {
        matchLocked = false
        listening = true
        endSegment()
        // keep the whole utterance, phrase included: the recognizer then hears the command's first word in
        // context and the phrase is removed from the text afterwards
        utterance = hit.segment
        listenVadBuffer.removeAll(keepingCapacity: true)
        listenSpeechChunks = 8          // the utterance already contains speech (the phrase itself)
        listenSilenceChunks = 0
        listenChunks = 0
        extended = false
        holding = false
        speechAtExtend = 0
        stats = ListenStats()
        resetTurnState()
        listenSilenceChunks = hit.trailingSilence
        vad.resetState()
    }

    /// The user opened the pill by hand (no wake phrase): listen for up to ~10 s for them to start speaking.
    func beginManual() {
        listening = true
        endSegment()
        utterance = []
        listenVadBuffer.removeAll(keepingCapacity: true)
        listenSpeechChunks = 0
        listenSilenceChunks = 0
        listenChunks = 0
        stats = ListenStats()
        holding = false
        extended = true
        speechAtExtend = 0
        resetTurnState()
        vad.resetState()
    }

    /// Feeds command audio. Ends on ~0.9 s of quiet after speech, or gives up after 5 s of nothing.
    func feedListening(_ chunk: [Float]) -> ListenEvent {
        utterance.append(contentsOf: chunk)
        var energy: Float = 0
        for v in chunk { energy += v * v }
        if chunk.count > 0, (energy / Float(chunk.count)).squareRoot() > 0.02 { stats.loudChunks += max(1, chunk.count / Self.vadChunk) }
        listenVadBuffer.append(contentsOf: chunk)
        while listenVadBuffer.count >= Self.vadChunk {
            let p = vad.processChunk(Array(listenVadBuffer.prefix(Self.vadChunk)))
            listenVadBuffer.removeFirst(Self.vadChunk)
            listenChunks += 1
            stats.chunks += 1
            if p > 0.5 {
                if listenSilenceChunks >= Self.pauseChunks { resumePending = true; resumeCount = 0 }
                if resumePending {
                    resumeCount += 1
                    if resumeCount >= 3 { resumeFlag = true; resumePending = false; endSilenceChunks = Turn.silenceAmbivalent }
                }
                listenSpeechChunks += 1; listenSilenceChunks = 0; stats.speechChunks += 1
            } else {
                listenSilenceChunks += 1
                if resumePending, resumeCount < 3 { resumePending = false }
                if listenSilenceChunks >= Self.pauseChunks, listenSpeechChunks > pauseMark, listenSpeechChunks >= 6 {
                    pauseFlag = true; pauseMark = listenSpeechChunks
                }
            }
        }
        return endCheck()
    }

    /// The end-of-turn test, also callable without new audio (when the engine has just learned the transcript looks finished).
    func endCheck() -> ListenEvent {
        if holding { return .none }
        if extended {
            // waiting for a command after a bare "hey tandem"
            if listenSpeechChunks - speechAtExtend >= 6 && listenSilenceChunks >= (adaptiveEnd ? endSilenceChunks : Turn.silenceFixedOld) { return .endOfSpeech }
            if listenSilenceChunks >= 312 { return .noSpeech }       // ~10 s of nothing
            if listenChunks > 900 { return .endOfSpeech }
            return .none
        }
        if listenSilenceChunks >= (adaptiveEnd ? endSilenceChunks : Turn.silenceFixedOld) { return .endOfSpeech }   // 0.4-1.3 s of quiet after speech, by how finished it sounds
        if utterance.count > 25 * Self.sampleRate { return .endOfSpeech }
        return .none
    }

    /// The utterance was only the wake phrase: keep waiting for the command that follows.
    func extendWait() {
        extended = true
        holding = false
        speechAtExtend = listenSpeechChunks
        listenSilenceChunks = 0
        endSilenceChunks = Turn.silenceAmbivalent
    }

    /// The speaker check failed, so this utterance is not for us: ignore the rest of it.
    func reject() {
        matchLocked = false
        endSegment()
        speechRun = 0
        cooldownChunks = 60   // ~2 s
    }

    func endSession() {
        matchLocked = false
        listening = false
        utterance.removeAll(keepingCapacity: true)
        endSegment()
        speechRun = 0
        silenceRun = 0
        vadBuffer.removeAll(keepingCapacity: true)
        vad.resetState()
    }

    /// Replays a recording through this pipeline from a clean state.
    func replay(_ audio: [Float]) -> WakeHit? {
        endSession()
        ring.removeAll(keepingCapacity: true)
        let chunk = 1600
        var hit: WakeHit?
        var i = 0
        while i < audio.count, hit == nil {
            let end = min(i + chunk, audio.count)
            hit = process(Array(audio[i..<end]))
            i = end
        }
        var pad = 0
        while hit == nil, pad < 8 { hit = process([Float](repeating: 0, count: chunk)); pad += 1 }
        endSession()
        return hit
    }
}
