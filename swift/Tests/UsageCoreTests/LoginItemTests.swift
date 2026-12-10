import Foundation
import XCTest
@testable import UsageCore

/// Taak 33: start at login without install.sh.
final class LoginItemTests: XCTestCase {
    let app = "/Applications/ClaudeUsage.app"

    func action(dev: Bool = false, os: Int = 14, path: String? = nil,
                agent: Bool = false, arranged: Bool = false) -> LoginItemAction {
        loginItemAction(isDev: dev, osMajor: os, appPath: path ?? app,
                        launchAgentExists: agent, alreadyArranged: arranged)
    }

    func testFreshInstallPerMacOSVersion() {
        XCTAssertEqual(action(os: 13), .registerAppService)
        XCTAssertEqual(action(os: 26), .registerAppService)
        XCTAssertEqual(action(os: 12), .writeLaunchAgent)
        XCTAssertEqual(action(os: 11), .writeLaunchAgent)
    }

    func testExistingLaunchAgentStays() {
        XCTAssertEqual(action(os: 14, agent: true), .none)
        XCTAssertEqual(action(os: 11, agent: true), .none)
    }

    func testOnlyOnceSoTheUsersChoiceSticks() {
        XCTAssertEqual(action(os: 14, arranged: true), .none)
        XCTAssertEqual(action(os: 12, arranged: true), .none)
    }

    func testNeverForTheDevBuildOrOutsideApplications() {
        XCTAssertEqual(action(dev: true), .none)
        XCTAssertEqual(action(path: "/Volumes/Usage Meter/ClaudeUsage.app"), .none)
        XCTAssertEqual(action(path: "/Users/x/Downloads/ClaudeUsage.app"), .none)
        XCTAssertEqual(action(path: "/Applications"), .none)
    }

    func testLaunchAgentPlistMatchesTheOldInstaller() throws {
        let text = launchAgentPlist(executablePath: app + "/Contents/MacOS/ClaudeUsage")
        let plist = try PropertyListSerialization.propertyList(from: Data(text.utf8), format: nil) as? [String: Any]
        XCTAssertEqual(plist?["Label"] as? String, "com.jos.claude-usage")
        XCTAssertEqual(plist?["ProgramArguments"] as? [String], [app + "/Contents/MacOS/ClaudeUsage"])
        XCTAssertEqual(plist?["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(plist?["KeepAlive"] as? Bool, false)
    }

    func testLaunchAgentPlistEscapesThePath() throws {
        let path = "/Applications/A & <B>.app/Contents/MacOS/ClaudeUsage"
        let plist = try PropertyListSerialization.propertyList(
            from: Data(launchAgentPlist(executablePath: path).utf8), format: nil) as? [String: Any]
        XCTAssertEqual(plist?["ProgramArguments"] as? [String], [path])
    }
}
