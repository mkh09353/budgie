import AVFoundation
import CryptoKit
import Darwin
import Foundation

/// Live+ mode: NVIDIA's Parakeet Unified English model on transcribe.cpp.
///
/// Works like `StreamingTranscriber` (the same calls, used the same way by
/// `AppDelegate`), but the model streams punctuated, capitalized text and
/// runs on the GPU. Each partial is the whole transcript so far, and the
/// model only ever appends to it. The model is downloaded on first use and
/// unloaded after `Config.idleTeardownSeconds` idle; reloading it takes well
/// under a second, and audio waits on the engine queue meanwhile.
final class UnifiedTranscriber: @unchecked Sendable {
    var onWarmChange: ((Bool) -> Void)?
    var onPartial: ((String) -> Void)?

    /// Audio is handed to the model in pieces this big (0.25 s).
    private static let feedChunkSampleCount = 4_000
    /// Unlike Live's 0.35 s, up to 4 s of audio waits while the model loads
    /// or catches up: it runs about five times faster than real time, and the
    /// first words of a dictation matter more than a moment's delay.
    private static let maximumPendingAudioSeconds = 4.0
    private static let maximumPendingBufferCount = 256

    private let queue = DispatchQueue(label: "com.maxheadley.budgie.unified")
    /// Each buffer carries the session it was recorded for, so audio for a
    /// new session never feeds the stream of one being cancelled.
    private let pendingBuffers = CoalescingQueue<(session: Int, buffer: AVAudioPCMBuffer)>(
        capacity: maximumPendingBufferCount
    )
    private let currentSession = LockedCounter()
    /// Buffers for a session that hasn't started on the queue yet, taken by
    /// the previous session's drain. Fed once that session begins.
    private var earlyBuffers: [(session: Int, buffer: AVAudioPCMBuffer)] = []
    private let resampler = PCMResampler()

    private var library: TranscribeLibrary?
    private var model: TranscribeModel?
    private var streaming = false
    private var pendingError: Error?
    private var transcript = ""
    private var pendingSamples: [Float] = []
    /// See `StreamingTranscriber`: partials from a cancelled session are dropped.
    private var mainGeneration = 0
    private var queueGeneration = 0
    private var idleTimer: Timer?

    static var modelAvailable: Bool {
        FileManager.default.fileExists(atPath: Config.unifiedModelPath)
    }

    static var libraryAvailable: Bool {
        FileManager.default.fileExists(atPath: Config.transcribeLibraryPath)
    }

    func warmUp() {
        queue.async {
            do {
                try self.ensureLoaded()
            } catch {
                self.setWarm(false)
                Log.error(.engine, "Live+ warm-up failed: \(error)")
            }
            self.scheduleIdleShutdown()
        }
    }

