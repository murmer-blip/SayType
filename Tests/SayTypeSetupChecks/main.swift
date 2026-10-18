import Foundation
import SayTypeCore

@main
struct SayTypeSetupChecks {
    static func main() throws {
        let checks = SayTypeSetupChecks()
        try checks.testWalkthroughShowsOnceAndRespectsOptIn()
        try checks.testSavesHintsWithoutChangingExistingTermsOrAddingReplacements()
        try checks.testMalformedDictionaryIsNeverOverwritten()
        try checks.testFullHintListDoesNotSilentlyDiscardNewWords()
        print("SayTypeSetupChecks: 4 checks passed")
    }

    private func expect(_ condition: Bool) {
        precondition(condition, "Setup regression check failed")
    }

    private func expectThrows(_ action: () throws -> Void) {
        do {
            try action()
            preconditionFailure("Expected the save to fail")
        } catch {}
    }
    func testWalkthroughShowsOnceAndRespectsOptIn() throws {
        let suite = "SayTypeSetupTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        expect(WalkthroughPreferences.shouldShowOnLaunch(in: defaults))
        defaults.set(false, forKey: WalkthroughPreferences.showOnLaunchKey)
        expect(WalkthroughPreferences.shouldShowOnLaunch(in: defaults))
        WalkthroughPreferences.didShow(in: defaults)
        expect(!WalkthroughPreferences.shouldShowOnLaunch(in: defaults))
        defaults.set(true, forKey: WalkthroughPreferences.showOnLaunchKey)
        WalkthroughPreferences.didShow(in: defaults)
        expect(WalkthroughPreferences.shouldShowOnLaunch(in: defaults))
        defaults.set(false, forKey: WalkthroughPreferences.showOnLaunchKey)
        expect(!WalkthroughPreferences.shouldShowOnLaunch(in: defaults))
    }

    func testSavesHintsWithoutChangingExistingTermsOrAddingReplacements() throws {
        let original = DomainVocabulary(terms: [.init(text: "Original", hints: ["Alias"], replacements: ["old phrase"])])
        try withDictionary(JSONEncoder().encode(original)) { url in
            let count = try VocabularyStore.addHints(" Original \nAlias\nNew phrase\nnew PHRASE\n\n Another phrase ", to: url)
            expect(count == 2)
            let saved = try JSONDecoder().decode(DomainVocabulary.self, from: Data(contentsOf: url))
            expect(saved.terms.first == original.terms.first)
            expect(saved.terms.dropFirst().map(\.text) == ["New phrase", "Another phrase"])
            expect(saved.terms.dropFirst().allSatisfy { $0.replacements.isEmpty })
        }
    }

    func testMalformedDictionaryIsNeverOverwritten() throws {
        let original = Data("not valid JSON".utf8)
        try withDictionary(original) { url in
            expectThrows { _ = try VocabularyStore.addHints("New phrase", to: url) }
            let saved = try Data(contentsOf: url)
            expect(saved == original)
        }
    }

    func testFullHintListDoesNotSilentlyDiscardNewWords() throws {
        let full = DomainVocabulary(terms: (1...100).map { .init(text: "Word \($0)") })
        let original = try JSONEncoder().encode(full)
        try withDictionary(original) { url in
            expectThrows { _ = try VocabularyStore.addHints("New phrase", to: url) }
            let saved = try Data(contentsOf: url)
            expect(saved == original)
        }
    }

    private func withDictionary(_ data: Data, check: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("dictionary.json")
        try data.write(to: url)
        try check(url)
    }
}
