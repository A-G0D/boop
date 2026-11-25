import Foundation
import Qwen3ASR

/// Speech-to-text for what the user says after waking Tandem (Qwen3-ASR, English). No vocabulary bias: with one, silence came back as "Tandem, hey Tandem.".
final class Transcriber {
    struct Update { let text: String; let isFinal: Bool; var quietMs = 0 }

    let model: Qwen3ASRModel
    init(model: Qwen3ASRModel) { self.model = model }

    static func loadModel() async throws -> Qwen3ASRModel {
        try await Qwen3ASRModel.fromPretrained()
    }

    func transcribe(_ audio: [Float]) -> String {
        guard audio.count > 3200 else { return "" }
        // keep the most recent 28 s
        let x = audio.count > 28 * 16000 ? Array(audio.suffix(28 * 16000)) : audio
        var options = Qwen3DecodingOptions()
        options.language = "English"
        return model.transcribe(audio: x, sampleRate: 16000, options: options)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
