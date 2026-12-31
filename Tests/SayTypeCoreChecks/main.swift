import Foundation
import SayTypeCore

@main
struct SayTypeCoreChecks {
    static func main() {
        checkTranscriptAssemblerReplacesVolatileTextUntilFinalized()
        checkTranscriptAssemblerKeepsFinalSegmentsAndCurrentVolatileTail()
        checkTranscriptPreservesNativeText()
        checkDomainVocabularyHasNoPublicBuiltInTerms()
        checkDomainVocabularyRewritesConfiguredPhrases()
        checkDomainVocabularyDecodesLocalJSONDefaults()
        checkSayTypeStatesExposeHumanStatusText()
        checkHotKeyToggleStartsFromIdleWithFeedback()
        checkHotKeyToggleStopsWhileRecording()
        checkMenuToggleStartsWithoutHotKeyFeedback()
        checkBusyToggleStatesIgnoreRepeatedToggle()
        checkDefaultHotKeyUsesOptionSpace()
        checkSpeechLocaleUsesSimplifiedChineseForHansKeyboard()
        checkSpeechLocaleUsesSimplifiedChineseForChineseRegionKeyboard()
        checkSpeechLocaleUsesEnglishForEnglishKeyboard()
        checkSpeechLocaleFallsBackToEnglishWithoutKeyboardLanguage()
        checkCapsLockUppercasesTranscript()
        checkCapsLockOffPreservesTranscript()
        checkAudioInputSelectorPrefersBuiltInMicOverDefaultBluetooth()
        checkAudioInputSelectorFallsBackToDefaultPhysicalInput()
        checkAudioInputSelectorIgnoresOutputOnlyDevices()
        checkAudioInputSelectorUsesVirtualOnlyAsLastResort()
        checkAudioInputSelectorActionUsesDefaultOrOverridesWithFallback()
        checkDomainVocabularyBilingualHintsAndPrompt()
        checkDomainVocabularyCJKAdjacentRewriteAndRegexCompilation()
        checkDictationModeAndQwen3ModelManifest()
        checkCompactEmojiCatalog()
        checkSpokenCommandFormatter()
        checkBilingualTranscriptPostProcessor()
        checkQwen3DecodingGuard()
        checkDomainVocabularyPrecompilationOrderingMutationAndPerformance()
        checkAudioInputSelectorPrivateAggregatePredicateAndSinglePassSemantics()
        checkModelInstallStatusCountingFileManager()
        checkAsyncFileLogWriter()
        print("SayTypeCoreChecks: all checks passed")
    }

    private static func checkTranscriptAssemblerReplacesVolatileTextUntilFinalized() {
        var assembler = TranscriptAssembler()

        assembler.accept(text: "hello wor", isFinal: false)
        expect(assembler.text == "hello wor")

        assembler.accept(text: "hello world", isFinal: false)
        expect(assembler.text == "hello world")

        assembler.accept(text: "hello world", isFinal: true)
        expect(assembler.text == "hello world")
    }

    private static func checkTranscriptAssemblerKeepsFinalSegmentsAndCurrentVolatileTail() {
        var assembler = TranscriptAssembler()

        assembler.accept(text: "hello world", isFinal: true)
        assembler.accept(text: " from say type", isFinal: false)

        expect(assembler.text == "hello world from say type")
    }

    private static func checkTranscriptPreservesNativeText() {
        let vocabulary = DomainVocabulary(terms: [
            .init(text: "ProjectTerm", replacements: ["project term"]),
        ])
        for input in ["\nFirst.\n\nSecond.\n", "A\tB  C", "\n\n", " 🇹🇼 😃 😂 ", "中文没有空格"] {
            var assembler = TranscriptAssembler()
            assembler.accept(text: input, isFinal: false)
            expect(assembler.text == input)
            assembler.accept(text: input, isFinal: true)
            expect(vocabulary.rewrite(assembler.text) == input)
            expect(DomainVocabulary().rewrite(assembler.text) == input)
            expect(TranscriptCapitalization.applyingCapsLock(to: assembler.text, enabled: false) == input)
        }
        var assembler = TranscriptAssembler()
        for segment in ["First.", "\n\n", "Second", ".", "\n", "🇹🇼", " 😃", " 😂", "\t", "中文", "没有空格"] {
            assembler.accept(text: segment, isFinal: true)
        }
        expect(assembler.text == "First.\n\nSecond.\n🇹🇼 😃 😂\t中文没有空格")
        assembler.accept(text: "stale", isFinal: false)
        assembler.accept(text: "", isFinal: false)
        expect(!assembler.text.contains("stale"))
        assembler.accept(text: "stale", isFinal: false)
        assembler.accept(text: "", isFinal: true)
        expect(!assembler.text.contains("stale"))
        assembler.reset()
        expect(assembler.text.isEmpty)
        assembler.accept(text: "First.", isFinal: true)
        assembler.accept(text: " Taiwan emoji", isFinal: false)
        expect(assembler.text == "First. Taiwan emoji")
        assembler.accept(text: "\n\n🇹🇼", isFinal: true)
        expect(assembler.text == "First.\n\n🇹🇼")
        expect(vocabulary.rewrite("project term\n\nproject  term") == "ProjectTerm\n\nProjectTerm")
        for separator in ["\n", "\r\n", "\n\n", "\t", "\u{2028}", "\u{2029}"] {
            let input = "project" + separator + "term"
            expect(vocabulary.rewrite(input) == input)
        }
    }

    private static func checkDomainVocabularyHasNoPublicBuiltInTerms() {
        let vocabulary = DomainVocabulary.builtIn

        expect(vocabulary.terms.isEmpty)
        expect(vocabulary.recognitionHints.isEmpty)
    }

    private static func checkDomainVocabularyRewritesConfiguredPhrases() {
        let vocabulary = DomainVocabulary(terms: [
            DomainVocabulary.Term(text: "ProjectTerm", replacements: ["project term"]),
            DomainVocabulary.Term(text: "ABC", replacements: ["a b c"]),
        ])

        expect(vocabulary.rewrite("ship project term.") == "ship ProjectTerm.")
        expect(vocabulary.rewrite("open a b c") == "open ABC")
        expect(vocabulary.rewrite("preproject term should stay") == "preproject term should stay")
    }

