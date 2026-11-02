import Foundation
import SayTypeCore
import Speech

enum SpeechAssetPrewarmer {
    static func prewarmDefaultLocales() async {
        for preference in [SpeechLocalePreference.english, .simplifiedChinese] {
            await prewarm(preference)
        }
    }

    private static func prewarm(_ preference: SpeechLocalePreference) async {
        guard let locale = await SpeechLocaleResolver.supportedLocale(for: preference) else {
            AppLog.write("speech asset prewarm skipped unsupported preference=\(preference.displayName)")
            return
        }

        let transcriber = DictationTranscriber(locale: locale, preset: DictationConfiguration.preset)
        let modules: [any SpeechModule] = [transcriber]

        do {
            switch await AssetInventory.status(forModules: modules) {
            case .installed:
                AppLog.write("speech asset prewarm already installed locale=\(locale.identifier)")
            case .supported, .downloading:
                AppLog.write("speech asset prewarm installing locale=\(locale.identifier)")
                guard let request = try await AssetInventory.assetInstallationRequest(supporting: modules) else {
                    AppLog.write("speech asset prewarm no request locale=\(locale.identifier)")
                    return
                }
                try await request.downloadAndInstall()
                AppLog.write("speech asset prewarm installed locale=\(locale.identifier)")
            case .unsupported:
                AppLog.write("speech asset prewarm unsupported locale=\(locale.identifier)")
            @unknown default:
                AppLog.write("speech asset prewarm unknown status locale=\(locale.identifier)")
            }
        } catch {
            AppLog.write("speech asset prewarm failed locale=\(locale.identifier): \(error.localizedDescription)")
        }
    }
}
