import AppKit
import Observation
import SwiftUI

enum OverlayLayout {
    static let listeningWidth: CGFloat = 560
    /// Twelve lines at 16 pt each with 3 pt between lines.
    static let transcriptHeight: CGFloat = 225
    static let inspectorHeight: CGFloat = 134
    static let noticeWidth: CGFloat = 340
    static let compactWidth: CGFloat = 220
    static let cornerRadius: CGFloat = 14

    /// Keep the bottom edge stationary as the live preview or Context grows upwards.
    static func panelFrame(for card: CGSize, in visibleFrame: CGRect) -> CGRect? {
        guard card.width.isFinite, card.height.isFinite, card.width > 0, card.height > 0 else { return nil }
        let width = ceil(card.width)
        return CGRect(
            x: visibleFrame.midX - width / 2, y: visibleFrame.minY + 18,
            width: width, height: ceil(card.height)
        )
    }
}

/// What the listening card's footer offers.
struct ListeningHints: Equatable {
    /// Hold-to-talk started from the shortcut: letting go inserts.
    var releaseToInsert: Bool
    /// Only advertise shortcuts macOS actually assigned for this session.
    var shortcuts: Set<DictationKey>

    var insertLabel: String? {
        if shortcuts.contains(.returnKey) { return "↩" }
        return shortcuts.contains(.keypadEnter) ? "⌤" : nil
    }
}

@MainActor
final class RecordingOverlayController {
    /// Called when Insert or Cancel is clicked in the listening card.
    var onInsert: (() -> Void)?
    var onCancel: (() -> Void)?

    private let model: RecordingOverlayModel
    private var panel: NSPanel?
    private var dismissTask: Task<Void, Never>?
    private var resizeTask: Task<Void, Never>?
    private var presentationScreen: NSScreen?

    init(model: RecordingOverlayModel) {
        self.model = model
    }

    func showListening(startedAt: Date, hints: ListeningHints, isGemini: Bool) {
        model.level = 0
        model.liveText = ""
        model.silentDeviceName = nil
        present(.listening(startedAt: startedAt, hints: hints, isGemini: isGemini))
    }

    func showSentVocabulary(_ vocabulary: GeminiVocabulary) {
        guard model.showsInspector else { return }
        model.sentVocabulary = vocabulary
    }

    func updateLevel(_ level: Double, silentDeviceName: String?) {
        guard case .listening = model.phase else { return }
        model.level = level
        if model.silentDeviceName != silentDeviceName {
            model.silentDeviceName = silentDeviceName
        }
    }

    /// Partial text from a live transcriber.
    func updateLiveText(_ text: String) {
        guard case .listening = model.phase else { return }
        model.liveText = text
    }

    func showTranscribing(engineName: String) {
        present(.transcribing(engineName: engineName))
    }

    /// A short notice that hides itself, for feedback when the menu is not open.
    func showMessage(_ message: String, duration: Duration = .seconds(3)) {
        present(.message(message), autoHideAfter: duration)
    }

    func showError(title: String, detail: String) {
        present(.error(title: title, detail: detail), autoHideAfter: .seconds(5))
    }

    func hide() {
        dismissTask?.cancel()
        resizeTask?.cancel()
        presentationScreen = nil
        panel?.ignoresMouseEvents = true
        model.phase = .hidden
        model.liveText = ""
        model.silentDeviceName = nil
        panel?.orderOut(nil)
    }

    private func present(_ phase: RecordingOverlayModel.Phase, autoHideAfter duration: Duration? = nil) {
        dismissTask?.cancel()
        resizeTask?.cancel()
        model.phase = phase
        presentationScreen = preferredScreen()
        guard presentationScreen != nil else { return }
        let panel = ensurePanel()
        panel.ignoresMouseEvents = true
        if let content = panel.contentView {
            resizePanel(to: content.fittingSize)
        }
        panel.orderFrontRegardless()

        guard let duration else { return }
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self, model.phase == phase else { return }
            hide()
        }
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }

        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        let card = RecordingOverlayView(
            model: model,
            onInsert: { [weak self] in self?.onInsert?() },
            onCancel: { [weak self] in self?.onCancel?() }
        )
        .onGeometryChange(for: CGSize.self) { $0.size } action: { [weak self] size in
            self?.scheduleResize(to: size)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        let hosting = FirstClickHostingView(rootView: card)
        hosting.sizingOptions = [.intrinsicContentSize]
        panel.contentView = hosting
        panel.backgroundColor = .clear
        panel.isOpaque = false
        // AppKit draws the shadow outside the window, leaving the area around the card click-through.
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.orderOut(nil)

        self.panel = panel
        return panel
    }

    /// Resize after SwiftUI layout and discard measurements superseded by another layout or presentation.
    private func scheduleResize(to size: CGSize) {
        resizeTask?.cancel()
        resizeTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            self?.resizePanel(to: size)
        }
    }

    private func resizePanel(to size: CGSize) {
        guard let panel, let screen = presentationScreen,
              let frame = OverlayLayout.panelFrame(for: size, in: screen.visibleFrame) else { return }
        if panel.frame != frame {
            panel.setFrame(frame, display: true)
            panel.invalidateShadow()
        }
        panel.ignoresMouseEvents = !model.phase.acceptsClicks
    }

    private func preferredScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        if let matchingScreen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
            return matchingScreen
        }
        return NSScreen.main ?? NSScreen.screens.first
    }
}

