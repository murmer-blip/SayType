import Foundation

public struct SpeechLocalePreference: Equatable, Sendable {
    public let displayName: String
    public let localeIdentifiers: [String]

    public init(displayName: String, localeIdentifiers: [String]) {
        self.displayName = displayName
        self.localeIdentifiers = Self.unique(localeIdentifiers)
    }

    public static let english = SpeechLocalePreference(
        displayName: "English",
        localeIdentifiers: ["en_US", "en"]
    )

    public static let simplifiedChinese = SpeechLocalePreference(
        displayName: "Mandarin Chinese",
        localeIdentifiers: ["zh_CN", "zh_Hans_CN", "zh_Hans", "zh"]
    )

    public static func keyboardInputSource(languages: [String]) -> SpeechLocalePreference {
        guard let language = primaryLanguage(from: languages) else {
            return .english
        }

        let normalized = normalizedLanguageTag(language)
        if isSimplifiedChinese(normalized) {
            return .simplifiedChinese
        }

        if normalized.hasPrefix("en") {
            return .english
        }

        return SpeechLocalePreference(
            displayName: language,
            localeIdentifiers: [localeIdentifier(from: normalized), language]
        )
    }

    private static func primaryLanguage(from languages: [String]) -> String? {
        languages
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    private static func normalizedLanguageTag(_ language: String) -> String {
        language
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()
    }

    private static func isSimplifiedChinese(_ normalizedLanguage: String) -> Bool {
        normalizedLanguage == "zh"
            || normalizedLanguage.hasPrefix("zh-hans")
            || normalizedLanguage.hasPrefix("zh-cn")
    }

    private static func localeIdentifier(from normalizedLanguage: String) -> String {
        normalizedLanguage.replacingOccurrences(of: "-", with: "_")
    }

    private static func unique(_ identifiers: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []

        for identifier in identifiers {
            let cleaned = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, seen.insert(cleaned).inserted else { continue }
            result.append(cleaned)
        }

        return result
    }
}
