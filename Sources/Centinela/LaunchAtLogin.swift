import Observation
import ServiceManagement

/// Launch at login, via `SMAppService` (macOS 13+).
///
/// The old way — a helper executable in `Contents/Library/LoginItems` registered with
/// `SMLoginItemSetEnabled` — was deprecated in macOS 13 and forces you to ship a second binary.
/// `SMAppService.mainApp` registers the app itself: no helper, no extra code, and the user can
/// see and disable it in System Settings, General, Login Items.
///
/// The status is NOT a boolean: `.requiresApproval` means registration went through but the user
/// has not approved it yet in System Settings. Treating that as "off" would show the switch down
/// while the system has it up and waiting.
@MainActor
@Observable
final class LaunchAtLogin {
    private(set) var status: SMAppService.Status = .notRegistered
    private(set) var lastError: String?

    /// macOS keeps the login item with the signature it was registered under, and refuses any other
    /// build of the same app with a bare "Operation not permitted", even with the item switched off.
    /// Reproduced on 2026-12-28 with two builds of one bundle id and two signatures. Only the user
    /// can remove the record, so the panel says where instead of printing that.
    private(set) var blockedByOldRecord = false

    init() { refresh() }

    var isEnabled: Bool { status == .enabled }

    var needsApproval: Bool { status == .requiresApproval }

    /// Re-reads the status, and drops any error from a previous attempt.
    ///
    /// Both halves matter. Without the second, somebody whose `register()` failed, who then went
    /// to System Settings and approved it by hand, comes back to a switch that is finally on with
    /// the orange failure still printed underneath it.
    func refresh() {
        status = SMAppService.mainApp.status
        if status == .enabled || status == .notRegistered {
            lastError = nil
            blockedByOldRecord = false
        }
    }

    func toggle(_ on: Bool) {
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            lastError = nil
            refresh()
        } catch {
            refresh()
            let refusal = error as NSError
            blockedByOldRecord = status == .notFound
                && refusal.domain == "SMAppServiceErrorDomain" && refusal.code == Int(EPERM)
            lastError = blockedByOldRecord ? nil : error.localizedDescription
        }
    }

    /// Opens the panel where the user approves or revokes the login item. It is the only way:
    /// an app cannot approve itself.
    func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
