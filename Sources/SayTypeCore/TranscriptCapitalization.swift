import Foundation

public enum TranscriptCapitalization {
    public static func applyingCapsLock(to text: String, enabled: Bool) -> String {
        enabled ? text.uppercased() : text
    }
}
