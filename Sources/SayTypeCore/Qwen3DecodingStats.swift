import Foundation

public enum Qwen3StopReason: String, Codable, CaseIterable, Sendable {
    case eos
    case repetitionGuard = "repetition_guard"
    case maxTokens = "max_tokens"

    /// Higher wins when chunks are aggregated.
    var severity: Int {
        switch self {
        case .eos: 0
        case .repetitionGuard: 1
        case .maxTokens: 2
        }
    }
}

public struct Qwen3ChunkDecodingStats: Codable, Equatable, Sendable {
    /// Full prompt length: context prefix + audio + suffix, whether or not the prefix KV was cached.
    public let promptTokens: Int
    /// Tokens the decoder emitted, excluding EOS and including any tokens the guard later trimmed.
    public let generatedTokens: Int
    /// Duration-scaled budget this chunk was allowed to generate.
    public let maxTokens: Int
    public let stopReason: Qwen3StopReason

    public init(promptTokens: Int, generatedTokens: Int, maxTokens: Int, stopReason: Qwen3StopReason) {
        self.promptTokens = promptTokens
        self.generatedTokens = generatedTokens
        self.maxTokens = maxTokens
        self.stopReason = stopReason
    }
}

/// Decoding totals for one transcription. Contains counts only, never text or token IDs.
public struct Qwen3DecodingStats: Equatable, Sendable {
    public private(set) var perChunk: [Qwen3ChunkDecodingStats]

    public init(perChunk: [Qwen3ChunkDecodingStats] = []) {
        self.perChunk = perChunk
    }

    public mutating func append(_ chunk: Qwen3ChunkDecodingStats) {
        perChunk.append(chunk)
    }

    /// Adds another decode from the same session, in order.
    public mutating func append(contentsOf other: Qwen3DecodingStats) {
        perChunk.append(contentsOf: other.perChunk)
    }

    public var chunks: Int { perChunk.count }
    public var promptTokens: Int { perChunk.reduce(0) { $0 + $1.promptTokens } }
    public var generatedTokens: Int { perChunk.reduce(0) { $0 + $1.generatedTokens } }
    public var maxTokens: Int { perChunk.reduce(0) { $0 + $1.maxTokens } }
    /// Worst chunk outcome; `nil` when every chunk was skipped as silence.
    public var stopReason: Qwen3StopReason? {
        perChunk.map(\.stopReason).max { $0.severity < $1.severity }
    }

    /// Fixed length, however many segments a live session decoded.
    public var summaryDescription: String {
        "chunks=\(chunks) promptTok=\(promptTokens) genTok=\(generatedTokens) maxTok=\(maxTokens) stopReason=\(stopReason?.rawValue ?? "none")"
    }

    public var logDescription: String {
        var line = summaryDescription
        if chunks > 1 {
            line += " chunkStops=" + perChunk.map(\.stopReason.rawValue).joined(separator: ",")
        }
        return line
    }

    /// The language label is parsed out of model output, so malformed output could carry transcript
    /// words into it. Only labels the model is documented to emit may reach the log.
    public static func logSafeLanguage(_ language: String?) -> String {
        guard let language else { return "unknown" }
        return supportedLanguages.contains(language) ? language : "other"
    }

    private static let supportedLanguages: Set<String> = [
        "Chinese", "English", "Cantonese", "Arabic", "German", "French", "Spanish", "Portuguese",
        "Indonesian", "Italian", "Korean", "Russian", "Thai", "Vietnamese", "Japanese", "Turkish",
        "Hindi", "Malay", "Dutch", "Swedish", "Danish", "Finnish", "Polish", "Czech", "Filipino",
        "Persian", "Greek", "Romanian", "Hungarian", "Macedonian",
    ]
}
