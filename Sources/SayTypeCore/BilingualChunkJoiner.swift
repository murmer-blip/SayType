import Foundation

/// Adds the spacing between separately decoded chunks.
public struct BilingualChunkJoiner: Equatable, Sendable {
    public private(set) var lastEmittedScalar: Unicode.Scalar?
    public private(set) var lastDetectedLanguage: String?
    /// Straight quotes look the same at both ends, so count them.
    private var isInsideStraightQuote = false

    private static let noSpaceLanguages: Set<String> = ["Chinese", "Cantonese", "Japanese"]
    private static let openingScalars = Set("([{（［｛「『《〈【“‘".unicodeScalars)
    private static let closingScalars = Set(")]}）］｝」』》〉】”’,.!?;:…，。！？；：、".unicodeScalars)
    private static let fullWidthPunctuation = Set("，。！？；：、（）「」『』《》〈〉【】".unicodeScalars)
    private static let asciiSentencePunctuation = Set(",.!?;:".unicodeScalars)

    public init() {}

    /// The rule used for batch chunks. Keep it in step with `Qwen3ASRModel.joinChunkTexts`.
    public static func needsSpace(
        after previous: Unicode.Scalar?,
        previousLanguage: String?,
        before next: Unicode.Scalar?,
        nextLanguage: String?
    ) -> Bool {
        let isCJKBoundary = [previousLanguage, nextLanguage].contains { language in
            language.map(noSpaceLanguages.contains) ?? false
        }
        guard isCJKBoundary else { return true }
        guard let previous, let next else { return false }
        return isLatinLetter(previous) && isLatinLetter(next)
    }

    /// Returns `text` with a leading space if one is needed. Never trims.
    public mutating func join(_ text: String, language: String?) -> String {
        guard let first = text.unicodeScalars.first else { return "" }
        let joined = needsLeadingSpace(before: first, language: language) ? " " + text : text
        for scalar in text.unicodeScalars {
            if scalar == "\"" {
                isInsideStraightQuote.toggle()
            } else if scalar == "\n" {
                isInsideStraightQuote = false
            }
        }
        lastEmittedScalar = text.unicodeScalars.last
        lastDetectedLanguage = language
        return joined
    }

    private func needsLeadingSpace(before first: Unicode.Scalar, language: String?) -> Bool {
        guard let last = lastEmittedScalar else { return false }
        if last.properties.isWhitespace || first.properties.isWhitespace { return false }
        if Self.openingScalars.contains(last) || (last == "\"" && isInsideStraightQuote) { return false }
        if Self.closingScalars.contains(first) || (first == "\"" && isInsideStraightQuote) { return false }
        if Self.fullWidthPunctuation.contains(last) || Self.fullWidthPunctuation.contains(first) { return false }
        if isCJKScriptScalar(last) || isCJKScriptScalar(first) { return false }
        if Self.asciiSentencePunctuation.contains(last), Self.isLatinLetter(first) { return true }
        return Self.needsSpace(
            after: last,
            previousLanguage: lastDetectedLanguage,
            before: first,
            nextLanguage: language
        )
    }

    private static func isLatinLetter(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        return (0x0041...0x005A).contains(value)
            || (0x0061...0x007A).contains(value)
            || (0x00C0...0x024F).contains(value)
    }
}