@Observable
@MainActor
final class RecordingOverlayModel {
    enum Phase: Equatable {
        case hidden
        case listening(startedAt: Date, hints: ListeningHints, isGemini: Bool = false)
        case transcribing(engineName: String)
        case message(String)
        case error(title: String, detail: String)

        var acceptsClicks: Bool {
            if case .listening = self { return true }
            return false
        }
    }

    var phase: Phase = .hidden {
        didSet { sentVocabulary = nil }
    }
    var showsInspector: Bool {
        if case .listening(_, _, isGemini: true) = phase { return true }
        return false
    }
    var sentVocabulary: GeminiVocabulary?
    var inspectorExpanded: Bool {
        didSet { onExpansionChange(inspectorExpanded) }
    }
    private let onExpansionChange: (Bool) -> Void
    var level: Double = 0
    var liveText = ""
    /// Set when nothing has been heard from this input device since recording began.
    var silentDeviceName: String?

    init(inspectorExpanded: Bool = false, onExpansionChange: @escaping (Bool) -> Void = { _ in }) {
        self.inspectorExpanded = inspectorExpanded
        self.onExpansionChange = onExpansionChange
    }
}

/// Lets a click on a button in the non-activating overlay act at once, instead of only focusing the panel.
private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct RecordingOverlayView: View {
    let model: RecordingOverlayModel
    var onInsert: () -> Void = {}
    var onCancel: () -> Void = {}

    var body: some View {
        card
            // Measure independently of the previous window size, including when content shrinks.
            .fixedSize()
            .animation(.snappy(duration: 0.2), value: model.phase)
            .animation(.snappy(duration: 0.2), value: model.liveText.isEmpty)
            .animation(.snappy(duration: 0.2), value: model.silentDeviceName)
            .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private var card: some View {
        switch model.phase {
        case .hidden:
            EmptyView()
        case .listening(let startedAt, let hints, _):
            listening(startedAt: startedAt, hints: hints)
                .cardStyle(width: OverlayLayout.listeningWidth)
        case .transcribing(let engineName):
            HStack(spacing: 8) {
                Spinner()
                    .frame(width: 16, height: 16)
                Text("Transcribing…")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
                Spacer(minLength: 8)
                Text(engineName)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textTertiary)
            }
            .cardStyle(width: OverlayLayout.compactWidth)
        case .message(let message):
            notice(icon: "info.circle", iconColor: Theme.accentBright, title: message, detail: nil)
                .cardStyle(width: OverlayLayout.noticeWidth)
        case .error(let title, let detail):
            notice(icon: "exclamationmark.circle", iconColor: Theme.errorAccent, title: title, detail: detail)
                .cardStyle(width: OverlayLayout.noticeWidth)
        }
    }

    private func listening(startedAt: Date, hints: ListeningHints) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                PulsingDot()
                Text("Listening")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
                ElapsedTimeText(since: startedAt)
                Spacer(minLength: 8)
                RecordingMeter(model: model)
            }

            if !model.liveText.isEmpty {
                // Grow by wrapped lines until the preview fills, then keep the full text scrollable.
                ViewThatFits(in: .vertical) {
                    transcript
                    ScrollView {
                        transcript
                    }
                    .defaultScrollAnchor(.bottom)
                    .frame(height: OverlayLayout.transcriptHeight)
                }
                .frame(maxHeight: OverlayLayout.transcriptHeight)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
            }

            if model.showsInspector {
                ContextInspector(vocabulary: model.sentVocabulary, expanded: model.inspectorExpanded) {
                    withAnimation(.snappy(duration: 0.2)) {
                        model.inspectorExpanded.toggle()
                    }
                }
                .padding(.top, 8)
            }

            if let deviceName = model.silentDeviceName {
                Label("No audio from \(deviceName). Check your input device.", systemImage: "mic.slash")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.warningAccent)
                    .lineLimit(2)
                    .padding(.top, 8)
            }

            // The warning must not hide the only way to cancel while holding a modified shortcut.
            Divider()
                .overlay(Theme.divider)
                .padding(.top, 8)
            HStack {
                if hints.releaseToInsert {
                    Label("Release to insert", systemImage: "hand.raised")
                        .padding(.vertical, 3)
                } else {
                    HintButton(key: hints.insertLabel, title: "Insert", action: onInsert)
                }
                Spacer()
                HintButton(key: hints.shortcuts.contains(.escape) ? "esc" : nil, title: "Cancel", action: onCancel)
            }
            .font(.system(size: 11))
            .foregroundStyle(Theme.textTertiary)
            .padding(.top, 4)
        }
    }

    private var transcript: some View {
        Text(verbatim: model.liveText)
            .font(.system(size: 13))
            .foregroundStyle(Theme.textBody)
            .lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func notice(icon: String, iconColor: Color, title: String, detail: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 14))
                .foregroundStyle(iconColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
                if let detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}

