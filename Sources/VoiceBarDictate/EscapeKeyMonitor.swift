import Carbon

enum DictationKey: CaseIterable {
    case escape, returnKey, keypadEnter

    var keyCode: UInt32 {
        switch self {
        case .escape: UInt32(kVK_Escape)
        case .returnKey: UInt32(kVK_Return)
        case .keypadEnter: UInt32(kVK_ANSI_KeypadEnter)
        }
    }
}

/// Temporarily reserve just the three unmodified dictation keys. A conflict leaves the other
/// keys and the overlay buttons usable. Never fall back to observing general keyboard events.
final class EscapeKeyMonitor {
    var onEscapePressed: (() -> Void)?
    var onReturnPressed: (() -> Void)?

    typealias Removal = () -> Void
    typealias Register = (DictationKey, @escaping (Bool) -> Void) -> Removal?
    private let register: Register
    private var removals: [DictationKey: Removal] = [:]
    private var pressed: Set<DictationKey> = []
    var registeredKeys: Set<DictationKey> { Set(removals.keys) }

    convenience init(hotkeyManager: HotkeyManager) {
        self.init(register: hotkeyManager.registerDictationKey)
    }

    init(register: @escaping Register) {
        self.register = register
    }

    deinit {
        stop()
    }

    func update(for phase: DictationPhase) {
        switch phase {
        case .starting:
            guard removals.isEmpty else { return }
            for key in DictationKey.allCases {
                removals[key] = register(key) { [weak self] isDown in
                    self?.handle(key, isDown: isDown)
                }
            }
        case .recording, .transcribing:
            // Escape remains available through transcription. Snapshot previews skip .starting.
            break
        case .idle:
            stop()
        }
    }

    private func handle(_ key: DictationKey, isDown: Bool) {
        guard removals[key] != nil else { return }
        guard isDown else {
            pressed.remove(key)
            return
        }
        guard pressed.insert(key).inserted else { return }
        switch key {
        case .escape: onEscapePressed?()
        case .returnKey, .keypadEnter: onReturnPressed?()
        }
    }

    private func stop() {
        let active = removals
        removals.removeAll()
        pressed.removeAll()
        for remove in active.values { remove() }
    }
}
