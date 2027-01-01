import Foundation
import MLX
import MLXNN
import SayTypeCore

public enum Qwen3ASRModelError: Error, LocalizedError {
    case missingModelFile(URL)

    public var errorDescription: String? {
        switch self {
        case .missingModelFile:
            return "Bilingual model files are missing. Download it again from the menu."
        }
    }
}

/// Holds single-entry evaluated prefix KV snapshots (keyed by `context`) and suffix embeddings
/// (keyed by `normalizedLanguage`). Owned by `LoadedQwen3ASR` and strictly serialized on `mlxQueue`.
final class Qwen3PromptCache {
    struct PrefixEntry {
        let context: String
        let tokenCount: Int
        let embedDType: DType
        let layerSnapshots: [(keys: MLXArray, values: MLXArray)]
    }

    struct SuffixEntry {
        let normalizedLanguage: String?
        let tokenCount: Int
        let embeds: MLXArray
    }

    private(set) var prefix: PrefixEntry?
    private(set) var suffix: SuffixEntry?

    func setPrefix(_ entry: PrefixEntry) {
        prefix = entry
    }

    func setSuffix(_ entry: SuffixEntry) {
        suffix = entry
    }

    func clear() {
        prefix = nil
        suffix = nil
    }
}

/// Complete Qwen3-ASR-0.6B-4bit model (audio encoder + quantized Qwen3 text decoder).
/// All methods are synchronous and MUST be called on the runtime's dedicated serial MLX queue.
final class Qwen3ASRModel: Module {
    let config: Qwen3ASRConfig

    @ModuleInfo(key: "audio_tower") var audioTower: Qwen3ASRAudioEncoder
    @ModuleInfo(key: "model") var model: Qwen3ASRTextModel
    @ModuleInfo(key: "lm_head") var lmHead: Linear?

    init(config: Qwen3ASRConfig) {
        self.config = config
        self._audioTower.wrappedValue = Qwen3ASRAudioEncoder(config: config.audioConfig)
        self._model.wrappedValue = Qwen3ASRTextModel(config: config.textConfig)
        if config.textConfig.tieWordEmbeddings {
            self._lmHead.wrappedValue = nil
        } else {
            self._lmHead.wrappedValue = Linear(
                config.textConfig.hiddenSize,
                config.textConfig.vocabSize,
                bias: false
            )
        }
    }

    static func load(from directory: URL) throws -> (model: Qwen3ASRModel, tokenizer: Qwen2BPETokenizer) {
        let weightsURL = directory.appendingPathComponent("model.safetensors", isDirectory: false)
        guard FileManager.default.fileExists(atPath: weightsURL.path) else {
            throw Qwen3ASRModelError.missingModelFile(weightsURL)
        }

        let config = try Qwen3ASRConfig.load(from: directory)
        let tokenizer = try Qwen2BPETokenizer(directory: directory)
        let rawWeights = try loadArrays(url: weightsURL)

        let hasThinkerPrefix = rawWeights.keys.contains { $0.hasPrefix("thinker.") }
        var sanitized: [String: MLXArray] = [:]
        sanitized.reserveCapacity(rawWeights.count)

        for (rawKey, rawValue) in rawWeights {
            var key = rawKey
            if key.hasPrefix("thinker.") {
                key.removeFirst("thinker.".count)
            }
            if config.textConfig.tieWordEmbeddings && key == "lm_head.weight" {
                continue
            }
            var value = rawValue
            if hasThinkerPrefix && key.contains("conv2d") && key.hasSuffix(".weight") && value.ndim == 4 {
                value = value.transposed(0, 2, 3, 1)
            }
            sanitized[key] = value
        }

        let asrModel = Qwen3ASRModel(config: config)

        // Dynamically quantize every layer whose sanitized path has `.scales` in safetensors.
        quantize(
            model: asrModel,
            groupSize: config.quantization.groupSize,
            bits: config.quantization.bits,
            mode: config.quantization.mlxMode,
            filter: { path, _ in
                sanitized["\(path).scales"] != nil
            }
        )

        try asrModel.update(parameters: ModuleParameters.unflattened(sanitized), verify: .all)

        // Mandatory eager materialization so parallel reload finishes GPU weight transfer while speaking.
        eval(asrModel.parameters())

        return (asrModel, tokenizer)
    }

    private func projectLogits(_ hiddenStates: MLXArray) -> MLXArray {
        if let lmHead {
            return lmHead(hiddenStates)
        }
        return model.embedTokens.asLinear(hiddenStates)
    }

