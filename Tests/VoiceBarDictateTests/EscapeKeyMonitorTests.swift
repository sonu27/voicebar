import Carbon
import Testing
@testable import VoiceBarDictate

@Suite("Dictation keyboard capture")
struct EscapeKeyMonitorTests {
    /// Record install and removal calls without touching system keyboard events or permissions.
    private final class Listeners {
        enum Action { case tryTap, removeTap, addFallback, removeFallback }
        var actions: [Action] = []
        var tapAllowed = true

        func makeMonitor() -> EscapeKeyMonitor {
            EscapeKeyMonitor(
                installTap: { _ in
                    self.actions.append(.tryTap)
                    guard self.tapAllowed else { return nil }
                    return { self.actions.append(.removeTap) }
                },
                installFallback: { _ in
                    self.actions.append(.addFallback)
                    return { self.actions.append(.removeFallback) }
                }
            )
        }
    }

    @Test func idleGrantsAndDebugPreviewsDoNotInstallListeners() {
        let listeners = Listeners()
        let monitor = listeners.makeMonitor()
        monitor.retryExclusiveCapture()
        monitor.update(for: .recording) // Snapshot previews skip .starting.
        monitor.update(for: .idle)
        #expect(listeners.actions.isEmpty)
        #expect(!monitor.hasExclusiveCapture)
    }

    @Test func oneTapPerSessionIncludingEarlyExits() {
        let listeners = Listeners()
        let monitor = listeners.makeMonitor()
        for lastPhase in [DictationPhase.starting, .recording, .transcribing] {
            listeners.actions.removeAll()
            monitor.update(for: .starting)
            if lastPhase != .starting { monitor.update(for: .recording) }
            if lastPhase == .transcribing { monitor.update(for: .transcribing) }
            #expect(monitor.hasExclusiveCapture)
            #expect(listeners.actions == [.tryTap])
            monitor.update(for: .idle)
            monitor.update(for: .idle)
            monitor.retryExclusiveCapture()
            #expect(!monitor.hasExclusiveCapture)
            #expect(listeners.actions == [.tryTap, .removeTap])
        }
    }

    @Test func deniedCaptureKeepsOneFallbackUntilIdle() {
        let listeners = Listeners()
        listeners.tapAllowed = false
        let monitor = listeners.makeMonitor()
        monitor.update(for: .starting)
        monitor.update(for: .recording)
        monitor.update(for: .transcribing)
        #expect(!monitor.hasExclusiveCapture)
        #expect(listeners.actions == [.tryTap, .addFallback, .tryTap])
        monitor.update(for: .idle)
        listeners.tapAllowed = true
        monitor.retryExclusiveCapture()
        #expect(listeners.actions == [.tryTap, .addFallback, .tryTap, .removeFallback])
    }

    @Test func activePermissionGrantReplacesFallbackOnlyOnce() {
        let listeners = Listeners()
        listeners.tapAllowed = false
        let monitor = listeners.makeMonitor()
        monitor.update(for: .starting)
        listeners.tapAllowed = true
        monitor.retryExclusiveCapture()
        monitor.update(for: .recording)
        #expect(monitor.hasExclusiveCapture)
        #expect(listeners.actions == [.tryTap, .addFallback, .tryTap, .removeFallback])
        monitor.update(for: .idle)
        #expect(listeners.actions.last == .removeTap)
    }

    @Test func captureSuppressesOnlyControlKeysEvenIfEscapeEndsTheSession() {
        let monitor = Listeners().makeMonitor()
        var inserts = 0
        monitor.onReturnPressed = { inserts += 1 }
        monitor.onEscapePressed = { [weak monitor] in monitor?.update(for: .idle) }

        #expect(!monitor.handleKeyDown(UInt16(kVK_Return), isRepeat: false))
        monitor.update(for: .starting)
        monitor.update(for: .recording)
        #expect(!monitor.handleKeyDown(UInt16(kVK_Space), isRepeat: false))
        for code in [kVK_Return, kVK_ANSI_KeypadEnter] {
            #expect(monitor.handleKeyDown(UInt16(code), isRepeat: false))
            #expect(monitor.handleKeyDown(UInt16(code), isRepeat: true))
        }
        #expect(inserts == 2)
        #expect(monitor.handleKeyDown(UInt16(kVK_Escape), isRepeat: true))
        #expect(monitor.hasExclusiveCapture)
        #expect(monitor.handleKeyDown(UInt16(kVK_Escape), isRepeat: false))
        #expect(!monitor.hasExclusiveCapture)
        #expect(!monitor.handleKeyDown(UInt16(kVK_Return), isRepeat: false))
        #expect(inserts == 2)
    }

    @Test func fallbackNeverSuppressesAndStopsWhenReleased() {
        let listeners = Listeners()
        listeners.tapAllowed = false
        var cancels = 0
        do {
            let monitor = listeners.makeMonitor()
            monitor.onEscapePressed = { cancels += 1 }
            monitor.update(for: .starting)
            monitor.update(for: .starting)
            #expect(!monitor.handleKeyDown(UInt16(kVK_Escape), isRepeat: false))
            #expect(!monitor.handleKeyDown(UInt16(kVK_Escape), isRepeat: true))
            #expect(cancels == 1)
        }
        #expect(listeners.actions == [.tryTap, .addFallback, .removeFallback])
    }
}
