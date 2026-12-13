import Foundation
import MLX

public struct Qwen3ASRQuantizationConfig: Decodable, Sendable, Equatable {
    public let groupSize: Int
    public let bits: Int
    public let mode: String

    enum CodingKeys: String, CodingKey {
        case groupSize = "group_size"
        case bits
        case mode
    }

    public init(groupSize: Int = 64, bits: Int = 4, mode: String = "affine") {
        self.groupSize = groupSize
        self.bits = bits
        self.mode = mode
    }

    var mlxMode: QuantizationMode {
        QuantizationMode(rawValue: mode) ?? .affine
    }
}

public struct Qwen3ASRAudioConfig: Decodable, Sendable, Equatable {
    public let numMelBins: Int
    public let encoderLayers: Int
    public let encoderAttentionHeads: Int
    public let encoderFFNDim: Int
    public let dModel: Int
    public let downsampleHiddenSize: Int
    public let maxSourcePositions: Int
    public let nWindow: Int
    public let nWindowInfer: Int
    public let convChunkSize: Int
    public let outputDim: Int
    public let scaleEmbedding: Bool

    enum CodingKeys: String, CodingKey {
        case numMelBins = "num_mel_bins"
        case encoderLayers = "encoder_layers"
        case encoderAttentionHeads = "encoder_attention_heads"
        case encoderFFNDim = "encoder_ffn_dim"
        case dModel = "d_model"
        case downsampleHiddenSize = "downsample_hidden_size"
        case maxSourcePositions = "max_source_positions"
        case nWindow = "n_window"
        case nWindowInfer = "n_window_infer"
        case convChunkSize = "conv_chunksize"
        case outputDim = "output_dim"
        case scaleEmbedding = "scale_embedding"
    }

    public init(
        numMelBins: Int = 128,
        encoderLayers: Int = 18,
        encoderAttentionHeads: Int = 14,
        encoderFFNDim: Int = 3584,
        dModel: Int = 896,
        downsampleHiddenSize: Int = 480,
        maxSourcePositions: Int = 1500,
        nWindow: Int = 50,
        nWindowInfer: Int = 800,
        convChunkSize: Int = 500,
        outputDim: Int = 1024,
        scaleEmbedding: Bool = false
    ) {
        self.numMelBins = numMelBins
        self.encoderLayers = encoderLayers
        self.encoderAttentionHeads = encoderAttentionHeads
        self.encoderFFNDim = encoderFFNDim
        self.dModel = dModel
        self.downsampleHiddenSize = downsampleHiddenSize
        self.maxSourcePositions = maxSourcePositions
        self.nWindow = nWindow
        self.nWindowInfer = nWindowInfer
        self.convChunkSize = convChunkSize
        self.outputDim = outputDim
        self.scaleEmbedding = scaleEmbedding
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.numMelBins = try c.decodeIfPresent(Int.self, forKey: .numMelBins) ?? 128
        self.encoderLayers = try c.decodeIfPresent(Int.self, forKey: .encoderLayers) ?? 18
        self.encoderAttentionHeads = try c.decodeIfPresent(Int.self, forKey: .encoderAttentionHeads) ?? 14
        self.encoderFFNDim = try c.decodeIfPresent(Int.self, forKey: .encoderFFNDim) ?? 3584
        self.dModel = try c.decodeIfPresent(Int.self, forKey: .dModel) ?? 896
        self.downsampleHiddenSize = try c.decodeIfPresent(Int.self, forKey: .downsampleHiddenSize) ?? 480
        self.maxSourcePositions = try c.decodeIfPresent(Int.self, forKey: .maxSourcePositions) ?? 1500
        self.nWindow = try c.decodeIfPresent(Int.self, forKey: .nWindow) ?? 50
        self.nWindowInfer = try c.decodeIfPresent(Int.self, forKey: .nWindowInfer) ?? 800
        self.convChunkSize = try c.decodeIfPresent(Int.self, forKey: .convChunkSize) ?? 500
        self.outputDim = try c.decodeIfPresent(Int.self, forKey: .outputDim) ?? 1024
        self.scaleEmbedding = try c.decodeIfPresent(Bool.self, forKey: .scaleEmbedding) ?? false
    }
}

public struct Qwen3ASRTextConfig: Decodable, Sendable, Equatable {
    public let vocabSize: Int
    public let hiddenSize: Int
    public let intermediateSize: Int
    public let numHiddenLayers: Int
    public let numAttentionHeads: Int
    public let numKeyValueHeads: Int
    public let headDim: Int
    public let rmsNormEps: Float
    public let ropeTheta: Float
    public let tieWordEmbeddings: Bool
    public let maxPositionEmbeddings: Int

