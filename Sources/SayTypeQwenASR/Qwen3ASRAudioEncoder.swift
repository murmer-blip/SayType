import Foundation
import MLX
import MLXNN

@inline(__always)
private func floorDiv(_ a: Int, _ b: Int) -> Int {
    if a >= 0 {
        return a / b
    }
    return -((-a + b - 1) / b)
}

/// Exact post-Conv2d audio encoder output token count matching Qwen3-ASR's 3x stride-2 chunked conv frontend.
public func getAudioEncoderOutputLengths(_ inputLength: Int) -> Int {
    guard inputLength > 0 else { return 0 }
    let leave = inputLength % 100
    let feat = floorDiv(leave - 1, 2) + 1
    let after2 = floorDiv(feat - 1, 2) + 1
    let after3 = floorDiv(after2 - 1, 2) + 1
    return after3 + (inputLength / 100) * 13
}

final class SinusoidalPositionEmbedding {
    private let table: MLXArray

    init(length: Int, channels: Int, maxTimescale: Float = 10_000.0) {
        precondition(channels % 2 == 0, "SinusoidalPositionEmbedding requires even channels")
        let half = channels / 2
        let logTimescaleIncrement = log(maxTimescale) / Float(half - 1)
        let invTimescales = exp(
            -logTimescaleIncrement * MLXArray(0..<half).asType(.float32)
        )
        let positions = MLXArray(0..<length).asType(.float32).expandedDimensions(axis: 1)
        let scaledTime = positions * invTimescales.expandedDimensions(axis: 0)
        let embedding = concatenated([sin(scaledTime), cos(scaledTime)], axis: 1)
        eval(embedding)
        self.table = embedding
    }

    func callAsFunction(_ seqLen: Int) -> MLXArray {
        table[0..<seqLen, 0...]
    }
}

final class AudioAttention: Module {
    let embedDim: Int
    let numHeads: Int
    let headDim: Int
    let scale: Float

    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "out_proj") var outProj: Linear

    init(config: Qwen3ASRAudioConfig) {
        self.embedDim = config.dModel
        self.numHeads = config.encoderAttentionHeads
        self.headDim = config.dModel / config.encoderAttentionHeads
        self.scale = 1.0 / sqrt(Float(self.headDim))

        self._qProj.wrappedValue = Linear(embedDim, embedDim, bias: true)
        self._kProj.wrappedValue = Linear(embedDim, embedDim, bias: true)
        self._vProj.wrappedValue = Linear(embedDim, embedDim, bias: true)
        self._outProj.wrappedValue = Linear(embedDim, embedDim, bias: true)
    }

    func callAsFunction(_ hiddenStates: MLXArray, mask: MLXArray?) -> MLXArray {
        let bsz = hiddenStates.dim(0)
        let seqLen = hiddenStates.dim(1)

        var queries = qProj(hiddenStates)
            .reshaped(bsz, seqLen, numHeads, headDim)
            .transposed(0, 2, 1, 3)
        let keys = kProj(hiddenStates)
            .reshaped(bsz, seqLen, numHeads, headDim)
            .transposed(0, 2, 1, 3)
        let values = vProj(hiddenStates)
            .reshaped(bsz, seqLen, numHeads, headDim)
            .transposed(0, 2, 1, 3)

        let maskMode: MLXFast.ScaledDotProductAttentionMaskMode =
            mask.map { .array($0) } ?? .none
        queries = queries * scale
        let attnOutput = MLXFast.scaledDotProductAttention(
            queries: queries,
            keys: keys,
            values: values,
            scale: 1.0,
            mask: maskMode
        )

        let merged = attnOutput.transposed(0, 2, 1, 3).reshaped(bsz, seqLen, embedDim)
        return outProj(merged)
    }
}

final class AudioEncoderLayer: Module {
    @ModuleInfo(key: "self_attn") var selfAttn: AudioAttention
    @ModuleInfo(key: "self_attn_layer_norm") var selfAttnLayerNorm: LayerNorm
    @ModuleInfo(key: "fc1") var fc1: Linear
    @ModuleInfo(key: "fc2") var fc2: Linear
    @ModuleInfo(key: "final_layer_norm") var finalLayerNorm: LayerNorm

