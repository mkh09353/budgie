import Foundation

/// Paths to the local speech models and the parakeet.cpp C library.
///
/// `build.sh` bundles the parakeet.cpp C library and the streaming GGUF model
/// inside `Budgie.app`, rewriting the library rpaths to `@rpath`, so Live mode
/// is self-contained. Punctuated mode resolves to a cached model in
/// Application Support, downloading it on first use.
enum Config {
    /// Repo root, derived from this source file's compile-time location, used
    /// only for the `swift run` dev fallback below. `ParakeetCpp/` and `models/`
    /// live inside the repo (see the README), so this resolves them wherever the
    /// repo is checked out — no hard-coded path to go stale.
    private static let devRoot: String = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // Sources/Budgie/
        .deletingLastPathComponent()   // Sources/
        .deletingLastPathComponent()   // repo root
        .path

    private static let runningFromAppBundle = Bundle.main.bundleURL.pathExtension == "app"

    /// The Punctuated-mode model: Moondream's parakeet-redux, a ternary
    /// (1.58-bit) Parakeet TDT 0.6b v3, kept packed and run on parakeet.cpp's
    /// native ternary CPU kernel. It is CPU-only and offline-only (no
    /// streaming), which matches how Budgie runs it. It is not bundled;
    /// Punctuated mode downloads it into Application Support on first use.
    static let standardModelFileName = "redux-packed.gguf"

    static let standardModelDownloadURL = URL(
        string: "https://huggingface.co/mudler/parakeet-cpp-gguf/resolve/main/redux-packed.gguf"
    )!

    /// Punctuated models earlier Budgie versions downloaded into the model
    /// cache. Nothing reads them anymore, so launch deletes them.
    static let legacyModelFileNames = ["tdt-0.6b-v3-q4_k.gguf"]

    static let applicationSupportDirectoryURL: URL = {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("Budgie", isDirectory: true)
    }()

    static let modelCacheDirectoryURL: URL = {
        applicationSupportDirectoryURL.appendingPathComponent("Models", isDirectory: true)
    }()

    static let standardModelCacheURL: URL = {
        modelCacheDirectoryURL.appendingPathComponent(standardModelFileName)
    }()

    static let standardModelPath: String = {
        if let bundled = Bundle.main.url(
            forResource: "redux-packed",
            withExtension: "gguf"
        ) {
            return bundled.path
        }
        if FileManager.default.fileExists(atPath: standardModelCacheURL.path) {
            return standardModelCacheURL.path
        }

        if !runningFromAppBundle {
            let developmentModelPath = "\(devRoot)/models/\(standardModelFileName)"
            if FileManager.default.fileExists(atPath: developmentModelPath) {
                return developmentModelPath
            }
        }

        return standardModelCacheURL.path
    }()

    static let streamingModelFileName = "realtime_eou_120m-v1-q8_0.gguf"

    static let streamingModelPath: String = {
        if let bundled = Bundle.main.url(
            forResource: "realtime_eou_120m-v1-q8_0",
            withExtension: "gguf"
        ) {
            return bundled.path
        }
        return "\(devRoot)/models/\(streamingModelFileName)"
    }()

    static let parakeetLibraryPath: String = {
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Frameworks/Parakeet/libparakeet.dylib")
            .path
        if FileManager.default.fileExists(atPath: bundled) { return bundled }

        let primary = "\(devRoot)/ParakeetCpp/build-shared/libparakeet.dylib"
        if FileManager.default.fileExists(atPath: primary) { return primary }

        return "\(devRoot)/parakeet.cpp/build-shared/libparakeet.dylib"
    }()

    /// The Live+ model: NVIDIA's Parakeet Unified English 0.6B, which streams
    /// punctuated, capitalized text. It runs on transcribe.cpp (not
    /// parakeet.cpp) on the GPU, and is downloaded on first use. Pinned to the
    /// exact file Hex ships, checked by size and SHA-256.
    static let unifiedModelFileName = "parakeet-unified-en-0.6b-Q8_0.gguf"
    static let unifiedModelDownloadURL = URL(
        string: "https://huggingface.co/handy-computer/parakeet-unified-en-0.6b-gguf/resolve/"
            + "7e948f21b7bdbac698d3318db9d350f1096f3b6c/parakeet-unified-en-0.6b-Q8_0.gguf"
    )!
    static let unifiedModelByteCount: Int64 = 731_357_568
    static let unifiedModelSHA256 = "4b50b6dd862bf6e346929aaf4f5eaacec003bfa3f56462d6c874b41ef2f38795"

    static let unifiedModelCacheURL: URL = {
        modelCacheDirectoryURL.appendingPathComponent(unifiedModelFileName)
    }()

    /// The cached download, or in a `swift run` dev build the repo's
    /// `models/` copy when there is one.
    static var unifiedModelPath: String {
        let cached = unifiedModelCacheURL.path
        if FileManager.default.fileExists(atPath: cached) { return cached }
        if !runningFromAppBundle {
            let development = "\(devRoot)/models/\(unifiedModelFileName)"
            if FileManager.default.fileExists(atPath: development) { return development }
        }
        return cached
    }

    /// Live+ buffered-streaming geometry, in milliseconds (multiples of the
    /// model's 80 ms frame). New text appears every chunk, at most
    /// chunk + right after it was spoken: 0.48 s. Measured on an M4 over a
    /// 10 s clip: 160+160 costs 33% of real time, 240+240 22%, 320+320 17%,
    /// all with identical text. The model's own default (1.04 s + 1.04 s) is
    /// cheaper still but slow to show words.
    static let unifiedStreamChunkMs: Int32 = 240
    static let unifiedStreamRightMs: Int32 = 240

    /// transcribe.cpp plus Budgie's flat C wrapper, one self-contained dylib
    /// (tools/build-transcribe.sh). `build.sh` bundles it when present.
    static let transcribeLibraryPath: String = {
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Frameworks/Transcribe/libbudgie_transcribe.dylib")
            .path
        if FileManager.default.fileExists(atPath: bundled) { return bundled }
        return "\(devRoot)/TranscribeCpp/build-static/libbudgie_transcribe.dylib"
    }()

    /// Ignore accidental key brushes while allowing brief, single-word dictation.
    static let minRecordingSeconds = 0.1

    /// A press of the dictation key shorter than this is a tap, not a hold.
    /// Live typing is held back for this long so a tap never types anything.
    static let gestureTapMaxSeconds: TimeInterval = 0.22

    /// How long after a tap a second press still makes a double tap.
    static let gestureDoubleTapWindowSeconds: TimeInterval = 0.3

    /// Local database holding saved selections and notes.
    static let savesDatabaseURL: URL = {
        applicationSupportDirectoryURL.appendingPathComponent("budgie.sqlite")
    }()

    /// Unload a warm model after this long with no use, reclaiming its memory.
    /// Re-warming `mmap`s the GGUF, so it costs only a fraction of a second.
    static let idleTeardownSeconds: TimeInterval = 300
}
