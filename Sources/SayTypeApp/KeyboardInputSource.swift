import Carbon
import Foundation
import SayTypeCore

struct KeyboardInputSourceSnapshot: Equatable, Sendable {
    var identifier: String?
    var localizedName: String?
    var languages: [String]

    var speechLocalePreference: SpeechLocalePreference {
        SpeechLocalePreference.keyboardInputSource(languages: languages)
    }

    var logDescription: String {
        let name = localizedName ?? "unknown"
        let id = identifier ?? "unknown"
        let languageList = languages.isEmpty ? "none" : languages.joined(separator: ",")
        return "name=\(name) id=\(id) languages=\(languageList)"
    }

    static func current() -> KeyboardInputSourceSnapshot {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else {
            return KeyboardInputSourceSnapshot(identifier: nil, localizedName: nil, languages: [])
        }

        return KeyboardInputSourceSnapshot(
            identifier: stringProperty(kTISPropertyInputSourceID, from: source),
            localizedName: stringProperty(kTISPropertyLocalizedName, from: source),
            languages: stringArrayProperty(kTISPropertyInputSourceLanguages, from: source)
        )
    }

    private static func stringProperty(_ key: CFString, from source: TISInputSource) -> String? {
        guard let rawValue = TISGetInputSourceProperty(source, key) else {
            return nil
        }

        return unsafeBitCast(rawValue, to: CFString.self) as String
    }

    private static func stringArrayProperty(_ key: CFString, from source: TISInputSource) -> [String] {
        guard let rawValue = TISGetInputSourceProperty(source, key) else {
            return []
        }

        let array = unsafeBitCast(rawValue, to: CFArray.self) as NSArray
        return array.compactMap { $0 as? String }
    }
}
