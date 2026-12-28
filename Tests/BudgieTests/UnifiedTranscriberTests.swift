import AVFoundation
import XCTest
@testable import Budgie

/// Live+ (Parakeet Unified English on transcribe.cpp). Skipped unless the
/// library (tools/build-transcribe.sh) and the model are present.
final class UnifiedTranscriberTests: XCTestCase {
    private func requireEngine() throws {
        guard UnifiedTranscriber.libraryAvailable, UnifiedTranscriber.modelAvailable else {
            throw XCTSkip("Live+ needs libbudgie_transcribe.dylib and the Parakeet Unified model")
        }
    }

    /// Says "The first number is four. The second number is one." at 16 kHz
    /// (Live+ writes the numbers as digits).
    private func numbersSpeech() throws -> [Float] {
        let url = try XCTUnwrap(Bundle.module.url(
            forResource: "numbers", withExtension: "wav", subdirectory: "Fixtures"
        ))
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)
        ))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    private func words(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    func testStreamsPunctuatedTextThatOnlyGrows() throws {
        try requireEngine()
        let library = try TranscribeLibrary(path: Config.transcribeLibraryPath)
        let model = try TranscribeModel(library: library, path: Config.unifiedModelPath)

        // Two phrases with a pause between, in one held-key session.
        let speech = try numbersSpeech()
        let audio = speech + Array(repeating: Float(0), count: 16_000) + speech
        try model.beginStream(
            chunkMs: Config.unifiedStreamChunkMs, rightMs: Config.unifiedStreamRightMs, vocabulary: []
        )
        var previous = ""
        for start in stride(from: 0, to: audio.count, by: 4_000) {
            let text = try model.feed(audio[start..<min(start + 4_000, audio.count)])
            XCTAssertTrue(text.hasPrefix(previous), "rewrote \"\(previous)\" as \"\(text)\"")
            previous = text
        }
        let final = try model.finishStream()

        let phrase = "the first number is 4 the second number is 1"
        XCTAssertEqual(words(final), phrase + " " + phrase)
        XCTAssertTrue(final.hasPrefix("The first"), final)
        XCTAssertTrue(final.contains("."), final)
    }

    func testWholeClipUsesVocabulary() throws {
        try requireEngine()
        let library = try TranscribeLibrary(path: Config.transcribeLibraryPath)
        let model = try TranscribeModel(library: library, path: Config.unifiedModelPath)
        let text = try model.transcribe(try numbersSpeech(), vocabulary: ["Medsender", "Codex"])
        XCTAssertEqual(words(text), "the first number is 4 the second number is 1")
    }

    /// The engine as AppDelegate drives it: 48 kHz mic buffers in, partials
    /// on the main thread, final text from `finish`, then a second session.
    func testEngineSessionsResampleAndReportPartials() throws {
        try requireEngine()
        let engine = UnifiedTranscriber()
        defer { engine.shutdown(wait: true) }
        var partials: [String] = []
        engine.onPartial = { partials.append($0) }

        let speech = try numbersSpeech()
        let micFormat = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false
        ))
        let upsampled = speech.flatMap { [$0, $0, $0] }

        for _ in 0..<2 {
            partials.removeAll()
            engine.beginSession(vocabulary: ["Ruhma"])
            for start in stride(from: 0, to: upsampled.count, by: 4_800) {
                let slice = upsampled[start..<min(start + 4_800, upsampled.count)]
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(
                    pcmFormat: micFormat, frameCapacity: AVAudioFrameCount(slice.count)
                ))
                buffer.frameLength = AVAudioFrameCount(slice.count)
                slice.withUnsafeBufferPointer {
                    buffer.floatChannelData![0].update(from: $0.baseAddress!, count: slice.count)
                }
                engine.append(buffer)
            }
            let final = try engine.finish()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))

            XCTAssertEqual(words(final), "the first number is 4 the second number is 1")
            XCTAssertFalse(partials.isEmpty, "no live text while speaking")
            for (earlier, later) in zip(partials, partials.dropFirst()) {
                XCTAssertTrue(later.hasPrefix(earlier), "partial rewrote \"\(earlier)\" as \"\(later)\"")
            }
        }
    }

    func testCancelledSessionLeavesEngineUsable() throws {
        try requireEngine()
        let engine = UnifiedTranscriber()
        defer { engine.shutdown(wait: true) }
        let speech = try numbersSpeech()
        let format = PCMResampler.outputFormat

        func feed(_ samples: [Float]) throws {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(
                pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)
            ))
            buffer.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer {
                buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count)
            }
            engine.append(buffer)
        }

        engine.beginSession(vocabulary: [])
        try feed(Array(speech.prefix(16_000)))
        engine.cancelSession()

        engine.beginSession(vocabulary: [])
        try feed(speech)
        XCTAssertEqual(words(try engine.finish()), "the first number is 4 the second number is 1")
    }
}
