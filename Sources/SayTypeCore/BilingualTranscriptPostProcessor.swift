import Foundation

/// Unified transcript post-processor for Bilingual (Qwen3) mode only.
/// Pipeline order:
/// 1. Protect `"literal <command/emoji>"` spans (stripping `"literal "`)
/// 2. Compact Apple-parity emoji replacement (`CompactEmojiCatalog`)
/// 3. Clause-bounded spoken formatting & punctuation (`SpokenCommandFormatter`)
/// 4. Restore protected literal spans
/// 5. Domain vocabulary phrase rewrites (`DomainVocabulary.rewrite(_:)`)
public enum BilingualTranscriptPostProcessor {
    static let cjkLiteralClosingSentinel: Unicode.Scalar = "\u{E002}"

    private static let literalPrefixRegex = try! NSRegularExpression(
        pattern: "(?i)(?<!\(DomainVocabulary.nonCJKWordCharacterClass))literal\\p{Zs}+"
    )

    public static func process(_ rawText: String, vocabulary: DomainVocabulary) -> String {
        guard !rawText.isEmpty else { return rawText }

        let (protectedText, placeholders) = protectLiteralSpans(in: rawText)
        let withEmoji = CompactEmojiCatalog.replaceEmojiCommands(in: protectedText)
        let withCommands = SpokenCommandFormatter.format(withEmoji)
        let restored = restoreProtectedSpans(in: withCommands, placeholders: placeholders)
        return vocabulary.rewrite(restored)
    }

    private static func protectLiteralSpans(
        in text: String
    ) -> (text: String, placeholders: [(token: String, literal: String)]) {
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = literalPrefixRegex.matches(in: text, options: [], range: fullRange)
        guard !matches.isEmpty else { return (text, []) }

        var sentinelPrefix = "\u{E000}ST"
        while text.contains(sentinelPrefix) {
            sentinelPrefix.append("X")
        }

        var output = ""
        var cursor = text.startIndex
        var placeholders: [(token: String, literal: String)] = []

        for match in matches {
            guard let prefixRange = Range(match.range, in: text),
                  prefixRange.lowerBound >= cursor else {
                continue
            }

            let phraseStart = prefixRange.upperBound
            guard let phraseEnd = matchLiteralTargetEnd(in: text, startingAt: phraseStart) else {
                continue
            }

            output.append(contentsOf: text[cursor..<prefixRange.lowerBound])
            let literal = String(text[phraseStart..<phraseEnd])
            let endsWithCJK = literal.unicodeScalars.last.map(isCJKScriptScalar) ?? false
            let closingSentinel = endsWithCJK ? String(cjkLiteralClosingSentinel) : "\u{E001}"
            let token = "\(sentinelPrefix)\(placeholders.count)\(closingSentinel)"
            placeholders.append((token: token, literal: literal))
            output.append(token)
            cursor = phraseEnd
        }

        guard !placeholders.isEmpty else { return (text, []) }
        output.append(contentsOf: text[cursor..<text.endIndex])
        return (output, placeholders)
    }

    private static func matchLiteralTargetEnd(in text: String, startingAt start: String.Index) -> String.Index? {
        let commandEnd = SpokenCommandFormatter.matchLiteralSpokenCommand(in: text, startingAt: start)
        let emojiEnd = CompactEmojiCatalog.matchLiteralEmojiCommand(in: text, startingAt: start)
        switch (commandEnd, emojiEnd) {
        case let (lhs?, rhs?):
            return lhs >= rhs ? lhs : rhs
        case let (lhs?, nil):
            return lhs
        case let (nil, rhs?):
            return rhs
        case (nil, nil):
            return nil
        }
    }

    private static func restoreProtectedSpans(
        in text: String,
        placeholders: [(token: String, literal: String)]
    ) -> String {
        guard !placeholders.isEmpty else { return text }
        var restored = text
        for entry in placeholders {
            restored = restored.replacingOccurrences(of: entry.token, with: entry.literal)
        }
        return restored
    }
}