    init(config: Qwen3ASRAudioConfig) {
        self._selfAttn.wrappedValue = AudioAttention(config: config)
        self._selfAttnLayerNorm.wrappedValue = LayerNorm(dimensions: config.dModel)
        self._fc1.wrappedValue = Linear(config.dModel, config.encoderFFNDim)
        self._fc2.wrappedValue = Linear(config.encoderFFNDim, config.dModel)
        self._finalLayerNorm.wrappedValue = LayerNorm(dimensions: config.dModel)
    }

    func callAsFunction(_ hiddenStates: MLXArray, mask: MLXArray?) -> MLXArray {
        var x = hiddenStates
        x = x + selfAttn(selfAttnLayerNorm(x), mask: mask)
        let ffnInput = finalLayerNorm(x)
        x = x + fc2(gelu(fc1(ffnInput)))
        return x
    }
}

final class Qwen3ASRAudioEncoder: Module {
    let config: Qwen3ASRAudioConfig
    private let positionalEmbedding: SinusoidalPositionEmbedding

    @ModuleInfo(key: "conv2d1") var conv2d1: Conv2d
    @ModuleInfo(key: "conv2d2") var conv2d2: Conv2d
    @ModuleInfo(key: "conv2d3") var conv2d3: Conv2d
    @ModuleInfo(key: "conv_out") var convOut: Linear
    @ModuleInfo(key: "layers") var layers: [AudioEncoderLayer]
    @ModuleInfo(key: "ln_post") var lnPost: LayerNorm
    @ModuleInfo(key: "proj1") var proj1: Linear
    @ModuleInfo(key: "proj2") var proj2: Linear

    init(config: Qwen3ASRAudioConfig) {
        self.config = config
        self._conv2d1.wrappedValue = Conv2d(
            inputChannels: 1,
            outputChannels: config.downsampleHiddenSize,
            kernelSize: 3,
            stride: 2,
            padding: 1
        )
        self._conv2d2.wrappedValue = Conv2d(
            inputChannels: config.downsampleHiddenSize,
            outputChannels: config.downsampleHiddenSize,
            kernelSize: 3,
            stride: 2,
            padding: 1
        )
        self._conv2d3.wrappedValue = Conv2d(
            inputChannels: config.downsampleHiddenSize,
            outputChannels: config.downsampleHiddenSize,
            kernelSize: 3,
            stride: 2,
            padding: 1
        )

        let freqAfterConv = ((((config.numMelBins + 1) / 2) + 1) / 2 + 1) / 2
        self._convOut.wrappedValue = Linear(
            config.downsampleHiddenSize * freqAfterConv,
            config.dModel,
            bias: false
        )
        self.positionalEmbedding = SinusoidalPositionEmbedding(
            length: config.maxSourcePositions,
            channels: config.dModel
        )
        self._layers.wrappedValue = (0..<config.encoderLayers).map { _ in
            AudioEncoderLayer(config: config)
        }
        self._lnPost.wrappedValue = LayerNorm(dimensions: config.dModel)
        self._proj1.wrappedValue = Linear(config.dModel, config.dModel)
        self._proj2.wrappedValue = Linear(config.dModel, config.outputDim)
    }

