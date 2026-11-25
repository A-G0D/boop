import Foundation

/// 16-bit mono WAV writer for the wake takes and live captures.
enum WavFile {
    static func write(_ samples: [Float], to url: URL, sampleRate: Int = 16000) {
        var data = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 2)) }
        let byteCount = UInt32(samples.count * 2)
        data.append("RIFF".data(using: .ascii)!); u32(36 + byteCount)
        data.append("WAVEfmt ".data(using: .ascii)!); u32(16); u16(1); u16(1)
        u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        data.append("data".data(using: .ascii)!); u32(byteCount)
        for s in samples {
            var v = Int16(max(-1, min(1, s)) * 32767).littleEndian
            data.append(Data(bytes: &v, count: 2))
        }
        try? data.write(to: url, options: .atomic)
    }
}
