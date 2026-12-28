import SwiftUI

/// The Settings window — replaces the two raw "open System Settings" menu
/// items with a real, sectioned preferences UI.
struct PreferencesView: View {
    @ObservedObject var state: AppState
    @ObservedObject var prefs: UserPrefs
    var onSelectTranscriptionMode: (TranscriptionMode) -> Void
    var onRunSetup: () -> Void
    var onCheckForUpdates: () -> Void

    var body: some View {
        TabView {
            GeneralTab(
                state: state,
                prefs: prefs,
                onSelectTranscriptionMode: onSelectTranscriptionMode
            )
                .tabItem { Label("General", systemImage: "gearshape") }
            HotkeyTab(prefs: prefs)
                .tabItem { Label("Hotkey", systemImage: "keyboard") }
            VocabularyTab(prefs: prefs)
                .tabItem { Label("Vocabulary", systemImage: "character.book.closed") }
            CleanupTab(prefs: prefs)
                .tabItem { Label("Cleanup", systemImage: "wand.and.stars") }
            MeetingsTab(prefs: prefs)
                .tabItem { Label("Meetings", systemImage: "record.circle") }
            PermissionsTab(state: state, onRunSetup: onRunSetup)
                .tabItem { Label("Permissions", systemImage: "lock.shield") }
            AboutTab(state: state, prefs: prefs, onCheckForUpdates: onCheckForUpdates)
                .tabItem { Label("About", systemImage: "info.circle") }
        }
        .frame(width: 540, height: 500)
    }
}

// MARK: - General

struct GeneralTab: View {
    @ObservedObject var state: AppState
    @ObservedObject var prefs: UserPrefs
    var onSelectTranscriptionMode: (TranscriptionMode) -> Void

    private var selectedMode: Binding<TranscriptionMode> {
        Binding(
            get: { state.pendingTranscriptionMode ?? prefs.transcriptionMode },
            set: { onSelectTranscriptionMode($0) }
        )
    }

    private var requestedMode: TranscriptionMode {
        state.pendingTranscriptionMode ?? prefs.transcriptionMode
    }