    /// Encodes `[1, 128, T]` mel spectrogram into `[totalAudioTokens, outputDim]`.
    func callAsFunction(_ inputFeatures: MLXArray) -> MLXArray {
        let feat: MLXArray
        if inputFeatures.ndim == 3 {
            feat = inputFeatures[0] // [128, T]
        } else {
            feat = inputFeatures
        }
        let totalFrames = feat.dim(1)
        let chunkSize = config.nWindow * 2 // 100 frames
        let numChunks = (totalFrames + chunkSize - 1) / chunkSize

        var chunkLengths: [Int] = []
        chunkLengths.reserveCapacity(numChunks)
        var rawChunks: [MLXArray] = []
        rawChunks.reserveCapacity(numChunks)

        var pos = 0
        for j in 0..<numChunks {
            let clen: Int
            if j == numChunks - 1 {
                let rem = totalFrames % chunkSize
                clen = rem == 0 ? chunkSize : rem
            } else {
                clen = chunkSize
            }
            chunkLengths.append(clen)
            rawChunks.append(feat[0..., pos..<(pos + clen)])
            pos += clen
        }

        // Pad any shorter tail chunk to maxChunkLen (100 when numChunks > 1) for batched Conv2d.
        let maxChunkLen = chunkLengths.max() ?? 0
        var paddedChunks: [MLXArray] = []
        paddedChunks.reserveCapacity(numChunks)
        for (idx, chunk) in rawChunks.enumerated() {
            let clen = chunkLengths[idx]
            if clen < maxChunkLen {
                let padWidth = maxChunkLen - clen
                let padZeros = MLXArray.zeros([feat.dim(0), padWidth], dtype: chunk.dtype)
                paddedChunks.append(concatenated([chunk, padZeros], axis: 1))
            } else {
                paddedChunks.append(chunk)
            }
        }

        let paddedFeature = stacked(paddedChunks, axis: 0) // [numChunks, 128, maxChunkLen]
        let chunkAfterCNN = chunkLengths.map(getAudioEncoderOutputLengths)
        let maxLenAfterCNN = chunkAfterCNN.max() ?? 0

        // Run Conv2d frontend in batches of convChunkSize to cap peak memory.
        var convOutputs: [MLXArray] = []
        var chunkOffset = 0
        while chunkOffset < numChunks {
            let batchEnd = min(chunkOffset + config.convChunkSize, numChunks)
            var x = paddedFeature[chunkOffset..<batchEnd, 0..., 0...].expandedDimensions(axis: -1)
            x = gelu(conv2d1(x))
            x = gelu(conv2d2(x))
            x = gelu(conv2d3(x))
            convOutputs.append(x)
            chunkOffset = batchEnd
        }

        var x = convOutputs.count == 1 ? convOutputs[0] : concatenated(convOutputs, axis: 0)
        // [numChunks, freq, time, channels] -> [numChunks, time, channels * freq]
        let b = x.dim(0)
        let f = x.dim(1)
        let t = x.dim(2)
        let c = x.dim(3)
        x = x.transposed(0, 2, 3, 1).reshaped(b, t, c * f)
        x = convOut(x)

        // Per-chunk sinusoidal positional embeddings restarting at 0 for each chunk.
        let posEmb = positionalEmbedding(x.dim(1)).asType(x.dtype)
        x = x + posEmb.expandedDimensions(axis: 0)

        // Slice each chunk to its exact post-conv valid length before concatenation.
        var hiddenList: [MLXArray] = []
        hiddenList.reserveCapacity(numChunks)
        for i in 0..<numChunks {
            let validLen = chunkAfterCNN[i]
            if validLen > 0 {
                hiddenList.append(x[i, 0..<validLen, 0...])
            }
        }
        var hiddenStates = concatenated(hiddenList, axis: 0) // [seqLen, dModel]
        let seqLen = hiddenStates.dim(0)

        // Windowed block-diagonal attention mask (n_window_infer = 800 -> 8 chunks per window).
        let windowsPerGroup = max(1, config.nWindowInfer / (config.nWindow * 2))
        let windowAfterCNN = max(1, maxLenAfterCNN * windowsPerGroup)

        var cuSeqlens: [Int] = [0]
        var remaining = seqLen
        var running = 0
        while remaining > 0 {
            let step = min(windowAfterCNN, remaining)
            running += step
            cuSeqlens.append(running)
            remaining -= step
        }

        let attentionMask: MLXArray?
        if cuSeqlens.count <= 2 {
            // Single full window: all tokens attend to all tokens, no mask needed.
            attentionMask = nil
        } else {
            attentionMask = createBlockAttentionMask(
                seqLen: seqLen,
                cuSeqlens: cuSeqlens,
                dtype: hiddenStates.dtype
            ).expandedDimensions(axes: [0, 1])
        }

        hiddenStates = hiddenStates.expandedDimensions(axis: 0) // [1, seqLen, dModel]
        for layer in layers {
            hiddenStates = layer(hiddenStates, mask: attentionMask)
        }

        hiddenStates = hiddenStates[0] // [seqLen, dModel]
        hiddenStates = lnPost(hiddenStates)
        hiddenStates = gelu(proj1(hiddenStates))
        hiddenStates = proj2(hiddenStates)
        return hiddenStates
    }

    private func createBlockAttentionMask(
        seqLen: Int,
        cuSeqlens: [Int],
        dtype: DType
    ) -> MLXArray {
        var values = [Float](repeating: -1e9, count: seqLen * seqLen)
        for i in 0..<(cuSeqlens.count - 1) {
            let start = cuSeqlens[i]
            let end = cuSeqlens[i + 1]
            for row in start..<end {
                let rowOffset = row * seqLen
                for col in start..<end {
                    values[rowOffset + col] = 0.0
                }
            }
        }
        return MLXArray(values, [seqLen, seqLen]).asType(dtype)
    }
}