    enum CodingKeys: String, CodingKey {
        case vocabSize = "vocab_size"
        case hiddenSize = "hidden_size"
        case intermediateSize = "intermediate_size"
        case numHiddenLayers = "num_hidden_layers"
        case numAttentionHeads = "num_attention_heads"
        case numKeyValueHeads = "num_key_value_heads"
        case headDim = "head_dim"
        case rmsNormEps = "rms_norm_eps"
        case ropeTheta = "rope_theta"
        case tieWordEmbeddings = "tie_word_embeddings"
        case maxPositionEmbeddings = "max_position_embeddings"
    }

    public init(
        vocabSize: Int = 151_936,
        hiddenSize: Int = 1024,
        intermediateSize: Int = 3072,
        numHiddenLayers: Int = 28,
        numAttentionHeads: Int = 16,
        numKeyValueHeads: Int = 8,
        headDim: Int = 128,
        rmsNormEps: Float = 1e-6,
        ropeTheta: Float = 1_000_000,
        tieWordEmbeddings: Bool = true,
        maxPositionEmbeddings: Int = 65_536
    ) {
        self.vocabSize = vocabSize
        self.hiddenSize = hiddenSize
        self.intermediateSize = intermediateSize
        self.numHiddenLayers = numHiddenLayers
        self.numAttentionHeads = numAttentionHeads
        self.numKeyValueHeads = numKeyValueHeads
        self.headDim = headDim
        self.rmsNormEps = rmsNormEps
        self.ropeTheta = ropeTheta
        self.tieWordEmbeddings = tieWordEmbeddings
        self.maxPositionEmbeddings = maxPositionEmbeddings
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.vocabSize = try c.decodeIfPresent(Int.self, forKey: .vocabSize) ?? 151_936
        self.hiddenSize = try c.decodeIfPresent(Int.self, forKey: .hiddenSize) ?? 1024
        self.intermediateSize = try c.decodeIfPresent(Int.self, forKey: .intermediateSize) ?? 3072
        self.numHiddenLayers = try c.decodeIfPresent(Int.self, forKey: .numHiddenLayers) ?? 28
        self.numAttentionHeads = try c.decodeIfPresent(Int.self, forKey: .numAttentionHeads) ?? 16
        self.numKeyValueHeads = try c.decodeIfPresent(Int.self, forKey: .numKeyValueHeads) ?? 8
        self.headDim = try c.decodeIfPresent(Int.self, forKey: .headDim) ?? 128
        self.rmsNormEps = try c.decodeIfPresent(Float.self, forKey: .rmsNormEps) ?? 1e-6
        self.ropeTheta = try c.decodeIfPresent(Float.self, forKey: .ropeTheta) ?? 1_000_000
        self.tieWordEmbeddings = try c.decodeIfPresent(Bool.self, forKey: .tieWordEmbeddings) ?? true
        self.maxPositionEmbeddings = try c.decodeIfPresent(Int.self, forKey: .maxPositionEmbeddings) ?? 65_536
    }
}

public struct Qwen3ASRConfig: Sendable, Equatable {
    public static let sampleRate: Int = 16_000
    public static let imStartTokenId: Int = 151_644
    public static let imEndTokenId: Int = 151_645
    public static let endoftextTokenId: Int = 151_643
    public static let asrTextTokenId: Int = 151_704

    public let audioConfig: Qwen3ASRAudioConfig
    public let textConfig: Qwen3ASRTextConfig
    public let quantization: Qwen3ASRQuantizationConfig
    public let audioStartTokenId: Int
    public let audioEndTokenId: Int
    public let audioTokenId: Int
    public let supportLanguages: [String]

    public init(
        audioConfig: Qwen3ASRAudioConfig = Qwen3ASRAudioConfig(),
        textConfig: Qwen3ASRTextConfig = Qwen3ASRTextConfig(),
        quantization: Qwen3ASRQuantizationConfig = Qwen3ASRQuantizationConfig(),
        audioStartTokenId: Int = 151_669,
        audioEndTokenId: Int = 151_670,
        audioTokenId: Int = 151_676,
        supportLanguages: [String] = ["Chinese", "English"]
    ) {
        self.audioConfig = audioConfig
        self.textConfig = textConfig
        self.quantization = quantization
        self.audioStartTokenId = audioStartTokenId
        self.audioEndTokenId = audioEndTokenId
        self.audioTokenId = audioTokenId
        self.supportLanguages = supportLanguages
    }

