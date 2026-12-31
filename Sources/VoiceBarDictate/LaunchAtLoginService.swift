import Foundation
import ServiceManagement

struct LaunchAtLoginService {
    var isSupportedEnvironment = Bundle.main.bundleURL.pathExtension == "app"
    var readStatus: () -> SMAppService.Status = { SMAppService.mainApp.status }
    var updateRegistration: (Bool) throws -> Void = { enabled in
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    var status: SMAppService.Status {
        isSupportedEnvironment ? readStatus() : .notRegistered
    }

    func setEnabled(_ enabled: Bool) throws {
        guard isSupportedEnvironment else { throw LaunchAtLoginError.requiresAppBundle }
        let desired: SMAppService.Status = enabled ? .enabled : .notRegistered
        let current = status
        guard current != desired else { return }
        if enabled, current == .requiresApproval { throw LaunchAtLoginError.pendingApproval }
        do {
            try updateRegistration(enabled)
        } catch {
            throw LaunchAtLoginError.updateFailed(error.localizedDescription)
        }
        let actual = status
        if enabled, actual == .requiresApproval { throw LaunchAtLoginError.pendingApproval }
        guard actual == desired else { throw LaunchAtLoginError.updateFailed("Check System Settings → General → Login Items.") }
    }
}

enum LaunchAtLoginError: LocalizedError {
    case requiresAppBundle
    case pendingApproval
    case updateFailed(String)

    var errorDescription: String? {
        switch self {
        case .requiresAppBundle:
            return "Start at login requires running the signed .app bundle (not swift run)."
        case .pendingApproval:
            return "Approve VoiceBar in System Settings → General → Login Items, then save again."
        case .updateFailed(let reason):
            return "Could not update Start at login. \(reason)"
        }
    }
}
