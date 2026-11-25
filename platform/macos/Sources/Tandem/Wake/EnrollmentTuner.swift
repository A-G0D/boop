import Foundation
import SpeechVAD
import SpeechWakeWord

struct TuneReport {
    var profile: VoiceProfile
    var takeHits: [Bool]
    var looDistances: [Float]
    var negativeDistances: [Float]
    var falseTriggers: Int
    var speakerSims: [Float]
}

/// Learns what the wake phrase sounds like in this user's voice, and how to tell it from normal speech.
/// Nothing is retrained: the user's own takes become templates and the decision threshold is set from
/// how those takes compare with each other and with the user's ordinary speech.
enum EnrollmentTuner {
    static func tune(
        takes: [[Float]],
        negatives: [[Float]],
        vad: SileroVADModel,
        detector: WakeWordDetector,
        speaker: WeSpeakerModel,
        phrase: String,
        progress: (String) -> Void
    ) -> TuneReport? {
        // 1. Template frames from the start of each take.
        var rawTemplates: [[[Float]]] = []
        for (i, x) in takes.enumerated() {
            progress("Listening to take \(i + 1) of \(takes.count)")
            autoreleasepool {
                guard let on = AcousticFeatures.speechOnset(x, vad: vad) else { return }
                let end = min(x.count, on + Int(AcousticModel.templateSeconds * 16000) + 2400)
                let f = AcousticFeatures.extract(Array(x[on..<end]), detector: detector)
                if f.count > 8 { rawTemplates.append(f) }
            }
        }
        guard rawTemplates.count >= 5 else { return nil }

        // 2. Windows from the user's ordinary speech: the first 3 s of each utterance.
        progress("Studying your normal speech")
        var negWindows: [[[Float]]] = []
        for x in negatives {
            autoreleasepool {
                for st in AcousticFeatures.utteranceStarts(x, vad: vad) {
                    let end = min(x.count, st + 3 * 16000)
                    let f = AcousticFeatures.extract(Array(x[st..<end]), detector: detector)
                    if f.count > 14 { negWindows.append(f) }
                }
            }
        }

        // 3. Centre the features, then compare each take with the others (leave-one-out).
        let all = rawTemplates.flatMap { $0 } + negWindows.flatMap { $0 }
        var mean = [Float](repeating: 0, count: all[0].count)
        for f in all { for k in 0..<mean.count { mean[k] += f[k] } }
        mean = mean.map { $0 / Float(all.count) }
        let templates = rawTemplates.map { AcousticModel.prepare($0, mean: mean) }

        progress("Checking each take against the others")
        var loo: [Float] = []
        for i in 0..<templates.count {
            var best: Float = 2
            for j in 0..<templates.count where j != i {
                best = min(best, AcousticModel.distance(template: templates[j], test: templates[i]))
            }
            loo.append(best)
        }
        var model = AcousticModel(mean: mean, templates: templates, threshold: 0)
        let negDistances = negWindows.map { model.score(testFrames: $0).distance }
        let farthestPositive = loo.max() ?? 0
        let closestNegative = negDistances.min() ?? 2

        // 4. Threshold: just past the hardest take, but never closer than a margin to the nearest
        //    ordinary-speech window. If they overlap, split the difference and report it.
        var threshold = farthestPositive + 0.02
        if closestNegative < 2 {
            let ceiling = closestNegative - 0.03
            threshold = threshold <= ceiling ? threshold : (farthestPositive + closestNegative) / 2
        }
        model.threshold = threshold

        // 5. Replay everything through the live pipeline to learn the voiceprint and count triggers.
        progress("Learning your voiceprint")
        let proc = WakeProcessor(vad: vad, detector: detector, model: model)
        var embeddings: [[Float]] = []
        var takeHits: [Bool] = []
        for x in takes {
            autoreleasepool {
                if let hit = proc.replay(x) {
                    takeHits.append(true)
                    embeddings.append(VectorMath.normalize(speaker.embed(audio: hit.window, sampleRate: 16000)))
                } else {
                    takeHits.append(false)
                }
            }
        }
        var falses = 0
        for x in negatives { autoreleasepool { if proc.replay(x) != nil { falses += 1 } } }

        let centroid = VectorMath.normalize(VectorMath.mean(embeddings))
        let sims = embeddings.map { VectorMath.cosine($0, centroid) }
        let spkThreshold: Float = sims.count >= 5 ? min(0.75, max(0.25, (sims.min() ?? 0.5) - 0.06)) : 0.30

        let profile = VoiceProfile(
            phrase: phrase,
            acoustic: model,
            speakerCentroid: centroid,
            speakerThreshold: spkThreshold,
            enrolledAt: Date(),
            takeCount: takes.count,
            detectedTakes: takeHits.filter { $0 }.count,
            heldOutDetected: loo.filter { $0 < threshold }.count,
            falseTriggers: falses,
            closestNegative: closestNegative,
            farthestPositive: farthestPositive
        )
        return TuneReport(profile: profile, takeHits: takeHits, looDistances: loo, negativeDistances: negDistances, falseTriggers: falses, speakerSims: sims)
    }
}
