import AppKit
import Carbon
import Testing
@testable import VoiceBarDictate

/// Use a private pasteboard and capture the events without sending them to another app.
@MainActor
@Suite("Automatic paste")
struct TextInjectorTests {
    @Test func deniedPasteLeavesClipboardUntouchedAndRetriesAfterGrant() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Previous", forType: .string)
        let count = board.changeCount
        var allowed = false
        var events: [CGEvent] = []
        let injector = TextInjector(restoreDelay: .zero, authorizedTarget: { allowed ? 123 : nil }, post: { event in
            events.append(event)
            #expect(board.string(forType: .string) == "Transcript")
        })

        await #expect(throws: TextInjectionError.pastePermissionMissing) {
            try await injector.inject(text: "Transcript", into: board)
        }
        #expect(board.changeCount == count)
        #expect(events.isEmpty)

        allowed = true
        try await injector.inject(text: "Transcript", into: board)
        await injector.waitForRestore()
        #expect(events.map(\.type) == [.keyDown, .keyUp])
        for event in events {
            #expect(event.flags == .maskCommand)
            #expect(event.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_ANSI_V))
        }
        #expect(board.string(forType: .string) == "Previous")

        allowed = false
        await #expect(throws: TextInjectionError.pastePermissionMissing) {
            try await injector.inject(text: "After revocation", into: board)
        }
        #expect(events.count == 2)
        #expect(board.string(forType: .string) == "Previous")
    }

    @Test func focusOrAccessChangeBeforePostingCancelsPaste() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Previous", forType: .string)
        let count = board.changeCount
        for nextTarget: pid_t? in [456, nil] {
            var target: pid_t? = 123
            let injector = TextInjector(restoreDelay: .zero, authorizedTarget: {
                defer { target = nextTarget }
                return target
            }, post: { _ in Issue.record("Sent a key after the destination changed") })
            await #expect(throws: TextInjectionError.destinationChanged) {
                try await injector.inject(text: "Transcript", into: board)
            }
            #expect(board.changeCount == count)
        }
    }

    @Test func newerClipboardContentsAreNeverOverwritten() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Previous", forType: .string)
        let injector = TextInjector(restoreDelay: .zero, authorizedTarget: { 123 }, post: { event in
            if event.type == .keyUp {
                board.clearContents()
                board.setString("New copy", forType: .string)
            }
        })
        try await injector.inject(text: "Transcript", into: board)
        await injector.waitForRestore()
        #expect(board.string(forType: .string) == "New copy")
    }

    @Test func pasteReturnsBeforeRestoreAndOverlappingPastesPreserveOriginal() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Original", forType: .string)
        var deliveries: [String] = []
        let injector = TextInjector(restoreDelay: .milliseconds(20), authorizedTarget: { 123 }) { event in
            if event.type == .keyUp {
                deliveries.append(board.string(forType: .string) ?? "")
            }
        }

        try await injector.inject(text: "First", into: board)
        #expect(board.string(forType: .string) == "First")
        let second = Task { try await injector.inject(text: "Second", into: board) }
        let third = Task { try await injector.inject(text: "Third", into: board) }
        try await second.value
        try await third.value
        await injector.waitForRestore()
        #expect(deliveries.first == "First")
        #expect(deliveries.sorted() == ["First", "Second", "Third"])
        #expect(board.string(forType: .string) == "Original")
    }

    @Test func queuedPasteChecksDestinationAndSessionAfterWaiting() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Original", forType: .string)
        for cancelled in [false, true] {
            var target: pid_t = 123
            var current = true
            var count = 0
            let injector = TextInjector(restoreDelay: .milliseconds(20), authorizedTarget: {
                let initialTarget = target
                if count == 1 {
                    // Simulate a change after the second paste has selected its destination.
                    if cancelled { current = false } else { target = 456 }
                }
                return initialTarget
            }, post: { event in
                if event.type == .keyUp { count += 1 }
            })
            try await injector.inject(text: "First", into: board)
            do {
                try await injector.inject(text: "Second", into: board, isCurrent: { current })
                Issue.record("Unexpected second paste")
            } catch is CancellationError {
                #expect(cancelled)
            } catch {
                #expect(!cancelled)
                #expect(error as? TextInjectionError == .destinationChanged)
            }
            #expect(count == 1)
            #expect(board.string(forType: .string) == "Original")
        }
    }
}
