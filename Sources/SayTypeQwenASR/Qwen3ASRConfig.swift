import Foundation
import MLX

struct Qwen3ASRQuantizationConfig: Sendable, Equatable {
    let groupSize: Int
    let bits: Int
    let mode: String
    var mlxMode: QuantizationMode { QuantizationMode(rawValue: mode) ?? .affine }
}

struct Qwen3ASRAudioConfig: Sendable, Equatable {
    let numMelBins: Int
    let encoderLayers: Int
    let encoderAttentionHeads: Int
    let encoderFfnDim: Int
    let dModel: Int
    let downsampleHiddenSize: Int
    let maxSourcePositions: Int
    let nWindow: Int
    let nWindowInfer: Int
    let convChunksize: Int
    let outputDim: Int
}

struct Qwen3ASRTextConfig: Sendable, Equatable {
    let vocabSize: Int
    let hiddenSize: Int
    let intermediateSize: Int
    let numHiddenLayers: Int
    let numAttentionHeads: Int
    let numKeyValueHeads: Int
    let headDim: Int
    let rmsNormEps: Float
    let ropeTheta: Float
    let tieWordEmbeddings: Bool
}

public struct Qwen3ASRConfig: Sendable, Equatable {
    public static let sampleRate: Int = 16_000
    static let imEndTokenId: Int = 151_645
    static let endoftextTokenId: Int = 151_643

    let audioConfig: Qwen3ASRAudioConfig
    let textConfig: Qwen3ASRTextConfig
    let quantization: Qwen3ASRQuantizationConfig
    let supportLanguages: [String]

    private struct RawRoot: Decodable {
        let quantization: RawQuant?
        let quantizationConfig: RawQuant?
        let supportLanguages: [String]?
        let thinkerConfig: RawThinker?

        struct RawQuant: Decodable { let groupSize: Int?; let bits: Int?; let mode: String? }
        struct RawThinker: Decodable { let audioConfig: RawAudio?; let textConfig: RawText? }
        struct RawAudio: Decodable {
            let numMelBins, encoderLayers, encoderAttentionHeads, encoderFfnDim, dModel: Int?
            let downsampleHiddenSize, maxSourcePositions, nWindow, nWindowInfer, convChunksize, outputDim: Int?
        }
        struct RawText: Decodable {
            let vocabSize, hiddenSize, intermediateSize, numHiddenLayers, numAttentionHeads, numKeyValueHeads, headDim: Int?
            let rmsNormEps, ropeTheta: Float?
            let tieWordEmbeddings: Bool?
        }
    }

    static func load(from directory: URL) throws -> Qwen3ASRConfig {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let raw = try decoder.decode(RawRoot.self, from: Data(contentsOf: directory.appendingPathComponent("config.json")))
        let a = raw.thinkerConfig?.audioConfig
        let t = raw.thinkerConfig?.textConfig
        let q = raw.quantization ?? raw.quantizationConfig

        return Qwen3ASRConfig(
            audioConfig: Qwen3ASRAudioConfig(
                numMelBins: a?.numMelBins ?? 128,
                encoderLayers: a?.encoderLayers ?? 18,
                encoderAttentionHeads: a?.encoderAttentionHeads ?? 14,
                encoderFfnDim: a?.encoderFfnDim ?? 3584,
                dModel: a?.dModel ?? 896,
                downsampleHiddenSize: a?.downsampleHiddenSize ?? 480,
                maxSourcePositions: a?.maxSourcePositions ?? 1500,
                nWindow: a?.nWindow ?? 50,
                nWindowInfer: a?.nWindowInfer ?? 800,
                convChunksize: a?.convChunksize ?? 500,
                outputDim: a?.outputDim ?? 1024
            ),
            textConfig: Qwen3ASRTextConfig(
                vocabSize: t?.vocabSize ?? 151_936,
                hiddenSize: t?.hiddenSize ?? 1024,
                intermediateSize: t?.intermediateSize ?? 3072,
                numHiddenLayers: t?.numHiddenLayers ?? 28,
                numAttentionHeads: t?.numAttentionHeads ?? 16,
                numKeyValueHeads: t?.numKeyValueHeads ?? 8,
                headDim: t?.headDim ?? 128,
                rmsNormEps: t?.rmsNormEps ?? 1e-6,
                ropeTheta: t?.ropeTheta ?? 1_000_000,
                tieWordEmbeddings: t?.tieWordEmbeddings ?? true
            ),
            quantization: Qwen3ASRQuantizationConfig(
                groupSize: q?.groupSize ?? 64,
                bits: q?.bits ?? 4,
                mode: q?.mode ?? "affine"
            ),
            supportLanguages: raw.supportLanguages ?? ["Chinese", "English"]
        )
    }

    func normalizeLanguage(_ language: String?) -> String? {
        guard let raw = language?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let key = raw.lowercased()
        return supportLanguages.first { $0.lowercased() == key } ?? raw
    }

    /// Parses Qwen3-ASR's `language <Lang><asr_text><transcript>` output format.
    func parseASROutput(_ rawText: String) -> (language: String?, text: String) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let marker = "<asr_text>"
        if trimmed.hasPrefix("language "), let markerRange = trimmed.range(of: marker) {
            let langStart = trimmed.index(trimmed.startIndex, offsetBy: "language ".count)
            let rawLang = String(trimmed[langStart..<markerRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let transcript = String(trimmed[markerRange.upperBound...])
            return (rawLang.lowercased() == "none" ? nil : normalizeLanguage(rawLang), transcript)
        }
        if let markerRange = trimmed.range(of: marker) {
            return (nil, String(trimmed[markerRange.upperBound...]))
        }
        if trimmed.lowercased().hasPrefix("language "),
           trimmed.dropFirst("language ".count).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "none" {
            return (nil, "")
        }
        return (nil, trimmed)
    }
}