    private static func checkDomainVocabularyDecodesLocalJSONDefaults() {
        let data = """
        {
          "terms": [
            {
              "text": "ProjectTerm"
            }
          ]
        }
        """.data(using: .utf8)!

        let vocabulary = try! JSONDecoder().decode(DomainVocabulary.self, from: data)
        let encoded = String(data: try! JSONEncoder().encode(vocabulary), encoding: .utf8)!

        expect(vocabulary.terms.first?.hints == [])
        expect(vocabulary.terms.first?.replacements == [])
        expect(encoded.contains("\"replace\""))
    }

    private static func checkSayTypeStatesExposeHumanStatusText() {
        expect(SayTypeState.idle.statusText == "Ready")
        expect(SayTypeState.hotkeyReceived.isBusy)
        expect(SayTypeState.recording(partialText: "").statusText == "Recording")
        expect(SayTypeState.recording(partialText: "hello").statusText == "Recording: hello")
        expect(SayTypeState.loadingModel.statusText == "Loading model…")
        expect(SayTypeState.loadingModel.isBusy)
        expect(!SayTypeState.finished(text: "done").isBusy)
    }

    private static func checkHotKeyToggleStartsFromIdleWithFeedback() {
        expect(SayTypeState.idle.toggleAction(fromHotKey: true) == .showHotKeyThenStart)
    }

    private static func checkHotKeyToggleStopsWhileRecording() {
        expect(SayTypeState.recording(partialText: "hello").toggleAction(fromHotKey: true) == .stop)
    }

    private static func checkMenuToggleStartsWithoutHotKeyFeedback() {
        expect(SayTypeState.idle.toggleAction(fromHotKey: false) == .start)
    }

    private static func checkBusyToggleStatesIgnoreRepeatedToggle() {
        expect(SayTypeState.hotkeyReceived.toggleAction(fromHotKey: true) == .ignore)
        expect(SayTypeState.preparing.toggleAction(fromHotKey: true) == .ignore)
        expect(SayTypeState.loadingModel.toggleAction(fromHotKey: true) == .ignore)
        expect(SayTypeState.transcribing(partialText: "").toggleAction(fromHotKey: true) == .ignore)
        expect(SayTypeState.pasting(text: "hello").toggleAction(fromHotKey: true) == .ignore)
    }

    private static func checkDefaultHotKeyUsesOptionSpace() {
        expect(SayTypeDefaults.hotKey.displayName == "Option+Space")
        expect(SayTypeDefaults.hotKey.carbonKeyCode == 49)
        expect(SayTypeDefaults.hotKey.carbonModifiers == 0x0800)
    }

    private static func checkSpeechLocaleUsesSimplifiedChineseForHansKeyboard() {
        let preference = SpeechLocalePreference.keyboardInputSource(languages: ["zh-Hans", "en"])

        expect(preference == .simplifiedChinese)
        expect(preference.localeIdentifiers.first == "zh_CN")
    }

    private static func checkSpeechLocaleUsesSimplifiedChineseForChineseRegionKeyboard() {
        let preference = SpeechLocalePreference.keyboardInputSource(languages: ["zh_CN"])

        expect(preference == .simplifiedChinese)
        expect(preference.localeIdentifiers.contains("zh_Hans"))
    }

    private static func checkSpeechLocaleUsesEnglishForEnglishKeyboard() {
        let preference = SpeechLocalePreference.keyboardInputSource(languages: ["en", "zh-Hans"])

        expect(preference == .english)
        expect(preference.localeIdentifiers.first == "en_US")
    }

    private static func checkSpeechLocaleFallsBackToEnglishWithoutKeyboardLanguage() {
        expect(SpeechLocalePreference.keyboardInputSource(languages: []) == .english)
        expect(SpeechLocalePreference.keyboardInputSource(languages: [""]) == .english)
    }

    private static func checkCapsLockUppercasesTranscript() {
        expect(TranscriptCapitalization.applyingCapsLock(to: "SayType 42, café. 中文", enabled: true) == "SAYTYPE 42, CAFÉ. 中文")
    }

    private static func checkCapsLockOffPreservesTranscript() {
        expect(TranscriptCapitalization.applyingCapsLock(to: "SayType", enabled: false) == "SayType")
    }

    private static func checkAudioInputSelectorPrefersBuiltInMicOverDefaultBluetooth() {
        let selected = AudioInputSelector.preferredInput(from: [
            AudioInputCandidate(
                id: 10,
                name: "Bluetooth Earbuds",
                inputChannelCount: 1,
                transport: .bluetooth,
                isDefault: true
            ),
            AudioInputCandidate(
                id: 20,
                name: "MacBook Air Microphone",
                inputChannelCount: 1,
                transport: .builtIn
            ),
        ])

        expect(selected?.name == "MacBook Air Microphone")
    }

    private static func checkAudioInputSelectorFallsBackToDefaultPhysicalInput() {
        let selected = AudioInputSelector.preferredInput(from: [
            AudioInputCandidate(id: 10, name: "USB Microphone", inputChannelCount: 1, transport: .usb, isDefault: true),
            AudioInputCandidate(id: 20, name: "Conference Headset", inputChannelCount: 1, transport: .bluetooth),
        ])

        expect(selected?.name == "USB Microphone")
    }

    private static func checkAudioInputSelectorIgnoresOutputOnlyDevices() {
        let selected = AudioInputSelector.preferredInput(from: [
            AudioInputCandidate(id: 10, name: "MacBook Air Speakers", inputChannelCount: 0, transport: .builtIn),
            AudioInputCandidate(id: 20, name: "Desk Mic", inputChannelCount: 1, transport: .usb),
        ])

        expect(selected?.name == "Desk Mic")
    }

    private static func checkAudioInputSelectorUsesVirtualOnlyAsLastResort() {
        let selected = AudioInputSelector.preferredInput(from: [
            AudioInputCandidate(id: 10, name: "Jump Desktop Microphone", inputChannelCount: 8, transport: .virtual),
        ])

        expect(selected?.name == "Jump Desktop Microphone")
    }

