import Foundation

public struct DomainVocabulary: Codable, Equatable, Sendable {
    public struct Term: Codable, Equatable, Sendable {
        public var text: String
        public var hints: [String]
        public var replacements: [String]

        public init(text: String, hints: [String] = [], replacements: [String] = []) {
            self.text = text
            self.hints = hints
            self.replacements = replacements
        }

        private enum CodingKeys: String, CodingKey {
            case text
            case hints
            case replacements = "replace"
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            text = try container.decode(String.self, forKey: .text)
            hints = try container.decodeIfPresent([String].self, forKey: .hints) ?? []
            replacements = try container.decodeIfPresent([String].self, forKey: .replacements) ?? []
        }
    }

    public static let maximumRecognitionHints = 100
    public static let maximumBilingualPromptHints = 30

    static let nonCJKWordCharacterClass = #"[\p{L}\p{N}_&&[^\p{Han}\p{Hiragana}\p{Katakana}]]"#

    public static let builtIn = DomainVocabulary()

    public var terms: [Term]

    public init(terms: [Term] = []) {
        self.terms = terms
    }

    public var recognitionHints: [String] {
        var hints: [String] = []
        var seen: Set<String> = []

        for term in terms {
            appendUniqueHint(term.text, to: &hints, seen: &seen)
            for hint in term.hints {
                appendUniqueHint(hint, to: &hints, seen: &seen)
            }
        }

        return Array(hints.prefix(Self.maximumRecognitionHints))
    }

    public var bilingualPromptHints: [String] {
        var hints: [String] = []
        var seen: Set<String> = []

        for term in terms {
            appendUniqueHint(term.text, to: &hints, seen: &seen)
            if hints.count >= Self.maximumBilingualPromptHints {
                break
            }
        }

        return hints
    }

    public func bilingualContextPrompt(verbatimCue: String? = nil) -> String {
        let cleanedCue = verbatimCue.map(normalize) ?? ""
        let hints = bilingualPromptHints.joined(separator: ", ")

        switch (cleanedCue.isEmpty, hints.isEmpty) {
        case (true, true):
            return ""
        case (false, true):
            return cleanedCue
        case (true, false):
            return hints
        case (false, false):
            return "\(cleanedCue)\n\(hints)"
        }
    }

    public static func replacementRegexPattern(for phrase: String) -> String? {
        let normalizedPhrase = normalize(phrase)
        let tokens = normalizedPhrase.split(separator: " ").map(String.init)
        guard !tokens.isEmpty,
              let firstScalar = normalizedPhrase.unicodeScalars.first,
              let lastScalar = normalizedPhrase.unicodeScalars.last else {
            return nil
        }

        let startsWithCJK = isCJKScriptScalar(firstScalar)
        let endsWithCJK = isCJKScriptScalar(lastScalar)
        if startsWithCJK && endsWithCJK
            && normalizedPhrase.unicodeScalars.allSatisfy(isCJKScriptScalar)
            && normalizedPhrase.unicodeScalars.count < 2
        {
            return nil
        }

        let body = tokens
            .map(NSRegularExpression.escapedPattern(for:))
            // Match horizontal spaces only; never consume a line break or tab.
            .joined(separator: #"\p{Zs}+"#)
        let leadingBoundary = startsWithCJK ? "" : "(?<!\(nonCJKWordCharacterClass))"
        let trailingBoundary = endsWithCJK ? "" : "(?!\(nonCJKWordCharacterClass))"
        return "(?i)" + leadingBoundary + body + trailingBoundary
    }

    public func rewrite(_ text: String) -> String {
        var rewritten = text
        for term in terms {
            for phrase in term.replacements.sorted(by: shouldPreferForReplacement) {
                rewritten = replace(phrase: phrase, with: term.text, in: rewritten)
            }
        }
        return rewritten
    }

    private func appendUniqueHint(_ hint: String, to hints: inout [String], seen: inout Set<String>) {
        let cleaned = normalize(hint)
        guard !cleaned.isEmpty else { return }

        let key = cleaned.lowercased()
        guard seen.insert(key).inserted else { return }

        hints.append(cleaned)
    }

    private func shouldPreferForReplacement(_ lhs: String, _ rhs: String) -> Bool {
        let left = normalize(lhs)
        let right = normalize(rhs)
        if left.count == right.count {
            return left < right
        }
        return left.count > right.count
    }

    private func replace(phrase: String, with replacement: String, in text: String) -> String {
        guard let pattern = Self.replacementRegexPattern(for: phrase),
              let expression = try? NSRegularExpression(pattern: pattern) else {
            return text
        }

        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return expression.stringByReplacingMatches(
            in: text,
            options: [],
            range: range,
            withTemplate: NSRegularExpression.escapedTemplate(for: replacement)
        )
    }
}

func isCJKScriptScalar(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x2E80...0x2FDF,
         0x3005, 0x3007, 0x3021...0x3029, 0x3038...0x303B,
         0x3041...0x3096, 0x309D...0x309F,
         0x30A1...0x30FA, 0x30FD...0x30FF,
         0x31F0...0x31FF,
         0x3400...0x4DBF,
         0x4E00...0x9FFF,
         0xF900...0xFAFF,
         0xFF66...0xFF9D,
         0x20000...0x2EBEF,
         0x30000...0x323AF:
        return true
    default:
        return false
    }
}
