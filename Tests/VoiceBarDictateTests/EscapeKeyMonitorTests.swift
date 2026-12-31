import Carbon
import Testing
@testable import VoiceBarDictate

@Suite("Dictation shortcuts")
struct EscapeKeyMonitorTests {
    /// Simulate Carbon registration, conflicts and delivery without intercepting the user's keyboard.
    private final class Registry {
        var unavailable: Set<DictationKey> = []
        var attempts: [DictationKey] = []
        var handlers: [DictationKey: (Bool) -> Void] = [:]
        var removed: [DictationKey] = []

        func makeMonitor() -> EscapeKeyMonitor {
            EscapeKeyMonitor { key, handler in
                self.attempts.append(key)
                guard !self.unavailable.contains(key) else { return nil }
                self.handlers[key] = handler
                return {
                    self.removed.append(key)
                    self.handlers[key] = nil
                }
            }
        }
    }

    @Test func idleAndSnapshotPreviewsLeaveAllKeysAlone() {
        let registry = Registry()
        let monitor = registry.makeMonitor()
        monitor.update(for: .recording) // Snapshot previews skip .starting.
        monitor.update(for: .idle)
        #expect(registry.attempts.isEmpty)
        #expect(monitor.registeredKeys.isEmpty)
    }

    @Test func threeKeysOncePerSessionIncludingEarlyExits() {
        let registry = Registry()
        let monitor = registry.makeMonitor()
        for lastPhase in [DictationPhase.starting, .recording, .transcribing] {
            registry.attempts.removeAll()
            registry.removed.removeAll()
            monitor.update(for: .starting)
            monitor.update(for: .starting)
            if lastPhase != .starting { monitor.update(for: .recording) }
            if lastPhase == .transcribing { monitor.update(for: .transcribing) }
            #expect(registry.attempts.map { Int($0.keyCode) } == [kVK_Escape, kVK_Return, kVK_ANSI_KeypadEnter])
            #expect(monitor.registeredKeys == [.escape, .returnKey, .keypadEnter])
            monitor.update(for: .idle)
            monitor.update(for: .idle)
            #expect(registry.handlers.isEmpty)
            #expect(registry.removed.count == 3)
            #expect(monitor.registeredKeys.isEmpty)
        }
    }

    @Test func repeatedPressesAreIgnoredUntilRelease() {
        let registry = Registry()
        let monitor = registry.makeMonitor()
        var inserts = 0
        var cancels = 0
        monitor.onReturnPressed = { inserts += 1 }
        monitor.onEscapePressed = { cancels += 1 }
        monitor.update(for: .starting)
        monitor.update(for: .recording)
        for key in DictationKey.allCases {
            registry.handlers[key]?(true)
            registry.handlers[key]?(true)
            registry.handlers[key]?(false)
            registry.handlers[key]?(true)
            registry.handlers[key]?(false)
        }
        #expect(inserts == 4)
        #expect(cancels == 2)
    }

    @Test func escapeCanEndTheSessionBeforeKeyUp() throws {
        let registry = Registry()
        let monitor = registry.makeMonitor()
        var cancels = 0
        monitor.onEscapePressed = { [weak monitor] in
            cancels += 1
            monitor?.update(for: .idle)
        }
        for phase in [DictationPhase.starting, .recording, .transcribing] {
            monitor.update(for: .starting)
            monitor.update(for: phase)
            let escape = try #require(registry.handlers[.escape])
            escape(true)
            #expect(registry.handlers.isEmpty)
            escape(false)
            escape(true)
        }
        #expect(cancels == 3)
    }

    @Test func conflictsLeaveOtherKeysAvailableAndRetryNextSession() {
        let registry = Registry()
        let monitor = registry.makeMonitor()
        var inserts = 0
        monitor.onReturnPressed = { inserts += 1 }
        registry.unavailable = [.returnKey]
        monitor.update(for: .starting)
        #expect(monitor.registeredKeys == [.escape, .keypadEnter])
        let hints = ListeningHints(releaseToInsert: false, shortcuts: monitor.registeredKeys)
        #expect(hints.insertLabel == "⌤")
        registry.handlers[.keypadEnter]?(true)
        #expect(inserts == 1)
        monitor.update(for: .idle)
        #expect(registry.removed.count == 2)
        registry.unavailable = []
        monitor.update(for: .starting)
        #expect(monitor.registeredKeys == [.escape, .returnKey, .keypadEnter])
        #expect(ListeningHints(releaseToInsert: false, shortcuts: monitor.registeredKeys).insertLabel == "↩")
    }

    @Test func noRegistrationsStillAllowsButtonOnlyHints() {
        let registry = Registry()
        registry.unavailable = Set(DictationKey.allCases)
        let monitor = registry.makeMonitor()
        monitor.update(for: .starting)
        monitor.update(for: .recording)
        #expect(registry.attempts.count == 3)
        #expect(monitor.registeredKeys.isEmpty)
        #expect(ListeningHints(releaseToInsert: false, shortcuts: monitor.registeredKeys).insertLabel == nil)
        monitor.update(for: .idle)
        #expect(registry.removed.isEmpty)
    }

    @Test func destructionReleasesActiveShortcuts() {
        let registry = Registry()
        do {
            let monitor = registry.makeMonitor()
            monitor.update(for: .starting)
        }
        #expect(registry.handlers.isEmpty)
        #expect(registry.removed.count == 3)
    }
}