/// Observe the 70 ms level updates here so they don't rebuild the transcript and context.
private struct RecordingMeter: View {
    let model: RecordingOverlayModel

    var body: some View {
        LevelBars(level: model.level, isSilent: model.silentDeviceName != nil)
    }
}

/// The disclosure stays just above the footer as both the transcript and context grow upward.
private struct ContextInspector: View {
    let vocabulary: GeminiVocabulary?
    let expanded: Bool
    let toggle: () -> Void

    private var summary: String {
        guard let vocabulary else { return "Preparing…" }
        let count = vocabulary.terms.count
        return count == 1 ? "1 term sent to Gemini" : "\(count) terms sent to Gemini"
    }

    var body: some View {
        VStack(spacing: 0) {
            if expanded, let vocabulary {
                ViewThatFits(in: .vertical) {
                    sources(vocabulary)
                    ScrollView { sources(vocabulary) }
                        .frame(height: OverlayLayout.inspectorHeight)
                }
                .frame(maxHeight: OverlayLayout.inspectorHeight)
                .fixedSize(horizontal: false, vertical: true)
                Divider().overlay(Theme.divider)
            }

            Button(action: toggle) {
                HStack(spacing: 6) {
                    Image(systemName: "text.magnifyingglass")
                        .foregroundStyle(Theme.accentBright)
                    Text("Context")
                        .fontWeight(.medium)
                        .foregroundStyle(Theme.textBody)
                    Spacer()
                    Text(verbatim: summary)
                    Image(systemName: expanded ? "chevron.down" : "chevron.up")
                        .font(.system(size: 10, weight: .semibold))
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(vocabulary == nil)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        }
        .font(.system(size: 12))
        .foregroundStyle(Theme.textSecondary)
        .background(Theme.cardBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func sources(_ vocabulary: GeminiVocabulary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            source("Dictionary", vocabulary.dictionary)
            if !vocabulary.learned.isEmpty { source("Learned", vocabulary.learned) }
            source("Text box", vocabulary.field)
            source("Window", vocabulary.window)
        }
        .padding(.vertical, 9)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func source(_ label: String, _ terms: [String]?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: label)
                .frame(width: 76, alignment: .leading)
            if let terms, !terms.isEmpty {
                Text(verbatim: terms.joined(separator: "  ·  "))
                    .foregroundStyle(Theme.textBody)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(terms == nil ? "Off" : "No terms added")
                    .foregroundStyle(Theme.textTertiary)
            }
        }
    }
}

private extension View {
    func cardStyle(width: CGFloat) -> some View {
        padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(width: width)
            .background(
                RoundedRectangle(cornerRadius: OverlayLayout.cornerRadius, style: .continuous)
                    .fill(Theme.overlayBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: OverlayLayout.cornerRadius, style: .continuous)
                    .strokeBorder(Theme.border, lineWidth: 0.5)
            )
            .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)))
    }
}

/// A footer action: the key that triggers it (when keys are captured) plus a label, clickable either way.
private struct HintButton: View {
    let key: String?
    let title: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let key {
                    KeyCap(label: key)
                }
                Text(title)
                    .foregroundStyle(isHovered ? Theme.textPrimary : Theme.textTertiary)
            }
            .padding(.horizontal, key == nil ? 8 : 3)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(key == nil || isHovered ? Theme.keycapBackground : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}