    var body: some View {
        Form {
            Picker("When dictation finishes:", selection: $prefs.insertMode) {
                ForEach(InsertMode.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.radioGroup)

            Divider().padding(.vertical, 4)

            VStack(alignment: .leading, spacing: 8) {
                Picker("Dictation style:", selection: selectedMode) {
                    ForEach(TranscriptionMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                Text(modeDescription)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if requestedMode == .unified || state.unifiedModelStatus.isDownloading {
                    unifiedModelStatus
                } else {
                    punctuatedModelStatus
                }
            }

            Divider().padding(.vertical, 4)

            Toggle("Play a sound when text is ready", isOn: $prefs.playSounds)
            Toggle("Show a text label in the menu bar", isOn: $prefs.showLabel)
            Toggle("Launch Budgie at login", isOn: $prefs.launchAtLogin)
        }
        .padding(20)
    }

    private var modeDescription: String {
        switch requestedMode {
        case .streaming:
            return "Streams text while you speak. This is Budgie's default mode."
        case .unified:
            if state.pendingTranscriptionMode == .unified {
                return "Your current mode stays active until the Live+ model is ready."
            }
            return "Streams text with punctuation and capitals while you speak, "
                + "using a larger, more accurate model on the GPU."
        case .standard:
            if state.pendingTranscriptionMode == .standard {
                return "Live mode stays active until the Punctuated model is ready."
            }
            return "Waits until you release the key, then returns text with punctuation."
        }
    }

    @ViewBuilder
    private var unifiedModelStatus: some View {
        switch state.unifiedModelStatus {
        case .unavailable:
            Text("Live+ downloads a 731 MB model the first time.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .downloading:
            HStack(spacing: 8) {
                if let progress = state.unifiedDownloadProgress {
                    ProgressView(value: progress)
                        .frame(width: 90)
                    Text("Downloading the Live+ model (\(Int(progress * 100))%).")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                } else {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading the Live+ model…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        case .ready:
            if requestedMode == .unified {
                Label("Live+ model ready", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.green)
            }
        case .failed(let message):
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var punctuatedModelStatus: some View {
        switch state.punctuatedModelStatus {
        case .unavailable:
            Text("Punctuated mode downloads a larger model the first time; it can take a few minutes.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .downloading:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Downloading the Punctuated model. You can keep using Live mode.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .ready:
            if requestedMode == .standard {
                Label("Punctuated model ready", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.green)
            }
        case .failed(let message):
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Meetings

struct MeetingsTab: View {
    @ObservedObject var prefs: UserPrefs
    /// Audio still sitting in transcribed meetings, e.g. from before
    /// recordings were deleted automatically. Nil until measured.
    @State private var oldAudioBytes: Int64?
    @State private var confirmingDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Save meetings in:")
                HStack(spacing: 8) {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(.secondary)
                    Text(prefs.meetingsFolder.abbreviatedPath)
                        .font(.system(size: 12, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Change…", action: chooseFolder)
                    Button("Show") {
                        try? FileManager.default.createDirectory(
                            at: prefs.meetingsFolder, withIntermediateDirectories: true
                        )
                        NSWorkspace.shared.open(prefs.meetingsFolder)
                    }
                }
                Text("Each meeting is a folder holding transcript.md, ready to paste into Claude or Codex, plus transcript.json.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 6) {
                Toggle("Keep audio recordings after transcribing", isOn: $prefs.keepMeetingAudio)
                Text("Off deletes me.wav and them.wav once the transcript is saved (about 460 MB an hour). A meeting that fails to transcribe always keeps its audio.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let oldAudioBytes, oldAudioBytes > 0 {
                    HStack(spacing: 8) {
                        Text("\(Self.byteFormatter.string(fromByteCount: oldAudioBytes)) of audio in transcribed meetings")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Button("Delete…") { confirmingDelete = true }
                            .controlSize(.small)
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("How it works")
                    .font(.system(size: 12, weight: .semibold))
                Text("\u{201C}Me\u{201D} is your microphone and \u{201C}Them\u{201D} is everything this Mac plays, so any call app works and no bot joins. When you stop, Budgie transcribes both on this Mac and merges them into one timeline. If you use speakers instead of headphones, words your mic picks up from the call are removed from \u{201C}Me\u{201D}.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("The first meeting asks to record system audio. If \u{201C}Them\u{201D} comes out empty, allow Budgie under Screen & System Audio Recording.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open Privacy Settings…") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .task(id: prefs.meetingsFolder) { await measureOldAudio() }
        .alert("Delete the audio of transcribed meetings?", isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive) { deleteOldAudio() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Transcripts are kept. Meetings that haven\u{2019}t been transcribed keep their audio.")
        }
    }

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    private func measureOldAudio() async {
        let root = prefs.meetingsFolder
        oldAudioBytes = await Task.detached { MeetingLibrary.transcribedAudioSize(in: root) }.value
    }

    private func deleteOldAudio() {
        let root = prefs.meetingsFolder
        Task {
            await Task.detached { MeetingLibrary.deleteTranscribedAudio(in: root) }.value
            await measureOldAudio()
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = prefs.meetingsFolder
        panel.prompt = "Choose"
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            prefs.meetingsFolder = url
        }
    }
}

// MARK: - Vocabulary

struct VocabularyTab: View {
    @ObservedObject var prefs: UserPrefs
    @State private var sample = ""
    @FocusState private var focusedTerm: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Budgie writes these words your way, in dictations and meeting transcripts. "
                 + "It also catches near misses: other casing, split words like \u{201C}code x\u{201D}, "
                 + "and made-up words that sound close. Add what it keeps writing under Heard as.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Text("Word or name").frame(width: 150, alignment: .leading)
                Text("Heard as (comma-separated)")
                Spacer()
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)

            ScrollView {
                VStack(spacing: 6) {
                    ForEach($prefs.vocabulary) { $entry in
                        row($entry)
                    }
                    if prefs.vocabulary.isEmpty {
                        Text("No words yet.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 6)
                    }
                }
                // Room for the fields' borders inside the scroll view's clip.
                .padding(2)
            }
            .frame(maxHeight: .infinity)

            Button {
                let entry = VocabularyEntry(term: "")
                prefs.vocabulary.append(entry)
                focusedTerm = entry.id
            } label: {
                Label("Add Word", systemImage: "plus")
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                TextField("Try it: type what Budgie wrote", text: $sample)
                    .textFieldStyle(.roundedBorder)
                Text(sample.isEmpty ? " " : VocabularyCorrector(entries: prefs.vocabulary).apply(to: sample))
                    .font(.system(size: 12))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(20)
    }

    private func row(_ entry: Binding<VocabularyEntry>) -> some View {
        HStack(spacing: 8) {
            TextField("Medsender", text: entry.term)
                .textFieldStyle(.roundedBorder)
                .frame(width: 150)
                .focused($focusedTerm, equals: entry.wrappedValue.id)
            TextField("optional", text: heardAs(entry))
                .textFieldStyle(.roundedBorder)
            Button {
                prefs.vocabulary.removeAll { $0.id == entry.wrappedValue.id }
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .help("Remove")
        }
    }

    /// The Heard as list, edited as one comma-separated field. Pieces are
    /// stored untrimmed so the field reads back exactly as typed; matching
    /// ignores the spaces.
    private func heardAs(_ entry: Binding<VocabularyEntry>) -> Binding<String> {
        Binding(
            get: { entry.wrappedValue.heardAs.joined(separator: ",") },
            set: { text in
                entry.wrappedValue.heardAs = text.isEmpty
                    ? []
                    : text.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            }
        )
    }
}

// MARK: - Cleanup

struct CleanupTab: View {
    @ObservedObject var prefs: UserPrefs

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                CleanupStepsForm(steps: $prefs.cleanup, compact: false)

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Apps with their own steps").font(.system(size: 13, weight: .semibold))
                        Spacer()
                        addAppMenu
                    }
                    Text("While one of these apps is in front, its steps are used instead, "
                         + "e.g. no rewrite in Terminal, or a casual style in Messages.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach($prefs.appCleanupRules) { $rule in
                        AppRuleRow(rule: $rule) {
                            prefs.appCleanupRules.removeAll { $0.id == rule.id }
                        }
                    }
                }
            }
            .padding(20)
        }
    }

    private var addAppMenu: some View {
        Menu("Add App") {
            ForEach(runningApps, id: \.bundleID) { app in
                Button(app.name) { add(bundleID: app.bundleID, name: app.name) }
            }
            Divider()
            Button("Choose…") { chooseApp() }
        }
        .fixedSize()
    }

    private var runningApps: [(bundleID: String, name: String)] {
        let taken = Set(prefs.appCleanupRules.map(\.bundleID))
        var seen = Set<String>()
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app -> (String, String)? in
                guard let id = app.bundleIdentifier, id != Bundle.main.bundleIdentifier,
                      !taken.contains(id), seen.insert(id).inserted else { return nil }
                return (id, app.localizedName ?? id)
            }
            .sorted { $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending }
            .map { (bundleID: $0.0, name: $0.1) }
    }

    private func add(bundleID: String, name: String) {
        guard !prefs.appCleanupRules.contains(where: { $0.bundleID == bundleID }) else { return }
        prefs.appCleanupRules.append(AppCleanupRule(bundleID: bundleID, appName: name, steps: prefs.cleanup))
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Add"
        guard panel.runModal() == .OK, let url = panel.url, let bundle = Bundle(url: url),
              let id = bundle.bundleIdentifier else { return }
        let name = FileManager.default.displayName(atPath: url.path)
            .replacingOccurrences(of: ".app", with: "")
        add(bundleID: id, name: name)
    }
}

/// The cleanup toggles, for everywhere or for one app.
private struct CleanupStepsForm: View {
    @Binding var steps: CleanupSteps
    let compact: Bool

    private var rewriteStatus: AIRewriter.Availability { AIRewriter.shared.availability }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 10) {
            step("Remove filler words", isOn: $steps.removeFillers,
                 detail: "Drops um, uh and erm, and stutters like \u{201C}the the\u{201D}.")
            step("Spoken punctuation", isOn: $steps.spokenPunctuation,
                 detail: "Say \u{201C}comma\u{201D}, \u{201C}period\u{201D}, \u{201C}question mark\u{201D}, "
                    + "\u{201C}new line\u{201D} or \u{201C}new paragraph\u{201D}. "
                    + "\u{201C}Add a comma\u{201D} or \u{201C}a period of time\u{201D} stay words.")
            step("Fit spacing and capitals to the cursor", isOn: $steps.smartSpacing,
                 detail: "Adds a space after a word, capitalizes at a sentence start and not "
                    + "mid-sentence. When typing into apps that report their text.")
            step("Rewrite with Apple Intelligence", isOn: $steps.aiRewrite,
                 detail: "Punctuated mode only. Fixes false starts and grammar on this Mac, "
                    + "in your words; adds about a second. Live mode types as you speak, so it skips this.")
            if steps.aiRewrite {
                if case .unavailable(let reason) = rewriteStatus {
                    Label(reason, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                }
                TextField("Style (optional), e.g. casual, no full stop at the end", text: $steps.rewriteStyle)
                    .textFieldStyle(.roundedBorder)
                    .padding(.leading, 20)
            }
        }
    }

    @ViewBuilder
    private func step(_ title: String, isOn: Binding<Bool>, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle(title, isOn: isOn)
            if !compact {
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 20)
            }
        }
    }
}

private struct AppRuleRow: View {
    @Binding var rule: AppCleanupRule
    var onRemove: () -> Void
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 18, height: 18)
                Text(rule.appName)
                Spacer()
                Text(summary)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Button { expanded.toggle() } label: {
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                }
                .buttonStyle(.borderless)
                Button(action: onRemove) { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless)
                    .help("Remove")
            }
            if expanded {
                CleanupStepsForm(steps: $rule.steps, compact: true)
                    .padding(.leading, 26)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.07)))
    }

    private var summary: String {
        let on = [
            rule.steps.removeFillers ? "fillers" : nil,
            rule.steps.spokenPunctuation ? "punctuation" : nil,
            rule.steps.smartSpacing ? "spacing" : nil,
            rule.steps.aiRewrite ? "rewrite" : nil,
        ].compactMap { $0 }
        return on.isEmpty ? "No cleanup" : on.joined(separator: ", ")
    }

    private var icon: NSImage {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: rule.bundleID) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return NSImage(systemSymbolName: "app", accessibilityDescription: nil) ?? NSImage()
    }
}

// MARK: - Hotkey

private struct HotkeyTab: View {
    @ObservedObject var prefs: UserPrefs

    var body: some View {
        VStack(spacing: 18) {
            Picker("Push-to-talk key:", selection: $prefs.hotKey) {
                ForEach(HotKey.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.menu)
            .fixedSize()

            VStack(alignment: .leading, spacing: 10) {
                gestureRow(keys: 1, action: "Hold", result: "Dictate into the focused app")
                gestureRow(keys: 2, action: "Double-tap", result: "Save the selected text",
                           enabled: prefs.saveGestureEnabled)
                gestureRow(keys: 2, action: "Tap, then hold", result: "Save it and say why",
                           enabled: prefs.saveGestureEnabled)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10)
                .fill(Color.secondary.opacity(0.07)))

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Double-tap to save selections", isOn: $prefs.saveGestureEnabled)
                Text("Saves appear in the panel under the menu bar icon. Turn this off "
                     + "to make the key plain push-to-talk.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Spacer()
        }
        .padding(20)
    }
}

private extension HotkeyTab {
    func gestureRow(keys: Int, action: String, result: String, enabled: Bool = true) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 3) {
                ForEach(0..<keys, id: \.self) { _ in
                    Keycap(text: prefs.hotKey.keycap, size: 13)
                }
            }
            .frame(width: 64, alignment: .leading)
            Text(action)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 96, alignment: .leading)
            Text(result)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .opacity(enabled ? 1 : 0.4)
    }
}

// MARK: - Permissions

private struct PermissionsTab: View {
    @ObservedObject var state: AppState
    var onRunSetup: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Budgie needs three macOS permissions to work.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)

