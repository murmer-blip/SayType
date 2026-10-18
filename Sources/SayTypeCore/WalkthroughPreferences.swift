import Foundation

public enum WalkthroughPreferences {
    public static let showOnLaunchKey = "showWalkthroughOnLaunch"
    public static let hasSeenKey = "hasSeenWalkthrough"

    public static func shouldShowOnLaunch(in defaults: UserDefaults = .standard) -> Bool {
        !defaults.bool(forKey: hasSeenKey) || defaults.bool(forKey: showOnLaunchKey)
    }

    public static func didShow(in defaults: UserDefaults = .standard) {
        // First use is independent of the opt-in for future launches.
        defaults.set(true, forKey: hasSeenKey)
    }
}