    private struct RawRootConfig: Decodable {
        let quantization: Qwen3ASRQuantizationConfig?
        let quantizationConfig: Qwen3ASRQuantizationConfig?
        let supportLanguages: [String]?
        let thinkerConfig: RawThinkerConfig?

        enum CodingKeys: String, CodingKey {
            case quantization
            case quantizationConfig = "quantization_config"
            case supportLanguages = "support_languages"
            case thinkerConfig = "thinker_config"
        }
    }

    private struct RawThinkerConfig: Decodable {
        let audioConfig: Qwen3ASRAudioConfig?
        let textConfig: Qwen3ASRTextConfig?
        let audioStartTokenId: Int?
        let audioEndTokenId: Int?
        let audioTokenId: Int?

        enum CodingKeys: String, CodingKey {
            case audioConfig = "audio_config"
            case textConfig = "text_config"
            case audioStartTokenId = "audio_start_token_id"
            case audioEndTokenId = "audio_end_token_id"
            case audioTokenId = "audio_token_id"
        }
    }

    public static func load(from directory: URL) throws -> Qwen3ASRConfig {
        let url = directory.appendingPathComponent("config.json", isDirectory: false)
        let data = try Data(contentsOf: url)
        let raw = try JSONDecoder().decode(RawRootConfig.self, from: data)
        let thinker = raw.thinkerConfig
        return Qwen3ASRConfig(
            audioConfig: thinker?.audioConfig ?? Qwen3ASRAudioConfig(),
            textConfig: thinker?.textConfig ?? Qwen3ASRTextConfig(),
            quantization: raw.quantization ?? raw.quantizationConfig ?? Qwen3ASRQuantizationConfig(),
            audioStartTokenId: thinker?.audioStartTokenId ?? 151_669,
            audioEndTokenId: thinker?.audioEndTokenId ?? 151_670,
            audioTokenId: thinker?.audioTokenId ?? 151_676,
            supportLanguages: raw.supportLanguages ?? ["Chinese", "English"]
        )
    }

    private static let isoLanguageCodes: [String: String] = [
        "ar": "Arabic", "cs": "Czech", "da": "Danish", "de": "German",
        "el": "Greek", "en": "English", "es": "Spanish", "fa": "Persian",
        "fi": "Finnish", "fil": "Filipino", "fr": "French", "hi": "Hindi",
        "hu": "Hungarian", "id": "Indonesian", "it": "Italian", "ja": "Japanese",
        "ko": "Korean", "mk": "Macedonian", "ms": "Malay", "nl": "Dutch",
        "pl": "Polish", "pt": "Portuguese", "ro": "Romanian", "ru": "Russian",
        "sv": "Swedish", "th": "Thai", "tl": "Filipino", "tr": "Turkish",
        "vi": "Vietnamese", "yue": "Cantonese", "zh": "Chinese",
    ]

    public func normalizeLanguage(_ language: String?) -> String? {
        guard let raw = language?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let key = raw.lowercased().replacingOccurrences(of: "_", with: "-")
        for supported in supportLanguages where supported.lowercased() == key {
            return supported
        }
        let subtags = key.split(separator: "-").map(String.init)
        if subtags.count >= 2 && subtags[0] == "zh" && subtags[1] == "yue" {
            return "Cantonese"
        }
        if let first = subtags.first, let mapped = Self.isoLanguageCodes[first] {
            return mapped
        }
        return raw
    }

    /// Parses Qwen3-ASR's `language <Lang><asr_text><transcript>` output format.
    public func parseASROutput(_ rawText: String) -> (language: String?, text: String) {
        let marker = "<asr_text>"
        if rawText.hasPrefix("language "), let markerRange = rawText.range(of: marker) {
            let langStart = rawText.index(rawText.startIndex, offsetBy: "language ".count)
            let rawLang = String(rawText[langStart..<markerRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let transcript = String(rawText[markerRange.upperBound...])
            if rawLang.lowercased() == "none" {
                return (nil, transcript)
            }
            return (normalizeLanguage(rawLang), transcript)
        }
        if let markerRange = rawText.range(of: marker) {
            return (nil, String(rawText[markerRange.upperBound...]))
        }
        return (nil, rawText)
    }
}
