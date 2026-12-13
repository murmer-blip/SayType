import Foundation

/// Unified transcript post-processor for Bilingual (Qwen3) mode only.
/// Pipeline order:
/// 1. Compact Apple-parity emoji replacement (`CompactEmojiCatalog`)
/// 2. Clause-bounded spoken formatting & punctuation (`SpokenCommandFormatter`)
/// 3. Domain vocabulary phrase rewrites (`DomainVocabulary.rewrite(_:)`)
public enum BilingualTranscriptPostProcessor {
    public static func process(_ rawText: String, vocabulary: DomainVocabulary) -> String {
        guard !rawText.isEmpty else { return rawText }
        let withEmoji = CompactEmojiCatalog.replaceEmojiCommands(in: rawText)
        let withCommands = SpokenCommandFormatter.format(withEmoji)
        return vocabulary.rewrite(withCommands)
    }
}