    private func makeCache() -> [Qwen3KVCache] {
        (0..<config.textConfig.numHiddenLayers).map { _ in Qwen3KVCache() }
    }

    private func resolvePrefixCache(
        context: String,
        tokenizer: Qwen2BPETokenizer,
        prefillStepSize: Int,
        promptCache: Qwen3PromptCache
    ) -> (cache: [Qwen3KVCache], tokenCount: Int, embedDType: DType) {
        if let cached = promptCache.prefix, cached.context == context {
            let seeded = cached.layerSnapshots.map {
                Qwen3KVCache(seededKeys: $0.keys, seededValues: $0.values)
            }
            return (seeded, cached.tokenCount, cached.embedDType)
        }

        let prefixPrompt = "<|im_start|>system\n\(context)<|im_end|>\n<|im_start|>user\n<|audio_start|>"
        let prefixIds = tokenizer.encode(prefixPrompt)
        let prefixEmbeds = model.embedTokens(
            MLXArray(prefixIds.map(Int32.init)).expandedDimensions(axis: 0)
        )
        let prefixCache = makeCache()

        var offset = 0
        while offset < prefixIds.count {
            let stepEnd = min(offset + prefillStepSize, prefixIds.count)
            let slice = prefixEmbeds[0..., offset..<stepEnd, 0...]
            let hidden = model(inputsEmbeds: slice, cache: prefixCache)
            if stepEnd < prefixIds.count {
                eval(hidden)
            }
            offset = stepEnd
        }

        let snapshots = prefixCache.compactMap { $0.snapshot() }
        if snapshots.count == config.textConfig.numHiddenLayers {
            eval(snapshots.flatMap { [$0.keys, $0.values] })
            promptCache.setPrefix(
                Qwen3PromptCache.PrefixEntry(
                    context: context,
                    tokenCount: prefixIds.count,
                    embedDType: prefixEmbeds.dtype,
                    layerSnapshots: snapshots
                )
            )
            let seeded = snapshots.map {
                Qwen3KVCache(seededKeys: $0.keys, seededValues: $0.values)
            }
            return (seeded, prefixIds.count, prefixEmbeds.dtype)
        }

        return (prefixCache, prefixIds.count, prefixEmbeds.dtype)
    }

    private func resolveSuffixEmbeds(
        normalizedLang: String?,
        tokenizer: Qwen2BPETokenizer,
        promptCache: Qwen3PromptCache?
    ) -> (embeds: MLXArray, tokenCount: Int) {
        if let promptCache,
           let cached = promptCache.suffix,
           cached.normalizedLanguage == normalizedLang {
            return (cached.embeds, cached.tokenCount)
        }

        let assistantPrefix = normalizedLang.map { "language \($0)<asr_text>" } ?? ""
        let suffixPrompt = "<|audio_end|><|im_end|>\n<|im_start|>assistant\n\(assistantPrefix)"
        let suffixIds = tokenizer.encode(suffixPrompt)
        let suffixEmbeds = model.embedTokens(
            MLXArray(suffixIds.map(Int32.init)).expandedDimensions(axis: 0)
        )
        if let promptCache {
            eval(suffixEmbeds)
            promptCache.setSuffix(
                Qwen3PromptCache.SuffixEntry(
                    normalizedLanguage: normalizedLang,
                    tokenCount: suffixIds.count,
                    embeds: suffixEmbeds
                )
            )
        }
        return (suffixEmbeds, suffixIds.count)
    }

