import Foundation
import SayTypeCore
import Speech

enum SpeechLocaleResolver {
    static func preferredLocale(for inputSource: KeyboardInputSourceSnapshot) async -> (locale: Locale, preference: SpeechLocalePreference) {
        let preference = inputSource.speechLocalePreference
        if let supported = await supportedLocale(for: preference) {
            return (supported, preference)
        }

        if let english = await supportedLocale(for: .english) {
            return (english, .english)
        }

        return (Locale(identifier: "en_US"), .english)
    }

    static func supportedLocale(for preference: SpeechLocalePreference) async -> Locale? {
        for identifier in preference.localeIdentifiers {
            if let supported = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: identifier)) {
                return supported
            }
        }
        return nil
    }
}
