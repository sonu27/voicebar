import AppKit
import ServiceManagement
import Testing
@testable import VoiceBarDictate

@MainActor
@Suite("Settings and quit")
struct AppStateTests {
    private let defaults = UserDefaults(suiteName: "VoiceBarTests.\(UUID().uuidString)")!
    private let keychain = KeychainTests.Keychain()
    private let newShortcut = Hotkey(keyCode: 2, carbonModifiers: Hotkey.default.carbonModifiers, keyLabel: "D")

    private final class System {
        var status: SMAppService.Status = .notRegistered
        var needsApproval = false
        var loginChanges: [Bool] = []
        var shortcuts: [Hotkey] = []
        var blocked: [Hotkey] = []

        var login: LaunchAtLoginService {
            LaunchAtLoginService(isSupportedEnvironment: true, readStatus: { self.status }) { enabled in
                self.loginChanges.append(enabled)
                self.status = enabled ? (self.needsApproval ? .requiresApproval : .enabled) : .notRegistered
            }
        }

        func register(_ hotkey: Hotkey) throws {
            shortcuts.append(hotkey)
            if blocked.contains(hotkey) { throw HotkeyError.registerFailed(hotkey.displayString, -1) }
        }
    }

    private let system = System()

    private func makeApp(injector: TextInjector = TextInjector()) -> AppState {
        let app = AppState(
            settingsStore: SettingsStore(defaults: defaults, keychain: keychain, loadsDotEnv: false),
            launchAtLoginService: system.login,
            textInjector: injector,
            registerShortcut: system.register
        )
        // Register through the fake, without starting permission checks or downloads.
        app.endShortcutCapture()
        return app
    }

    #if DEBUG
    @Test func recordingBlocksSettingsAndShortcutCapture() throws {
        let app = makeApp()
        let restore = app.debugApply(.recording)
        defer { restore() }
        let original = app.currentSettings
        _ = try app.apiKeyForSettings(.gptTranscribe)
        var draft = original
        draft.apiKeys[.gptTranscribe] = "edited"
        draft.apiBaseURL = "https://example.test"
        draft.startAtLogin = true
        draft.hotkeyMode = .hold
        #expect(!app.canChangeSettings)
        #expect(!app.beginShortcutCapture())
        #expect(!app.saveSettings(draft))
        #expect(app.currentSettings == original)
        #expect(system.loginChanges.isEmpty)
        #expect(keychain.writes.isEmpty)
    }
    #endif

    @Test(arguments: [false, true])
    func shortcutConflictKeepsSettingsAndRetriesFailedRestore(restoreFails: Bool) {
        let app = makeApp()
        let original = app.currentSettings
        var draft = original
        draft.hotkey = newShortcut
        draft.prompt = "edited"
        draft.startAtLogin = true
        system.blocked = restoreFails ? [newShortcut, .default] : [newShortcut]
        #expect(!app.saveSettings(draft))
        #expect(app.errorMessage?.contains("could not be registered") == true)
        #expect(system.shortcuts == [.default, newShortcut, .default])
        #expect(system.loginChanges.isEmpty)
        #expect(app.currentSettings == original)
        system.blocked = []
        #expect(app.saveSettings(original))
        #expect(app.errorMessage == nil)
        #expect(system.shortcuts.count == (restoreFails ? 4 : 3))
    }

    @Test func loginApprovalSurvivesRelaunchAndUnrelatedSaves() {
        defaults.set(false, forKey: "settings.startAtLogin")
        system.needsApproval = true
        let app = makeApp()
        var draft = app.currentSettings
        draft.startAtLogin = true
        draft.prompt = "edited"
        #expect(!app.saveSettings(draft))
        #expect(app.errorMessage?.contains("Approve VoiceBar") == true)
        #expect(app.prompt.isEmpty)
        #expect(app.loginStatus == .requiresApproval)
        #expect(!app.saveSettings(draft))
        #expect(makeApp().loginStatus == .requiresApproval)
        system.status = .enabled
        #expect(app.saveSettings(draft))
        let relaunched = makeApp()
        #expect(relaunched.launchAtLogin)
        #expect(relaunched.prompt == "edited")
        var unrelated = relaunched.currentSettings
        unrelated.prompt = ""
        system.status = .notRegistered
        #expect(relaunched.saveSettings(unrelated))
        #expect(system.loginChanges == [true])
    }

    @Test func keyFailureRestoresShortcutAndLoginBeforeRetry() throws {
        let app = makeApp()
        let original = app.currentSettings
        _ = try app.apiKeyForSettings(.gptTranscribe)
        var draft = original
        draft.hotkey = newShortcut
        draft.startAtLogin = true
        draft.apiKeys[.gptTranscribe] = "edited"
        draft.apiBaseURL = "https://example.test"
        keychain.failingWrites = [1]
        #expect(!app.saveSettings(draft))
        #expect(app.currentSettings == original)
        #expect(system.shortcuts == [.default, newShortcut, .default])
        #expect(system.loginChanges == [true, false])
        #expect(!app.launchAtLogin)
        #expect(keychain.items.isEmpty)
        #expect(app.saveSettings(draft))
        let relaunched = makeApp()
        #expect(relaunched.hotkey == newShortcut)
        #expect(relaunched.launchAtLogin)
        #expect(relaunched.apiBaseURL == draft.apiBaseURL)
        #expect(try relaunched.apiKeyForSettings(.gptTranscribe) == "edited")
    }

    @Test func idleQuitNeedsNoReply() {
        let app = makeApp()
        let reply = app.prepareForTermination { Issue.record("Unexpected deferred quit") }
        #expect(reply == .terminateNow)
        #expect(!app.beginShortcutCapture())
        #expect(!app.saveSettings(app.currentSettings))
    }

    @Test(arguments: [false, true])
    func quitWaitsForClipboardRestoreAndRespectsNewerCopies(newCopy: Bool) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("original", forType: .string)
        let injector = TextInjector(restoreDelay: .milliseconds(20), authorizedTarget: { 123 }, post: { _ in })
        let app = makeApp(injector: injector)
        try await injector.inject(text: "temporary", into: board)
        var replied = false
        let reply = app.prepareForTermination { replied = true }
        #expect(reply == .terminateLater)
        #expect(!replied)
        #expect(app.isTerminating)
        #expect(!app.canChangeSettings)
        if newCopy {
            board.clearContents()
            board.setString("new", forType: .string)
        }
        // AppKit pumps this mode, not queued main-actor tasks, while waiting for the reply.
        runQuitLoop(until: { replied })
        #expect(board.string(forType: .string) == (newCopy ? "new" : "original"))
        #expect(replied)
    }

    private func runQuitLoop(until replied: () -> Bool) {
        let deadline = Date().addingTimeInterval(1)
        while !replied(), Date() < deadline {
            _ = RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.02))
        }
    }
}