    private static func checkAudioInputSelectorActionUsesDefaultOrOverridesWithFallback() {
        let defaultBuiltIn = AudioInputCandidate(
            id: 20,
            uid: "builtin-uid",
            name: "MacBook Air Microphone",
            inputChannelCount: 1,
            transport: .builtIn,
            isDefault: true
        )
        let secondaryBuiltIn = AudioInputCandidate(
            id: 10,
            name: "Built-In Mic Array",
            inputChannelCount: 1,
            transport: .builtIn,
            isDefault: false
        )
        let defaultAirPods = AudioInputCandidate(
            id: 30,
            uid: "airpods-uid",
            name: "Bluetooth Earbuds",
            inputChannelCount: 1,
            transport: .bluetooth,
            isDefault: true
        )
        let nonDefaultBuiltIn = AudioInputCandidate(
            id: 40,
            uid: "builtin-2-uid",
            name: "MacBook Air Microphone",
            inputChannelCount: 1,
            transport: .builtIn,
            isDefault: false
        )
        let usbMic = AudioInputCandidate(
            id: 50,
            uid: "usb-uid",
            name: "Desk USB Microphone",
            inputChannelCount: 1,
            transport: .usb,
            isDefault: false
        )
        let outputOnly = AudioInputCandidate(
            id: 60,
            uid: "speakers-uid",
            name: "MacBook Air Speakers",
            inputChannelCount: 0,
            transport: .builtIn,
            isDefault: true
        )

        let defaultVirtual = AudioInputCandidate(
            id: 70,
            uid: "virtual-uid",
            name: "Virtual Loopback",
            inputChannelCount: 2,
            transport: .virtual,
            isDefault: true
        )

        // Manual selection by UID overrides the default, with the default as fallback.
        expect(
            AudioInputSelector.selectionAction(from: [defaultBuiltIn, usbMic], preferredUID: usbMic.uid)
                == .overrideDevice(usbMic, fallbackDefault: defaultBuiltIn)
        )
        // Selected UID matching the current default -> no override needed.
        expect(
            AudioInputSelector.selectionAction(from: [defaultAirPods, nonDefaultBuiltIn], preferredUID: defaultAirPods.uid)
                == .useSystemDefault(defaultAirPods)
        )
        // Selected input disconnected -> current default (UID stays saved for next dictation).
        expect(
            AudioInputSelector.selectionAction(from: [defaultBuiltIn], preferredUID: usbMic.uid)
                == .useSystemDefault(defaultBuiltIn)
        )
        // Reconnected on a later dictation -> selected again, even with a new CoreAudio object id.
        let reconnectedUSB = AudioInputCandidate(
            id: 99, uid: usbMic.uid, name: usbMic.name, inputChannelCount: 1, transport: .usb
        )
        expect(
            AudioInputSelector.selectionAction(from: [defaultBuiltIn, reconnectedUSB], preferredUID: usbMic.uid)
                == .overrideDevice(reconnectedUSB, fallbackDefault: defaultBuiltIn)
        )
        // Output-only device can't be selected; name match alone doesn't select.
        expect(
            AudioInputSelector.selectionAction(from: [defaultBuiltIn, outputOnly], preferredUID: outputOnly.uid)
                == .useSystemDefault(defaultBuiltIn)
        )
        expect(
            AudioInputSelector.selectionAction(from: [defaultBuiltIn, usbMic], preferredUID: usbMic.name)
                == .useSystemDefault(defaultBuiltIn)
        )
        // Empty UID == System Default.
        expect(
            AudioInputSelector.selectionAction(from: [defaultBuiltIn, usbMic], preferredUID: "")
                == .useSystemDefault(defaultBuiltIn)
        )

        // Default built-in mic -> .useSystemDefault(builtIn)
        expect(
            AudioInputSelector.selectionAction(from: [defaultBuiltIn])
                == .useSystemDefault(defaultBuiltIn)
        )

        // No preference: follow macOS default even when it's Bluetooth or virtual.
        expect(
            AudioInputSelector.selectionAction(from: [defaultAirPods, nonDefaultBuiltIn])
                == .useSystemDefault(defaultAirPods)
        )
        expect(
            AudioInputSelector.selectionAction(from: [nonDefaultBuiltIn, defaultVirtual])
                == .useSystemDefault(defaultVirtual)
        )

        // Menu list: usable inputs only, sorted by name, private aggregates hidden.
        let aggregate = AudioInputCandidate(
            id: 80, uid: "CADefaultDeviceAggregate-1234-0", name: "CADefaultDeviceAggregate-1234-0",
            inputChannelCount: 1, transport: .other
        )
        expect(
            AudioInputSelector.selectableInputs(from: [usbMic, outputOnly, aggregate, defaultAirPods])
                == [defaultAirPods, usbMic]
        )

        // Private aggregates are never selected: not by UID, not as default, not as no-default fallback.
        let defaultAggregate = AudioInputCandidate(
            id: 81, uid: "CADefaultDeviceAggregate-5678-0", name: "CADefaultDeviceAggregate-5678-0",
            inputChannelCount: 2, transport: .other, isDefault: true
        )
        expect(
            AudioInputSelector.selectionAction(from: [defaultBuiltIn, aggregate], preferredUID: aggregate.uid)
                == .useSystemDefault(defaultBuiltIn)
        )
        expect(
            AudioInputSelector.selectionAction(from: [defaultAggregate, usbMic])
                == .overrideDevice(usbMic, fallbackDefault: nil)
        )
        expect(AudioInputSelector.selectionAction(from: [aggregate, outputOnly]) == nil)

        // Missing selected input with no usable default -> best remaining input, no fallback.
        expect(
            AudioInputSelector.selectionAction(from: [outputOnly, usbMic, aggregate], preferredUID: "gone-uid")
                == .overrideDevice(usbMic, fallbackDefault: nil)
        )
        expect(AudioInputSelector.selectionAction(from: [outputOnly], preferredUID: "gone-uid") == nil)

        // Empty-UID inputs can't be persisted, so they're excluded from the picker.
        let noUID = AudioInputCandidate(id: 82, name: "Mystery Mic", inputChannelCount: 1, transport: .usb)
        expect(AudioInputSelector.selectableInputs(from: [noUID, usbMic]) == [usbMic])
        expect(
            AudioInputSelector.selectionAction(from: [defaultBuiltIn, noUID], preferredUID: "")
                == .useSystemDefault(defaultBuiltIn)
        )

        // Duplicate names are differentiated: by manufacturer when unique, else by ordinal.
        let dupA = AudioInputCandidate(id: 90, uid: "a", name: "USB Mic", manufacturer: "Acme", inputChannelCount: 1, transport: .usb)
        let dupB = AudioInputCandidate(id: 91, uid: "b", name: "USB Mic", manufacturer: "Zed", inputChannelCount: 1, transport: .usb)
        let dupC = AudioInputCandidate(id: 92, uid: "c", name: "USB Mic", manufacturer: "Zed", inputChannelCount: 1, transport: .usb)
        expect(AudioInputSelector.menuTitles(for: [usbMic, dupA, dupB]) == ["Desk USB Microphone", "USB Mic (Acme)", "USB Mic (Zed)"])
        expect(AudioInputSelector.menuTitles(for: [dupA, dupB, dupC]) == ["USB Mic (Acme)", "USB Mic (2)", "USB Mic (3)"])

        // Preferences roundtrip/reset in an isolated suite.
        let suiteName = "SayTypeCoreChecks.audioInput.\(UUID().uuidString)"
        if let defaults = UserDefaults(suiteName: suiteName) {
            defer { defaults.removePersistentDomain(forName: suiteName) }
            expect(AudioInputPreferences.selectedDeviceUID(in: defaults) == nil)
            AudioInputPreferences.setSelectedDeviceUID("usb-uid", in: defaults)
            expect(AudioInputPreferences.selectedDeviceUID(in: defaults) == "usb-uid")
            AudioInputPreferences.setSelectedDeviceUID(nil, in: defaults)
            expect(AudioInputPreferences.selectedDeviceUID(in: defaults) == nil)
            expect(defaults.object(forKey: AudioInputPreferences.selectedDeviceUIDKey) == nil)
            AudioInputPreferences.setSelectedDeviceUID("usb-uid", in: defaults)
            AudioInputPreferences.setSelectedDeviceUID("", in: defaults)
            expect(AudioInputPreferences.selectedDeviceUID(in: defaults) == nil)
            defaults.set("", forKey: AudioInputPreferences.selectedDeviceUIDKey)
            expect(AudioInputPreferences.selectedDeviceUID(in: defaults) == nil)
        } else {
            expect(false)
        }

        // Non-default physical mic when no default exists -> .overrideDevice(usbMic, fallbackDefault: nil)
        expect(
            AudioInputSelector.selectionAction(from: [usbMic])
                == .overrideDevice(usbMic, fallbackDefault: nil)
        )

        // Non-default physical mic when default device is output-only -> fallbackDefault is nil
        expect(
            AudioInputSelector.selectionAction(from: [outputOnly, usbMic])
                == .overrideDevice(usbMic, fallbackDefault: nil)
        )

        // Equal-score tie prefers isDefault == true even with higher id
        expect(
            AudioInputSelector.preferredInput(from: [secondaryBuiltIn, defaultBuiltIn]) == defaultBuiltIn
        )
        expect(
            AudioInputSelector.selectionAction(from: [secondaryBuiltIn, defaultBuiltIn])
                == .useSystemDefault(defaultBuiltIn)
        )

        // Output-only / empty list -> nil
        expect(AudioInputSelector.selectionAction(from: [outputOnly]) == nil)
        expect(AudioInputSelector.selectionAction(from: []) == nil)
    }

