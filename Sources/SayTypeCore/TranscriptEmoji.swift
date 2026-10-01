import Foundation

public enum TranscriptEmoji {
    // Sentence punctuation bounds a command. Commas, hyphens and apostrophes inside
    // descriptions are accepted because dictation may introduce them automatically.
    private static let command = try! NSRegularExpression(pattern:
        #"(?i)(?<![\p{L}\p{N}_])(?:(literal\s+))?insert[\s,]+((?:(?!\binsert\b|\bemoji\b)[\p{L}\p{N}\s,'’:&-])+?)[\s,]+emoji(?![\p{L}\p{N}_])"#
    )

    /// Rewrites only finalized text. Unknown commands and surrounding punctuation survive.
    public static func rewrite(_ text: String, catalog: EmojiCatalog = .bundled) -> String {
        let matches = command.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text))
        let rewritten = NSMutableString(string: text)
        for match in matches.reversed() {
            guard let descriptionRange = Range(match.range(at: 2), in: text) else { continue }
            let description = String(text[descriptionRange])
            guard description.split(whereSeparator: \.isWhitespace).count <= 16 else { continue }
            if match.range(at: 1).location != NSNotFound {
                // "literal insert Taiwan emoji" produces the actual words "insert Taiwan emoji".
                rewritten.replaceCharacters(in: match.range(at: 1), with: "")
            } else if let emoji = catalog.bestMatch(for: description) {
                rewritten.replaceCharacters(in: match.range, with: emoji)
            }
        }
        return rewritten as String
    }
}
