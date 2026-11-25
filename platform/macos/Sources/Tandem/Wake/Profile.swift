import Foundation

/// Everything learned during voice enrollment. Stored locally, never uploaded.
struct VoiceProfile: Codable {
    var phrase: String
    /// What the phrase sounds like in this user's voice (frames from the wake encoder, see AcousticModel).
    var acoustic: AcousticModel
    var speakerCentroid: [Float]
    var speakerThreshold: Float
    var enrolledAt: Date
    var takeCount: Int
    var detectedTakes: Int
    /// Takes recognised when scored only against the other 19 (the honest, held-out number).
    var heldOutDetected: Int
    var falseTriggers: Int
    var closestNegative: Float
    var farthestPositive: Float

    static func load() -> VoiceProfile? {
        guard let data = try? Data(contentsOf: Paths.profile) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(VoiceProfile.self, from: data)
    }

    func save() throws {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: Paths.profile, options: .atomic)
    }
}

enum VectorMath {
    static func normalize(_ v: [Float]) -> [Float] {
        let n = sqrt(v.reduce(0) { $0 + $1 * $1 })
        return n > 0 ? v.map { $0 / n } : v
    }
    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0, na: Float = 0, nb: Float = 0
        for i in 0..<a.count { dot += a[i] * b[i]; na += a[i] * a[i]; nb += b[i] * b[i] }
        let d = sqrt(na) * sqrt(nb)
        return d > 0 ? dot / d : 0
    }
    static func mean(_ vs: [[Float]]) -> [Float] {
        guard let first = vs.first else { return [] }
        var out = [Float](repeating: 0, count: first.count)
        for v in vs { for i in 0..<out.count { out[i] += v[i] } }
        return out.map { $0 / Float(vs.count) }
    }
}
