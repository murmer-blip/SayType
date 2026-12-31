import Foundation
import MLX
import MLXNN

final class Qwen3KVCache {
    private var keys: MLXArray?
    private var values: MLXArray?
    private(set) var offset: Int = 0
    private let step: Int
    private var isSharedSeed = false

    init(step: Int = 256) {
        self.step = step
    }

    /// Creates a fresh cache seeded from a trimmed, evaluated prefix KV snapshot.
    /// The first `update` always allocates a new buffer so the shared snapshot is never mutated.
    init(seededKeys: MLXArray, seededValues: MLXArray, step: Int = 256) {
        self.keys = seededKeys
        self.values = seededValues
        self.offset = seededKeys.dim(2)
        self.step = step
        self.isSharedSeed = true
    }

    /// Returns trimmed `(keys, values)` tensors covering `[0..<offset]` for snapshot reuse.
    func snapshot() -> (keys: MLXArray, values: MLXArray)? {
        guard offset > 0, let keys, let values else { return nil }
        return (
            keys[0..., 0..., 0..<offset, 0...],
            values[0..., 0..., 0..<offset, 0...]
        )
    }

    func update(keys newKeys: MLXArray, values newValues: MLXArray) -> (MLXArray, MLXArray) {
        let prev = offset
        let incoming = newKeys.dim(2)

        if keys == nil || isSharedSeed || (prev + incoming) > keys!.dim(2) {
            let b = newKeys.dim(0)
            let kvHeads = newKeys.dim(1)
            let headDim = newKeys.dim(3)
            let nSteps = (step + incoming - 1) / step
            let allocLen = nSteps * step
            let kPad = MLXArray.zeros([b, kvHeads, allocLen, headDim], dtype: newKeys.dtype)
            let vPad = MLXArray.zeros([b, kvHeads, allocLen, headDim], dtype: newValues.dtype)

            if var existingK = keys, var existingV = values {
                if isSharedSeed || prev % step != 0 {
                    existingK = existingK[0..., 0..., 0..<prev, 0...]
                    existingV = existingV[0..., 0..., 0..<prev, 0...]
                }
                keys = concatenated([existingK, kPad], axis: 2)
                values = concatenated([existingV, vPad], axis: 2)
            } else {
                keys = kPad
                values = vPad
            }
            isSharedSeed = false
        }

        offset += incoming
        keys![0..., 0..., prev..<offset, 0...] = newKeys
        values![0..., 0..., prev..<offset, 0...] = newValues
        return (
            keys![0..., 0..., 0..<offset, 0...],
            values![0..., 0..., 0..<offset, 0...]
        )
    }
}

final class TextAttention: Module {
    let numHeads: Int
    let numKVHeads: Int
    let headDim: Int
    let scale: Float

    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "o_proj") var oProj: Linear
    @ModuleInfo(key: "q_norm") var qNorm: RMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: RMSNorm
    let rope: RoPE

    init(config: Qwen3ASRTextConfig) {
        self.numHeads = config.numAttentionHeads
        self.numKVHeads = config.numKeyValueHeads
        self.headDim = config.headDim
        self.scale = 1.0 / sqrt(Float(config.headDim))

        self._qProj.wrappedValue = Linear(config.hiddenSize, numHeads * headDim, bias: false)
        self._kProj.wrappedValue = Linear(config.hiddenSize, numKVHeads * headDim, bias: false)
        self._vProj.wrappedValue = Linear(config.hiddenSize, numKVHeads * headDim, bias: false)
        self._oProj.wrappedValue = Linear(numHeads * headDim, config.hiddenSize, bias: false)
        self._qNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: config.rmsNormEps)
        self._kNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: config.rmsNormEps)
        self.rope = RoPE(dimensions: headDim, traditional: false, base: config.ropeTheta)
    }

    func callAsFunction(
        _ hiddenStates: MLXArray,
        mask: MLXFast.ScaledDotProductAttentionMaskMode,
        cache: Qwen3KVCache?
    ) -> MLXArray {
        let b = hiddenStates.dim(0)
        let l = hiddenStates.dim(1)

        var queries = qProj(hiddenStates).reshaped(b, l, numHeads, headDim)
        var keys = kProj(hiddenStates).reshaped(b, l, numKVHeads, headDim)
        var values = vProj(hiddenStates).reshaped(b, l, numKVHeads, headDim)

        // Qwen3 applies RMSNorm to Q and K before RoPE.
        queries = qNorm(queries).transposed(0, 2, 1, 3)
        keys = kNorm(keys).transposed(0, 2, 1, 3)
        values = values.transposed(0, 2, 1, 3)

        let offset = cache?.offset ?? 0
        queries = rope(queries, offset: offset)
        keys = rope(keys, offset: offset)

        if let cache {
            (keys, values) = cache.update(keys: keys, values: values)
        }

        let attnOutput = MLXFast.scaledDotProductAttention(
            queries: queries,
            keys: keys,
            values: values,
            scale: scale,
            mask: mask
        )
        let merged = attnOutput.transposed(0, 2, 1, 3).reshaped(b, l, numHeads * headDim)
        return oProj(merged)
    }
}

