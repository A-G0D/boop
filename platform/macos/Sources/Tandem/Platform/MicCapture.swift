import AVFoundation
import CoreAudio

/// Always-on microphone tap, resampled to 16 kHz mono Float32.
final class MicCapture {
    let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private var monoFormat: AVAudioFormat?
    /// Echo cancellation lets the mic stay open while Tandem talks through the speakers.
    var echoCancellation = true
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    private var observer: NSObjectProtocol?
    private(set) var running = false
    private var lastChannelLog = Date.distantPast
    private var channelPeak: [Float] = []

    /// Called on an audio thread with 16 kHz samples and their RMS level.
    var onAudio: (([Float], Float) -> Void)?

    static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    func start() throws {
        guard !running else { return }
        let input = engine.inputNode
        // Echo cancellation also routes Tandem's own voice through the voice-processing unit, which sounds fuzzy and
        // thin on Bluetooth or wired headphones (and is pointless there: nothing leaks back into the mic).
        // So it is used only when the sound comes out of the Mac's own speakers.
        let speakers = Self.outputIsBuiltInSpeakers()
        EventLog.write("output device: \(speakers ? "built-in speakers" : "headphones/external")")
        if echoCancellation && !speakers {
            try? input.setVoiceProcessingEnabled(false)
        }
        if echoCancellation && speakers {
            do {
                try input.setVoiceProcessingEnabled(true)
                if #available(macOS 14.0, *) {
                    // keep music and other apps from being ducked while Tandem listens
                    input.voiceProcessingOtherAudioDuckingConfiguration =
                        AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
                }
            } catch { EventLog.write("echo cancellation unavailable: \(error.localizedDescription)") }
        }
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0 else { throw NSError(domain: "Tandem", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone input"]) }
        EventLog.write("mic format: \(Int(inFormat.sampleRate)) Hz, \(inFormat.channelCount) ch, echo cancellation \(input.isVoiceProcessingEnabled ? "on" : "off")")
        let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inFormat.sampleRate, channels: 1, interleaved: false)!
        monoFormat = mono
        converter = AVAudioConverter(from: mono, to: outFormat)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2048, format: inFormat) { [weak self] buffer, _ in
            self?.handle(buffer)
        }
        engine.prepare()
        try engine.start()
        running = true
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            self?.restart()
        }
    }

    /// True when the default output is the Mac's built-in speakers (not headphones, Bluetooth, USB or HDMI).
    static func outputIsBuiltInSpeakers() -> Bool {
        var dev = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev) == noErr else { return true }
        var transport: UInt32 = 0
        var tsize = UInt32(MemoryLayout<UInt32>.size)
        var taddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                               mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(dev, &taddr, 0, nil, &tsize, &transport) == noErr else { return true }
        guard transport == kAudioDeviceTransportTypeBuiltIn else { return false }
        // built-in output with the headphone jack in use
        var source: UInt32 = 0
        var ssize = UInt32(MemoryLayout<UInt32>.size)
        var saddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDataSource,
                                               mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        if AudioObjectGetPropertyData(dev, &saddr, 0, nil, &ssize, &source) == noErr, source == 0x6864706E /* 'hdpn' */ { return false }
        return true
    }

    func stop() {
        guard running else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
        if let o = observer { NotificationCenter.default.removeObserver(o); observer = nil }
    }

    private func restart() {
        stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in try? self?.start() }
    }

    private func handle(_ buffer: AVAudioPCMBuffer) {
        guard let converter, let monoFormat, let src = buffer.floatChannelData else { return }
        // diagnostics: which channel carries the voice? (logged at most every 3 s while there is sound)
        let nch = Int(buffer.format.channelCount)
        if channelPeak.count != nch { channelPeak = [Float](repeating: 0, count: nch) }
        for c in 0..<nch {
            var sum: Float = 0
            let n = Int(buffer.frameLength)
            for i in 0..<n { sum += src[c][i] * src[c][i] }
            channelPeak[c] = max(channelPeak[c], (sum / Float(max(1, n))).squareRoot())
        }
        if Date().timeIntervalSince(lastChannelLog) > 3 {
            if (channelPeak.max() ?? 0) > 0.01 {
                EventLog.write("channel levels: " + channelPeak.map { String(format: "%.3f", $0) }.joined(separator: " "))
                lastChannelLog = Date()
            }
            channelPeak = [Float](repeating: 0, count: nch)
        }
        // use the first channel only (echo-cancelled voice-processing input can be multi-channel)
        guard let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength),
              let dst = mono.floatChannelData?[0] else { return }
        mono.frameLength = buffer.frameLength
        dst.update(from: src[0], count: Int(buffer.frameLength))
        let ratio = outFormat.sampleRate / monoFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(mono.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return mono
        }
        guard error == nil, out.frameLength > 0, let ch = out.floatChannelData?[0] else { return }
        let samples = Array(UnsafeBufferPointer(start: ch, count: Int(out.frameLength)))
        var sum: Float = 0
        for s in samples { sum += s * s }
        onAudio?(samples, sqrt(sum / Float(samples.count)))
    }
}
