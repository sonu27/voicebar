import AppKit
import AVFoundation
import Foundation
import Observation
import ServiceManagement
import Speech

/// Where the dictation pipeline is. A single value replaces separate flags that could disagree.
enum DictationPhase: Equatable {
    case idle
    /// Checking the API key, microphone permission, and language before capture begins.
    case starting
    case recording
    case transcribing
}

/// The one notice the popover shows between the engine switch and the last transcript, highest priority first.
enum PopoverNotice: Equatable {
    case downloading(progress: Double, languageName: String)
    case pasteAccess
    case microphoneDenied
    case apiKeyMissing
    case onDeviceUnavailable
    case error(String)
    /// A one-off notice, e.g. that a retired OpenAI model was replaced.
    case info(String)
}

/// What the menu bar icon shows.
enum MenuBarIconState: Equatable {
    case idle
    case recording
    case transcribing
    case downloading(progress: Double)
}

/// Editable settings, saved together from the Settings window.
struct SettingsDraft: Equatable {
    var apiKeys: [TranscriptionModel: String] = [:]
    var geminiPreferences = GeminiPreferences()
    var learnVocabulary = false
    var vocabularyEdits: [VocabularyLibrary.Edit] = []
    var model: TranscriptionModel
    var openAIModelID: String
    var apiBaseURL: String
    var language: String
    var prompt: String
    /// Only a deliberate edit may change the system login item.
    var startAtLogin: Bool?
    var hotkey: Hotkey
    var hotkeyMode: HotkeyMode
}

@Observable
@MainActor
final class AppState {
    private(set) var phase: DictationPhase = .idle {
        didSet {
            escapeKeyMonitor.update(for: phase)
        }
    }
    private(set) var statusMessage = "Ready"
    private(set) var errorMessage: String?
    private(set) var lastTranscript = ""
    private(set) var lastTranscriptDate: Date?
    private(set) var loginStatus: SMAppService.Status
    var launchAtLogin: Bool { loginStatus == .enabled || loginStatus == .requiresApproval }
    private(set) var isTerminating = false
    /// 0...1 while the Apple On-Device language model downloads, otherwise nil.
    private(set) var appleModelDownloadProgress: Double?
    /// The display name of the language being downloaded, e.g. "English (United Kingdom)".
    private(set) var appleModelDownloadLanguageName = ""
    /// When the current recording began; drives the timers in the popover and the overlay.
    private(set) var recordingStartedAt: Date?
    /// Partial text from a live transcriber while recording.
    private(set) var liveText = ""
    private(set) var appControl = AppControlAccess(canPostEvents: false, accessibility: .none)
    private(set) var microphoneAccess: AVAuthorizationStatus = .notDetermined
    var isMicrophoneDenied: Bool { microphoneAccess == .denied || microphoneAccess == .restricted }
    private(set) var infoMessage: String?

    private var isAPIKeyMissing = false
    private(set) var geminiPreferences: GeminiPreferences
    private(set) var vocabularyLibrary: VocabularyLibrary
    private var lastGeminiContext: GeminiVocabulary?
    var lastGeminiVocabulary: [String]? { lastGeminiContext?.terms }
    private(set) var model: TranscriptionModel
    private(set) var openAIModelID: String
    private(set) var apiBaseURL: String
    private(set) var language: String
    private(set) var prompt: String
    private(set) var hotkey: Hotkey
    private(set) var hotkeyMode: HotkeyMode

    var isRecording: Bool { phase == .recording }
    var isTranscribing: Bool { phase == .transcribing }
    var canChangeSettings: Bool { phase == .idle && !isTerminating }

    var isUsingDotEnvAPIKey: Bool {
        settingsStore.isUsingDotEnvAPIKey
    }

    var isUsingDotEnvGeminiKey: Bool {
        settingsStore.isUsingDotEnvGeminiKey
    }

    func refreshKeyStatus() {
        isAPIKeyMissing = !settingsStore.hasAPIKey(for: model)
    }

    func apiKeyForSettings(_ model: TranscriptionModel) throws -> String {
        try settingsStore.apiKey(for: model)
    }

    var canConfigureLaunchAtLogin: Bool {
        launchAtLoginService.isSupportedEnvironment
    }

    var currentSettings: SettingsDraft {
        SettingsDraft(
            geminiPreferences: geminiPreferences,
            learnVocabulary: vocabularyLibrary.enabled,
            model: model,
            openAIModelID: openAIModelID,
            apiBaseURL: apiBaseURL,
            language: language,
            prompt: prompt,
            hotkey: hotkey,
            hotkeyMode: hotkeyMode
        )
    }

