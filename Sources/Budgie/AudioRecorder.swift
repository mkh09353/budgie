import AVFoundation
import CoreAudio

/// Captures microphone audio while the key is held, then writes it out as a
/// 16 kHz mono 16-bit WAV for the Punctuated engine to transcribe.
final class AudioRecorder {
    /// Called on the main thread with a live input level (0...1) while recording.
    var onLevel: ((Float) -> Void)?
    /// Called from the audio tap with each captured buffer.
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    /// Called on the main thread, once per recording, with the uptime at
    /// which the first buffer arrived.
    var onFirstBuffer: ((TimeInterval) -> Void)?
    /// How long the last `start()` took, step by step. Written on the mic
    /// queue; read it on the main thread only after `stop()` has returned.
    private(set) var lastStartTiming = MicStartTiming()

    private let engine = AVAudioEngine()
    /// Opening the input device can take seconds when macOS is slow to bring
    /// it up, so the engine is only ever touched on this queue, never on main
    /// (where it froze the app and dropped key presses).
    private let queue = DispatchQueue(label: "com.maxheadley.budgie.mic", qos: .userInitiated)
    private let lock = NSCondition()
    private var buffers: [AVAudioPCMBuffer] = []
    private var inputFormat: AVAudioFormat?
    private var recording = false
    private var activeCallbacks = 0
    private var heardFirstBuffer = false
    private var configurationObserver: NSObjectProtocol?