            PermissionRow(
                title: "Microphone",
                detail: "Record your voice.",
                granted: state.micGranted,
                pane: .microphone)
            PermissionRow(
                title: "Input Monitoring",
                detail: "Detect the push-to-talk key. Relaunch after granting.",
                granted: state.inputMonitoringGranted,
                pane: .inputMonitoring)
            PermissionRow(
                title: "Accessibility",
                detail: "Type the transcript at your cursor.",
                granted: state.accessibilityGranted,
                pane: .accessibility)

            Spacer()
            HStack {
                Button("Open Setup Assistant…") { onRunSetup() }
                Spacer()
                Button("Re-check") { state.refreshPermissions() }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { state.refreshPermissions() }
    }
}

private struct PermissionRow: View {
    let title: String
    let detail: String
    let granted: Bool
    let pane: Permissions.SettingsPane

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 15))
                .foregroundStyle(granted ? .green : .secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12, weight: .medium))
                Text(detail).font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Spacer()
            if !granted {
                Button("Open Settings") {
                    Permissions.openSettings(pane)
                }
                .controlSize(.small)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.07)))
    }
}

// MARK: - About

struct AboutTab: View {
    @ObservedObject var state: AppState
    @ObservedObject var prefs: UserPrefs
    var onCheckForUpdates: () -> Void

