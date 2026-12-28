import AppKit
import CoreGraphics
import ServiceManagement

/// A modifier key that can be held to dictate. All are tracked via
/// `flagsChanged` events, so each needs both a keycode and a modifier mask.
enum HotKey: String, CaseIterable, Identifiable {
    case rightCommand, leftCommand, rightOption, rightControl

    var id: String { rawValue }

    var keyCode: Int64 {
        switch self {
        case .rightCommand: return 54
        case .leftCommand:  return 55
        case .rightOption:  return 61
        case .rightControl: return 62
        }
    }

    var flag: CGEventFlags {
        switch self {
        case .rightCommand, .leftCommand: return .maskCommand
        case .rightOption:                return .maskAlternate
        case .rightControl:               return .maskControl
        }
    }

    var label: String {
        switch self {
        case .rightCommand: return "Right Command"
        case .leftCommand:  return "Left Command"
        case .rightOption:  return "Right Option"
        case .rightControl: return "Right Control"
        }
    }

    /// The symbol shown on keycaps in the panel and Settings.
    var keycap: String {
        switch self {
        case .rightCommand, .leftCommand: return "⌘"
        case .rightOption:                return "⌥"
        case .rightControl:               return "⌃"
        }
    }
}

/// What happens to the transcript once it's ready.
enum InsertMode: String, CaseIterable, Identifiable {
    case type, clipboard

    var id: String { rawValue }

    var label: String {
        switch self {
        case .type:      return "Type into the active app"
        case .clipboard: return "Copy to the clipboard"
        }
    }
}

/// Which transcription backend should handle the push-to-talk session.
enum TranscriptionMode: String, CaseIterable, Identifiable {
    case standard, streaming
    /// Live+: Parakeet Unified English on transcribe.cpp, streaming text
    /// with punctuation and capitals.
    case unified

    var id: String { rawValue }

    var label: String {
        switch self {
        case .standard:  return "Punctuated"
        case .streaming: return "Live"
        case .unified:   return "Live+"
        }
    }

    /// Text is typed while the key is held (Live and Live+).
    var streamsText: Bool { self != .standard }

    /// Needs a model downloaded on first use (Punctuated and Live+).
    var needsDownload: Bool { self != .streaming }
}

/// User-changeable settings, persisted to `UserDefaults`. Distinct from
/// `Config`, which holds fixed engine/model paths.
final class UserPrefs: ObservableObject {
    static let shared = UserPrefs()
    private let d = UserDefaults.standard

    @Published var hotKey: HotKey {
        didSet { d.set(hotKey.rawValue, forKey: "hotKey") }
    }
    @Published var insertMode: InsertMode {
        didSet { d.set(insertMode.rawValue, forKey: "insertMode") }
    }
    @Published var transcriptionMode: TranscriptionMode {
        didSet { d.set(transcriptionMode.rawValue, forKey: "transcriptionMode") }
    }
    @Published var playSounds: Bool {
        didSet { d.set(playSounds, forKey: "playSounds") }
    }
    @Published var showLabel: Bool {
        didSet { d.set(showLabel, forKey: "showLabel") }
    }
    @Published var launchAtLogin: Bool {
        didSet { applyLaunchAtLogin() }
    }
    /// Set when the user clicks through the setup window's final screen. The
    /// window reopens on launch until then (or whenever a permission is lost),
    /// which is what lets it resume after Input Monitoring's forced relaunch.
    @Published var onboardingCompleted: Bool {
        didSet { d.set(onboardingCompleted, forKey: "onboardingCompleted") }
    }

    /// Where meeting folders are saved. Plain files, outside any app container,
    /// so coding agents can read transcripts straight from disk.
    @Published var meetingsFolder: URL {
        didSet { d.set(meetingsFolder.path, forKey: "meetingsFolder") }
    }

    static let defaultMeetingsFolder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Meetings", isDirectory: true)

