import ApplicationServices
import CoreGraphics
import Foundation

/// macOS presents event posting and Accessibility in the same pane. They can have different grants.
struct AppControlAccess: Equatable {
    enum Scope {
        case none, limited, all

        func includes(_ bundleID: String?, check: (String) -> Bool = AppControlAccess.isTrusted) -> Bool {
            switch self {
            case .none: return false
            case .all: return true
            case .limited:
                guard let bundleID, !bundleID.isEmpty else { return false }
                return check(bundleID)
            }
        }
    }

    let canPostEvents: Bool
    let accessibility: Scope

    /// Respect an explicit app restriction. Posting alone doesn't require permission to read the UI.
    var paste: Scope {
        guard canPostEvents else { return .none }
        return accessibility == .limited ? .limited : .all
    }

    static func current() -> Self {
        Self(canPostEvents: CGPreflightPostEventAccess(), accessibility: accessibilityScope())
    }

    static func accessibilityScope() -> Scope {
        guard AXIsProcessTrusted() else { return .none }
        // Since 27.3 the general check can succeed for just one approved app.
        if #available(macOS 27.3, *) {
            return isTrusted(nil) ? .all : .limited
        }
        return .all
    }

    /// The only prompting check. Never escalate a user's selection of individual apps.
    @discardableResult
    func requestAtStartupIfNeeded(store: SettingsStore, request: () -> Void = requestAccess) -> Bool {
        guard !canPostEvents, accessibility == .none, !store.hasShownAccessibilityPrompt else { return false }
        store.hasShownAccessibilityPrompt = true
        request()
        return true
    }

    private static func requestAccess() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    private static func isTrusted(_ bundleID: String?) -> Bool {
        guard #available(macOS 27.3, *), let targets = TargetOptions.shared else { return false }
        return AXIsProcessTrustedWithOptions([targets.key: bundleID ?? targets.all] as CFDictionary)
    }

    // Resolve the two public 27.3 constants at runtime so builds made with the macOS 26 SDK also
    // check the actual scope on newer systems. Cache only the constants, never an authorization.
    private struct TargetOptions {
        let key: String
        let all: String

        static let shared: Self? = {
            guard let handle = dlopen(nil, RTLD_LAZY) else { return nil }
            defer { dlclose(handle) }
            guard let key = dlsym(handle, "kAXTrustedCheckOptionTargetBundleIdentifier"),
                  let all = dlsym(handle, "kAXTrustedCheckTargetAllApplications") else { return nil }
            return Self(key: key.assumingMemoryBound(to: CFString.self).pointee as String,
                        all: all.assumingMemoryBound(to: CFString.self).pointee as String)
        }()
    }
}

enum AppControlSettings: String {
    case accessibility = "Accessibility"
    case deviceControl = "Device Control and Data Access"
    case protectionOverride = "System & App Protection Override"

    static let current = Self(version: ProcessInfo.processInfo.operatingSystemVersion)

    init(version: OperatingSystemVersion) {
        switch (version.majorVersion, version.minorVersion) {
        case (..<27, _): self = .accessibility
        case (27, ..<3): self = .deviceControl
        default: self = .protectionOverride
        }
    }

    // The Privacy_Accessibility anchor follows the renamed pane on macOS 27.3.
    var url: URL {
        URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility")!
    }

    var instructions: String {
        if self == .protectionOverride {
            return "In Privacy & Security → \(rawValue), use + to add VoiceBar if needed. Access to all apps gives VoiceBar broad control of your Mac."
        }
        return "Enable VoiceBar in Privacy & Security → \(rawValue)."
    }

    func pasteNotice(for access: AppControlAccess) -> String {
        if access.accessibility == .limited {
            return access.canPostEvents
                ? "Automatic paste is limited to approved apps. Review access in \(rawValue)."
                : "Access is limited to selected apps. macOS is blocking automatic paste. Review \(rawValue)."
        }
        if self == .protectionOverride {
            return "To paste with ⌘V, enable VoiceBar in \(rawValue). Use + if it’s missing."
        }
        return "Enable VoiceBar in \(rawValue) to paste with ⌘V."
    }
}
