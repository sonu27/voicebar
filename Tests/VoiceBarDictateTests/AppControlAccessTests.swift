import Foundation
import Testing
@testable import VoiceBarDictate

@Suite("App control permissions")
struct AppControlAccessTests {
    @Test func accessibilityAloneCannotSendPaste() {
        for scope in [AppControlAccess.Scope.none, .limited, .all] {
            let access = AppControlAccess(canPostEvents: false, accessibility: scope)
            #expect(access.paste == .none)
            #expect(access.accessibility == scope)
        }
    }

    @Test func postingDoesNotRequireOrGrantContextAccess() {
        let postOnly = AppControlAccess(canPostEvents: true, accessibility: .none)
        #expect(postOnly.paste == .all)
        #expect(postOnly.accessibility == .none)
        #expect(AppControlAccess(canPostEvents: true, accessibility: .limited).paste == .limited)
        #expect(AppControlAccess(canPostEvents: true, accessibility: .all).paste == .all)
    }

    @Test func onlyLimitedScopeChecksIndividualApps() {
        var checked: [String] = []
        func check(_ id: String) -> Bool {
            checked.append(id)
            return id == "test.approved"
        }

        let access = AppControlAccess(canPostEvents: true, accessibility: .limited)
        #expect(AppControlAccess.Scope.all.includes(nil, check: check))
        #expect(AppControlAccess.Scope.all.includes("test.other", check: check))
        #expect(!AppControlAccess.Scope.none.includes("test.approved", check: check))
        #expect(!access.paste.includes(nil, check: check))
        #expect(!access.paste.includes("", check: check))
        #expect(checked.isEmpty)

        #expect(access.paste.includes("test.approved", check: check))
        #expect(!access.paste.includes("test.other", check: check))
        #expect(checked == ["test.approved", "test.other"])
    }

    @Test func limitedAccessIsRecheckedAfterRevocation() {
        let scope = AppControlAccess.Scope.limited
        #expect(scope.includes("test.editor", check: { _ in true }))
        #expect(!scope.includes("test.editor", check: { _ in false }))
    }

    @Test func startupRequestsOnceAcrossLaunchesAndNeverEscalatesExistingAccess() {
        let suite = "VoiceBarDictateTests.appControl.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SettingsStore(defaults: defaults, loadsDotEnv: false)
        var requests = 0
        func request() { requests += 1 }

        for access in [
            AppControlAccess(canPostEvents: true, accessibility: .none),
            AppControlAccess(canPostEvents: true, accessibility: .limited),
            AppControlAccess(canPostEvents: true, accessibility: .all),
            AppControlAccess(canPostEvents: false, accessibility: .limited),
            AppControlAccess(canPostEvents: false, accessibility: .all)
        ] {
            access.requestAtStartupIfNeeded(store: store, request: request)
        }
        #expect(requests == 0)
        #expect(!store.hasShownAccessibilityPrompt)

        let denied = AppControlAccess(canPostEvents: false, accessibility: .none)
        denied.requestAtStartupIfNeeded(store: store, request: request)
        #expect(requests == 1)
        #expect(store.hasShownAccessibilityPrompt)
        let relaunched = SettingsStore(defaults: defaults, loadsDotEnv: false)
        denied.requestAtStartupIfNeeded(store: relaunched, request: request)
        #expect(requests == 1)
    }
}

@Suite("App control settings")
struct AppControlSettingsTests {
    @Test func instructionsUseTheCorrectPaneForEachMacOSVersion() {
        let cases: [(Int, Int, Int, AppControlSettings)] = [
            (14, 0, 0, .accessibility),
            (26, 5, 1, .accessibility),
            (27, 0, 0, .deviceControl),
            (27, 2, 9, .deviceControl),
            (27, 3, 0, .protectionOverride),
            (27, 3, 1, .protectionOverride),
            (28, 0, 0, .protectionOverride)
        ]
        for (major, minor, patch, expected) in cases {
            let version = OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: patch)
            let pane = AppControlSettings(version: version)
            #expect(pane == expected)
            #expect(pane.instructions.contains(expected.rawValue))
            #expect(pane.url.scheme == "x-apple.systempreferences")
            #expect(pane.url.query == "Privacy_Accessibility")
        }
    }
}