    /// Downloads the model if needed (reporting 0...1 progress on the main
    /// thread), then loads it.
    func prepareForActivation(
        progress: @escaping (Double) -> Void,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        queue.async {
            do {
                if !Self.modelAvailable {
                    try UnifiedModelDownload.run(progress: progress)
                }
                try self.ensureLoaded()
                self.scheduleIdleShutdown()
                DispatchQueue.main.async { completion(.success(())) }
            } catch {
                self.setWarm(false)
                Log.error(.engine, "Live+ model preparation failed: \(error)")
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    /// `vocabulary` is passed to the model as custom terms. (Version 0.6
    /// applies them to whole-clip runs; streaming ignores them, and Budgie's
    /// own vocabulary corrector fixes the text either way.)
    func beginSession(vocabulary: [String]) {
        pendingBuffers.reset()
        mainGeneration += 1
        let generation = mainGeneration
        currentSession.set(generation)
        let requested = Log.uptime
        cancelIdleShutdown()
        queue.async {
            let waited = Log.uptime - requested
            if waited > 0.1 {
                Log.warning(.engine, "Live+ session waited \(Log.ms(waited)) for the engine queue")
            }
            self.queueGeneration = generation
            self.pendingError = nil
            self.transcript = ""
            self.pendingSamples.removeAll(keepingCapacity: true)
            do {
                let wasLoaded = self.model != nil
                let started = Log.uptime
                try self.ensureLoaded()
                guard let model = self.model else { throw StreamingTranscriberError.notLoaded }
                try model.beginStream(
                    chunkMs: Config.unifiedStreamChunkMs,
                    rightMs: Config.unifiedStreamRightMs,
                    vocabulary: vocabulary
                )
                self.streaming = true
                let early = self.earlyBuffers.filter { $0.session == generation }
                self.earlyBuffers.removeAll()
                if !early.isEmpty { try self.feedBuffers(early.map(\.buffer), to: model) }
                let elapsed = Log.uptime - started
                if !wasLoaded {
                    Log.info(.engine, "Live+ model loaded at key press; session ready after \(Log.ms(elapsed))")
                } else {
                    Log.debug(.engine, "Live+ session ready in \(Log.ms(elapsed)) (queue wait \(Log.ms(waited)))")
                }
            } catch {
                self.earlyBuffers.removeAll()
                self.pendingError = error
                self.setWarm(false)
                Log.error(.engine, "Live+ session failed to start: \(error)")
            }
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        let frames = max(1, Int(buffer.frameLength))
        let limit = max(1, Int(Self.maximumPendingAudioSeconds * buffer.format.sampleRate / Double(frames)))
        switch pendingBuffers.enqueue((currentSession.value, buffer), limit: limit) {
        case .scheduleDrain:
            queue.async { self.drainPendingBuffers() }
        case .queued, .replacedOldest:
            break
        }
    }

    /// Flushes the stream and returns the final transcript. Blocks the
    /// calling (background) queue.
    func finish() throws -> String {
        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<String, Error> = .success("")

        queue.async {
            defer { semaphore.signal() }
            do {
                self.drainPendingBuffers()
                if let pendingError = self.pendingError { throw pendingError }
                guard let model = self.model, self.streaming else {
                    throw StreamingTranscriberError.notLoaded
                }
                try self.feedPendingSamples(to: model, flush: true)
                self.streaming = false
                let final = try model.finishStream()
                self.pendingSamples.removeAll(keepingCapacity: true)
                result = .success(final.trimmingCharacters(in: .whitespacesAndNewlines))
            } catch {
                self.streaming = false
                self.model?.cancelStream()
                result = .failure(error)
            }
        }

        semaphore.wait()
        scheduleIdleShutdown()
        return try result.get()
    }

    func cancelSession() {
        mainGeneration += 1
        currentSession.set(mainGeneration)
        queue.async {
            self.pendingError = nil
            self.transcript = ""
            self.pendingSamples.removeAll(keepingCapacity: true)
            self.pendingBuffers.reset()
            if self.streaming {
                self.model?.cancelStream()
                self.streaming = false
            }
        }
        scheduleIdleShutdown()
    }

    /// Frees the model. Must run before the app exits: ggml's Metal backend
    /// asserts at process exit if a model is still loaded.
    func shutdown(wait: Bool = false) {
        cancelIdleShutdown()
        if wait {
            queue.sync { self.shutdownOnQueue() }
        } else {
            queue.async { self.shutdownOnQueue() }
        }
    }

    private func ensureLoaded() throws {
        if model != nil {
            setWarm(true)
            return
        }

        let libraryPath = Config.transcribeLibraryPath
        guard FileManager.default.fileExists(atPath: libraryPath) else {
            throw StreamingTranscriberError.libraryMissing(libraryPath)
        }
        let modelPath = Config.unifiedModelPath
        guard FileManager.default.fileExists(atPath: modelPath) else {
            throw StreamingTranscriberError.modelFileMissing(modelPath)
        }

        let started = Log.uptime
        let library = try self.library ?? TranscribeLibrary(path: libraryPath)
        self.library = library
        let model = try TranscribeModel(library: library, path: modelPath)
        self.model = model
        Log.info(.engine, "Live+ model loaded in \(Log.ms(Log.uptime - started)) on \(model.backend) "
            + "(transcribe.cpp \(library.version))")
        setWarm(true)
    }

    private func shutdownOnQueue() {
        if streaming { model?.cancelStream() }
        streaming = false
        // The library stays open: dlclose would run ggml's exit-time
        // teardown early. Freeing the model releases its memory.
        model = nil
        pendingError = nil
        transcript = ""
        pendingSamples.removeAll(keepingCapacity: true)
        pendingBuffers.reset()
        earlyBuffers.removeAll()
        resampler.reset()
        setWarm(false)
    }

    private func drainPendingBuffers() {
        guard pendingError == nil else {
            pendingBuffers.reset()
            return
        }

        do {
            while true {
                let batch = pendingBuffers.takeBatch()
                if batch.didOverflow {
                    Log.warning(.engine, "Live+ discarded stale audio while the machine was busy")
                }
                guard !batch.elements.isEmpty else { return }

                earlyBuffers.append(contentsOf: batch.elements.filter { $0.session > queueGeneration })
                let current = batch.elements.filter { $0.session == queueGeneration }
                guard !current.isEmpty else { continue }
                guard let model, streaming else { throw StreamingTranscriberError.notLoaded }
                try feedBuffers(current.map(\.buffer), to: model)
            }
        } catch {
            pendingError = error
            pendingSamples.removeAll(keepingCapacity: true)
            pendingBuffers.reset()
            Log.error(.engine, "Live+ chunk failed: \(error)")
        }
    }

    private func feedBuffers(_ buffers: [AVAudioPCMBuffer], to model: TranscribeModel) throws {
        for buffer in buffers {
            pendingSamples.append(contentsOf: try resampler.samples(from: buffer))
        }
        try feedPendingSamples(to: model, flush: false)
    }

    private func feedPendingSamples(to model: TranscribeModel, flush: Bool) throws {
        let chunkSize = Self.feedChunkSampleCount
        var consumed = 0
        while pendingSamples.count - consumed >= chunkSize {
            let end = consumed + chunkSize
            try feed(pendingSamples[consumed..<end], to: model)
            consumed = end
        }
        if flush, consumed < pendingSamples.count {
            try feed(pendingSamples[consumed...], to: model)
            consumed = pendingSamples.count
        }
        if consumed > 0 {
            pendingSamples.removeFirst(consumed)
        }
    }

    private func feed(_ samples: ArraySlice<Float>, to model: TranscribeModel) throws {
        guard !samples.isEmpty else { return }
        let started = Log.uptime
        let text = try model.feed(samples)
        let elapsed = Log.uptime - started
        let audioDuration = Double(samples.count) / PCMResampler.outputFormat.sampleRate
        if elapsed > audioDuration {
            Log.warning(.engine, "Live+ feed lag — \(Log.ms(elapsed)) inference for \(Log.ms(audioDuration)) audio")
        }
        if text != transcript {
            transcript = text
            emitPartial(text)
        }
    }

    private func setWarm(_ warm: Bool) {
        DispatchQueue.main.async { self.onWarmChange?(warm) }
    }

    private func emitPartial(_ partial: String) {
        let text = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let generation = queueGeneration
        DispatchQueue.main.async {
            guard generation == self.mainGeneration else { return }
            self.onPartial?(text)
        }
    }

    private func scheduleIdleShutdown() {
        DispatchQueue.main.async {
            self.idleTimer?.invalidate()
            self.idleTimer = Timer.scheduledTimer(
                withTimeInterval: Config.idleTeardownSeconds, repeats: false
            ) { [weak self] _ in
                Log.info(.engine, "Live+ model unloaded after idling; the next dictation reloads it")
                self?.shutdown()
            }
        }
    }

    private func cancelIdleShutdown() {
        let cancel = { self.idleTimer?.invalidate(); self.idleTimer = nil }
        if Thread.isMainThread { cancel() } else { DispatchQueue.main.async(execute: cancel) }
    }
}

/// An integer read on the audio thread and written on the main thread.
private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func set(_ newValue: Int) {
        lock.lock()
        stored = newValue
        lock.unlock()
    }
}

// MARK: - Model download

/// Fetches the Live+ model into the model cache, checking its size and
/// SHA-256 before it is moved into place.
enum UnifiedModelDownload {
    static func run(progress: @escaping (Double) -> Void) throws {
        let fileManager = FileManager.default
        let destination = Config.unifiedModelCacheURL
        let directory = Config.modelCacheDirectoryURL
        let temporary = directory.appendingPathComponent(".\(Config.unifiedModelFileName).download")
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: destination.path) { return }

        try? fileManager.removeItem(at: temporary)
        Log.info(.engine, "downloading Live+ model to \(destination.path)")

        let semaphore = DispatchSemaphore(value: 0)
        var failure: Error?
        let task = URLSession.shared.downloadTask(with: Config.unifiedModelDownloadURL) { url, response, error in
            defer { semaphore.signal() }
            if let error {
                failure = StreamingTranscriberError.modelDownloadFailed(error.localizedDescription)
                return
            }
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                failure = StreamingTranscriberError.modelDownloadFailed("HTTP \(http.statusCode)")
                return
            }
            guard let url else {
                failure = StreamingTranscriberError.modelDownloadFailed("download produced no file")
                return
            }
            do {
                try fileManager.moveItem(at: url, to: temporary)
            } catch {
                failure = StreamingTranscriberError.modelDownloadFailed(error.localizedDescription)
            }
        }
        let observation = task.progress.observe(\.fractionCompleted) { taskProgress, _ in
            let fraction = taskProgress.fractionCompleted
            DispatchQueue.main.async { progress(fraction) }
        }
        task.resume()
        semaphore.wait()
        observation.invalidate()
        if let failure { throw failure }

        do {
            try verify(temporary)
            try? fileManager.removeItem(at: destination)
            try fileManager.moveItem(at: temporary, to: destination)
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw error
        }
        Log.info(.engine, "Live+ model ready at \(destination.path)")
    }

    private static func verify(_ url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? -1
        guard size == Config.unifiedModelByteCount else {
            throw StreamingTranscriberError.modelDownloadFailed("unexpected size \(size) bytes")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try handle.read(upToCount: 8 << 20), !data.isEmpty {
            hasher.update(data: data)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == Config.unifiedModelSHA256 else {
            throw StreamingTranscriberError.modelDownloadFailed("checksum mismatch")
        }
    }
}

// MARK: - transcribe.cpp C API

/// dlopen wrapper around libbudgie_transcribe.dylib's flat C API
/// (tools/transcribe-shim/budgie_transcribe.c). Never closed once opened:
/// the library's Metal backend tears itself down at process exit.
final class TranscribeLibrary {
    typealias AbiVersion = @convention(c) () -> CInt
    typealias Version = @convention(c) () -> UnsafePointer<CChar>?
    typealias Load = @convention(c) (UnsafePointer<CChar>?, UnsafeMutablePointer<CChar>?, CInt) -> OpaquePointer?
    typealias Free = @convention(c) (OpaquePointer?) -> Void
    typealias HandleString = @convention(c) (OpaquePointer?) -> UnsafePointer<CChar>?
    typealias Transcribe = @convention(c) (
        OpaquePointer?, UnsafePointer<Float>?, CInt, UnsafePointer<CChar>?
    ) -> UnsafeMutablePointer<CChar>?
    typealias StreamBegin = @convention(c) (OpaquePointer?, CInt, CInt, UnsafePointer<CChar>?) -> CInt
    typealias StreamFeed = @convention(c) (OpaquePointer?, UnsafePointer<Float>?, CInt) -> UnsafeMutablePointer<CChar>?
    typealias StreamFinalize = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?
    typealias StreamCancel = @convention(c) (OpaquePointer?) -> Void
    typealias FreeString = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void

    let version: String
    let load: Load
    let free: Free
    let lastError: HandleString
    let backend: HandleString
    let transcribe: Transcribe
    let streamBegin: StreamBegin
    let streamFeed: StreamFeed
    let streamFinalize: StreamFinalize
    let streamCancel: StreamCancel
    let freeString: FreeString

    init(path: String) throws {
        guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            let message = dlerror().map { String(cString: $0) } ?? "unknown dlopen error"
            throw StreamingTranscriberError.libraryLoadFailed(path, message)
        }
        func symbol<T>(_ name: String) throws -> T {
            guard let raw = dlsym(handle, name) else {
                throw StreamingTranscriberError.symbolMissing(name)
            }
            return unsafeBitCast(raw, to: T.self)
        }
        do {
            let abi: AbiVersion = try symbol("btc_abi_version")
            guard abi() == 1 else {
                throw StreamingTranscriberError.libraryLoadFailed(path, "unsupported wrapper ABI \(abi())")
            }
            let version: Version = try symbol("btc_version")
            self.version = version().map { String(cString: $0) } ?? "?"
            load = try symbol("btc_load")
            free = try symbol("btc_free")
            lastError = try symbol("btc_last_error")
            backend = try symbol("btc_backend")
            transcribe = try symbol("btc_transcribe")
            streamBegin = try symbol("btc_stream_begin")
            streamFeed = try symbol("btc_stream_feed")
            streamFinalize = try symbol("btc_stream_finalize")
            streamCancel = try symbol("btc_stream_cancel")
            freeString = try symbol("btc_free_string")
        } catch {
            dlclose(handle)
            throw error
        }
    }
}

/// One loaded model with its session. Use from one thread at a time.
final class TranscribeModel {
    private let library: TranscribeLibrary
    private let handle: OpaquePointer

    init(library: TranscribeLibrary, path: String) throws {
        self.library = library
        var error = [CChar](repeating: 0, count: 512)
        let loaded = path.withCString { library.load($0, &error, CInt(error.count)) }
        guard let loaded else {
            let message = String(cString: error)
            throw StreamingTranscriberError.contextLoadFailed(message.isEmpty ? path : message)
        }
        handle = loaded
    }

    deinit {
        library.free(handle)
    }

    var backend: String {
        library.backend(handle).map { String(cString: $0) } ?? "?"
    }

    private var lastErrorMessage: String {
        let message = library.lastError(handle).map { String(cString: $0) } ?? ""
        return message.isEmpty ? "unknown error" : message
    }

    /// Whole-clip transcription of 16 kHz mono PCM.
    func transcribe(_ samples: [Float], vocabulary: [String] = []) throws -> String {
        let result = samples.withUnsafeBufferPointer { buffer in
            Self.withTerms(vocabulary) { library.transcribe(handle, buffer.baseAddress, CInt(buffer.count), $0) }
        }
        return try take(result, failure: .transcribeFailed(lastErrorMessage))
    }

    func beginStream(chunkMs: Int32, rightMs: Int32, vocabulary: [String]) throws {
        let status = Self.withTerms(vocabulary) {
            library.streamBegin(handle, CInt(chunkMs), CInt(rightMs), $0)
        }
        guard status == 0 else {
            throw StreamingTranscriberError.streamStartFailed(lastErrorMessage)
        }
    }

    /// Feeds 16 kHz mono PCM; returns the whole transcript so far.
    func feed(_ samples: ArraySlice<Float>) throws -> String {
        guard samples.count <= Int(CInt.max) else {
            throw StreamingTranscriberError.streamFeedFailed("too many samples")
        }
        let result = samples.withUnsafeBufferPointer {
            library.streamFeed(handle, $0.baseAddress, CInt($0.count))
        }
        return try take(result, failure: .streamFeedFailed(lastErrorMessage))
    }

    func finishStream() throws -> String {
        try take(library.streamFinalize(handle), failure: .streamFinalizeFailed(lastErrorMessage))
    }

    func cancelStream() {
        library.streamCancel(handle)
    }

    private func take(
        _ pointer: UnsafeMutablePointer<CChar>?,
        failure: @autoclosure () -> StreamingTranscriberError
    ) throws -> String {
        guard let pointer else { throw failure() }
        defer { library.freeString(pointer) }
        return String(cString: pointer)
    }

    /// Newline-separated custom terms, or NULL for none.
    private static func withTerms<T>(_ terms: [String], _ body: (UnsafePointer<CChar>?) -> T) -> T {
        let cleaned = terms
            .map { $0.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return body(nil) }
        return cleaned.joined(separator: "\n").withCString(body)
    }
}
