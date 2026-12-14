import Foundation
import SayTypeCore
import Speech

enum SpeechAssetPrewarmer {
    static func prewarmIfNeeded(for mode: DictationMode) async {
        guard mode == .appleFollowKeyboard else { return }

        let currentPreference = await MainActor.run {
            KeyboardInputSourceSnapshot.current().speechLocalePreference
        }

        var orderedPreferences: [SpeechLocalePreference] = []
        for preference in [currentPreference, .english, .simplifiedChinese] where !orderedPreferences.contains(preference) {
            orderedPreferences.append(preference)
        }

        var seenLocaleIdentifiers = Set<String>()
        for preference in orderedPreferences {
            guard !Task.isCancelled else { break }
            guard let locale = await SpeechLocaleResolver.supportedLocale(for: preference),
                  seenLocaleIdentifiers.insert(locale.identifier).inserted else {
                continue
            }

            let modules: [any SpeechModule] = [DictationTranscriber(locale: locale, preset: DictationConfiguration.preset)]
            guard await ensureAssetsInstalled(for: modules, locale: locale),
                  !Task.isCancelled,
                  let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules),
                  !Task.isCancelled else {
                if Task.isCancelled { break }
                continue
            }

            let startTime = ContinuousClock.now
            let analyzer = SpeechAnalyzer(
                modules: modules,
                options: SpeechAnalyzer.Options(priority: .utility, modelRetention: .processLifetime)
            )
            do {
                try await withTaskCancellationHandler {
                    try await analyzer.prepareToAnalyze(in: format)
                } onCancel: {
                    Task { await analyzer.cancelAndFinishNow() }
                }
                await analyzer.cancelAndFinishNow()
                guard !Task.isCancelled else { break }
                AppLog.write("speech asset prewarm prepared locale=\(locale.identifier) elapsed=\(startTime.duration(to: .now))")
            } catch is CancellationError {
                await analyzer.cancelAndFinishNow()
                break
            } catch {
                await analyzer.cancelAndFinishNow()
                if Task.isCancelled { break }
                AppLog.write("speech asset prewarm prepare failed locale=\(locale.identifier): \(error.localizedDescription)")
            }
        }
    }

    private static func ensureAssetsInstalled(
        for modules: [any SpeechModule],
        locale: Locale
    ) async -> Bool {
        do {
            switch await AssetInventory.status(forModules: modules) {
            case .installed:
                return true
            case .supported, .downloading:
                AppLog.write("speech asset prewarm installing locale=\(locale.identifier)")
                guard let request = try await AssetInventory.assetInstallationRequest(supporting: modules) else {
                    return false
                }
                try await withTaskCancellationHandler {
                    try await request.downloadAndInstall()
                } onCancel: {
                    request.progress.cancel()
                }
                AppLog.write("speech asset prewarm installed locale=\(locale.identifier)")
                return true
            case .unsupported:
                return false
            @unknown default:
                return false
            }
        } catch is CancellationError {
            return false
        } catch {
            AppLog.write("speech asset prewarm failed locale=\(locale.identifier): \(error.localizedDescription)")
            return false
        }
    }
}