    private static func checkDomainVocabularyBilingualHintsAndPrompt() {
        expect(DomainVocabulary.maximumRecognitionHints == 100)
        expect(DomainVocabulary.maximumBilingualPromptHints == 30)

        let terms = (1...35).map { index in
            DomainVocabulary.Term(
                text: "  Term\(index)  ",
                hints: ["phonetic alias \(index)", "misspelled \(index)"],
                replacements: ["term \(index)"]
            )
        }
        let duplicatedTerms = [
            DomainVocabulary.Term(text: "SayType", hints: ["say tight", "say type"]),
            DomainVocabulary.Term(text: "saytype", hints: ["duplicate canonical"]),
            DomainVocabulary.Term(text: "   ", hints: ["blank term"]),
        ] + terms
        let vocabulary = DomainVocabulary(terms: duplicatedTerms)

        let bilingualHints = vocabulary.bilingualPromptHints
        expect(bilingualHints.count == 30)
        expect(bilingualHints.first == "SayType")
        expect(bilingualHints[1] == "Term1")
        expect(bilingualHints.last == "Term29")
        expect(!bilingualHints.contains(where: { $0.contains("phonetic") || $0.contains("say tight") }))

        let empty = DomainVocabulary()
        expect(empty.bilingualPromptHints.isEmpty)
        expect(empty.bilingualContextPrompt() == "")

        let small = DomainVocabulary(terms: [
            .init(text: "SayType", hints: ["say tight"]),
            .init(text: "Qwen3", hints: ["chwen three"]),
        ])
        expect(small.bilingualContextPrompt() == "SayType, Qwen3")
    }

    private static func checkDomainVocabularyCJKAdjacentRewriteAndRegexCompilation() {
        for phrase in ["say type", "a b c", "苹果电脑", "AI助手", "微软Word", "ひらがな", "カタカナ", "c++"] {
            guard let pattern = DomainVocabulary.replacementRegexPattern(for: phrase) else {
                expect(false)
                return
            }
            let compiled = try? NSRegularExpression(pattern: pattern)
            expect(compiled != nil)
        }
        expect(DomainVocabulary.replacementRegexPattern(for: "测") == nil)
        expect(DomainVocabulary.replacementRegexPattern(for: " あ ") == nil)
        expect(DomainVocabulary.replacementRegexPattern(for: "   ") == nil)

        let vocabulary = DomainVocabulary(terms: [
            .init(text: "SayType", replacements: ["say type"]),
            .init(text: "Mac", replacements: ["苹果电脑"]),
            .init(text: "Claude", replacements: ["AI助手"]),
            .init(text: "Microsoft Word", replacements: ["微软Word"]),
            .init(text: "ShouldNeverApply", replacements: ["测"]),
        ])

        expect(vocabulary.rewrite("我用say type写代码") == "我用SayType写代码")
        expect(vocabulary.rewrite("これはsay typeです") == "これはSayTypeです")
        expect(vocabulary.rewrite("テストsay typeテスト") == "テストSayTypeテスト")
        expect(vocabulary.rewrite("presay type") == "presay type")
        expect(vocabulary.rewrite("say types") == "say types")
        expect(vocabulary.rewrite("我的苹果电脑很好用") == "我的Mac很好用")
        expect(vocabulary.rewrite("用AI助手写代码") == "用Claude写代码")
        expect(vocabulary.rewrite("myAI助手") == "myAI助手")
        expect(vocabulary.rewrite("用微软Word写文档") == "用Microsoft Word写文档")
        expect(vocabulary.rewrite("用微软Words") == "用微软Words")
        expect(vocabulary.rewrite("测试一下测") == "测试一下测")
    }

