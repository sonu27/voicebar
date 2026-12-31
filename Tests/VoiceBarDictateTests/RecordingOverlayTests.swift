import Foundation
import Testing
@testable import VoiceBarDictate

@Suite("Recording overlay")
struct RecordingOverlayTests {
    @Test func panelFollowsTheCardWithoutCapturingItsMargins() throws {
        // A secondary display with a different origin and room reserved for the Dock.
        let visible = CGRect(x: -1440, y: 64, width: 1440, height: 810)
        for height in [109.0, 133, 477, 109] {
            let card = CGSize(width: 560, height: height)
            let frame = try #require(OverlayLayout.panelFrame(for: card, in: visible))
            #expect(frame.size == card)
            #expect(frame.midX == visible.midX)
            #expect(frame.minY == visible.minY + 18)
        }
    }

    @Test func partialPointsRoundUpAndEmptyMeasurementsAreIgnored() throws {
        let visible = CGRect(x: 0, y: 0, width: 1280, height: 800)
        let frame = try #require(OverlayLayout.panelFrame(for: CGSize(width: 340, height: 67.5), in: visible))
        #expect(frame == CGRect(x: 470, y: 18, width: 340, height: 68))
        #expect(OverlayLayout.panelFrame(for: .zero, in: visible) == nil)
        #expect(OverlayLayout.panelFrame(for: CGSize(width: 560, height: CGFloat.infinity), in: visible) == nil)
    }

    @Test func onlyTheListeningCardAcceptsClicks() {
        typealias Phase = RecordingOverlayModel.Phase
        let hints = ListeningHints(releaseToInsert: false, capturesKeys: false)
        #expect(Phase.listening(startedAt: Date(), hints: hints).acceptsClicks)
        #expect(!Phase.transcribing(engineName: "Test").acceptsClicks)
        #expect(!Phase.message("Test").acceptsClicks)
        #expect(!Phase.error(title: "Error", detail: "Detail").acceptsClicks)
        #expect(!Phase.hidden.acceptsClicks)
    }
}
