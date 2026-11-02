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
                name: "Matthew's AirPods",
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

    private static func expect(_ condition: @autoclosure () -> Bool, file: StaticString = #file, line: UInt = #line) {
        guard condition() else {
            fputs("Check failed at \(file):\(line)\n", stderr)
            exit(1)
        }
    }
}