    private var version: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        return "Version \(v)"
    }

    var body: some View {
        VStack(spacing: 8) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 56, height: 56)
            Text("Budgie").font(.system(size: 18, weight: .semibold))
            Text(version).font(.system(size: 11)).foregroundStyle(.secondary)
            Text("Push-to-talk dictation that runs fully offline\non local Parakeet speech engines.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 4)

            Button("Check for Updates…", action: onCheckForUpdates)
                .padding(.top, 4)

            HStack(spacing: 24) {
                lifetimeStat("\(state.wordsAllTime)", "words spoken")
                lifetimeStat(AppState.durationText(state.timeSavedAllTime), "of typing avoided")
            }
            .padding(.top, 10)

            Spacer(minLength: 0)
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Toggle("Diagnostic logging", isOn: $prefs.diagnosticLogging)
                        .disabled(Log.forcedByEnvironment)
                    Spacer()
                    Button("Show Log") {
                        Log.flush()
                        if FileManager.default.fileExists(atPath: Log.fileURL.path) {
                            NSWorkspace.shared.activateFileViewerSelecting([Log.fileURL])
                        } else {
                            try? FileManager.default.createDirectory(
                                at: Log.directoryURL, withIntermediateDirectories: true
                            )
                            NSWorkspace.shared.open(Log.directoryURL)
                        }
                    }
                }
                Text("Records step-by-step timings, like how long the mic took to open, in ~/Library/Logs/Budgie/budgie.log. Slow starts and errors are logged either way. Never includes what you say.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 6)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func lifetimeStat(_ value: String, _ label: String) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.system(size: 17, weight: .bold, design: .rounded))
                .foregroundStyle(.tint)
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
    }
}
