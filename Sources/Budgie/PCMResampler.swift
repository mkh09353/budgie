import AVFoundation

/// Converts microphone buffers to the 16 kHz mono float PCM the speech
/// engines take, reusing one converter while the input format stays the same.
/// Not thread-safe: each engine keeps its own and uses it on its queue.
final class PCMResampler {
    static let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!

    private var converter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?

    func samples(from buffer: AVAudioPCMBuffer) throws -> [Float] {
        let outputFormat = Self.outputFormat
        if isOutputFormat(buffer.format) {
            return try Self.floatSamples(from: buffer)
        }

        let converter: AVAudioConverter
        if let existing = self.converter,
           let inputFormat = converterInputFormat,
           formatsMatch(inputFormat, buffer.format) {
            existing.reset()
            converter = existing
        } else {
            guard let created = AVAudioConverter(from: buffer.format, to: outputFormat) else {
                throw StreamingTranscriberError.resampleFailed("could not create converter")
            }
            self.converter = created
            converterInputFormat = buffer.format
            converter = created
        }

        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 4096
        guard let converted = AVAudioPCMBuffer(
            pcmFormat: outputFormat,
            frameCapacity: capacity
        ) else {
            throw StreamingTranscriberError.resampleFailed("could not allocate output buffer")
        }

        var suppliedInput = false
        var conversionError: NSError?
        let status = converter.convert(to: converted, error: &conversionError) { _, outStatus in
            if suppliedInput {
                outStatus.pointee = .endOfStream
                return nil
            }
            suppliedInput = true
            outStatus.pointee = .haveData
            return buffer
        }

        if status == .error {
            throw StreamingTranscriberError.resampleFailed(
                conversionError?.localizedDescription ?? "unknown converter error"
            )
        }

        return try Self.floatSamples(from: converted)
    }

    /// Drops the cached converter (when an engine shuts down).
    func reset() {
        converter = nil
        converterInputFormat = nil
    }

    private func isOutputFormat(_ format: AVAudioFormat) -> Bool {
        format.commonFormat == .pcmFormatFloat32 &&
            format.channelCount == 1 &&
            abs(format.sampleRate - Self.outputFormat.sampleRate) < 0.5
    }

    private func formatsMatch(_ lhs: AVAudioFormat, _ rhs: AVAudioFormat) -> Bool {
        lhs.commonFormat == rhs.commonFormat &&
            lhs.channelCount == rhs.channelCount &&
            lhs.isInterleaved == rhs.isInterleaved &&
            abs(lhs.sampleRate - rhs.sampleRate) < 0.5
    }

    private static func floatSamples(from buffer: AVAudioPCMBuffer) throws -> [Float] {
        let count = Int(buffer.frameLength)
        guard count > 0 else { return [] }
        guard let channel = buffer.floatChannelData?[0] else {
            throw StreamingTranscriberError.invalidPCMBuffer
        }
        return Array(UnsafeBufferPointer(start: channel, count: count))
    }
}