    init() {
        // An input switch (AirPods connecting, a USB mic unplugged) makes the
        // next start reopen a different device, often slowly.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            Log.info(.audio, "audio configuration changed; input is now \(Self.defaultInputDescription())")
            self?.prewarm(reason: "input changed")
        }
    }

    /// Opens the input device without capturing anything, so the next press
    /// doesn't pay for it. Leaves the engine in the same state a finished
    /// dictation does (prepared, not running), so the mic indicator stays off.
    func prewarm(reason: String) {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        queue.async { [self] in
            lock.lock()
            let busy = recording
            lock.unlock()
            guard !busy else { return }
            let started = Log.uptime
            let format = engine.inputNode.inputFormat(forBus: 0)
            if format.sampleRate > 0 { engine.prepare() }
            Log.debug(.audio, "mic warmed (\(reason)) in \(Log.ms(Log.uptime - started)): "
                + "\(Self.defaultInputDescription()) @ \(Int(format.sampleRate)) Hz")
        }
    }

    deinit {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
    }

    /// Starts capture on the mic queue and returns at once. `ready` runs on
    /// the main thread once the microphone is open (or failed to open).
    func start(ready: @escaping (MicStartTiming) -> Void = { _ in }) {
        queue.async { [self] in
            startOnQueue()
            let timing = lastStartTiming
            DispatchQueue.main.async { ready(timing) }
        }
    }

    private func startOnQueue() {
        lock.lock()
        guard !recording else {
            lock.unlock()
            return
        }
        buffers.removeAll()
        recording = true
        heardFirstBuffer = false
        lock.unlock()

        var timing = MicStartTiming()
        var stepStart = Log.uptime
        func step() -> TimeInterval {
            let now = Log.uptime
            defer { stepStart = now }
            return now - stepStart
        }
        defer {
            timing.device = Self.defaultInputDescription()
            timing.readyAt = Log.uptime
            lastStartTiming = timing
            Log.debug(.audio, "mic started: \(timing.summary)")
        }

        let input = engine.inputNode
        let format = input.inputFormat(forBus: 0)
        timing.inputNode = step()
        timing.sampleRate = format.sampleRate
        guard format.sampleRate > 0 else {
            Log.error(.audio, "no input format — is microphone access granted?")
            lock.lock(); recording = false; lock.unlock()
            return
        }
        inputFormat = format

        input.installTap(
            onBus: 0,
            bufferSize: AVAudioFrameCount(StreamingRuntimePolicy.audioTapBufferFrames),
            format: format
        ) { [weak self] buffer, _ in
            guard let self, let copy = buffer.copy() as? AVAudioPCMBuffer else { return }
            self.lock.lock()
            guard self.recording else {
                self.lock.unlock()
                return
            }
            self.activeCallbacks += 1
            let onBuffer = self.onBuffer
            if !self.heardFirstBuffer {
                self.heardFirstBuffer = true
                let heard = Log.uptime
                DispatchQueue.main.async { self.onFirstBuffer?(heard) }
            }
            if onBuffer == nil {
                self.buffers.append(copy)
            }
            self.lock.unlock()

            if let onBuffer {
                // Live mode owns the copied buffer and processes it immediately;
                // keeping a second copy for a WAV that will never be written
                // makes memory grow for the full duration of the dictation.
                onBuffer(copy)
            }
            self.reportLevel(of: buffer)

            self.lock.lock()
            self.activeCallbacks -= 1
            if self.activeCallbacks == 0 {
                self.lock.broadcast()
            }
            self.lock.unlock()
        }

        timing.installTap = step()

        do {
            try engine.start()
            timing.engineStart = step()
        } catch {
            timing.engineStart = step()
            Log.error(.audio, "audio engine failed to start: \(error)")
            lock.lock(); recording = false; lock.unlock()
            input.removeTap(onBus: 0)
            waitForActiveCallbacks()
        }
    }

    /// Stops capture and returns the WAV file URL, or nil if nothing usable.
    /// Waits for a start that is still opening the mic to finish first.
    func stop(shouldWriteWav: Bool = true) -> URL? {
        queue.sync { stopOnQueue(shouldWriteWav: shouldWriteWav) }
    }

    private func stopOnQueue(shouldWriteWav: Bool) -> URL? {
        lock.lock()
        guard recording else {
            lock.unlock()
            return nil
        }
        recording = false
        lock.unlock()

        engine.inputNode.removeTap(onBus: 0)
        engine.stop()

        lock.lock()
        while activeCallbacks > 0 {
            lock.wait()
        }
        let captured = buffers
        buffers.removeAll()
        lock.unlock()
        DispatchQueue.main.async { self.onLevel?(0) }
        guard shouldWriteWav else { return nil }
        return writeWav(from: captured)
    }

    private func waitForActiveCallbacks() {
        lock.lock()
        while activeCallbacks > 0 {
            lock.wait()
        }
        lock.unlock()
    }

    /// Computes an RMS level from a buffer and maps it to a perceptual 0...1
    /// scale (roughly -50 dB ... 0 dB), then reports it on the main thread.
    private func reportLevel(of buffer: AVAudioPCMBuffer) {
        guard let channel = buffer.floatChannelData?[0] else { return }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return }

        var sum: Float = 0
        for i in 0..<count {
            let sample = channel[i]
            sum += sample * sample
        }
        let rms = (sum / Float(count)).squareRoot()
        let db = 20 * log10(max(rms, 1e-7))
        let level = max(0, min(1, (db + 50) / 50))
        DispatchQueue.main.async { self.onLevel?(level) }
    }

    /// The default input's name and transport, e.g. "AirPods Pro (Bluetooth)".
    /// Bluetooth mics in particular can take a second or more to open.
    static func defaultInputDescription() -> String {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        ) == noErr, deviceID != 0 else { return "no input device" }

        var name: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        address.mSelector = kAudioObjectPropertyName
        let deviceName = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &name) == noErr
            ? (name?.takeRetainedValue() as String?) ?? "unnamed input"
            : "unnamed input"

        var transport: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        address.mSelector = kAudioDevicePropertyTransportType
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport) == noErr else {
            return deviceName
        }
        let kind: String
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn:     kind = "built-in"
        case kAudioDeviceTransportTypeBluetooth,
             kAudioDeviceTransportTypeBluetoothLE: kind = "Bluetooth"
        case kAudioDeviceTransportTypeUSB:         kind = "USB"
        case kAudioDeviceTransportTypeVirtual:     kind = "virtual"
        case kAudioDeviceTransportTypeAggregate:   kind = "aggregate"
        case kAudioDeviceTransportTypeContinuityCaptureWired,
             kAudioDeviceTransportTypeContinuityCaptureWireless: kind = "Continuity"
        default:                                   kind = "other"
        }
        return "\(deviceName) (\(kind))"
    }

    private func writeWav(from chunks: [AVAudioPCMBuffer]) -> URL? {
        guard let inFmt = inputFormat, !chunks.isEmpty else { return nil }

        let totalFrames = chunks.reduce(AVAudioFrameCount(0)) { $0 + $1.frameLength }
        guard Double(totalFrames) >= inFmt.sampleRate * Config.minRecordingSeconds else { return nil }

        // Concatenate every captured chunk into one contiguous buffer.
        guard let combined = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: totalFrames) else { return nil }
        var offset = 0
        let channels = Int(inFmt.channelCount)
        for chunk in chunks {
            guard let src = chunk.floatChannelData, let dst = combined.floatChannelData else { continue }
            let frames = Int(chunk.frameLength)
            for ch in 0..<channels {
                memcpy(dst[ch] + offset, src[ch], frames * MemoryLayout<Float>.size)
            }
            offset += frames
        }
        combined.frameLength = totalFrames

        // Resample to 16 kHz mono.
        guard let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inFmt, to: outFmt) else { return nil }

        let outCapacity = AVAudioFrameCount(Double(totalFrames) * 16_000.0 / inFmt.sampleRate) + 4096
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: outCapacity) else { return nil }

        var supplied = false
        var convError: NSError?
        let status = converter.convert(to: outBuf, error: &convError) { _, outStatus in
            if supplied {
                outStatus.pointee = .endOfStream
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return combined
        }
        if status == .error {
            Log.error(.audio, "resample failed: \(String(describing: convError))")
            return nil
        }

        // Write a 16-bit PCM WAV; AVAudioFile converts the float buffer on write.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("budgie-\(UUID().uuidString).wav")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings)
            try file.write(from: outBuf)
            return url
        } catch {
            Log.error(.audio, "failed to write WAV: \(error)")
            return nil
        }
    }
}
