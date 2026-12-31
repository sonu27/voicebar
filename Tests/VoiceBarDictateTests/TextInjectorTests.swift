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
        #expect(board.string(forType: .string) == "New copy")
    }
}
