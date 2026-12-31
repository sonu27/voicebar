import AppKit
import SwiftUI

struct SettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.closeWindow) private var dismiss

    @State private var draft = SettingsDraft(
        model: .gptTranscribe,
        openAIModelID: TranscriptionModel.defaultOpenAIModelID,
        apiBaseURL: SettingsStore.defaultAPIBaseURL,
        language: "",
        prompt: "",
        hotkey: .default,
        hotkeyMode: .toggle
    )
    @State private var revealAPIKey = false
    @State private var keyError: String?
    @State private var saveError: String?
    @State private var showVocabulary = false
    @State private var reviewingWords = false

    private var library: VocabularyLibrary {
        appState.vocabularyLibrary.applying(draft.vocabularyEdits)
    }

    private var dictionaryCount: Int {
        let personal = draft.geminiPreferences.personalTerms
        guard draft.learnVocabulary else { return personal.count }
        return Set(personal.map { $0.lowercased() }).union(
            library.entries.values.filter { $0.status == .learned }.map(\.id)
        ).count
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                transcriptionSection
                if draft.model == .gptTranscribe {
                    openAISection
                } else if draft.model == .gemini {
                    geminiSection
                    vocabularySection
                }
                learningSection
                languageSection
                shortcutSection
                permissionsSection
                launchSection
            }
            .formStyle(.grouped)
            .frame(height: min(580, (NSScreen.main?.visibleFrame.height ?? 720) - 120))

            if let saveError {
                Text(saveError).foregroundStyle(Theme.warningAccent)
            }
            HStack {
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Save") {
                    if appState.saveSettings(draft) {
                        dismiss()
                    } else {
                        saveError = appState.errorMessage
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!appState.canChangeSettings || dictionaryCount > 1_000)
            }
            .padding([.horizontal, .bottom], 20)
            .padding(.top, 4)
        }
        .frame(width: 540)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            revealAPIKey = false
            saveError = nil
            keyError = nil
            draft = appState.currentSettings
            loadSelectedKey()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            appState.refreshPermissions()
        }
    }

    private var transcriptionSection: some View {
        Section {
            Picker("Engine", selection: Binding(
                get: { draft.model },
                set: { model in
                    draft.model = model
                    revealAPIKey = false
                    keyError = nil
                    loadSelectedKey()
                }
            )) {
                ForEach(TranscriptionModel.allCases, id: \.self) { model in
                    Text(model.displayName).tag(model)
                }
            }
            .disabled(!appState.canChangeSettings)
        } header: {
            Text("Transcription")
        } footer: {
            if !appState.canChangeSettings {
                footnote("Finish dictation to save settings or change the shortcut.")
            } else if draft.model == .appleOnDevice {
                footnote("Runs locally with live results while you speak. Requires macOS 26 and a supported Mac. The language model downloads automatically the first time.")
            }
        }
    }

    @ViewBuilder
    private func keyFields(_ model: TranscriptionModel, placeholder: String, fromEnvironment: Bool) -> some View {
        if let keyError {
            Text(keyError).foregroundStyle(Theme.warningAccent)
            Button("Retry Keychain access") { loadSelectedKey() }
        } else if let key = Binding($draft.apiKeys[model]) {
            Group {
                if revealAPIKey {
                    TextField("API Key", text: key, prompt: Text(placeholder))
                } else {
                    SecureField("API Key", text: key, prompt: Text(placeholder))
                }
            }
            .disabled(fromEnvironment)

            Toggle("Show API key", isOn: $revealAPIKey)
        }
    }

    private func loadSelectedKey() {
        let model = draft.model
        guard model != .appleOnDevice, draft.apiKeys[model] == nil else { return }
        do {
            draft.apiKeys[model] = try appState.apiKeyForSettings(model)
            keyError = nil
        } catch {
            keyError = error.localizedDescription
        }
    }

    private var geminiSection: some View {
        Section {
            keyFields(.gemini, placeholder: "Gemini API key", fromEnvironment: appState.isUsingDotEnvGeminiKey)
            Link("Get a Gemini API key", destination: URL(string: "https://aistudio.google.com/apikey")!)
            Toggle("Smart transcription", isOn: $draft.geminiPreferences.smart)
        } header: {
            Text("Google Gemini")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if appState.isUsingDotEnvGeminiKey {
                    footnote("Using GEMINI_API_KEY from .env for this debug build.")
                }
                footnote("Audio streams to Google for up to 10 minutes. Smart mode cleans up fillers and applies spoken edits to this dictation when you stop.")
            }
        }
    }

    private var vocabularySection: some View {
        let count = dictionaryCount
        return Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Personal dictionary")
                    Spacer()
                    Text("\(count) / 1,000")
                        .font(.caption)
                        .foregroundStyle(count > 1_000 ? Color.red : Color.secondary)
                }
                TextEditor(text: $draft.geminiPreferences.dictionary)
                    .font(.body)
                    .autocorrectionDisabled()
                    .scrollContentBackground(.hidden)
                    .padding(5)
                    .frame(height: 76)
                    .background(.black.opacity(0.2), in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityLabel("Personal dictionary")
                footnote("Separate names or phrases with commas or new lines. The limit includes approved words.")
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Automatic context")
                footnote("Google receives your dictionary and up to 80 terms from enabled sources in the focused app. These can include private names. VoiceBar takes no screenshots.")
            }
            Toggle("Use text near the cursor", isOn: $draft.geminiPreferences.useField)
            Toggle("Use visible text in the active window", isOn: $draft.geminiPreferences.useWindow)
            if let terms = appState.lastGeminiVocabulary {
                Button("Review last vocabulary (\(terms.count))") { showVocabulary = true }
                    .popover(isPresented: $showVocabulary) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Terms sent to Gemini").font(.headline)
                            ScrollView {
                                Text(terms.isEmpty ? "No terms were sent." : terms.joined(separator: "\n"))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: 260)
                        }
                        .padding().frame(width: 320)
                    }
            }
        } header: {
            Text("Gemini vocabulary")
        } footer: {
            if usesContext && appState.appControl.accessibility != .all {
                footnote("VoiceBar skips automatic context in apps it can’t read. Your dictionary still works. Review access under Permissions below.")
            } else {
                footnote("Your dictionary is saved on this Mac. You can review the last terms sent here after dictating.")
            }
        }
        .disabled(!appState.canChangeSettings)
    }

    private var learningSection: some View {
        Section {
            Toggle("Learn from dictations", isOn: $draft.learnVocabulary)
            if draft.learnVocabulary || !appState.vocabularyLibrary.entries.isEmpty {
                LabeledContent("Vocabulary") {
                    Button("Review words…") { reviewingWords = true }
                        .sheet(isPresented: $reviewingWords) {
                            VocabularyReview(
                                library: appState.vocabularyLibrary, edits: $draft.vocabularyEdits,
                                enabled: draft.learnVocabulary
                            )
                        }
                }
            }
            if dictionaryCount > 1_000 {
                Text("Remove \(dictionaryCount - 1_000) words to fit Gemini’s 1,000-term limit.")
                    .font(.caption)
                    .foregroundStyle(Theme.warningAccent)
            }
        } header: {
            Text("Vocabulary learning")
        } footer: {
            footnote("Save words and counts on this Mac from all three engines. Gemini receives approved spellings while learning is on. Turn it off to pause collection and sharing of learned words. Automatic context works separately.")
        }
        .disabled(!appState.canChangeSettings)
    }

    private var openAISection: some View {
        Section {
            keyFields(.gptTranscribe, placeholder: "sk-...", fromEnvironment: appState.isUsingDotEnvAPIKey)

            TextField("Model", text: $draft.openAIModelID, prompt: Text(TranscriptionModel.defaultOpenAIModelID))

            TextField("API Base URL", text: $draft.apiBaseURL, prompt: Text(SettingsStore.defaultAPIBaseURL))

            TextField("Prompt Hint", text: $draft.prompt, prompt: Text("Example: English technical dictation"), axis: .vertical)
                .lineLimit(2, reservesSpace: true)
        } header: {
            Text("OpenAI")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if appState.isUsingDotEnvAPIKey {
                    footnote(".env detected (debug build): OPENAI_API_KEY is being used, so this field will not be saved to Keychain.")
                }
                footnote("For EU projects use https://eu.api.openai.com. For US projects use https://us.api.openai.com.")
            }
        }
    }

    private var languageSection: some View {
        Section {
            TextField(
                "Language",
                text: $draft.language,
                prompt: Text(draft.model == .appleOnDevice ? "System language" : "Auto-detect")
            )
        } footer: {
            footnote(draft.model == .gptTranscribe ? "Optional, for example en." : "Optional, for example en-GB.")
        }
    }

    private var shortcutSection: some View {
        Section {
            LabeledContent("Global Shortcut") {
                ShortcutRecorder(hotkey: $draft.hotkey)
            }

            Picker("Behavior", selection: $draft.hotkeyMode) {
                ForEach(HotkeyMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
        } header: {
            Text("Shortcut")
        } footer: {
            if draft.hotkeyMode == .hold {
                footnote("Release to insert. Click Cancel to discard while holding the shortcut.")
            } else {
                footnote("Press Return or keypad Enter to insert. Press Escape to cancel. Use these keys without modifiers.")
            }
        }
        .disabled(!appState.canChangeSettings)
    }

    private var usesContext: Bool {
        draft.model == .gemini && (draft.geminiPreferences.useField || draft.geminiPreferences.useWindow)
    }

    private var permissionsSection: some View {
        let access = appState.appControl
        let needsSetup = access.paste != .all || (usesContext && access.accessibility != .all)
        return Section {
            LabeledContent("Microphone") {
                if appState.microphoneAccess == .authorized {
                    grantedLabel
                } else if appState.isMicrophoneDenied {
                    Button("Open Microphone Settings…") { appState.openMicrophoneSettings() }
                } else {
                    Text("Asked on first dictation").foregroundStyle(.secondary)
                }
            }
            LabeledContent("Automatic paste") { accessLabel(access.paste) }
            if usesContext {
                LabeledContent("Gemini automatic context") { accessLabel(access.accessibility) }
            }
            if needsSetup {
                Button("Open System Settings…") { appState.openAppControlSettings() }
            }
        } header: {
            Text("Permissions")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if !access.canPostEvents && access.accessibility == .limited {
                    footnote("Access is limited to selected apps. macOS is blocking ⌘V.")
                }
                if needsSetup {
                    footnote(AppControlSettings.current.instructions)
                }
                footnote("VoiceBar records audio during dictation and sends ⌘V to paste. It uses registered shortcuts and doesn’t monitor your typing or mouse movements across apps.")
                if usesContext {
                    footnote("For Gemini context, VoiceBar reads only the text sources you selected in the focused app.")
                }
            }
        }
    }

    private var grantedLabel: some View {
        Label("Granted", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.accentBright)
    }

    @ViewBuilder
    private func accessLabel(_ scope: AppControlAccess.Scope) -> some View {
        switch scope {
        case .all:
            grantedLabel
        case .limited:
            Label("Limited to selected apps", systemImage: "exclamationmark.triangle").foregroundStyle(Theme.warningAccent)
        case .none:
            Label("Unavailable", systemImage: "exclamationmark.triangle").foregroundStyle(Theme.warningAccent)
        }
    }

    private var launchSection: some View {
        Section {
            Toggle("Start at login", isOn: Binding(
                get: { draft.startAtLogin ?? appState.launchAtLogin },
                set: { draft.startAtLogin = $0 }
            ))
            .disabled(!appState.canConfigureLaunchAtLogin)
        } footer: {
            if !appState.canConfigureLaunchAtLogin {
                footnote("Launch at login can be enabled after you open the signed .app bundle.")
            } else if appState.loginStatus == .requiresApproval {
                footnote("Approve VoiceBar in System Settings → General → Login Items.")
            }
        }
    }

    private func footnote(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}

/// A button that records the next key combination pressed and turns it into a `Hotkey`.
private struct ShortcutRecorder: View {
    @Binding var hotkey: Hotkey
    @Environment(AppState.self) private var appState

    @State private var isRecording = false
    @State private var monitor: Any?
    @State private var validationMessage: String?

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 6) {
                Button(isRecording ? "Press shortcut..." : hotkey.displayString) {
                    isRecording ? stopRecording() : startRecording()
                }
                .font(.body.monospaced())

                if hotkey != .default, !isRecording {
                    Button("Reset") {
                        hotkey = .default
                        validationMessage = nil
                    }
                }
            }

            if let validationMessage {
                Text(validationMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .onDisappear(perform: stopRecording)
        .onChange(of: appState.canChangeSettings) {
            if !appState.canChangeSettings { stopRecording() }
        }
    }

    private func startRecording() {
        guard appState.beginShortcutCapture() else { return }
        validationMessage = nil
        isRecording = true

        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 /* Escape */ && event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
                stopRecording()
                return nil
            }

            switch Hotkey.make(
                keyCode: event.keyCode,
                modifiers: event.modifierFlags.intersection(.deviceIndependentFlagsMask),
                characters: event.characters(byApplyingModifiers: [])
            ) {
            case .success(let recorded):
                hotkey = recorded
                stopRecording()
            case .failure(let error):
                validationMessage = error.localizedDescription
            }
            return nil
        }
    }

    private func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
        appState.endShortcutCapture()
    }
}