    /// Transcribes a single audio chunk (<= 60s) with greedy decoding (`temperature = 0.0`).
    func transcribeChunk(
        samples: [Float],
        melExtractor: Qwen3ASRMelSpectrogram,
        tokenizer: Qwen2BPETokenizer,
        context: String,
        language: String?,
        maxTokens: Int = 512,
        prefillStepSize: Int = 2048,
        promptCache: Qwen3PromptCache? = nil
    ) -> (text: String, detectedLanguage: String?, stats: Qwen3ChunkDecodingStats) {
        let inputFeatures = melExtractor.extractFeatures(from: samples) // [1, 128, T]
        let audioFeatures = audioTower(inputFeatures) // [numAudioTokens, 1024]
        eval(audioFeatures)
        let numAudioTokens = audioFeatures.dim(0)

        let normalizedLang = config.normalizeLanguage(language)
        let (suffixEmbeds, suffixTokenCount) = resolveSuffixEmbeds(
            normalizedLang: normalizedLang,
            tokenizer: tokenizer,
            promptCache: promptCache
        )

        let cache: [Qwen3KVCache]
        let embedsToPrefill: MLXArray
        let promptTokenCount: Int

        if let promptCache {
            let prefixState = resolvePrefixCache(
                context: context,
                tokenizer: tokenizer,
                prefillStepSize: prefillStepSize,
                promptCache: promptCache
            )
            cache = prefixState.cache
            let audioEmbeds = audioFeatures
                .asType(prefixState.embedDType)
                .expandedDimensions(axis: 0)
            embedsToPrefill = concatenated([audioEmbeds, suffixEmbeds], axis: 1)
            promptTokenCount = prefixState.tokenCount + numAudioTokens + suffixTokenCount
        } else {
            let prefixPrompt = "<|im_start|>system\n\(context)<|im_end|>\n<|im_start|>user\n<|audio_start|>"
            let prefixIds = tokenizer.encode(prefixPrompt)
            let prefixEmbeds = model.embedTokens(
                MLXArray(prefixIds.map(Int32.init)).expandedDimensions(axis: 0)
            )
            let audioEmbeds = audioFeatures
                .asType(prefixEmbeds.dtype)
                .expandedDimensions(axis: 0)
            cache = makeCache()
            embedsToPrefill = concatenated([prefixEmbeds, audioEmbeds, suffixEmbeds], axis: 1)
            promptTokenCount = prefixIds.count + numAudioTokens + suffixTokenCount
        }

        // Chunked prefill if remaining prompt exceeds prefillStepSize, projecting only the final position.
        let prefillCount = embedsToPrefill.dim(1)
        var prefillOffset = 0
        var lastHidden: MLXArray?
        while prefillOffset < prefillCount {
            let stepEnd = min(prefillOffset + prefillStepSize, prefillCount)
            let slice = embedsToPrefill[0..., prefillOffset..<stepEnd, 0...]
            let hidden = model(inputsEmbeds: slice, cache: cache)
            if stepEnd < prefillCount {
                eval(hidden)
            } else {
                lastHidden = hidden[0..., (hidden.dim(1) - 1)..., 0...]
            }
            prefillOffset = stepEnd
        }

        let chunkDuration = Double(samples.count) / Double(Qwen3ASRConfig.sampleRate)
        let effectiveMaxTokens = Qwen3DecodingGuard.effectiveMaxTokens(
            forAudioDurationSeconds: chunkDuration,
            ceiling: maxTokens
        )

        guard let finalPrefillHidden = lastHidden, effectiveMaxTokens > 0 else {
            return ("", normalizedLang, Qwen3ChunkDecodingStats(
                promptTokens: promptTokenCount,
                generatedTokens: 0,
                maxTokens: effectiveMaxTokens,
                stopReason: .maxTokens
            ))
        }

        let firstLogits = projectLogits(finalPrefillHidden) // [1, 1, vocab]
        var currentToken = argMax(firstLogits[0, -1, 0...], axis: -1)
        asyncEval(currentToken)

        let eosIds = tokenizer.eosTokenIds
        var generatedIds: [Int] = []
        generatedIds.reserveCapacity(min(effectiveMaxTokens, 128))
        var executedGenerationTokens = 0
        // Falling out of the loop means the budget ran out; every early exit overwrites this.
        var stopReason = Qwen3StopReason.maxTokens

        for step in 0..<effectiveMaxTokens {
            let nextToken: MLXArray?
            if step + 1 < effectiveMaxTokens {
                let nextEmbed = model.embedTokens(currentToken.reshaped(1, 1))
                let hidden = model(inputsEmbeds: nextEmbed, cache: cache)
                let logits = projectLogits(hidden)
                let candidate = argMax(logits[0, -1, 0...], axis: -1)
                asyncEval(candidate)
                nextToken = candidate
            } else {
                nextToken = nil
            }

            let tokenId = Int(currentToken.item(Int32.self))
            if eosIds.contains(tokenId) {
                stopReason = .eos
                if let nextToken {
                    eval(nextToken)
                }
                break
            }
            generatedIds.append(tokenId)
            executedGenerationTokens += 1

            if let loop = Qwen3DecodingGuard.detectRepetitionLoop(in: generatedIds) {
                let keepCount = Qwen3DecodingGuard.trimmedTokenCount(for: loop, in: generatedIds) {
                    tokenizer.decode($0, skipSpecialTokens: false)
                }
                generatedIds.removeLast(generatedIds.count - keepCount)
                stopReason = .repetitionGuard
                if let nextToken {
                    eval(nextToken)
                }
                break
            }

            if let nextToken {
                currentToken = nextToken
            }
        }

        let stats = Qwen3ChunkDecodingStats(
            promptTokens: promptTokenCount,
            generatedTokens: executedGenerationTokens,
            maxTokens: effectiveMaxTokens,
            stopReason: stopReason
        )
        let rawDecoded = tokenizer.decode(generatedIds, skipSpecialTokens: true)
        if let forcedLang = normalizedLang {
            return (rawDecoded.trimmingCharacters(in: .whitespacesAndNewlines), forcedLang, stats)
        }
        let parsed = config.parseASROutput(rawDecoded)
        return (
            parsed.text.trimmingCharacters(in: .whitespacesAndNewlines),
            parsed.language,
            stats
        )
    }