final class TextMLP: Module {
    @ModuleInfo(key: "gate_proj") var gateProj: Linear
    @ModuleInfo(key: "up_proj") var upProj: Linear
    @ModuleInfo(key: "down_proj") var downProj: Linear

    init(config: Qwen3ASRTextConfig) {
        self._gateProj.wrappedValue = Linear(config.hiddenSize, config.intermediateSize, bias: false)
        self._upProj.wrappedValue = Linear(config.hiddenSize, config.intermediateSize, bias: false)
        self._downProj.wrappedValue = Linear(config.intermediateSize, config.hiddenSize, bias: false)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        downProj(silu(gateProj(x)) * upProj(x))
    }
}

final class TextDecoderLayer: Module {
    @ModuleInfo(key: "self_attn") var selfAttn: TextAttention
    @ModuleInfo(key: "mlp") var mlp: TextMLP
    @ModuleInfo(key: "input_layernorm") var inputLayernorm: RMSNorm
    @ModuleInfo(key: "post_attention_layernorm") var postAttentionLayernorm: RMSNorm

    init(config: Qwen3ASRTextConfig) {
        self._selfAttn.wrappedValue = TextAttention(config: config)
        self._mlp.wrappedValue = TextMLP(config: config)
        self._inputLayernorm.wrappedValue = RMSNorm(dimensions: config.hiddenSize, eps: config.rmsNormEps)
        self._postAttentionLayernorm.wrappedValue = RMSNorm(dimensions: config.hiddenSize, eps: config.rmsNormEps)
    }

    func callAsFunction(
        _ hiddenStates: MLXArray,
        mask: MLXFast.ScaledDotProductAttentionMaskMode,
        cache: Qwen3KVCache?
    ) -> MLXArray {
        var x = hiddenStates
        x = x + selfAttn(inputLayernorm(x), mask: mask, cache: cache)
        x = x + mlp(postAttentionLayernorm(x))
        return x
    }
}

final class Qwen3ASRTextModel: Module {
    let config: Qwen3ASRTextConfig

    @ModuleInfo(key: "embed_tokens") var embedTokens: Embedding
    @ModuleInfo(key: "layers") var layers: [TextDecoderLayer]
    @ModuleInfo(key: "norm") var norm: RMSNorm

    init(config: Qwen3ASRTextConfig) {
        self.config = config
        self._embedTokens.wrappedValue = Embedding(
            embeddingCount: config.vocabSize,
            dimensions: config.hiddenSize
        )
        self._layers.wrappedValue = (0..<config.numHiddenLayers).map { _ in
            TextDecoderLayer(config: config)
        }
        self._norm.wrappedValue = RMSNorm(dimensions: config.hiddenSize, eps: config.rmsNormEps)
    }

    func callAsFunction(
        inputsEmbeds: MLXArray,
        cache: [Qwen3KVCache]?
    ) -> MLXArray {
        var hiddenStates = inputsEmbeds
        let maskMode: MLXFast.ScaledDotProductAttentionMaskMode =
            hiddenStates.dim(1) > 1 ? .causal : .none

        for (i, layer) in layers.enumerated() {
            hiddenStates = layer(hiddenStates, mask: maskMode, cache: cache?[i])
        }
        return norm(hiddenStates)
    }
}
