import Foundation

public struct TranscriptAssembler: Equatable, Sendable {
    private var finalizedSegments: [String] = []
    private var volatileText = ""
    /// Raw finalized text not yet released for live typing.
    private var pendingFinalizedText = ""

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
        pendingFinalizedText = ""
    }

    /// Records a finalized segment for live typing. Whitespace is kept exactly.
    public mutating func appendFinalSegment(_ rawText: String) {
        accept(text: rawText, isFinal: true)
        pendingFinalizedText += rawText
    }

    /// Returns rewritten text that later segments can no longer change.
    public mutating func drainReleasableDelta(vocabulary: DomainVocabulary) -> String {
        guard !pendingFinalizedText.isEmpty else { return "" }
        let holdbackWordCount = max(0, vocabulary.maxReplacementWordCount - 1)
        guard holdbackWordCount > 0 else {
            defer { pendingFinalizedText = "" }
            return vocabulary.rewrite(pendingFinalizedText)
        }

        let starts = DomainVocabulary.replacementWordStarts(in: pendingFinalizedText)
        guard starts.count > holdbackWordCount else { return "" }

        // Move the cut left until it does not split a replacement.
        let whole = vocabulary.rewrite(pendingFinalizedText)
        var wordIndex = starts.count - holdbackWordCount
        while wordIndex > 0 {
            let cut = starts[wordIndex]
            let head = vocabulary.rewrite(String(pendingFinalizedText[..<cut]))
            let tail = vocabulary.rewrite(String(pendingFinalizedText[cut...]))
            if head + tail == whole {
                pendingFinalizedText = String(pendingFinalizedText[cut...])
                return head
            }
            wordIndex -= 1
        }
        return ""
    }

    /// Returns everything not yet released. Call once, after recognition has finished.
    public mutating func drainRemaining(vocabulary: DomainVocabulary) -> String {
        defer {
            pendingFinalizedText = ""
            volatileText = ""
        }
        return vocabulary.rewrite(pendingFinalizedText + volatileText)
    }
}

public func normalize(_ text: String) -> String {
    text
        .split(whereSeparator: \.isWhitespace)
        .joined(separator: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
}
