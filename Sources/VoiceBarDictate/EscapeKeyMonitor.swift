import AppKit
import Carbon
import CoreGraphics
import Foundation

final class EscapeKeyMonitor {
    var onEscapePressed: (() -> Void)?
    var onReturnPressed: (() -> Void)?

    // Each installation returns the matching cleanup action. No system listeners exist at launch.
    typealias Removal = () -> Void
    private let installTap: (EscapeKeyMonitor) -> Removal?
    private let installFallback: (EscapeKeyMonitor) -> Removal
    private var removeTap: Removal?
    private var removeFallback: Removal?
    private var eventTap: CFMachPort?
    var hasExclusiveCapture: Bool { removeTap != nil }

    init(
        installTap: @escaping (EscapeKeyMonitor) -> Removal? = EscapeKeyMonitor.setupEventTap,
        installFallback: @escaping (EscapeKeyMonitor) -> Removal = EscapeKeyMonitor.setupFallback
    ) {
        self.installTap = installTap
        self.installFallback = installFallback
    }

    deinit {
        stop()
    }

    /// A real session always enters .starting before .recording. Keep Escape available through transcription.
    func update(for phase: DictationPhase) {
        switch phase {
        case .starting:
            guard removeTap == nil, removeFallback == nil else { return }
            removeTap = installTap(self)
            if removeTap == nil { removeFallback = installFallback(self) }
        case .recording:
            retryExclusiveCapture()
        case .transcribing:
            break
        case .idle:
            stop()
        }
    }

    /// Upgrade an active fallback after a permission grant. A grant while idle must never start a listener.
    func retryExclusiveCapture() {
        guard let removeFallback, let removal = installTap(self) else { return }
        removeTap = removal
        self.removeFallback = nil
        removeFallback()
    }

    private func stop() {
        removeTap?()
        removeTap = nil
        eventTap = nil
        removeFallback?()
        removeFallback = nil
    }

    /// Without exclusive capture, keys can also reach the focused app.
    private static func setupFallback(_ monitor: EscapeKeyMonitor) -> Removal {
        // Global events are delivered asynchronously. A queued event must not affect the next session.
        var installed = true
        let handle: (NSEvent) -> Void = { [weak monitor] event in
            guard installed else { return }
            monitor?.handleKeyDown(event.keyCode, isRepeat: event.isARepeat)
        }
        let global = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown], handler: handle)
        let local = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
            handle(event)
            return event
        }
        return {
            installed = false
            if let global { NSEvent.removeMonitor(global) }
            if let local { NSEvent.removeMonitor(local) }
        }
    }

    private static func setupEventTap(_ monitor: EscapeKeyMonitor) -> Removal? {
        let eventMask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let userInfo = UnsafeMutableRawPointer(Unmanaged.passUnretained(monitor).toOpaque())

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: { _, eventType, event, userInfo in
                guard let userInfo else {
                    return Unmanaged.passUnretained(event)
                }

                let monitor = Unmanaged<EscapeKeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()
                return monitor.handleEventTap(eventType: eventType, event: event)
            },
            userInfo: userInfo
        ) else {
            return nil
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return nil
        }

        monitor.eventTap = tap
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFMachPortInvalidate(tap)
        }
    }

    private func handleEventTap(eventType: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if eventType == .tapDisabledByTimeout || eventType == .tapDisabledByUserInput {
            if let eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard hasExclusiveCapture, eventType == .keyDown else {
            return Unmanaged.passUnretained(event)
        }

        let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        return handleKeyDown(keyCode, isRepeat: isRepeat) ? nil : Unmanaged.passUnretained(event)
    }

    /// Whether to suppress this key in the focused app. Escape may tear down the tap synchronously.
    @discardableResult
    func handleKeyDown(_ keyCode: CGKeyCode, isRepeat: Bool) -> Bool {
        let exclusive = hasExclusiveCapture
        guard exclusive || removeFallback != nil else { return false }
        switch Int(keyCode) {
        case kVK_Escape:
            if !isRepeat { onEscapePressed?() }
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if !isRepeat { onReturnPressed?() }
        default:
            return false
        }
        return exclusive
    }
}
