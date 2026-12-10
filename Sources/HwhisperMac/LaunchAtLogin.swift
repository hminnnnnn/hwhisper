import Foundation
import ServiceManagement

/// "로그인 시 자동 실행" — registers the app itself as a login item through
/// `SMAppService.mainApp` (macOS 13+). The system, not a UserDefaults flag, is
/// the source of truth: the user can also switch it off in System Settings >
/// General > Login Items, so the settings toggle always reads `status` back.
@MainActor
enum LaunchAtLogin {
    /// Set once the first-launch default has been applied, so a user who
    /// turned it off is never re-registered on a later launch.
    private static let defaultAppliedKey = "launchAtLoginDefaultApplied"

    /// Only a real `.app` bundle can be a login item. The unbundled debug
    /// binary (`.build/debug/HwhisperMac`) would register nothing useful.
    static var isBundled: Bool { Bundle.main.bundlePath.hasSuffix(".app") }

    /// Whether Settings shows the toggle: bundled builds, plus test runs so
    /// `--agent`/capture hooks on the debug binary can check the layout —
    /// `set` still refuses there.
    static var isAvailable: Bool { isBundled || HwhisperLog.isTestRun }

    static var status: SMAppService.Status { SMAppService.mainApp.status }

    /// On for the toggle when registered — including "registered but the user
    /// must approve it in System Settings", which the footer explains.
    static var isOn: Bool { status == .enabled || status == .requiresApproval }

    static var needsApproval: Bool { status == .requiresApproval }

    static func set(_ on: Bool) throws {
        guard isBundled else { throw CocoaError(.featureUnsupported) }
        if on {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
        UserDefaults.standard.set(on ? Bundle.main.bundlePath : nil, forKey: registeredPathKey)
        HwhisperLog.log("launch at login: \(on ? "registered" : "unregistered") (status=\(describe(status)))")
    }

    /// On by default: applied once on the first launch of a bundled build,
    /// never in test runs (they must not leave a login item behind).
    static func applyDefaultIfNeeded() {
        guard isBundled, !HwhisperLog.isTestRun else { return }
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: defaultAppliedKey) else {
            followMovedBundle()
            HwhisperLog.log("launch at login: status=\(describe(status))")
            return
        }
        defaults.set(true, forKey: defaultAppliedKey)
        // A never-registered main app can report `.notFound` rather than
        // `.notRegistered` (observed on macOS 26 with this self-signed build).
        guard status == .notRegistered || status == .notFound else {
            HwhisperLog.log("launch at login: default skipped (status=\(describe(status)))")
            return
        }
        do {
            try set(true)
            defaults.set(Bundle.main.bundlePath, forKey: registeredPathKey)
        } catch {
            HwhisperLog.log("launch at login: default registration failed (\((error as NSError).code))")
        }
    }

    private static let registeredPathKey = "launchAtLoginBundlePath"

    /// The login item records the bundle's location. When the app moves
    /// (dist/ → /Applications), re-register from here so the next login
    /// starts this copy rather than a path that no longer exists.
    private static func followMovedBundle() {
        let defaults = UserDefaults.standard
        let here = Bundle.main.bundlePath
        guard isOn, defaults.string(forKey: registeredPathKey) != here else { return }
        do {
            try? SMAppService.mainApp.unregister()
            try SMAppService.mainApp.register()
            defaults.set(here, forKey: registeredPathKey)
            HwhisperLog.log("launch at login: re-registered after the app moved (status=\(describe(status)))")
        } catch {
            HwhisperLog.log("launch at login: re-registration after move failed (\((error as NSError).code))")
        }
    }

    static func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    static func describe(_ status: SMAppService.Status) -> String {
        switch status {
        case .notRegistered: return "notRegistered"
        case .enabled: return "enabled"
        case .requiresApproval: return "requiresApproval"
        case .notFound: return "notFound"
        @unknown default: return "unknown(\(status.rawValue))"
        }
    }
}
