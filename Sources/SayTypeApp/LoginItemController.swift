import Foundation
import ServiceManagement

@MainActor
enum LoginItemController {
    static let didChangeNotification = Notification.Name("SayTypeLoginItemDidChange")
    private static let legacyLabel = "com.matthewowusu.saytype.login"
    private static var legacyURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(legacyLabel).plist")
    }

    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled || legacyStatus == .enabled
    }

    static var requiresApproval: Bool {
        SMAppService.mainApp.status == .requiresApproval || legacyStatus == .requiresApproval
    }

    private static var legacyStatus: SMAppService.Status {
        guard FileManager.default.fileExists(atPath: legacyURL.path) else { return .notRegistered }
        return SMAppService.statusForLegacyPlist(at: legacyURL)
    }

    static func setEnabled(_ enabled: Bool) throws {
        defer { NotificationCenter.default.post(name: didChangeNotification, object: nil) }
        if enabled {
            if isEnabled { return }
            if requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
                return
            }
            try SMAppService.mainApp.register()
            if SMAppService.mainApp.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            }
        } else {
            if SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval {
                try SMAppService.mainApp.unregister()
            }
            // Older installs used our per-user LaunchAgent. Disable that too.
            if FileManager.default.fileExists(atPath: legacyURL.path) {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                process.arguments = ["bootout", "gui/\(getuid())/\(legacyLabel)"]
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                try process.run()
                process.waitUntilExit()
                try FileManager.default.removeItem(at: legacyURL)
            }
        }
    }

    static func openSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
