import AppKit
import SwiftUI
import XCTest
@testable import Budgie

/// Renders the Saved panel in each meeting state to PNGs for design review:
/// BUDGIE_RENDER_POPOVER=/some/dir swift test --filter PanelSnapshotTests
@MainActor
final class PanelSnapshotTests: XCTestCase {
    func testRenderPanelStates() throws {
        guard let output = ProcessInfo.processInfo.environment["BUDGIE_RENDER_POPOVER"] else {
            throw XCTSkip("Set BUDGIE_RENDER_POPOVER to a directory to render the panel")
        }
        let directory = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let now = Date()
        let meetings = [
            MeetingSummary(folder: URL(fileURLWithPath: "/tmp/a"), started: now.addingTimeInterval(-3_000),
                           duration: 2_530, preview: "Okay, let's get started. Thanks everyone for joining the weekly sync.",
                           hasTranscript: true),
            MeetingSummary(folder: URL(fileURLWithPath: "/tmp/b"), started: now.addingTimeInterval(-90_000),
                           duration: 1_810, preview: "Hi, thanks for joining. Can you hear me okay?",
                           hasTranscript: true),
            MeetingSummary(folder: URL(fileURLWithPath: "/tmp/c"), started: now.addingTimeInterval(-200_000),
                           duration: 640, preview: nil, hasTranscript: false)
        ]
        let recent = [
            Transcription(text: "Can you send me the deck before the call tomorrow?", date: now.addingTimeInterval(-120)),
            Transcription(text: "Let's push the release candidate to the twenty first.", date: now.addingTimeInterval(-900)),
            Transcription(text: "Sounds good, I'll take a look tonight.", date: now.addingTimeInterval(-86_400 - 600))
        ]
        let history: [MeetingLevels] = (0..<AppState.meetingLevelHistoryLength).map { (i: Int) -> MeetingLevels in
            let me: Float = i < 20 ? Float(abs(sin(Double(i) * 0.7))) * 0.8 : 0.02
            let them: Float = i >= 22 ? Float(abs(sin(Double(i) * 0.9))) * 0.9 : 0
            return MeetingLevels(me: me, them: them)
        }

        let states: [(String, (AppState) -> Void)] = [
            ("saved", { _ in }),
            ("idle", { _ in }),
            ("recording", { s in
                s.meeting = .recording(started: now.addingTimeInterval(-754))
                s.meetingLevelHistory = history
                s.meetingProgress = MeetingLiveProgress(through: 720, lastLine: TranscriptLine(
                    speaker: .them, start: 700, end: 712,
                    text: "Okay, so if we move the launch to the twenty first, does that give design enough time to finish the onboarding pass?"
                ))
            }),
            ("recording-first-minute", { s in
                s.meeting = .recording(started: now.addingTimeInterval(-21))
                s.meetingLevelHistory = Array(history.prefix(12))
            }),
            ("processing", { s in s.meeting = .processing(.transcribingThem) }),
            ("failed", { s in
                s.meeting = .failed("Transcription failed. The recording is saved.",
                                    folder: URL(fileURLWithPath: "/tmp/c"))
            }),
            ("dictating-during-meeting", { s in
                s.meeting = .recording(started: now.addingTimeInterval(-61))
                s.meetingLevelHistory = history
                s.meetingProgress = MeetingLiveProgress(through: 60, lastLine: nil)
                s.dictation = .recording
                s.recordingStarted = now.addingTimeInterval(-4)
                s.level = 0.6
            }),
            ("empty", { s in s.meetings = []; s.recent = [] }),
            ("update-ready", { s in s.update = .ready(version: "1.6.2") }),
            ("update-during-meeting", { s in
                s.update = .ready(version: "1.6.2")
                s.meeting = .recording(started: now.addingTimeInterval(-300))
                s.meetingLevelHistory = history
            }),
            ("long-history", { s in
                s.recent = (0..<20).map { i in
                    Transcription(text: "Dictation number \(i) about the plan for the week.",
                                  date: now.addingTimeInterval(Double(-i) * 7_000))
                }
            })
        ]

        for (name, configure) in states {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let state = AppState()
                state.meetings = meetings
                state.recent = recent
                state.wordsToday = 412
                state.recordingSecondsToday = 140
                configure(state)
                let view = panel(state: state, tab: name == "saved" ? .saved : .meetings)
                let suffix = appearance == .aqua ? "light" : "dark"
                try render(view, size: panelSize, appearance: appearance,
                           to: directory.appendingPathComponent("panel-\(name)-\(suffix).png"))
            }
        }
    }

    func testRenderMenuBarIcons() throws {
        guard let output = ProcessInfo.processInfo.environment["BUDGIE_RENDER_POPOVER"] else {
            throw XCTSkip("Set BUDGIE_RENDER_POPOVER to a directory to render the icons")
        }
        let icons = HStack(spacing: 24) {
            ForEach([false, true], id: \.self) { badge in
                Image(nsImage: badge ? MenuBarIcon.idleWithBadge() : MenuBarIcon.idle())
                    .renderingMode(.template)
                    .resizable()
                    .frame(width: 72, height: 72)
            }
        }
        .padding(16)
        try render(icons, size: NSSize(width: 216, height: 104), appearance: .aqua,
                   to: URL(fileURLWithPath: output).appendingPathComponent("menu-bar-icons.png"))
    }

    func testRenderMeetingsSettings() throws {
        guard let output = ProcessInfo.processInfo.environment["BUDGIE_RENDER_POPOVER"] else {
            throw XCTSkip("Set BUDGIE_RENDER_POPOVER to a directory to render the settings tab")
        }
        // The Settings window is 480x460; its tab bar takes about 50 pt.
        try render(MeetingsTab(prefs: UserPrefs.shared), size: NSSize(width: 480, height: 410),
                   appearance: .aqua,
                   to: URL(fileURLWithPath: output).appendingPathComponent("settings-meetings.png"))
    }

    func testRenderVocabularyAndCleanupSettings() throws {
        guard let output = ProcessInfo.processInfo.environment["BUDGIE_RENDER_POPOVER"] else {
            throw XCTSkip("Set BUDGIE_RENDER_POPOVER to a directory to render the settings tabs")
        }
        let prefs = UserPrefs.shared
        let saved = (prefs.vocabulary, prefs.cleanup, prefs.appCleanupRules)
        defer { (prefs.vocabulary, prefs.cleanup, prefs.appCleanupRules) = saved }
        prefs.vocabulary = [
            VocabularyEntry(term: "Medsender"),
            VocabularyEntry(term: "Claude Code", heardAs: ["claude cog", " cloud code"]),
            VocabularyEntry(term: "Ruhma"),
        ]
        var steps = CleanupSteps()
        steps.aiRewrite = true
        prefs.cleanup = steps
        var terminal = CleanupSteps()
        terminal.smartSpacing = false
        prefs.appCleanupRules = [
            AppCleanupRule(bundleID: "com.apple.Terminal", appName: "Terminal", steps: terminal),
        ]
        // The Settings window is 540x500; its tab bar takes about 50 pt.
        let size = NSSize(width: 540, height: 450)
        try render(VocabularyTab(prefs: prefs), size: size, appearance: .aqua,
                   to: URL(fileURLWithPath: output).appendingPathComponent("settings-vocabulary.png"))
        try render(CleanupTab(prefs: prefs), size: size, appearance: .aqua,
                   to: URL(fileURLWithPath: output).appendingPathComponent("settings-cleanup.png"))
    }

    func testRenderLivePlusSettings() throws {
        guard let output = ProcessInfo.processInfo.environment["BUDGIE_RENDER_POPOVER"] else {
            throw XCTSkip("Set BUDGIE_RENDER_POPOVER to a directory to render the settings tab")
        }
        let size = NSSize(width: 540, height: 450)
        let downloading = AppState()
        downloading.pendingTranscriptionMode = .unified
        downloading.unifiedModelStatus = .downloading
        downloading.unifiedDownloadProgress = 0.42
        try render(GeneralTab(state: downloading, prefs: UserPrefs.shared, onSelectTranscriptionMode: { _ in }),
                   size: size, appearance: .aqua,
                   to: URL(fileURLWithPath: output).appendingPathComponent("settings-liveplus-downloading.png"))
        let ready = AppState()
        ready.pendingTranscriptionMode = .unified
        ready.unifiedModelStatus = .ready
        try render(GeneralTab(state: ready, prefs: UserPrefs.shared, onSelectTranscriptionMode: { _ in }),
                   size: size, appearance: .aqua,
                   to: URL(fileURLWithPath: output).appendingPathComponent("settings-liveplus-ready.png"))
    }

    func testRenderAboutSettings() throws {
        guard let output = ProcessInfo.processInfo.environment["BUDGIE_RENDER_POPOVER"] else {
            throw XCTSkip("Set BUDGIE_RENDER_POPOVER to a directory to render the settings tab")
        }
        try render(AboutTab(state: AppState(), prefs: UserPrefs.shared, onCheckForUpdates: {}),
                   size: NSSize(width: 480, height: 410), appearance: .aqua,
                   to: URL(fileURLWithPath: output).appendingPathComponent("settings-about.png"))
    }

    private let panelSize = NSSize(width: 320, height: 640)

    private func panel(state: AppState, tab: SavedListModel.Tab) -> SavedPanelView {
        let store = SaveStore(url: FileManager.default.temporaryDirectory
            .appendingPathComponent("BudgieSnapshot-\(UUID().uuidString).sqlite"))
        store.add(text: "Keep the core configuration declarative, with an optional TypeScript escape hatch.",
                  kind: .capture, why: "for the config RFC",
                  source: SaveSource(appName: "Claude", windowTitle: "Compare configuration formats"))
        store.add(text: "Ask design about the onboarding pass", kind: .note)
        let coordinator = SaveCoordinator(store: store, prefs: UserPrefs.shared)
        let model = SavedListModel(store: store, coordinator: coordinator, state: state, prefs: UserPrefs.shared)
        model.tab = tab
        return SavedPanelView(model: model, store: store, coordinator: coordinator,
                              state: state, prefs: UserPrefs.shared)
    }

    private func render<V: View>(_ view: V, size: NSSize, appearance: NSAppearance.Name, to url: URL) throws {
        let host = NSHostingView(rootView: view
            .frame(width: size.width, height: size.height, alignment: .top)
            .background(Color(nsColor: .windowBackgroundColor)))
        host.appearance = NSAppearance(named: appearance)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))

        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: url)
    }
}