    private static func checkDictationModeAndQwen3ModelManifest() {
        expect(DictationMode.default == .appleFollowKeyboard)
        expect(DictationMode.allCases == [.appleFollowKeyboard, .bilingual])

        let suiteName = "com.saytype.checks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        expect(DictationModePreferences.current(in: defaults) == .appleFollowKeyboard)
        DictationModePreferences.set(.bilingual, in: defaults)
        expect(DictationModePreferences.current(in: defaults) == .bilingual)
        defaults.set("invalid-mode", forKey: DictationModePreferences.modeKey)
        expect(DictationModePreferences.current(in: defaults) == .appleFollowKeyboard)

        expect(Qwen3ModelManifest.pinnedCommit == "313d850181767edf09f00a9c289becca70e58cd0")
        expect(Qwen3ModelManifest.files.count == 5)
        expect(Qwen3ModelManifest.files.reduce(Int64(0)) { $0 + $1.expectedBytes } == Qwen3ModelManifest.totalBytes)
        expect(Qwen3ModelManifest.totalBytes == 712_705_305)
        expect(Qwen3ModelManifest.minimumFreeDiskBytes == 1_500_000_000)
        for spec in Qwen3ModelManifest.files {
            expect(spec.sha256.count == 64)
            expect(spec.sha256.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) })
        }

        expect(
            Qwen3ModelManifest.fileURL(for: Qwen3ModelManifest.files[0]).absoluteString
                == "\(Qwen3ModelManifest.defaultBaseURLString)/config.json"
        )

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("saytype-manifest-\(UUID().uuidString)", isDirectory: true)
        let modelDir = Qwen3ModelManifest.modelDirectory(in: tempDir)
        let stagingDir = Qwen3ModelManifest.stagingDirectory(in: tempDir)
        expect(modelDir.lastPathComponent == Qwen3ModelManifest.modelDirectoryName)
        expect(stagingDir.lastPathComponent == Qwen3ModelManifest.stagingDirectoryName)
        try! FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        expect(!Qwen3ModelManifest.isModelInstalled(at: modelDir))
        for spec in Qwen3ModelManifest.files {
            let fileURL = modelDir.appendingPathComponent(spec.filename, isDirectory: false)
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
            let handle = try! FileHandle(forWritingTo: fileURL)
            try! handle.truncate(atOffset: UInt64(spec.expectedBytes))
            try! handle.close()
        }
        expect(Qwen3ModelManifest.isModelInstalled(at: modelDir))

        let configURL = modelDir.appendingPathComponent("config.json", isDirectory: false)
        try! Data([0x7B, 0x7D]).write(to: configURL)
        expect(!Qwen3ModelManifest.isModelInstalled(at: modelDir))
    }

    private static func checkCompactEmojiCatalog() {
        expect(CompactEmojiCatalog.emojiCount >= 260)

        // README examples
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "Taiwan emoji") == "🇹🇼")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "Taiwanese flag emoji") == "🇹🇼")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "smiley emoji") == "😊")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "smiling emoji") == "🙂")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "laughing emoji") == "😆")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "face with tears of joy emoji") == "😂")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "thumbs up emoji") == "👍")

        // Expanded everyday categories (faces, gestures, animals, food, activities, flags)
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "hugging emoji") == "🤗")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "heart hands emoji") == "🫶")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "chef's kiss emoji") == "🤌")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "chef’s kiss emoji") == "🤌")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "awkward emoji") == "😬")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "fox emoji") == "🦊")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "whale emoji") == "🐳")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "hotpot emoji") == "🍲")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "hot pot emoji") == "🍲")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "money bag emoji") == "💰")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "soccer emoji") == "⚽")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "american football emoji") == "🏈")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "weight lifting emoji") == "🏋️")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "red flag emoji") == "🚩")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "Argentina flag emoji") == "🇦🇷")

        // Longest-suffix window (1-5 words), case-insensitivity, hyphens, plural trigger
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "I sent a face with tears of joy emoji.") == "I sent a 😂.")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "THUMBS-UP EMOJIS.") == "👍")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "Send a thumbs up emoji.") == "Send a 👍.")

        // Standalone clause consumes auto-inserted trailing . / 。, never ! / ? / ...
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "Sounds great! Thumbs up emoji. New line.") == "Sounds great! 👍 New line.")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "Thumbs up emoji!") == "👍!")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "Thumbs up emoji...") == "👍...")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "Sounds great! Thumbs up emoji. Fire emoji.") == "Sounds great! 👍 🔥")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "Line 1\r\nThumbs up emoji.\r\nLine 2") == "Line 1\r\n👍\r\nLine 2")

        // Chinese aliases & triggers
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "太棒了！点赞表情。") == "太棒了！👍")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "大拇指表情符号。") == "👍")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "笑哭表情") == "😂")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "开心表情符号") == "😊")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "爱心表情") == "❤️")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "加油火焰表情") == "加油🔥")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "火箭表情") == "🚀")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "小狗表情") == "🐶")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "中国龙表情") == "🐉")

        // Prose, compound CJK nouns & unknown phrases remain untouched
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "I like using emoji in messages.") == "I like using emoji in messages.")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "Stop writing emojis in commit messages.") == "Stop writing emojis in commit messages.")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "Send us emoji.") == "Send us emoji.")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "We should emojify this.") == "We should emojify this.")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "热狗表情") == "热狗表情")
        expect(CompactEmojiCatalog.replaceEmojiCommands(in: "恐龙表情") == "恐龙表情")
    }

    private static func checkSpokenCommandFormatter() {
        // Ordinary prose must NEVER be corrupted
        for prose in [
            "add a new line of code",
            "press the tab key",
            "came to a full stop",
            "a question mark over the launch",
            "这里需要换行",
            "这里需要换行。",
            "部分号码",
            "We should add a new line.",
            "New line of code.",
            "He said \"new line\"",
            "(new line)",
        ] {
            expect(SpokenCommandFormatter.format(prose) == prose)
        }

        // Whitespace commands
        expect(SpokenCommandFormatter.format("First. New line. Second.") == "First.\nSecond.")
        expect(SpokenCommandFormatter.format("First, newline, second.") == "First\nsecond.")
        expect(SpokenCommandFormatter.format("First. Next line. Second.") == "First.\nSecond.")
        expect(SpokenCommandFormatter.format("第一句。换行。第二句。") == "第一句。\n第二句。")
        expect(SpokenCommandFormatter.format("First. New paragraph. Second.") == "First.\n\nSecond.")
        expect(SpokenCommandFormatter.format("First. Next paragraph. Second.") == "First.\n\nSecond.")
        expect(SpokenCommandFormatter.format("第一段。另起一段。第二段。") == "第一段。\n\n第二段。")
        expect(SpokenCommandFormatter.format("第一段。新段落。第二段。") == "第一段。\n\n第二段。")
        expect(SpokenCommandFormatter.format("Col A, tab key, Col B") == "Col A\tCol B")

        // Punctuation commands (English & full-width after CJK)
        expect(SpokenCommandFormatter.format("Are you ready, question mark.") == "Are you ready?")
        expect(SpokenCommandFormatter.format("你好，问号。") == "你好？")
        expect(SpokenCommandFormatter.format("Watch out, exclamation mark.") == "Watch out!")
        expect(SpokenCommandFormatter.format("Watch out, exclamation point.") == "Watch out!")
        expect(SpokenCommandFormatter.format("太棒了，感叹号。") == "太棒了！")
        expect(SpokenCommandFormatter.format("First, semicolon, second.") == "First; second.")
        expect(SpokenCommandFormatter.format("第一项，分号，第二项。") == "第一项；第二项。")
        expect(SpokenCommandFormatter.format("Wait, ellipsis, let me check.") == "Wait... let me check.")
        expect(SpokenCommandFormatter.format("等等，省略号，我看看。") == "等等……我看看。")
        expect(SpokenCommandFormatter.format("Done, full stop.") == "Done.")
        expect(SpokenCommandFormatter.format("你好，full stop。") == "你好。")
        expect(SpokenCommandFormatter.format("Items, open parenthesis, a and b, close parenthesis, are ready.") == "Items (a and b) are ready.")
        expect(SpokenCommandFormatter.format("测试，左括号，内容，右括号。") == "测试（内容）")
        expect(SpokenCommandFormatter.format("左括号，测试，右括号。") == "（测试）")
        expect(SpokenCommandFormatter.format("第一句。左括号，注释，右括号。") == "第一句。（注释）")
        expect(SpokenCommandFormatter.format("预算，左括号，100，右括号。") == "预算（100）")
        expect(SpokenCommandFormatter.format("测试，左括号，API，右括号。") == "测试（API）")
        expect(SpokenCommandFormatter.format("Test, open parenthesis, 中文, close parenthesis.") == "Test (中文)")
        expect(SpokenCommandFormatter.format("测试，左括号，内容，右括号，问号。") == "测试（内容）？")
        expect(SpokenCommandFormatter.format("测试，左括号，内容，右括号，question mark.") == "测试（内容）？")
        expect(SpokenCommandFormatter.format("Test, open parenthesis, a, open parenthesis, 中文, close parenthesis, close parenthesis.") == "Test (a (中文))")
        expect(SpokenCommandFormatter.format("Index, open bracket, 0, close bracket.") == "Index [0]")
        expect(SpokenCommandFormatter.format("He said, open quote, hello, close quote.") == "He said \"hello\"")

        // Duplicate punctuation collapse, spaced trailing punctuation, CRLF boundaries & chained commands
        expect(SpokenCommandFormatter.format("? Question mark.") == "?")
        expect(SpokenCommandFormatter.format("Are you ready? Question mark.") == "Are you ready?")
        expect(SpokenCommandFormatter.format("Are you ready, question mark?") == "Are you ready?")
        expect(SpokenCommandFormatter.format("Are you ready, question mark ?") == "Are you ready?")
        expect(SpokenCommandFormatter.format("Are you ready, question mark . Next.") == "Are you ready? Next.")
        expect(SpokenCommandFormatter.format("Are you ready, question mark   \nNext.") == "Are you ready?   \nNext.")
        expect(SpokenCommandFormatter.format("First. New line . Second.") == "First.\nSecond.")
        expect(SpokenCommandFormatter.format("Line 1\r\nOpen parenthesis, a, close parenthesis.") == "Line 1\r\n(a)")
        expect(SpokenCommandFormatter.format("First. New line\r\nSecond.") == "First.\n\r\nSecond.")
        expect(SpokenCommandFormatter.format("你好？问号。") == "你好？")
        expect(SpokenCommandFormatter.format("Wow! Exclamation mark.") == "Wow!")
        expect(SpokenCommandFormatter.format("Wait... Ellipsis.") == "Wait...")
        expect(SpokenCommandFormatter.format("Done. Full stop.") == "Done.")
        expect(SpokenCommandFormatter.format("First. Question mark. New line. Second.") == "First?\nSecond.")
        expect(SpokenCommandFormatter.format("Hello, open parenthesis, world, close parenthesis. New line. Next.") == "Hello (world)\nNext.")
        expect(SpokenCommandFormatter.format("Sounds great! 👍 New line. Next.") == "Sounds great! 👍\nNext.")
        expect(SpokenCommandFormatter.format("Flag 🇹🇼 New line. Heart ❤️ New line. Done.") == "Flag 🇹🇼\nHeart ❤️\nDone.")
    }

    private static func checkBilingualTranscriptPostProcessor() {
        let emptyVocab = DomainVocabulary()

        // Exact real Qwen3 output from design doc
        expect(
            BilingualTranscriptPostProcessor.process(
                "Sounds great! Thumbs up emoji. New line. I will send the updated slides before five.",
                vocabulary: emptyVocab
            ) == "Sounds great! 👍\nI will send the updated slides before five."
        )

        // End-to-end with vocabulary rewrite applied last
        let vocabulary = DomainVocabulary(terms: [
            .init(text: "SayType", replacements: ["say type"]),
        ])
        expect(
            BilingualTranscriptPostProcessor.process(
                "我用say type写代码，点赞表情。换行。继续。",
                vocabulary: vocabulary
            ) == "我用SayType写代码，👍\n继续。"
        )
        expect(BilingualTranscriptPostProcessor.process("", vocabulary: vocabulary) == "")
    }

    private static func checkQwen3DecodingGuard() {
        // Duration-scaled maxTokens: conservative floor, linear scaling, ceiling, warmup, and extreme doubles
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: 0.5) == 64)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: 1.0) == 64)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: 6.0) == 128)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: 30.0) == 512)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: 60.0) == 512)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: 1.0, ceiling: 8) == 8)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: 5.0, ceiling: 0) == 0)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: 5.0, ceiling: -5) == 0)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: -2.0) == 64)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: .nan) == 64)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: .infinity) == 64)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: -.infinity) == 64)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: 1e20) == 512)
        expect(Qwen3DecodingGuard.effectiveMaxTokens(forAudioDurationSeconds: .greatestFiniteMagnitude) == 512)

        // Normal speech / unformatted multi-zero numbers (e.g. 1000000000 -> 9 zeros) must NOT trigger
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: []) == nil)
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: [1, 2, 3, 4, 5]) == nil)
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: [10] + Array(repeating: 42, count: 9)) == nil)
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: [1, 2, 100, 200, 100, 200, 100, 200, 100, 200]) == nil)

        // Single-token runaway loop (10 consecutive identical tokens) -> keep prefix + 1 copy
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: [10, 20] + Array(repeating: 42, count: 10)) == 3)

        // Zero-prefix loop (baseStart == 0)
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: Array(repeating: [11, 22], count: 5).flatMap { $0 }) == 2)

        // Multi-token runaway loop (e.g. ", finally" repeated 5x after prefix) -> keep prefix + 1 copy
        let prefix = [1, 2, 3, 4, 5]
        let bigramLoop = prefix + Array(repeating: [11, 22], count: 5).flatMap { $0 }
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: bigramLoop) == prefix.count + 2)

        // maxPatternPeriod boundary: period 12 triggers, period 13 does not
        let period12 = Array(1...12)
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: Array(repeating: period12, count: 5).flatMap { $0 }) == 12)
        let period13 = Array(1...13)
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: Array(repeating: period13, count: 5).flatMap { $0 }) == nil)

        // Pattern interrupted by a new token at the end must NOT trigger
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: bigramLoop + [999]) == nil)

        // Large caller-supplied repeat thresholds must not overflow or let period>=2 bypass singleTokenMinRepeats
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: bigramLoop, singleTokenMinRepeats: .max, multiTokenMinRepeats: .max) == nil)
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: Array(repeating: 42, count: 10), singleTokenMinRepeats: 12) == nil)
        expect(Qwen3DecodingGuard.repetitionLoopTrimCount(in: [1] + Array(repeating: 0, count: 8), multiTokenMinRepeats: 4) == nil)
    }

    private static func checkDomainVocabularyPrecompilationOrderingMutationAndPerformance() {
        // Longest-first ordering and lexicographical tie-breaking must match previous semantics.
        let ordered = DomainVocabulary(terms: [
            .init(text: "Target", replacements: ["alpha", "alpha beta", "alpha beta gamma"]),
        ])
        expect(ordered.rewrite("run alpha beta gamma and alpha beta and alpha") == "run Target and Target and Target")

        // Codable round-trip fidelity and Equatable semantics (compiled rules excluded from equality/encoding).
        let encoded = try! JSONEncoder().encode(ordered)
        let decoded = try! JSONDecoder().decode(DomainVocabulary.self, from: encoded)
        expect(decoded == ordered)
        expect(decoded.rewrite("alpha beta gamma") == "Target")

        // Mutating terms via append must rebuild compiled rules through didSet.
        var mutable = DomainVocabulary(terms: [
            .init(text: "SayType", replacements: ["say type"]),
        ])
        expect(mutable.rewrite("open say type") == "open SayType")
        expect(mutable.rewrite("use qwen three") == "use qwen three")
        mutable.terms.append(.init(text: "Qwen3", replacements: ["qwen three"]))
        expect(mutable.rewrite("open say type with qwen three") == "open SayType with Qwen3")

        // Empty text and empty replacement lists short-circuit cleanly.
        expect(mutable.rewrite("") == "")
        let hintsOnly = DomainVocabulary(terms: [.init(text: "HintOnly", hints: ["hint only"])])
        expect(hintsOnly.rewrite("hint only") == "hint only")

        // Repeated rewrites on a 100-phrase vocabulary stay fast (no per-call regex compilation).
        let largeTerms = (1...100).map { i in
            DomainVocabulary.Term(text: "Term\(i)", replacements: ["phrase number \(i)"])
        }
        let largeVocab = DomainVocabulary(terms: largeTerms)
        let start = ContinuousClock.now
        var output = ""
        for step in 1...200 {
            let partial = "streaming update \(step) with phrase number 42 and phrase number 99"
            output = largeVocab.rewrite(partial)
        }
        let elapsed = ContinuousClock.now - start
        expect(output == "streaming update 200 with Term42 and Term99")
        expect(elapsed < .seconds(2))
    }

    private static func checkAudioInputSelectorPrivateAggregatePredicateAndSinglePassSemantics() {
        expect(AudioInputSelector.isPrivateAggregate(uid: "CADefaultDeviceAggregate-123-0", name: "Built-In"))
        expect(AudioInputSelector.isPrivateAggregate(uid: "normal-uid", name: "CADefaultDeviceAggregate-456-0"))
        expect(!AudioInputSelector.isPrivateAggregate(uid: "builtin-uid", name: "MacBook Pro Microphone"))

        let defaultMic = AudioInputCandidate(
            id: 1, uid: "default-uid", name: "Built-In Mic", inputChannelCount: 1, transport: .builtIn, isDefault: true
        )
        let usbMic = AudioInputCandidate(
            id: 2, uid: "usb-uid", name: "USB Mic", inputChannelCount: 1, transport: .usb, isDefault: false
        )
        let outputOnly = AudioInputCandidate(
            id: 3, uid: "spk-uid", name: "Speakers", inputChannelCount: 0, transport: .builtIn, isDefault: false
        )

        // Single-pass selection action identifies disconnected preferred UIDs directly.
        let disconnectedAction = AudioInputSelector.selectionAction(from: [defaultMic, outputOnly], preferredUID: usbMic.uid)
        expect(disconnectedAction == .useSystemDefault(defaultMic))
        if case let .useSystemDefault(selected) = disconnectedAction {
            expect(selected.uid != usbMic.uid)
        } else {
            expect(false)
        }

        // Connected preferred UID resolves directly without needing a separate selectableInputs pass.
        expect(
            AudioInputSelector.selectionAction(from: [defaultMic, usbMic], preferredUID: usbMic.uid)
                == .overrideDevice(usbMic, fallbackDefault: defaultMic)
        )
    }

    private static func checkModelInstallStatusCountingFileManager() {
        final class CountingFileManager: FileManager, @unchecked Sendable {
            var attributesCallCount = 0
            override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
                attributesCallCount += 1
                return try super.attributesOfItem(atPath: path)
            }
        }

        let fm = CountingFileManager()
        let tempDir = fm.temporaryDirectory.appendingPathComponent("saytype-install-cache-\(UUID().uuidString)", isDirectory: true)
        let modelDir = Qwen3ModelManifest.modelDirectory(in: tempDir, fileManager: fm)
        try! fm.createDirectory(at: modelDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        for spec in Qwen3ModelManifest.files {
            let fileURL = modelDir.appendingPathComponent(spec.filename, isDirectory: false)
            fm.createFile(atPath: fileURL.path, contents: nil)
            let handle = try! FileHandle(forWritingTo: fileURL)
            try! handle.truncate(atOffset: UInt64(spec.expectedBytes))
            try! handle.close()
        }

        fm.attributesCallCount = 0
        expect(Qwen3ModelManifest.isModelInstalled(at: modelDir, fileManager: fm))
        expect(fm.attributesCallCount == Qwen3ModelManifest.files.count)

        // Removing one file is immediately detected on refresh.
        try! fm.removeItem(at: modelDir.appendingPathComponent("config.json", isDirectory: false))
        fm.attributesCallCount = 0
        expect(!Qwen3ModelManifest.isModelInstalled(at: modelDir, fileManager: fm))
        expect(fm.attributesCallCount == 1)
    }

    private static func checkAsyncFileLogWriter() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("saytype-log-\(UUID().uuidString)", isDirectory: true)
        let logURL = tempDir.appendingPathComponent("SayType.log", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let writer = AsyncFileLogWriter(url: logURL, queueLabel: "com.saytype.checks.applog")

        // Measure non-blocking caller-thread dispatch time for 14 consecutive writes.
        let dispatchStart = ContinuousClock.now
        for i in 1...14 {
            writer.write("entry-\(i)")
        }
        let dispatchElapsed = ContinuousClock.now - dispatchStart
        expect(dispatchElapsed < .milliseconds(50))

        writer.flush()
        let content = try! String(contentsOf: logURL, encoding: .utf8)
        let lines = content.split(separator: "\n", omittingEmptySubsequences: true)
        expect(lines.count == 14)

        let isoFormatter = ISO8601DateFormatter()
        for (idx, line) in lines.enumerated() {
            let parts = line.split(separator: " ", maxSplits: 1)
            expect(parts.count == 2)
            expect(isoFormatter.date(from: String(parts[0])) != nil)
            expect(parts[1] == "entry-\(idx + 1)")
        }

        // Recovery after external deletion of the log file.
        try! FileManager.default.removeItem(at: logURL)
        writer.write("after-delete")
        writer.flush()
        let recreated = try! String(contentsOf: logURL, encoding: .utf8)
        expect(recreated.contains("after-delete"))

        // Concurrent callers preserve delivery of all lines after flush().
        let group = DispatchGroup()
        let concurrentQueue = DispatchQueue(label: "com.saytype.checks.concurrent", attributes: .concurrent)
        for i in 0..<20 {
            group.enter()
            concurrentQueue.async {
                writer.write("concurrent-\(i)")
                group.leave()
            }
        }
        group.wait()
        writer.flush()
        let finalContent = try! String(contentsOf: logURL, encoding: .utf8)
        let finalLines = finalContent.split(separator: "\n", omittingEmptySubsequences: true)
        expect(finalLines.count == 21)

        // Keep the descriptor open across a rename followed by immediate replacement.
        writer.write("before-rotation")
        let deadline = ContinuousClock.now + .seconds(2)
        while (try? String(contentsOf: logURL, encoding: .utf8).contains("before-rotation")) != true {
            expect(ContinuousClock.now < deadline)
            Thread.sleep(forTimeInterval: 0.01)
        }
        let rotatedURL = tempDir.appendingPathComponent("SayType.log.1")
        try! FileManager.default.moveItem(at: logURL, to: rotatedURL)
        try! Data().write(to: logURL)
        writer.write("after-rotation")
        writer.flush()
        expect(try! String(contentsOf: logURL, encoding: .utf8).contains("after-rotation"))
        expect(try! !String(contentsOf: rotatedURL, encoding: .utf8).contains("after-rotation"))
    }

    private static func expect(_ condition: @autoclosure () -> Bool, file: StaticString = #file, line: UInt = #line) {
        guard condition() else {
            fputs("Check failed at \(file):\(line)\n", stderr)
            exit(1)
        }
    }
}