    /// Decodes one live-typing segment (at most 30 s) without splitting it. The caller checks for silence.
    func transcribeSegment(
        samples: [Float],
        melExtractor: Qwen3ASRMelSpectrogram,
        tokenizer: Qwen2BPETokenizer,
        context: String,
        language: String?,
        promptCache: Qwen3PromptCache?
    ) -> Qwen3TranscriptionOutput {
        let start = CFAbsoluteTimeGetCurrent()
        let result = transcribeChunk(
            samples: samples,
            melExtractor: melExtractor,
            tokenizer: tokenizer,
            context: context,
            language: language,
            promptCache: promptCache
        )
        return Qwen3TranscriptionOutput(
            text: result.text,
            detectedLanguage: result.detectedLanguage,
            processingSeconds: CFAbsoluteTimeGetCurrent() - start,
            audioDurationSeconds: Double(samples.count) / Double(Qwen3ASRConfig.sampleRate),
            decoding: Qwen3DecodingStats(perChunk: [result.stats])
        )
    }

    /// Transcribes arbitrary-length 16 kHz mono Float32 audio with silence guard and 60s chunking.
    func transcribe(
        samples: [Float],
        melExtractor: Qwen3ASRMelSpectrogram,
        tokenizer: Qwen2BPETokenizer,
        context: String = "",
        language: String? = nil,
        maxTokens: Int = 512,
        promptCache: Qwen3PromptCache? = nil
    ) -> Qwen3TranscriptionOutput {
        let start = CFAbsoluteTimeGetCurrent()
        let durationSeconds = Double(samples.count) / Double(Qwen3ASRConfig.sampleRate)

        if Qwen3ASRMelSpectrogram.isSilenceOrTooShort(samples) {
            return Qwen3TranscriptionOutput(
                text: "",
                detectedLanguage: nil,
                processingSeconds: CFAbsoluteTimeGetCurrent() - start,
                audioDurationSeconds: durationSeconds
            )
        }

        let chunks = Qwen3ASRMelSpectrogram.splitAudioIntoChunks(
            samples,
            sampleRate: Qwen3ASRConfig.sampleRate,
            chunkDuration: 60.0,
            minChunkDuration: 1.0,
            searchExpandSeconds: 5.0
        )

        var chunkTexts: [String] = []
        var chunkLanguages: [String?] = []
        chunkTexts.reserveCapacity(chunks.count)
        chunkLanguages.reserveCapacity(chunks.count)
        var decoding = Qwen3DecodingStats()

        for chunk in chunks {
            if Qwen3ASRMelSpectrogram.isSilenceOrTooShort(chunk.samples) {
                continue
            }
            let result = transcribeChunk(
                samples: chunk.samples,
                melExtractor: melExtractor,
                tokenizer: tokenizer,
                context: context,
                language: language,
                maxTokens: maxTokens,
                promptCache: promptCache
            )
            chunkTexts.append(result.text)
            chunkLanguages.append(result.detectedLanguage)
            decoding.append(result.stats)
        }

        let joined = Self.joinChunkTexts(chunkTexts, languages: chunkLanguages)
        let primaryLanguage = chunkLanguages.compactMap { $0 }.first
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        return Qwen3TranscriptionOutput(
            text: joined,
            detectedLanguage: primaryLanguage,
            processingSeconds: elapsed,
            audioDurationSeconds: durationSeconds,
            decoding: decoding
        )
    }

    private static func joinChunkTexts(_ texts: [String], languages: [String?]) -> String {
        var out = ""
        var prevLanguage: String?
        for (rawText, lang) in zip(texts, languages) {
            let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if !out.isEmpty, BilingualChunkJoiner.needsSpace(
                after: out.unicodeScalars.last,
                previousLanguage: prevLanguage,
                before: text.unicodeScalars.first,
                nextLanguage: lang
            ) {
                out.append(" ")
            }
            out.append(text)
            prevLanguage = lang
        }
        return out
    }
}