    /// Keep me.wav and them.wav after a meeting is transcribed. Off by
    /// default: an hour of meeting audio is ~460 MB, the transcript a few KB.
    @Published var keepMeetingAudio: Bool {
        didSet { d.set(keepMeetingAudio, forKey: "keepMeetingAudio") }
    }

    /// Double-tap the dictation key to save the selection; tap then hold to
    /// add a spoken note. Off makes the key plain push-to-talk again.
    @Published var saveGestureEnabled: Bool {
        didSet { d.set(saveGestureEnabled, forKey: "saveGestureEnabled") }
    }
    /// A pinned Saved panel stays up when you click into other apps.
    @Published var panelPinned: Bool {
        didSet { d.set(panelPinned, forKey: "panelPinned") }
    }
    /// Keeps per-step timings in the log file, and watches for a blocked main
    /// thread. Slow starts and errors are logged either way. See `Log`.
    @Published var diagnosticLogging: Bool {
        didSet {
            d.set(diagnosticLogging, forKey: "diagnosticLogging")
            Log.verbose = diagnosticLogging
        }
    }
    /// Words and names written the user's way in dictations and meetings.
    @Published var vocabulary: [VocabularyEntry] {
        didSet {
            if let data = try? JSONEncoder().encode(vocabulary) { d.set(data, forKey: "vocabulary") }
        }
    }
    /// How dictations are cleaned up, unless the app in front has its own rule.
    @Published var cleanup: CleanupSteps {
        didSet { if let data = try? JSONEncoder().encode(cleanup) { d.set(data, forKey: "cleanup") } }
    }
    /// Apps with their own cleanup steps.
    @Published var appCleanupRules: [AppCleanupRule] {
        didSet {
            if let data = try? JSONEncoder().encode(appCleanupRules) { d.set(data, forKey: "appCleanupRules") }
        }
    }

    func cleanupSteps(forBundleID bundleID: String?) -> CleanupSteps {
        guard let bundleID else { return cleanup }
        return appCleanupRules.first { $0.bundleID == bundleID }?.steps ?? cleanup
    }

    /// Checked-off saves stay visible (struck through) until cleared.
    @Published var showDoneItems: Bool {
        didSet { d.set(showDoneItems, forKey: "showDoneItems") }
    }

    private init() {
        hotKey = HotKey(rawValue: d.string(forKey: "hotKey") ?? "") ?? .rightCommand
        insertMode = InsertMode(rawValue: d.string(forKey: "insertMode") ?? "") ?? .type
        transcriptionMode = TranscriptionMode(
            rawValue: d.string(forKey: "transcriptionMode") ?? ""
        ) ?? .streaming
        playSounds = d.object(forKey: "playSounds") as? Bool ?? true
        showLabel = d.bool(forKey: "showLabel")
        launchAtLogin = SMAppService.mainApp.status == .enabled
        onboardingCompleted = d.bool(forKey: "onboardingCompleted")
        meetingsFolder = d.string(forKey: "meetingsFolder")
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? Self.defaultMeetingsFolder
        keepMeetingAudio = d.bool(forKey: "keepMeetingAudio")
        saveGestureEnabled = d.object(forKey: "saveGestureEnabled") as? Bool ?? true
        panelPinned = d.bool(forKey: "panelPinned")
        showDoneItems = d.object(forKey: "showDoneItems") as? Bool ?? true
        diagnosticLogging = d.bool(forKey: "diagnosticLogging")
        vocabulary = d.data(forKey: "vocabulary")
            .flatMap { try? JSONDecoder().decode([VocabularyEntry].self, from: $0) } ?? []
        cleanup = d.data(forKey: "cleanup")
            .flatMap { try? JSONDecoder().decode(CleanupSteps.self, from: $0) } ?? CleanupSteps()
        appCleanupRules = d.data(forKey: "appCleanupRules")
            .flatMap { try? JSONDecoder().decode([AppCleanupRule].self, from: $0) } ?? []
        Log.verbose = diagnosticLogging
    }

    private func applyLaunchAtLogin() {
        do {
            if launchAtLogin {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            Log.error(.app, "launch-at-login toggle failed: \(error)")
        }
    }
}
