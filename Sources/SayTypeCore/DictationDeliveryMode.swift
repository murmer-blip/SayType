import Foundation

/// Controls when dictated text reaches the focused app.
public enum DictationDeliveryMode: String, Codable, Equatable, Sendable, CaseIterable {
    /// Types committed phrases while the user is still speaking.
    case continual
    /// Pastes the whole transcript once, after the user stops.
    case pasteAtEnd

    public static let `default`: DictationDeliveryMode = .continual
}

public enum DictationDeliveryModePreferences {
    public static let modeKey = "saytype.deliveryMode"

    public static func current(in defaults: UserDefaults = .standard) -> DictationDeliveryMode {
        guard let rawValue = defaults.string(forKey: modeKey),
              let mode = DictationDeliveryMode(rawValue: rawValue) else {
            return .default
        }
        return mode
    }

    public static func set(_ mode: DictationDeliveryMode, in defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: modeKey)
    }
}
