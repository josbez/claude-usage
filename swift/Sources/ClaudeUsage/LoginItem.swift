import AppKit
import ServiceManagement
import UsageCore

/// Start at login without install.sh (taak 33); the decision is `loginItemAction` in UsageCore.
extension AppDelegate {
    private static let loginItemArrangedKey = "loginItemArranged"

    func arrangeLoginItem() {
        let defaults = UserDefaults.standard
        let action = loginItemAction(
            isDev: isDev,
            osMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
            appPath: Bundle.main.bundleURL.path,
            launchAgentExists: paths.launchAgent.map { FileManager.default.fileExists(atPath: $0.path) } ?? false,
            alreadyArranged: defaults.bool(forKey: Self.loginItemArrangedKey))
        switch action {
        case .none:
            return
        case .registerAppService:
            guard #available(macOS 13.0, *) else { return }
            do {
                try SMAppService.mainApp.register()
                log("login item registered")
            } catch {
                log("registering the login item failed: \(error)")
                return   // try again at the next launch
            }
        case .writeLaunchAgent:
            guard let plist = paths.launchAgent, let exe = Bundle.main.executableURL else { return }
            do {
                try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try launchAgentPlist(executablePath: exe.path).write(to: plist, atomically: true, encoding: .utf8)
                log("LaunchAgent written, starts at next login")
            } catch {
                log("writing the LaunchAgent failed: \(error)")
                return
            }
        }
        defaults.set(true, forKey: Self.loginItemArrangedKey)
    }

    /// "Uninstall…": the macOS 13+ login item (the LaunchAgent is removed with the other files).
    func removeLoginItem() {
        guard !isDev, #available(macOS 13.0, *), SMAppService.mainApp.status == .enabled else { return }
        try? SMAppService.mainApp.unregister()
    }
}
