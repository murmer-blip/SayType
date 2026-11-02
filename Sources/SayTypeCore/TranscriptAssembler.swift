import Foundation

public struct TranscriptAssembler: Equatable, Sendable {
    private var finalizedSegments: [String] = []
    private var volatileText = ""

    public init() {}

    public var text: String {
        // Dictation results carry their own spacing, including between segments.
        // Adding separators would corrupt paragraphs, punctuation and unspaced text.
        finalizedSegments.joined() + volatileText
    }

    public mutating func accept(text rawText: String, isFinal: Bool) {
        if isFinal {
            finalizedSegments.append(rawText)
            volatileText = ""
        } else {
            volatileText = rawText
        }
    }

    public mutating func reset() {
        finalizedSegments.removeAll()
        volatileText = ""
    }
}

public func normalize(_ text: String) -> String {
    text
        .split(whereSeparator: \.isWhitespace)
        .joined(separator: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
}
