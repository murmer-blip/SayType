import Foundation
import SayTypeCore
import Speech

enum SpeechAssetPrewarmer {
    static func prewarmDefaultLocales() async {
        await prewarmIfNeeded(for: .appleFollowKeyboard)
    }

    static func prewarmIfNeeded(for mode: DictationMode) async {
        guard mode != .bilingual else {
            AppLog.write("speech asset prewarm skipped mode=bilingual")
            return
        }

        let currentPreference = await MainActor.run {
            KeyboardInputSourceSnapshot.current().speechLocalePreference
        }

        var orderedPreferences: [SpeechLocalePreference] = []
        for preference in [currentPreference, .english, .simplifiedChinese] {
            if !orderedPreferences.contains(preference) {
                orderedPreferences.append(preference)
            }
        }

        var seenLocaleIdentifiers = Set<String>()
        for preference in orderedPreferences {
            guard !Task.isCancelled else {
                AppLog.write("speech asset prewarm cancelled before preference=\(preference.displayName)")
                break
            }

            guard let locale = await SpeechLocaleResolver.supportedLocale(for: preference) else {
                AppLog.write("speech asset prewarm skipped unsupported preference=\(preference.displayName)")
                continue
            }

            guard seenLocaleIdentifiers.insert(locale.identifier).inserted else {
                continue
            }

            let transcriber = DictationTranscriber(locale: locale, preset: DictationConfiguration.preset)
            let modules: [any SpeechModule] = [transcriber]

            guard await ensureAssetsInstalled(for: modules, locale: locale) else {
                if Task.isCancelled { break }
                continue
            }

            guard !Task.isCancelled else {
                AppLog.write("speech asset prewarm cancelled before prepare locale=\(locale.identifier)")
                break
            }

            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules) else {
                AppLog.write("speech asset prewarm skipped no audio format locale=\(locale.identifier)")
                continue
            }

            guard !Task.isCancelled else {
                AppLog.write("speech asset prewarm cancelled before analyzer locale=\(locale.identifier)")
                break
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
                    Task {
                        await analyzer.cancelAndFinishNow()
                    }
                }
                await analyzer.cancelAndFinishNow()
                if Task.isCancelled {
                    AppLog.write("speech asset prewarm cancelled during prepare locale=\(locale.identifier)")
                    break
                }
                let elapsedMs = elapsedMilliseconds(since: startTime)
                AppLog.write("speech asset prewarm prepared locale=\(locale.identifier) elapsedMs=\(elapsedMs)")
            } catch is CancellationError {
                await analyzer.cancelAndFinishNow()
                AppLog.write("speech asset prewarm cancelled during prepare locale=\(locale.identifier)")
                break
            } catch {
                await analyzer.cancelAndFinishNow()
                if Task.isCancelled {
                    AppLog.write("speech asset prewarm cancelled during prepare locale=\(locale.identifier)")
                    break
                }
                AppLog.write("speech asset prewarm prepare failed locale=\(locale.identifier): \(error.localizedDescription)")
                continue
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
                AppLog.write("speech asset prewarm already installed locale=\(locale.identifier)")
                return true
            case .supported, .downloading:
                AppLog.write("speech asset prewarm installing locale=\(locale.identifier)")
                guard let request = try await AssetInventory.assetInstallationRequest(supporting: modules) else {
                    AppLog.write("speech asset prewarm no request locale=\(locale.identifier)")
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
                AppLog.write("speech asset prewarm unsupported locale=\(locale.identifier)")
                return false
            @unknown default:
                AppLog.write("speech asset prewarm unknown status locale=\(locale.identifier)")
                return false
            }
        } catch is CancellationError {
            AppLog.write("speech asset prewarm cancelled during install locale=\(locale.identifier)")
            return false
        } catch {
            AppLog.write("speech asset prewarm failed locale=\(locale.identifier): \(error.localizedDescription)")
            return false
        }
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let duration = start.duration(to: .now)
        let (seconds, attoseconds) = duration.components
        return Int(seconds * 1_000 + attoseconds / 1_000_000_000_000_000)
    }
}
