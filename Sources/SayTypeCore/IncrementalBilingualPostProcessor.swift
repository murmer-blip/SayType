import Foundation

/// Live-typing counterpart of `BilingualTranscriptPostProcessor`, one per session.
public struct IncrementalBilingualPostProcessor: Sendable {
    private let vocabulary: DomainVocabulary
    private var formatterState = SpokenCommandFormatter.SessionState()
    private var joiner = BilingualChunkJoiner()

    public init(vocabulary: DomainVocabulary) {
        self.vocabulary = vocabulary
    }

    /// Returns the exact text to append. Empty when there is nothing to type.
    public mutating func process(_ rawText: String, language: String?) -> String {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let withEmoji = CompactEmojiCatalog.replaceEmojiCommands(in: trimmed)
        let withCommands = SpokenCommandFormatter.format(withEmoji, state: &formatterState)
        let delta = joiner.join(vocabulary.rewrite(withCommands), language: language)
        if let last = delta.last { formatterState.lastEmittedCharacter = last }
        return delta
    }
}