    var menuBarIconState: MenuBarIconState {
        switch phase {
        case .recording: return .recording
        case .transcribing: return .transcribing
        case .idle, .starting:
            if let progress = appleModelDownloadProgress { return .downloading(progress: progress) }
            return .idle
        }
    }

    var isOnDeviceSupported: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }

    /// True while the on-device model is still downloading, so dictation with it cannot start yet.
    var isWaitingForAppleModel: Bool {
        model == .appleOnDevice && appleModelDownloadProgress != nil
    }

    var notice: PopoverNotice? {
        if model == .appleOnDevice, let progress = appleModelDownloadProgress {
            return .downloading(progress: progress, languageName: appleModelDownloadLanguageName)
        }
        if !appControl.canPostEvents && appControl.accessibility == .none { return .pasteAccess }
        if isMicrophoneDenied { return .microphoneDenied }
        if isAPIKeyMissing { return .apiKeyMissing }
        if model == .appleOnDevice, !isOnDeviceSupported { return .onDeviceUnavailable }
        if let errorMessage { return .error(errorMessage) }
        if appControl.paste != .all { return .pasteAccess }
        if let infoMessage { return .info(infoMessage) }
        return nil
    }

    @ObservationIgnored private let settingsStore: SettingsStore
    @ObservationIgnored private let launchAtLoginService: LaunchAtLoginService
    @ObservationIgnored private let recorderService = AudioRecorderService()
    @ObservationIgnored private let transcriptionClient = OpenAITranscriptionClient()
    @ObservationIgnored private let textInjector: TextInjector
    @ObservationIgnored private let hotkeyManager: HotkeyManager
    @ObservationIgnored private let registerShortcut: (Hotkey) throws -> Void
    @ObservationIgnored private var registeredShortcut: Hotkey?
    @ObservationIgnored private let escapeKeyMonitor: EscapeKeyMonitor
    @ObservationIgnored private let recordingOverlay: RecordingOverlayController

    @ObservationIgnored private var recordingLevelTask: Task<Void, Never>?
    @ObservationIgnored private var transcriptionTask: Task<String, Error>?
    @ObservationIgnored private var activeRecording: ActiveRecording?
    @ObservationIgnored private var startGeneration = 0
    @ObservationIgnored private var isHoldingHotkey = false
    @ObservationIgnored private var recordingLevel = 0.0
    @ObservationIgnored private var appleModelDownloadTask: Task<Void, Never>?
    @ObservationIgnored private var permissionRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var silenceDetector = SilenceDetector()
    /// The last app other than this one to become active, so popover actions can paste back into it.
    @ObservationIgnored private var previousApplication: NSRunningApplication?
    @ObservationIgnored private var appActivationObserver: NSObjectProtocol?

    private enum ActiveRecording {
        /// Compressed audio stays in memory until the upload finishes.
        case openAI(apiKey: String)
        /// Audio streams into a live session; `startTask` attaches the session to the recorder.
        case live(any LiveTranscriptionSession, startTask: Task<Void, Error>?)
    }

    init(
        settingsStore: SettingsStore = SettingsStore(),
        launchAtLoginService: LaunchAtLoginService = LaunchAtLoginService(),
        textInjector: TextInjector = TextInjector(),
        registerShortcut: ((Hotkey) throws -> Void)? = nil
    ) {
        self.settingsStore = settingsStore
        self.launchAtLoginService = launchAtLoginService
        self.textInjector = textInjector
        let hotkeyManager = HotkeyManager()
        self.hotkeyManager = hotkeyManager
        self.registerShortcut = registerShortcut ?? hotkeyManager.register
        self.escapeKeyMonitor = EscapeKeyMonitor(hotkeyManager: hotkeyManager)
        self.recordingOverlay = RecordingOverlayController(model: RecordingOverlayModel(
            inspectorExpanded: settingsStore.contextInspectorExpanded,
            onExpansionChange: { settingsStore.contextInspectorExpanded = $0 }
        ))
        self.geminiPreferences = settingsStore.geminiPreferences
        self.vocabularyLibrary = settingsStore.vocabularyLibrary
        self.model = settingsStore.model
        self.openAIModelID = settingsStore.openAIModelID
        self.apiBaseURL = settingsStore.apiBaseURL
        self.language = settingsStore.language
        self.prompt = settingsStore.prompt
        self.loginStatus = launchAtLoginService.status
        self.hotkey = settingsStore.hotkey
        self.hotkeyMode = settingsStore.hotkeyMode

        // Carbon delivers shortcut events on the main thread. Handle them synchronously and in order.
        hotkeyManager.onHotKeyPressed = { [weak self] in
            MainActor.assumeIsolated { self?.handleHotkeyPressed() }
        }
        hotkeyManager.onHotKeyReleased = { [weak self] in
            MainActor.assumeIsolated { self?.handleHotkeyReleased() }
        }
        escapeKeyMonitor.onEscapePressed = { [weak self] in
            MainActor.assumeIsolated { self?.handleEscapePressed() }
        }
        escapeKeyMonitor.onReturnPressed = { [weak self] in
            MainActor.assumeIsolated { self?.handleReturnPressed() }
        }
        // The overlay's Insert and Cancel buttons do what Return and Escape do.
        recordingOverlay.onInsert = { [weak self] in self?.handleReturnPressed() }
        recordingOverlay.onCancel = { [weak self] in self?.handleEscapePressed() }
        recorderService.onInputInterrupted = { [weak self] in
            self?.handleInputInterrupted()
        }

        if let legacyModelID = settingsStore.migratedLegacyModelID {
            statusMessage = "\(legacyModelID) was retired. Now using \(openAIModelID)."
            infoMessage = statusMessage
        }
    }

    func start() {
        registerHotkey()
        trackPreviousApplication()
        refreshPermissions()
        scheduleStartupPermissionCheck()

        if model == .appleOnDevice {
            prepareAppleModelIfNeeded()
        }
    }

    /// Invalidate queued pastes synchronously. Only a paste already posted needs time to finish.
    func prepareForTermination(afterRestore: @escaping () -> Void) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        startGeneration &+= 1
        hotkeyManager.unregister()
        registeredShortcut = nil
        transcriptionTask?.cancel()
        transcriptionTask = nil
        if activeRecording != nil { cancelRecording() }
        phase = .idle
        return textInjector.afterPendingRestore(afterRestore) ? .terminateLater : .terminateNow
    }

    // MARK: - Menu and Settings actions

    /// The popover's primary button. The popover closes itself first; this hands focus back to the app the
    /// user was typing in, so the transcript is pasted there and not into this app's panel.
    func toggleFromMenu() {
        Task {
            await focusPreviousApplicationIfNeeded()
            handleToggleRequest()
        }
    }

    func setEngine(_ newModel: TranscriptionModel) {
        guard canChangeSettings, newModel != model else { return }
        var draft = currentSettings
        draft.model = newModel
        saveSettings(draft)
    }

    /// Re-reads permission states that can change in System Settings while the app runs.
    func refreshPermissions() {
        appControl = .current()
        microphoneAccess = recorderService.microphoneAccess
        loginStatus = launchAtLoginService.status
    }

    func dismissError() {
        clearError()
    }

    func dismissInfo() {
        infoMessage = nil
    }

    func openAppControlSettings() {
        if !NSWorkspace.shared.open(AppControlSettings.current.url) {
            openPrivacySettings(anchor: "Privacy_Accessibility")
        }
        watchPermissionChanges()
    }

    func openMicrophoneSettings() {
        openPrivacySettings(anchor: "Privacy_Microphone")
    }

    private func openPrivacySettings(anchor: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") else { return }
        NSWorkspace.shared.open(url)
    }

    /// Pastes the last transcript again into the app the user was in before opening the popover.
    func pasteLastTranscript() {
        guard !isTerminating, phase == .idle, !lastTranscript.isEmpty else { return }
        let text = lastTranscript
        let generation = startGeneration
        Task { await insert(text, generation: generation) }
    }

    @discardableResult
    func saveSettings(_ draft: SettingsDraft) -> Bool {
        guard canChangeSettings else {
            setError("Finish dictation before saving settings.")
            return false
        }

        let shortcutChanged = draft.hotkey != hotkey
        var previousLogin: Bool?
        do {
            try ensureShortcutRegistered(draft.hotkey)
            if let requested = draft.startAtLogin {
                loginStatus = launchAtLoginService.status
                let previous = launchAtLogin
                try launchAtLoginService.setEnabled(requested)
                loginStatus = launchAtLoginService.status
                if previous != requested { previousLogin = previous }
            }
            // Save credentials last so the OpenAI key and endpoint always change together.
            try settingsStore.saveAPIKeys(draft.apiKeys)
        } catch {
            var message = error.localizedDescription
            if shortcutChanged {
                do { try ensureShortcutRegistered(hotkey) }
                catch { message += " Could not restore the previous shortcut. \(error.localizedDescription)" }
            }
            if let previousLogin {
                do { try launchAtLoginService.setEnabled(previousLogin) }
                catch { message += " Check Start at login. \(error.localizedDescription)" }
            }
            loginStatus = launchAtLoginService.status
            refreshKeyStatus()
            setError(message)
            return false
        }

        clearError()
        let previousModel = model
        let previousLanguage = language
        if draft.geminiPreferences != geminiPreferences {
            settingsStore.geminiPreferences = draft.geminiPreferences
            geminiPreferences = settingsStore.geminiPreferences
            lastGeminiContext = nil
        }
        if draft.learnVocabulary != vocabularyLibrary.enabled || !draft.vocabularyEdits.isEmpty {
            var updated = vocabularyLibrary.applying(draft.vocabularyEdits)
            updated.enabled = draft.learnVocabulary
            vocabularyLibrary = updated
            settingsStore.vocabularyLibrary = updated
            lastGeminiContext = nil
        }

        if draft.model != model {
            model = draft.model
            settingsStore.model = draft.model
        }

        let modelID = draft.openAIModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        openAIModelID = modelID.isEmpty ? TranscriptionModel.defaultOpenAIModelID : modelID
        settingsStore.openAIModelID = openAIModelID

        let baseURL = draft.apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        apiBaseURL = baseURL.isEmpty ? SettingsStore.defaultAPIBaseURL : baseURL
        settingsStore.apiBaseURL = apiBaseURL

        language = draft.language.trimmingCharacters(in: .whitespacesAndNewlines)
        settingsStore.language = language

        // Each language has its own on-device model, so fetch it as soon as it is chosen.
        if model == .appleOnDevice, previousModel != model || previousLanguage != language {
            prepareAppleModelIfNeeded()
        }

        prompt = draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        settingsStore.prompt = prompt

        hotkeyMode = draft.hotkeyMode
        settingsStore.hotkeyMode = draft.hotkeyMode

        if shortcutChanged {
            hotkey = draft.hotkey
            settingsStore.hotkey = hotkey
        }
        refreshKeyStatus()
        return true
    }

    /// Stops the global shortcut from firing while the Settings window records a new one.
    func beginShortcutCapture() -> Bool {
        guard canChangeSettings else { return false }
        hotkeyManager.unregister()
        registeredShortcut = nil
        return true
    }

    func endShortcutCapture() {
        registerHotkey()
    }

    func copyLastTranscriptToClipboard() {
        guard !isTerminating, !lastTranscript.isEmpty else { return }
        TextInjector.copyToClipboard(lastTranscript)
        statusMessage = "Last transcript copied."
    }

    // MARK: - Focus

    private func trackPreviousApplication() {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if let frontmost = NSWorkspace.shared.frontmostApplication, frontmost.processIdentifier != ownPID {
            previousApplication = frontmost
        }
        appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                app.processIdentifier != ownPID
            else {
                return
            }
            MainActor.assumeIsolated { self?.previousApplication = app }
        }
    }

    private static func isSettingsWindow(_ window: NSWindow) -> Bool {
        window.identifier?.rawValue.hasPrefix("settings") == true || window.title == "VoiceBar Settings"
    }

    /// When this app is frontmost (the popover was just used), reactivates the previous app and waits for it,
    /// so a synthetic Cmd+V reaches the user's text field. Does nothing for hotkey-driven dictation.
    private func focusPreviousApplicationIfNeeded() async {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        // Leave focus alone when the user is typing in this app's own Settings window.
        if let keyWindow = NSApp.keyWindow, Self.isSettingsWindow(keyWindow) {
            return
        }
        MenuBarPanel.close()
        guard
            NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPID || NSApp.isActive,
            let target = previousApplication,
            !target.isTerminated
        else {
            return
        }

        target.activate()
        for _ in 0..<20 where NSWorkspace.shared.frontmostApplication?.processIdentifier != target.processIdentifier {
            try? await Task.sleep(for: .milliseconds(25))
        }
        // Give the app a moment to restore its key window and text focus.
        try? await Task.sleep(for: .milliseconds(80))
    }

    /// Carbon drops the old registration before attempting a new one. Retry even an unchanged
    /// shortcut after a failed registration or rollback.
    private func ensureShortcutRegistered(_ shortcut: Hotkey) throws {
        guard registeredShortcut != shortcut else { return }
        registeredShortcut = nil
        try registerShortcut(shortcut)
        registeredShortcut = shortcut
    }

    private func registerHotkey() {
        guard !isTerminating else { return }
        do {
            try ensureShortcutRegistered(hotkey)
        } catch {
            setError("Could not register global shortcut. \(error.localizedDescription)")
        }
    }

    // MARK: - Shortcut handling

    private func handleHotkeyPressed() {
        switch hotkeyMode {
        case .toggle:
            handleToggleRequest()
        case .hold:
            guard phase == .idle else { return }
            isHoldingHotkey = true
            startRecording()
        }
    }

    private func handleHotkeyReleased() {
        guard hotkeyMode == .hold, isHoldingHotkey else { return }
        isHoldingHotkey = false

        switch phase {
        case .recording:
            Task { await stopAndTranscribe() }
        case .starting:
            // Released before capture began: treat it as a cancelled tap.
            cancelStart()
        case .idle, .transcribing:
            break
        }
    }

    private func handleToggleRequest() {
        switch phase {
        case .idle:
            startRecording()
        case .recording:
            Task { await stopAndTranscribe() }
        case .starting, .transcribing:
            break
        }
    }

    private func handleEscapePressed() {
        switch phase {
        case .starting:
            cancelStart()
        case .recording:
            cancelRecording()
        case .transcribing:
            cancelTranscription()
        case .idle:
            break
        }
    }

    private func handleReturnPressed() {
        guard phase == .recording else { return }
        Task { await stopAndTranscribe() }
    }

    private func handleInputInterrupted() {
        guard phase == .recording else { return }
        let generation = startGeneration
        Task {
            guard startGeneration == generation else { return }
            await stopAndTranscribe()
            if startGeneration == generation, errorMessage == nil {
                statusMessage = "Audio input changed, so dictation stopped. \(statusMessage)"
            }
        }
    }

    // MARK: - Recording

    /// Moves to `.starting` synchronously, so a key release or Escape that arrives during the
    /// async checks below always sees the right phase.
    private func startRecording() {
        guard !isTerminating, phase == .idle else { return }
        clearError()
        phase = .starting
        startGeneration &+= 1
        let generation = startGeneration
        Task { await performStart(generation: generation) }
    }

    private func isCurrentStart(_ generation: Int) -> Bool {
        phase == .starting && startGeneration == generation
    }

    private func cancelStart() {
        guard phase == .starting else { return }
        startGeneration &+= 1
        phase = .idle
        recordingOverlay.hide()
        statusMessage = "Dictation canceled."
    }

    private func failStart(_ message: String) {
        phase = .idle
        setError(message)
        recordingOverlay.showError(title: "Couldn't start dictation", detail: message)
    }

    private func performStart(generation: Int) async {
        guard isCurrentStart(generation) else { return }
        let selectedModel = model
        let language = language.trimmingCharacters(in: .whitespacesAndNewlines)
        let key: String
        do {
            key = try settingsStore.apiKey(for: selectedModel)
        } catch {
            failStart(error.localizedDescription)
            return
        }
        guard isCurrentStart(generation) else { return }
        guard selectedModel == .appleOnDevice || !key.isEmpty else {
            failStart("Add your \(selectedModel.shortName) API key in Settings before recording.")
            return
        }

        let microphonePermission = await recorderService.requestPermission()
        microphoneAccess = recorderService.microphoneAccess
        guard isCurrentStart(generation) else { return }
        guard microphonePermission else {
            failStart("Microphone permission is not granted. Enable it in System Settings > Privacy & Security > Microphone.")
            return
        }

        do {
            switch selectedModel {
            case .gptTranscribe:
                _ = try await recorderService.startRecording(destination: .m4a, retryIf: { isCurrentStart(generation) })
                activeRecording = .openAI(apiKey: key)
            case .gemini:
                activeRecording = try await startGeminiRecording(apiKey: key, language: language, generation: generation)
            case .appleOnDevice:
                guard #available(macOS 26.0, *) else { throw AppleTranscriptionError.unavailable }
                guard let recording = try await startAppleRecording(language: language, generation: generation) else {
                    return
                }
                activeRecording = recording
            }
        } catch {
            guard isCurrentStart(generation) else { return }
            failStart("Could not start recording: \(error.localizedDescription)")
            return
        }

        let startedAt = Date()
        recordingStartedAt = startedAt
        liveText = ""
        phase = .recording
        statusMessage = "Recording..."
        let releaseToInsert = hotkeyMode == .hold && isHoldingHotkey
        recordingOverlay.showListening(
            startedAt: startedAt,
            hints: ListeningHints(
                releaseToInsert: releaseToInsert,
                // Plain Escape won’t match while the user holds the shortcut’s modifiers.
                shortcuts: releaseToInsert && hotkey.carbonModifiers != 0 ? [] : escapeKeyMonitor.registeredKeys
            ),
            isGemini: selectedModel == .gemini
        )
        startRecordingLevelUpdates(startedAt: startedAt)
    }

    private func updateLiveText(_ text: String) {
        guard phase == .recording else { return }
        liveText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        recordingOverlay.updateLiveText(liveText)
    }

    private func endRecordingState() {
        stopRecordingLevelUpdates()
        recordingStartedAt = nil
        liveText = ""
    }

    /// Buffer the first words while the selected live transcriber prepares.
    private func startLiveCapture(generation: Int) async throws -> RecordingSink {
        try await recorderService.startRecording(
            destination: .live, retryIf: { isCurrentStart(generation) }
        )
    }

    private func startGeminiRecording(apiKey: String, language: String, generation: Int) async throws -> ActiveRecording {
        let preferences = geminiPreferences
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        lastGeminiContext = nil
        let sink = try await startLiveCapture(generation: generation)
        let hints = vocabularyLibrary.hints
        let session = GeminiLiveTranscription(apiKey: apiKey, language: language)
        do {
            let handler = try session.start(
                inputFormat: sink.inputFormat,
                smart: preferences.smart,
                vocabulary: { await DictationContext.vocabulary(for: preferences, pid: pid, hints: hints) },
                onVocabularySent: { [weak self, generation = startGeneration] context in
                    guard let self, startGeneration == generation, isRecording || isTranscribing else { return }
                    lastGeminiContext = context
                    recordingOverlay.showSentVocabulary(context)
                },
                onUpdate: { [weak self] in self?.updateLiveText($0) },
                onFailure: { [weak self, weak session] error in
                    if let session { self?.failLiveSession(session, error: error) }
                }
            )
            sink.attachBufferHandler(handler)
            return .live(session, startTask: nil)
        } catch {
            _ = try? recorderService.stopRecording()
            throw error
        }
    }

    /// Returns nil when the start was abandoned (cancelled, or the language model still needs downloading).
    @available(macOS 26.0, *)
    private func startAppleRecording(language: String, generation: Int) async throws -> ActiveRecording? {
        let locale = try await AppleSpeechModel.locale(for: language)
        guard isCurrentStart(generation) else { return nil }

        // The model must be installed before live audio can be analyzed. Download it in the background
        // rather than leaving the user talking into a session that cannot start yet.
        if appleModelDownloadTask != nil {
            reportAppleModelDownloadInProgress()
            return nil
        }
        if let request = try await AppleSpeechModel.installationRequest(for: locale) {
            guard isCurrentStart(generation) else { return nil }
            startAppleModelDownload(request, locale: locale, announceCompletion: true)
            reportAppleModelDownloadInProgress()
            return nil
        }
        guard isCurrentStart(generation) else { return nil }

        let sink = try await startLiveCapture(generation: generation)
        let session = AppleLiveTranscription(locale: locale)
        let startTask = Task { [weak self] in
            do {
                let handler = try await session.start(inputFormat: sink.inputFormat) { text in
                    self?.updateLiveText(text)
                }
                sink.attachBufferHandler(handler)
            } catch {
                self?.failLiveSession(session, error: error)
                throw error
            }
        }
        return .live(session, startTask: startTask)
    }

    private func failLiveSession(_ session: any LiveTranscriptionSession, error: Error) {
        guard case .live(let active, _) = activeRecording, active === session else { return }
        cancelRecording()
        setError("\(model.shortName) dictation failed. \(error.localizedDescription)")
        recordingOverlay.showError(title: "\(model.shortName) dictation failed", detail: error.localizedDescription)
    }

    private func stopAndTranscribe() async {
        guard phase == .recording, let recording = activeRecording else { return }
        let generation = startGeneration
        activeRecording = nil
        endRecordingState()
        phase = .transcribing
        recordingOverlay.showTranscribing(engineName: model.shortName)
        statusMessage = "Transcribing..."

        defer {
            // Escape can release a queued paste while a previous clipboard restore is still pending.
            if startGeneration == generation {
                transcriptionTask = nil
                phase = .idle
            }
        }

        let audio: Data?
        do {
            audio = try recorderService.stopRecording()
        } catch {
            failTranscription(error.localizedDescription)
            return
        }

        let task: Task<String, Error>
        switch recording {
        case .openAI(let apiKey):
            guard let audio, !audio.isEmpty else {
                failTranscription("No audio was recorded.")
                return
            }
            let client = transcriptionClient
            let baseURL = apiBaseURL
            let modelID = openAIModelID
            let prompt = prompt
            let language = language
            task = Task {
                try await client.transcribe(
                    audio: audio,
                    apiKey: apiKey,
                    baseURL: baseURL,
                    model: modelID,
                    prompt: prompt,
                    language: language
                )
            }
        case .live(let session, let startTask):
            task = Task {
                try await startTask?.value
                return try await session.finish()
            }
        }
        transcriptionTask = task

        let normalizedText: String
        do {
            let transcript = try await task.value
            guard !task.isCancelled, startGeneration == generation else { throw CancellationError() }
            normalizedText = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            if error is CancellationError || task.isCancelled {
                clearError()
                statusMessage = "Dictation canceled."
                recordingOverlay.hide()
            } else {
                failTranscription(error.localizedDescription)
            }
            return
        }

        guard !normalizedText.isEmpty else {
            // Nothing to paste, so nothing to show: the overlay just goes away.
            statusMessage = "No speech detected."
            recordingOverlay.hide()
            return
        }

        // Allow Escape while waiting for focus or an earlier paste. Only remember completed
        // dictations, including transcripts left on the clipboard for a manual paste.
        transcriptionTask = nil
        await insert(normalizedText, generation: generation)
        guard startGeneration == generation else { return }
        lastTranscript = normalizedText
        lastTranscriptDate = Date()
        if vocabularyLibrary.enabled {
            vocabularyLibrary.observe(
                transcript: normalizedText,
                context: model == .gemini ? lastGeminiContext : nil,
                personal: geminiPreferences.personalTerms
            )
            settingsStore.vocabularyLibrary = vocabularyLibrary
        }
    }

    private func failTranscription(_ detail: String) {
        setError("Could not transcribe: \(detail)")
        recordingOverlay.showError(title: "Couldn't transcribe", detail: detail)
    }

    /// Pastes `text` into the frontmost app and reports the result in the overlay.
    /// If pasting is impossible, the transcript is left on the clipboard instead.
    private func insert(_ text: String, generation: Int) async {
        guard startGeneration == generation else { return }
        await focusPreviousApplicationIfNeeded()
        guard startGeneration == generation else { return }
        do {
            try await textInjector.inject(text: text, isCurrent: { startGeneration == generation })
            recordingOverlay.hide()
            clearError()
            statusMessage = "Sent ⌘V to paste the transcript."
        } catch is CancellationError {
            // A cancelled dictation or superseded Paste again must leave the clipboard alone.
            return
        } catch {
            // `inject` throws before it touches the clipboard, so put the transcript there for a manual paste.
            TextInjector.copyToClipboard(text)
            refreshPermissions()
            let reason = error.localizedDescription
            if (error as? TextInjectionError) == .pastePermissionMissing {
                // The live permission notice disappears as soon as access is restored.
                statusMessage = reason
            } else {
                setError("\(reason) The transcript is on your clipboard.")
            }
            recordingOverlay.showError(
                title: "Couldn't paste the transcript",
                detail: "\(reason) The transcript is on your clipboard. Press ⌘V to paste it."
            )
        }
    }

    private func cancelRecording() {
        guard let recording = activeRecording else { return }
        activeRecording = nil

        _ = try? recorderService.stopRecording()
        if case .live(let session, let startTask) = recording {
            startTask?.cancel()
            Task { await session.cancel() }
        }

        endRecordingState()
        phase = .idle
        recordingOverlay.hide()
        clearError()
        statusMessage = "Dictation canceled."
    }

    private func cancelTranscription() {
        if let transcriptionTask {
            transcriptionTask.cancel()
            statusMessage = "Canceling..."
            return
        }
        // Only a paste is outstanding. Release the shortcuts without waiting for the clipboard.
        startGeneration &+= 1
        phase = .idle
        recordingOverlay.hide()
        statusMessage = "Dictation canceled."
    }

    private func startRecordingLevelUpdates(startedAt: Date) {
        stopRecordingLevelUpdates()
        silenceDetector = SilenceDetector(startedAt: startedAt)

        recordingLevelTask = Task { [weak self] in
            var silentDeviceName: String?
            while !Task.isCancelled {
                guard let self else { return }
                let sample = recorderService.currentInputLevel()
                recordingLevel = Self.smoothedLevel(previous: recordingLevel, next: sample)
                let isSilent = silenceDetector.update(level: sample)
                if isSilent, silentDeviceName == nil {
                    silentDeviceName = recorderService.defaultInputDeviceName ?? "your microphone"
                }
                recordingOverlay.updateLevel(
                    recordingLevel,
                    silentDeviceName: isSilent ? silentDeviceName : nil
                )
                try? await Task.sleep(for: .milliseconds(70))
            }
        }
    }

    private func stopRecordingLevelUpdates() {
        recordingLevelTask?.cancel()
        recordingLevelTask = nil
        recordingLevel = 0
    }

    /// Rises quickly and falls slowly so the meter reads as speech, not noise.
    nonisolated static func smoothedLevel(previous: Double, next: Double) -> Double {
        let rise = 0.6
        let fall = 0.2
        let blend = next > previous ? rise : fall
        return (next * blend) + (previous * (1 - blend))
    }

    // MARK: - Apple On-Device model

    /// Downloads the language model for the current language ahead of time, so the first dictation can start at once.
    private func prepareAppleModelIfNeeded() {
        guard #available(macOS 26.0, *), appleModelDownloadTask == nil else { return }
        let language = language
        Task {
            guard
                let locale = try? await AppleSpeechModel.locale(for: language),
                let request = try? await AppleSpeechModel.installationRequest(for: locale),
                appleModelDownloadTask == nil
            else {
                return
            }
            startAppleModelDownload(request, locale: locale, announceCompletion: false)
            statusMessage = "Downloading the Apple On-Device language model..."
        }
    }

    @available(macOS 26.0, *)
    private func startAppleModelDownload(_ request: AssetInstallationRequest, locale: Locale, announceCompletion: Bool) {
        appleModelDownloadLanguageName = Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
        appleModelDownloadProgress = 0
        appleModelDownloadTask = Task {
            let progressTask = Task {
                while !Task.isCancelled {
                    appleModelDownloadProgress = request.progress.fractionCompleted
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
            defer {
                progressTask.cancel()
                appleModelDownloadProgress = nil
                appleModelDownloadTask = nil
            }

            do {
                try await request.downloadAndInstall()
                statusMessage = "Apple On-Device is ready."
                if announceCompletion {
                    recordingOverlay.showMessage("On-device dictation is ready. Press \(hotkey.displayString) to dictate.")
                }
            } catch {
                setError("Could not download the Apple On-Device language model: \(error.localizedDescription)")
            }
        }
    }

    private func reportAppleModelDownloadInProgress() {
        let percent = Int(((appleModelDownloadProgress ?? 0) * 100).rounded())
        let message = "The on-device model is downloading (\(percent)%). Dictation is available when it finishes."
        phase = .idle
        statusMessage = message
        recordingOverlay.showMessage(message)
    }

    // MARK: - Errors

    private func clearError() {
        errorMessage = nil
    }

    private func setError(_ message: String) {
        errorMessage = message
        statusMessage = message
    }

    // MARK: - Automatic paste and optional context

    private func scheduleStartupPermissionCheck() {
        Task { [weak self] in
            // Let macOS register the app before making the one startup request.
            try? await Task.sleep(for: .milliseconds(1_200))
            guard let self else { return }
            appControl = .current()
            if appControl.requestAtStartupIfNeeded(store: settingsStore) {
                watchPermissionChanges()
            }
        }
    }

    private func watchPermissionChanges() {
        permissionRefreshTask?.cancel()
        permissionRefreshTask = Task { [weak self] in
            // Refresh while setup is in progress. The panel and Settings also refresh on open,
            // and the actual paste and context read always perform their own live checks.
            for _ in 0..<120 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                let access = AppControlAccess.current()
                if appControl != access { appControl = access }
                if access.paste == .all && access.accessibility == .all { return }
            }
        }
    }
}

