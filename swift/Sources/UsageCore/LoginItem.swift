import Foundation

/// Start at login without Terminal (taak 33). Since the app is notarized, users
/// drag it to Applications and open it; the app itself arranges the start at login.
public enum LoginItemAction: Equatable {
    case none
    /// macOS 13+: `SMAppService.mainApp.register()` (shows up under Login Items).
    case registerAppService
    /// macOS 11–12: write the LaunchAgent the old install.sh wrote; launchd loads it at next login.
    case writeLaunchAgent
}

/// What to arrange at launch. Only once per install (`alreadyArranged`): a user who
/// turns the login item off in System Settings, or removes the LaunchAgent, keeps it off.
/// An existing LaunchAgent (installs from before taak 33) stays as it is, otherwise
/// the app would start twice at login.
public func loginItemAction(isDev: Bool, osMajor: Int, appPath: String,
                            launchAgentExists: Bool, alreadyArranged: Bool) -> LoginItemAction {
    if isDev || alreadyArranged || launchAgentExists { return .none }
    // Not from the DMG, Downloads or a build folder: a login item there breaks once it moves.
    guard appPath.hasPrefix("/Applications/") else { return .none }
    return osMajor >= 13 ? .registerAppService : .writeLaunchAgent
}

/// The LaunchAgent for macOS 11–12, identical to what install.sh wrote (label, no
/// KeepAlive), so the updater's `launchctl kickstart` and "Uninstall…" keep working.
public func launchAgentPlist(executablePath: String) -> String {
    func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
    return """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>Label</key>
        <string>\(Paths.launchAgentLabel)</string>
        <key>ProgramArguments</key>
        <array>
            <string>\(esc(executablePath))</string>
        </array>
        <key>RunAtLoad</key>
        <true/>
        <key>KeepAlive</key>
        <false/>
        <key>StandardOutPath</key>
        <string>/tmp/claude-usage.log</string>
        <key>StandardErrorPath</key>
        <string>/tmp/claude-usage-error.log</string>
    </dict>
    </plist>

    """
}
