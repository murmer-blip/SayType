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

    private struct CompiledReplacementRule: Sendable {
        let expression: NSRegularExpression
        let template: String
        let wordCount: Int
    }

    public static let maximumRecognitionHints = 100
    public static let maximumBilingualPromptHints = 30

    static let nonCJKWordCharacterClass = #"[\p{L}\p{N}_&&[^\p{Han}\p{Hiragana}\p{Katakana}]]"#

    public static let builtIn = DomainVocabulary()

    public var terms: [Term] {
        didSet {
            compiledRules = Self.compileRules(for: terms)
        }
    }

    private var compiledRules: [CompiledReplacementRule]

    private enum CodingKeys: String, CodingKey {
        case terms
    }

    public init(terms: [Term] = []) {
        self.terms = terms
        self.compiledRules = Self.compileRules(for: terms)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedTerms = try container.decode([Term].self, forKey: .terms)
        self.terms = decodedTerms
        self.compiledRules = Self.compileRules(for: decodedTerms)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(terms, forKey: .terms)
    }

    public static func == (lhs: DomainVocabulary, rhs: DomainVocabulary) -> Bool {
        lhs.terms == rhs.terms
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

    public func bilingualContextPrompt() -> String {
        bilingualPromptHints.joined(separator: ", ")
    }

    /// Words in the longest active replacement phrase, or 0 with hints only.
    /// Each CJK character counts as one word, because those scripts do not use spaces.
    public var maxReplacementWordCount: Int {
        compiledRules.reduce(0) { max($0, $1.wordCount) }
    }

    /// Start of each word, counted the same way for phrases and transcripts.
    static func replacementWordStarts(in text: String) -> [String.Index] {
        var starts: [String.Index] = []
        var isInsideWord = false
        for index in text.indices {
            let character = text[index]
            if character.isWhitespace {
                isInsideWord = false
            } else if let scalar = character.unicodeScalars.first, isCJKScriptScalar(scalar) {
                starts.append(index)
                isInsideWord = false
            } else if !isInsideWord {
                starts.append(index)
                isInsideWord = true
            }
        }
        return starts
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
        guard !text.isEmpty, !compiledRules.isEmpty else {
            return text
        }

        var rewritten = text
        for rule in compiledRules {
            let range = NSRange(rewritten.startIndex..<rewritten.endIndex, in: rewritten)
            rewritten = rule.expression.stringByReplacingMatches(
                in: rewritten,
                options: [],
                range: range,
                withTemplate: rule.template
            )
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

    private static func compileRules(for terms: [Term]) -> [CompiledReplacementRule] {
        var rules: [CompiledReplacementRule] = []
        for term in terms {
            guard !term.replacements.isEmpty else { continue }
            let sortedPhrases = term.replacements
                .map { (phrase: $0, normalized: normalize($0)) }
                .sorted { lhs, rhs in
                    if lhs.normalized.count == rhs.normalized.count {
                        return lhs.normalized < rhs.normalized
                    }
                    return lhs.normalized.count > rhs.normalized.count
                }
            let template = NSRegularExpression.escapedTemplate(for: term.text)
            for candidate in sortedPhrases {
                guard let pattern = replacementRegexPattern(for: candidate.phrase),
                      let expression = try? NSRegularExpression(pattern: pattern) else {
                    continue
                }
                rules.append(CompiledReplacementRule(
                    expression: expression,
                    template: template,
                    wordCount: replacementWordStarts(in: candidate.normalized).count
                ))
            }
        }
        return rules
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