#if DEBUG
extension AppState {
    /// The popover scenarios drawn in `docs/design/voicebar-dark-mockups.html`.
    enum DebugScenario: String, CaseIterable {
        case idleOnDevice = "popover-idle"
        case recording = "popover-recording"
        case gemini = "popover-gemini"
        case downloading = "popover-downloading"
        case holdOpenAIPermissionMissing = "popover-hold-openai"
        case limitedAccess = "popover-limited-access"
    }

    /// Puts in-memory state into a scenario for snapshots. Nothing is persisted, and `restore` undoes it.
    func debugApply(_ scenario: DebugScenario) -> () -> Void {
        let saved = (phase, model, hotkeyMode, lastTranscript, lastTranscriptDate, liveText, recordingStartedAt,
                     appleModelDownloadProgress, appleModelDownloadLanguageName, appControl, errorMessage)
        errorMessage = nil
        appControl = AppControlAccess(canPostEvents: true, accessibility: .all)
        switch scenario {
        case .gemini:
            model = .gemini
            lastTranscript = ""
            lastTranscriptDate = nil
        case .idleOnDevice:
            model = .appleOnDevice
            lastTranscript = "Could you check the PostgreSQL connection before the meeting?"
            lastTranscriptDate = Date().addingTimeInterval(-120)
        case .recording:
            model = .appleOnDevice
            recordingStartedAt = Date().addingTimeInterval(-7)
            liveText = "Could you check the PostgreSQL connection before the meet"
            phase = .recording
        case .downloading:
            model = .appleOnDevice
            appleModelDownloadProgress = 0.62
            appleModelDownloadLanguageName = "English (United Kingdom)"
            lastTranscript = "Send the release notes to the design channel."
            lastTranscriptDate = Date().addingTimeInterval(-86_400)
        case .holdOpenAIPermissionMissing:
            model = .gptTranscribe
            hotkeyMode = .hold
            appControl = AppControlAccess(canPostEvents: false, accessibility: .none)
            lastTranscript = ""
            lastTranscriptDate = nil
        case .limitedAccess:
            model = .appleOnDevice
            appControl = AppControlAccess(canPostEvents: false, accessibility: .limited)
            lastTranscript = ""
            lastTranscriptDate = nil
        }
        return { [self] in
            (phase, model, hotkeyMode, lastTranscript, lastTranscriptDate, liveText, recordingStartedAt,
             appleModelDownloadProgress, appleModelDownloadLanguageName, appControl, errorMessage) = saved
        }
    }
}
#endif
