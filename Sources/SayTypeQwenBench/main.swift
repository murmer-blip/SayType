import Foundation
import SayTypeCore
import SayTypeQwenASR

// MARK: - CLI Arguments

struct BenchCLI {
    let modelDir: URL
    let corpusPath: URL
    let metallibURL: URL
    let outPath: URL?
    let pythonBin: String?

    static func parse(_ args: [String]) -> BenchCLI {
        let env = ProcessInfo.processInfo.environment
        var modelDirPath = env["SAYTYPE_QWEN_MODEL_DIR"]
        var corpusPath = env["SAYTYPE_QWEN_CORPUS"]
        var metallibPath = env["SAYTYPE_MLX_METALLIB"]
        var outPath = env["SAYTYPE_QWEN_OUT"]
        var pythonBin = env["SAYTYPE_BENCH_PYTHON"]

        var i = 1
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--model-dir":
                i += 1
                if i < args.count { modelDirPath = args[i] }
            case "--corpus":
                i += 1
                if i < args.count { corpusPath = args[i] }
            case "--metallib":
                i += 1
                if i < args.count { metallibPath = args[i] }
            case "--out":
                i += 1
                if i < args.count { outPath = args[i] }
            case "--python":
                i += 1
                if i < args.count { pythonBin = args[i] }
            case "--help", "-h":
                printUsageAndExit(code: 0)
            default:
                fputs("Unknown argument: \(arg)\n", stderr)
                printUsageAndExit(code: 2)
            }
            i += 1
        }

        guard let m = modelDirPath, !m.isEmpty,
              let c = corpusPath, !c.isEmpty,
              let ml = metallibPath, !ml.isEmpty else {
            fputs("Missing required arguments.\n", stderr)
            printUsageAndExit(code: 2)
        }

        return BenchCLI(
            modelDir: URL(fileURLWithPath: m, isDirectory: true),
            corpusPath: URL(fileURLWithPath: c, isDirectory: false),
            metallibURL: URL(fileURLWithPath: ml, isDirectory: false),
            outPath: outPath.map { URL(fileURLWithPath: $0, isDirectory: false) },
            pythonBin: pythonBin
        )
    }

    static func printUsageAndExit(code: Int32) -> Never {
        let msg = """
        Usage: SayTypeQwenBench --model-dir <dir> --corpus <manifest.json> --metallib <default.metallib> [--out <results.json>] [--python <python3>]
        Environment fallbacks: SAYTYPE_QWEN_MODEL_DIR, SAYTYPE_QWEN_CORPUS, SAYTYPE_MLX_METALLIB, SAYTYPE_QWEN_OUT, SAYTYPE_BENCH_PYTHON
        """
        fputs(msg + "\n", stderr)
        exit(code)
    }
}

// MARK: - WAV Reader (16 kHz mono PCM16 / Float32)

enum WAVError: Error, LocalizedError {
    case invalidHeader(String)
    case unsupportedFormat(audioFormat: UInt16, channels: UInt16, sampleRate: UInt32, bitsPerSample: UInt16)

    var errorDescription: String? {
        switch self {
        case .invalidHeader(let msg): return "Invalid WAV: \(msg)"
        case .unsupportedFormat(let fmt, let ch, let sr, let bps):
            return "Unsupported WAV format (fmt=\(fmt), ch=\(ch), sr=\(sr), bps=\(bps))"
        }
    }
}

func loadWAV16kMono(url: URL) throws -> [Float] {
    let data = try Data(contentsOf: url)
    guard data.count >= 44 else {
        throw WAVError.invalidHeader("File too small: \(url.path)")
    }
    func readUInt16(_ offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }
    func readUInt32(_ offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    guard String(decoding: data[0..<4], as: Unicode.ASCII.self) == "RIFF",
          String(decoding: data[8..<12], as: Unicode.ASCII.self) == "WAVE" else {
        throw WAVError.invalidHeader("Not RIFF/WAVE: \(url.path)")
    }

    var audioFormat: UInt16 = 0
    var numChannels: UInt16 = 0
    var sampleRate: UInt32 = 0
    var bitsPerSample: UInt16 = 0
    var pcmDataRange: Range<Int>?

    var offset = 12
    while offset + 8 <= data.count {
        let chunkId = String(decoding: data[offset..<(offset + 4)], as: Unicode.ASCII.self)
        let chunkSize = Int(readUInt32(offset + 4))
        let bodyStart = offset + 8
        let bodyEnd = min(bodyStart + chunkSize, data.count)

        if chunkId == "fmt " && chunkSize >= 16 {
            audioFormat = readUInt16(bodyStart)
            numChannels = readUInt16(bodyStart + 2)
            sampleRate = readUInt32(bodyStart + 4)
            bitsPerSample = readUInt16(bodyStart + 14)
        } else if chunkId == "data" {
            pcmDataRange = bodyStart..<bodyEnd
            break
        }
        offset = bodyStart + chunkSize + (chunkSize & 1)
    }

    guard let range = pcmDataRange else {
        throw WAVError.invalidHeader("Missing data chunk in \(url.path)")
    }
    guard sampleRate == 16_000, numChannels >= 1 else {
        throw WAVError.unsupportedFormat(
            audioFormat: audioFormat,
            channels: numChannels,
            sampleRate: sampleRate,
            bitsPerSample: bitsPerSample
        )
    }

    let ch = Int(numChannels)
    if audioFormat == 1 && bitsPerSample == 16 {
        let sampleCount = (range.upperBound - range.lowerBound) / (2 * ch)
        var out = [Float](repeating: 0, count: sampleCount)
        data.withUnsafeBytes { raw in
            for i in 0..<sampleCount {
                var acc: Float = 0
                for c in 0..<ch {
                    let byteOffset = range.lowerBound + (i * ch + c) * 2
                    let sample = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: byteOffset, as: Int16.self))
                    acc += Float(sample) / 32768.0
                }
                out[i] = acc / Float(ch)
            }
        }
        return out
    } else if audioFormat == 3 && bitsPerSample == 32 {
        let sampleCount = (range.upperBound - range.lowerBound) / (4 * ch)
        var out = [Float](repeating: 0, count: sampleCount)
        data.withUnsafeBytes { raw in
            for i in 0..<sampleCount {
                var acc: Float = 0
                for c in 0..<ch {
                    let byteOffset = range.lowerBound + (i * ch + c) * 4
                    let bits = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: byteOffset, as: UInt32.self))
                    acc += Float(bitPattern: bits)
                }
                out[i] = acc / Float(ch)
            }
        }
        return out
    }

    throw WAVError.unsupportedFormat(
        audioFormat: audioFormat,
        channels: numChannels,
        sampleRate: sampleRate,
        bitsPerSample: bitsPerSample
    )
}

// MARK: - ASCEND Mixed MER Scoring (exact match to bench_local.py)

func isCJKScalar(_ scalar: UnicodeScalar) -> Bool {
    let v = scalar.value
    return (0x4E00...0x9FFF).contains(v)
        || (0x3400...0x4DBF).contains(v)
        || (0xF900...0xFAFF).contains(v)
}

func hasCJK(_ text: String) -> Bool {
    text.unicodeScalars.contains(where: isCJKScalar)
}

func tokenizeMixed(_ text: String) -> [String] {
    let normalized = text.precomposedStringWithCompatibilityMapping.lowercased()
    var tokens: [String] = []
    var buf = ""

    for scalar in normalized.unicodeScalars {
        if isCJKScalar(scalar) {
            if !buf.isEmpty {
                tokens.append(buf)
                buf.removeAll(keepingCapacity: true)
            }
            tokens.append(String(scalar))
        } else if CharacterSet.alphanumerics.contains(scalar) || scalar == "'" {
            buf.unicodeScalars.append(scalar)
        } else {
            if !buf.isEmpty {
                tokens.append(buf)
                buf.removeAll(keepingCapacity: true)
            }
        }
    }
    if !buf.isEmpty {
        tokens.append(buf)
    }
    return tokens
}

func editDistance(_ ref: [String], _ hyp: [String]) -> Int {
    let n = ref.count
    let m = hyp.count
    var dp = Array(0...m)
    for i in 1...max(1, n) {
        guard i <= n else { break }
        var prev = dp[0]
        dp[0] = i
        for j in 1...max(1, m) {
            guard j <= m else { break }
            let temp = dp[j]
            let cost = ref[i - 1] == hyp[j - 1] ? 0 : 1
            dp[j] = min(dp[j] + 1, dp[j - 1] + 1, prev + cost)
            prev = temp
        }
    }
    return dp[m]
}

struct MERMetrics: Codable {
    let refTokens: Int
    let hypTokens: Int
    let editDistance: Int
    let mer: Double
    let exactNormalized: Bool
}

func computeMER(ref: String, hyp: String) -> MERMetrics {
    let r = tokenizeMixed(ref)
    let h = tokenizeMixed(hyp)
    let d = editDistance(r, h)
    let mer = Double(d) / Double(max(r.count, 1))
    return MERMetrics(
        refTokens: r.count,
        hypTokens: h.count,
        editDistance: d,
        mer: (mer * 10_000).rounded() / 10_000,
        exactNormalized: r == h
    )
}

func percentile(_ values: [Double], _ p: Double) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    let idx = (p / 100.0) * Double(sorted.count - 1)
    let lo = Int(floor(idx))
    let hi = Int(ceil(idx))
    if lo == hi { return sorted[lo] }
    let frac = idx - Double(lo)
    return sorted[lo] * (1.0 - frac) + sorted[hi] * frac
}

// MARK: - Corpus & Output Schemas

struct CorpusItem: Decodable {
    let id: String
    let category: String
    let wavPath: String
    let referenceText: String
    let isRealHuman: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case category
        case wavPath = "wav_path"
        case referenceText = "reference_text"
        case isRealHuman = "is_real_human"
    }
}

struct ClipResult: Codable {
    let id: String
    let category: String
    let isRealHuman: Bool
    let durationSeconds: Double
    let referenceText: String
    let transcript: String
    let detectedLanguage: String?
    let latencyMs: Double
    let rtf: Double
    let refTokens: Int
    let hypTokens: Int
    let editDistance: Int
    let mer: Double
    let exactNormalized: Bool
}

struct CategorySummary: Codable {
    let count: Int
    let mer: Double
    let exactMatches: Int
    let avgLatencyMs: Double
    let medianLatencyMs: Double
    let avgRTF: Double
}

struct RunSummary: Codable {
    let label: String
    let cacheLimitMB: Int
    let overallMER: Double
    let realHumanMER: Double
    let synthMER: Double
    let exactMatches: Int
    let totalClips: Int
    let avgLatencyMs: Double
    let medianLatencyMs: Double
    let p95LatencyMs: Double
    let avgRTF: Double
    let activeMemoryMB: Double
    let cacheMemoryMB: Double
    let peakMemoryMB: Double
    let targetHits: [String: Bool]
    let byCategory: [String: CategorySummary]
    let clips: [ClipResult]
}

struct BenchReport: Codable {
    let tokenizerParityPassed: Bool
    let tokenizerPythonVerified: Bool
    let melMaxAbsDiff: Double
    let melParityPassed: Bool
    let melPythonVerified: Bool
    let tailChunkAndSilencePassed: Bool
    let coldLoadMs: Double
    let warmupMs: Double
    let unloadActiveMemoryMB: Double
    let unloadCheckPassed: Bool
    let parallelReloadMs: Double
    let parallelReloadPassed: Bool
    let cacheLimit32Vs64: [String: Double]
    let runs: [String: RunSummary]
    let real06ABNote: String
}

// MARK: - Independent Reference Mel Check (Pure Swift Double-Precision DFT)

func computeReferenceMelFrames(samples: [Float], frameIndices: [Int]) -> [[Double]] {
    let nFFT = 400
    let hop = 160
    let nMels = 128
    let pad = 200
    let n = samples.count

    func reflectSample(_ raw: Int) -> Double {
        let period = 2 * (n - 1)
        var idx = raw % period
        if idx < 0 { idx += period }
        if idx >= n { idx = period - idx }
        return Double(samples[idx])
    }

    var padded = [Double](repeating: 0, count: n + 2 * pad)
    for i in 0..<pad { padded[i] = reflectSample(pad - i) }
    for i in 0..<n { padded[pad + i] = Double(samples[i]) }
    for i in 0..<pad { padded[pad + n + i] = reflectSample(n - 2 - i) }

    var window = [Double](repeating: 0, count: nFFT)
    for k in 0..<nFFT {
        window[k] = 0.5 * (1.0 - cos(2.0 * Double.pi * Double(k) / Double(nFFT)))
    }

    func hertzToMel(_ f: Double) -> Double {
        f >= 1000.0 ? 15.0 + log(f / 1000.0) * (27.0 / log(6.4)) : 3.0 * f / 200.0
    }
    func melToHertz(_ m: Double) -> Double {
        m >= 15.0 ? 1000.0 * exp((log(6.4) / 27.0) * (m - 15.0)) : 200.0 * m / 3.0
    }

    let nFreqs = nFFT / 2 + 1
    let fftFreqs = (0..<nFreqs).map { Double($0) * 8000.0 / Double(nFreqs - 1) }
    let melMin = hertzToMel(0.0)
    let melMax = hertzToMel(8000.0)
    let filterFreqs = (0..<(nMels + 2)).map { i in
        melToHertz(melMin + (melMax - melMin) * Double(i) / Double(nMels + 1))
    }

    var filters = [[Double]](repeating: [Double](repeating: 0, count: nFreqs), count: nMels)
    for m in 0..<nMels {
        let fL = filterFreqs[m], fC = filterFreqs[m + 1], fR = filterFreqs[m + 2]
        let enorm = 2.0 / (fR - fL)
        for k in 0..<nFreqs {
            let f = fftFreqs[k]
            let w = max(0.0, min((f - fL) / (fC - fL), (fR - f) / (fR - fC))) * enorm
            filters[m][k] = w
        }
    }

    // Direct DFT on requested frames (returns unnormalized log10 mel energy per frame).
    var results: [[Double]] = []
    for fIdx in frameIndices {
        let base = fIdx * hop
        var x = [Double](repeating: 0, count: nFFT)
        for i in 0..<nFFT { x[i] = padded[base + i] * window[i] }

        var power = [Double](repeating: 0, count: nFreqs)
        for k in 0..<nFreqs {
            var re = 0.0, im = 0.0
            let omega = -2.0 * Double.pi * Double(k) / Double(nFFT)
            for t in 0..<nFFT {
                let angle = omega * Double(t)
                re += x[t] * cos(angle)
                im += x[t] * sin(angle)
            }
            power[k] = re * re + im * im
        }

        var melCol = [Double](repeating: 0, count: nMels)
        for m in 0..<nMels {
            var sum = 0.0
            for k in 0..<nFreqs { sum += filters[m][k] * power[k] }
            melCol[m] = log10(max(sum, 1e-10))
        }
        results.append(melCol)
    }
    return results
}

// MARK: - Optional Python Subprocess Helper (when --python is provided)

final class PipeDataBox: @unchecked Sendable {
    var data = Data()
}

func runPythonHelper(pythonBin: String, script: String, args: [String]) -> (status: Int32, stdout: Data, stderr: Data)? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: pythonBin)
    process.arguments = ["-c", script] + args
    let outPipe = Pipe()
    let errPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = errPipe
    do {
        try process.run()
        let group = DispatchGroup()
        let outBox = PipeDataBox()
        let errBox = PipeDataBox()
        let outHandle = outPipe.fileHandleForReading
        let errHandle = errPipe.fileHandleForReading

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.data = outHandle.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.data = errHandle.readDataToEndOfFile()
            group.leave()
        }

        group.wait()
        process.waitUntilExit()
        return (process.terminationStatus, outBox.data, errBox.data)
    } catch {
        return nil
    }
}

// MARK: - Focused 31 Hints (exact match to Python reference benchmark)

let focusedHints31: [String] = [
    "mafan", "麻烦", "jiayou", "加油", "guanxi", "关系", "laoban", "老板",
    "suibian", "随便", "不好意思", "辛苦了", "review", "pull request", "PR",
    "deploy", "production", "meeting", "deadline", "Slack", "update",
    "feature", "bug", "sync", "feedback", "Kubernetes", "Terraform",
    "GraphQL", "schedule", "hardware", "software",
]

let verbatimCueLine = "Transcribe verbatim in the original spoken languages without translating."

// MARK: - Corpus Runner

func runCorpus(
    label: String,
    runtime: Qwen3ASRRuntime,
    corpus: [CorpusItem],
    audioById: [String: [Float]],
    context: String,
    cacheLimitMB: Int
) async throws -> RunSummary {
    await runtime.setCacheLimit(cacheLimitMB * 1024 * 1024)
    await runtime.resetPeakMemory()

    var clipResults: [ClipResult] = []
    clipResults.reserveCapacity(corpus.count)

    for item in corpus {
        let samples = audioById[item.id]!
        let t0 = CFAbsoluteTimeGetCurrent()
        let out = try await runtime.transcribe(samples: samples, context: context, language: nil)
        let latencyMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        let dur = Double(samples.count) / Double(Qwen3ASRConfig.sampleRate)
        let mer = computeMER(ref: item.referenceText, hyp: out.text)

        clipResults.append(
            ClipResult(
                id: item.id,
                category: item.category,
                isRealHuman: item.isRealHuman,
                durationSeconds: (dur * 1000).rounded() / 1000,
                referenceText: item.referenceText,
                transcript: out.text,
                detectedLanguage: out.detectedLanguage,
                latencyMs: (latencyMs * 100).rounded() / 100,
                rtf: ((latencyMs / 1000.0) / max(dur, 1e-6) * 10_000).rounded() / 10_000,
                refTokens: mer.refTokens,
                hypTokens: mer.hypTokens,
                editDistance: mer.editDistance,
                mer: mer.mer,
                exactNormalized: mer.exactNormalized
            )
        )
    }

    let snap = await runtime.memorySnapshot()

    var byCatGrouped: [String: [ClipResult]] = [:]
    for c in clipResults {
        byCatGrouped[c.category, default: []].append(c)
    }
    var byCategory: [String: CategorySummary] = [:]
    for (cat, items) in byCatGrouped {
        let ed = items.reduce(0) { $0 + $1.editDistance }
        let ref = items.reduce(0) { $0 + $1.refTokens }
        let lats = items.map(\.latencyMs)
        let rtfs = items.map(\.rtf)
        byCategory[cat] = CategorySummary(
            count: items.count,
            mer: (Double(ed) / Double(max(ref, 1)) * 10_000).rounded() / 10_000,
            exactMatches: items.filter(\.exactNormalized).count,
            avgLatencyMs: ((lats.reduce(0, +) / Double(lats.count)) * 10).rounded() / 10,
            medianLatencyMs: (percentile(lats, 50) * 10).rounded() / 10,
            avgRTF: ((rtfs.reduce(0, +) / Double(rtfs.count)) * 10_000).rounded() / 10_000
        )
    }

    let totalED = clipResults.reduce(0) { $0 + $1.editDistance }
    let totalRef = clipResults.reduce(0) { $0 + $1.refTokens }
    let realClips = clipResults.filter(\.isRealHuman)
    let synthClips = clipResults.filter { !$0.isRealHuman }
    let realMER = Double(realClips.reduce(0) { $0 + $1.editDistance })
        / Double(max(realClips.reduce(0) { $0 + $1.refTokens }, 1))
    let synthMER = Double(synthClips.reduce(0) { $0 + $1.editDistance })
        / Double(max(synthClips.reduce(0) { $0 + $1.refTokens }, 1))

    let allLat = clipResults.map(\.latencyMs)
    let allRTF = clipResults.map(\.rtf)

    let byId = Dictionary(uniqueKeysWithValues: clipResults.map { ($0.id, $0) })
    let mafan01Text = byId["en_zh_01_mafan_en_voice"]?.transcript.lowercased() ?? ""
    let mafan02Text = byId["en_zh_02_mafan_spliced"]?.transcript.lowercased() ?? ""
    let targetHits: [String: Bool] = [
        "en_zh_01_mafan": mafan01Text.contains("mafan") || mafan01Text.contains("麻烦"),
        "en_zh_02_mafan": mafan02Text.contains("麻烦") || mafan02Text.contains("mafan"),
        "pure_en_04_graphql": (byId["pure_en_04_macos_say_daniel"]?.transcript ?? "").contains("GraphQL"),
        "en_zh_04_guanxi": (byId["en_zh_04_guanxi_spliced_neural"]?.transcript ?? "").contains("关系"),
        "real_04_hw_sw": {
            let t = (byId["real_04_zh_en_hw_sw"]?.transcript ?? "").lowercased()
            return t.contains("hardware") && t.contains("software")
        }(),
        "real_06_no_translate": hasCJK(byId["real_06_clause_zh_to_en"]?.transcript ?? ""),
    ]

    return RunSummary(
        label: label,
        cacheLimitMB: cacheLimitMB,
        overallMER: (Double(totalED) / Double(max(totalRef, 1)) * 10_000).rounded() / 10_000,
        realHumanMER: (realMER * 10_000).rounded() / 10_000,
        synthMER: (synthMER * 10_000).rounded() / 10_000,
        exactMatches: clipResults.filter(\.exactNormalized).count,
        totalClips: clipResults.count,
        avgLatencyMs: ((allLat.reduce(0, +) / Double(allLat.count)) * 10).rounded() / 10,
        medianLatencyMs: (percentile(allLat, 50) * 10).rounded() / 10,
        p95LatencyMs: (percentile(allLat, 95) * 10).rounded() / 10,
        avgRTF: ((allRTF.reduce(0, +) / Double(allRTF.count)) * 10_000).rounded() / 10_000,
        activeMemoryMB: (Double(snap.activeBytes) / (1024 * 1024) * 10).rounded() / 10,
        cacheMemoryMB: (Double(snap.cacheBytes) / (1024 * 1024) * 10).rounded() / 10,
        peakMemoryMB: (Double(snap.peakBytes) / (1024 * 1024) * 10).rounded() / 10,
        targetHits: targetHits,
        byCategory: byCategory,
        clips: clipResults
    )
}

func printRunSummary(_ summary: RunSummary) {
    print("\n=== Corpus Run: \(summary.label) (cacheLimit=\(summary.cacheLimitMB) MB) ===")
    print(String(
        format: "Overall MER: %.4f | Real Human MER: %.4f | Synth MER: %.4f | Exact: %d/%d",
        summary.overallMER, summary.realHumanMER, summary.synthMER, summary.exactMatches, summary.totalClips
    ))
    print(String(
        format: "Latency (ms): avg=%.1f med=%.1f p95=%.1f | Avg RTF: %.4f",
        summary.avgLatencyMs, summary.medianLatencyMs, summary.p95LatencyMs, summary.avgRTF
    ))
    print(String(
        format: "GPU Memory (MB): active=%.1f cache=%.1f peak=%.1f",
        summary.activeMemoryMB, summary.cacheMemoryMB, summary.peakMemoryMB
    ))
    print("Per-category MER:")
    for cat in summary.byCategory.keys.sorted() {
        let c = summary.byCategory[cat]!
        print(String(
            format: "  %-20s count=%2d mer=%.4f exact=%d/%d avg_lat=%.1fms",
            (cat as NSString).utf8String!, c.count, c.mer, c.exactMatches, c.count, c.avgLatencyMs
        ))
    }
    print("Target hits:")
    for k in summary.targetHits.keys.sorted() {
        print("  \(k): \(summary.targetHits[k]! ? "HIT" : "MISS")")
    }
}

// MARK: - Main Entry Point

enum SayTypeQwenBenchMain {
    static func run() async throws {
        let cli = BenchCLI.parse(CommandLine.arguments)
        print("SayTypeQwenBench")
        print("  modelDir: \(cli.modelDir.path)")
        print("  corpus:   \(cli.corpusPath.path)")
        print("  metallib: \(cli.metallibURL.path)")

        let corpusData = try Data(contentsOf: cli.corpusPath)
        let corpus = try JSONDecoder().decode([CorpusItem].self, from: corpusData)
        var audioById: [String: [Float]] = [:]
        audioById.reserveCapacity(corpus.count)
        for item in corpus {
            audioById[item.id] = try loadWAV16kMono(url: URL(fileURLWithPath: item.wavPath))
        }
        print("Loaded \(corpus.count) corpus WAV clips.")

        let runtime = Qwen3ASRRuntime(
            modelDirectoryProvider: { cli.modelDir },
            metallibURL: cli.metallibURL
        )
        // Regression check: unloading before first load must not initialize MLX or bypass metallibURL.
        await runtime.unload(reason: "pre_first_load_check")
        let initializedAfterPreLoadUnload = await runtime.isMLXInitialized()

        // ============================================================
        // CHECK 1: Tokenizer Parity Check
        // ============================================================
        print("\n[Check 1] Qwen2BPETokenizer parity check...")
        let tokenizer = try Qwen2BPETokenizer(directory: cli.modelDir)

        let tokenizerTestStrings: [String] = [
            "Hey Sarah, let's push the Kubernetes deployment to staging after Matt reviews the Terraform PR.",
            "明天上午九点半我们开个会，把下个月的计划确认一下。",
            "我今天要 review 一下这个 pull request，然后 deploy 到 production。",
            "It's too 麻烦 to set up at 2:30 PM! 👍\nNew line.",
            "  leading spaces   and\t\ttabs\n\nmultiple\r\nnewlines!@#",
            "<|im_start|>system\nmafan, 麻烦<|im_end|>\n<|im_start|>user\n<|audio_start|><|audio_pad|><|audio_end|><|im_end|>\n<|im_start|>assistant\nlanguage English<asr_text>Hello!",
        ]

        var tokenizerPassed = true
        for s in tokenizerTestStrings {
            let ids = tokenizer.encode(s)
            let roundtrip = tokenizer.decode(ids, skipSpecialTokens: false)
            if roundtrip != s {
                fputs("  FAIL roundtrip mismatch:\n    expected: \(s.debugDescription)\n    got:      \(roundtrip.debugDescription)\n", stderr)
                tokenizerPassed = false
            }
        }

        // Verify special/added token IDs and skipSpecialTokens behavior.
        let specialPrompt = "<|im_start|><|im_end|><|endoftext|><|audio_start|><|audio_end|><|audio_pad|><asr_text>"
        let specialIds = tokenizer.encode(specialPrompt)
        let expectedSpecialIds = [151_644, 151_645, 151_643, 151_669, 151_670, 151_676, 151_704]
        if specialIds != expectedSpecialIds {
            fputs("  FAIL special IDs: expected \(expectedSpecialIds), got \(specialIds)\n", stderr)
            tokenizerPassed = false
        }
        let decodedSkip = tokenizer.decode(specialIds, skipSpecialTokens: true)
        if decodedSkip != "<asr_text>" {
            fputs("  FAIL skipSpecialTokens should preserve <asr_text> (special=false), got \(decodedSkip.debugDescription)\n", stderr)
            tokenizerPassed = false
        }

        // Verify multi-token UTF-8 CJK byte concatenation (3 raw byte tokens for '麻' = E9 BA BB).
        let cjkSample = "麻烦"
        let cjkEncoded = tokenizer.encode(cjkSample)
        let cjkDecoded = tokenizer.decode(cjkEncoded, skipSpecialTokens: true)
        if cjkDecoded != cjkSample {
            fputs("  FAIL CJK decode mismatch: got \(cjkDecoded)\n", stderr)
            tokenizerPassed = false
        }

        // Optional exact parity against Python transformers Qwen2Tokenizer if --python provided.
        var tokenizerPythonVerified = false
        if let py = cli.pythonBin {
            let pyScript = """
            import json, sys
            from transformers import AutoTokenizer
            tok = AutoTokenizer.from_pretrained(sys.argv[1], trust_remote_code=True)
            texts = json.loads(sys.argv[2])
            out = [tok.encode(t, add_special_tokens=False) for t in texts]
            print(json.dumps(out))
            """
            let jsonTexts = String(decoding: try JSONEncoder().encode(tokenizerTestStrings), as: UTF8.self)
            if let res = runPythonHelper(pythonBin: py, script: pyScript, args: [cli.modelDir.path, jsonTexts]),
               res.status == 0,
               let pyIds = try? JSONDecoder().decode([[Int]].self, from: res.stdout),
               pyIds.count == tokenizerTestStrings.count {
                tokenizerPythonVerified = true
                for (idx, s) in tokenizerTestStrings.enumerated() {
                    let swiftIds = tokenizer.encode(s)
                    if swiftIds != pyIds[idx] {
                        fputs("  FAIL Python Qwen2Tokenizer mismatch on test[\(idx)]:\n    swift:  \(swiftIds)\n    python: \(pyIds[idx])\n", stderr)
                        tokenizerPassed = false
                    }
                }
                print("  Python Qwen2Tokenizer exact token-ID match: \(tokenizerPassed ? "PASS" : "FAIL") (\(tokenizerTestStrings.count) vectors)")
            } else {
                print("  Python Qwen2Tokenizer unavailable via \(py); verified roundtrip & special token IDs.")
            }
        }
        guard tokenizerPassed else {
            fputs("Tokenizer parity check FAILED\n", stderr)
            exit(1)
        }
        print("  [Check 1] PASS")

        // ============================================================
        // CHECK 2: Mel Spectrogram Parity Check (max_abs_diff < 1e-3)
        // ============================================================
        print("\n[Check 2] Whisper Mel Spectrogram parity check...")
        guard let melClip = corpus.first, let melSamples = audioById[melClip.id] else {
            fputs("  FAIL corpus is empty; cannot run mel spectrogram parity check\n", stderr)
            exit(1)
        }
        let swiftMel = await runtime.extractMelFeatures(samples: melSamples)
        let expectedFrames = melSamples.count / 160
        guard swiftMel.bins == 128 && swiftMel.frames == expectedFrames else {
            fputs("  FAIL mel shape: expected (128, \(expectedFrames)), got (\(swiftMel.bins), \(swiftMel.frames))\n", stderr)
            exit(1)
        }

        // Verify against independent Double-precision reference DFT on representative frames.
        // Note: reconstruct raw log10 max from swiftMel for clamp parity, or check Python WhisperFeatureExtractor if provided.
        var maxAbsDiff: Double = 0
        var melPythonVerified = false

        if let py = cli.pythonBin {
            let pyMelScript = """
            import json, struct, sys
            import numpy as np
            import soundfile as sf
            from transformers import WhisperFeatureExtractor
            fe = WhisperFeatureExtractor.from_pretrained(sys.argv[1])
            audio, sr = sf.read(sys.argv[2], dtype="float32")
            out = fe(audio, sampling_rate=16000, return_attention_mask=True, truncation=False, padding=True, return_tensors="np")
            feats = out["input_features"][0].astype(np.float32)
            sys.stdout.buffer.write(struct.pack("<II", feats.shape[0], feats.shape[1]))
            sys.stdout.buffer.write(feats.tobytes())
            """
            if let res = runPythonHelper(pythonBin: py, script: pyMelScript, args: [cli.modelDir.path, melClip.wavPath]),
               res.status == 0, res.stdout.count >= 8 {
                let rawData = res.stdout
                let pyBins = Int(rawData.withUnsafeBytes {
                    UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
                })
                let pyFrames = Int(rawData.withUnsafeBytes {
                    UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
                })
                if pyBins == swiftMel.bins && pyFrames == swiftMel.frames && rawData.count == 8 + pyBins * pyFrames * 4 {
                    melPythonVerified = true
                    rawData.withUnsafeBytes { raw in
                        for idx in 0..<(pyBins * pyFrames) {
                            let bits = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 8 + idx * 4, as: UInt32.self))
                            let pyVal = Float(bitPattern: bits)
                            let diff = abs(Double(swiftMel.values[idx]) - Double(pyVal))
                            if diff > maxAbsDiff { maxAbsDiff = diff }
                        }
                    }
                    print(String(format: "  Python WhisperFeatureExtractor parity: shape=(%d, %d) max_abs_diff=%.6e", pyBins, pyFrames, maxAbsDiff))
                }
            }
        }

        if !melPythonVerified {
            // Pure-Swift independent Double-precision DFT reference on 8 frames across the clip.
            // Recover global max before clamp from Swift's normalized max: norm = (log - 0 + 4) / 4 => log_max = norm_max * 4 - 4.
            let normMax = Double(swiftMel.values.max() ?? 0)
            let globalLogMax = normMax * 4.0 - 4.0
            let sampleFrames = [0, 1, 10, 50, expectedFrames / 4, expectedFrames / 2, expectedFrames - 2, expectedFrames - 1]
                .filter { $0 >= 0 && $0 < expectedFrames }
            let refCols = computeReferenceMelFrames(samples: melSamples, frameIndices: sampleFrames)
            for (k, frameIdx) in sampleFrames.enumerated() {
                for m in 0..<128 {
                    let refLog = max(refCols[k][m], globalLogMax - 8.0)
                    let refNorm = (refLog + 4.0) / 4.0
                    let swiftVal = Double(swiftMel.values[m * swiftMel.frames + frameIdx])
                    let diff = abs(swiftVal - refNorm)
                    if diff > maxAbsDiff { maxAbsDiff = diff }
                }
            }
            print(String(format: "  Pure-Swift Double DFT reference parity: shape=(%d, %d) max_abs_diff=%.6e", swiftMel.bins, swiftMel.frames, maxAbsDiff))
        }

        let melPassed = maxAbsDiff < 1e-3
        guard melPassed else {
            fputs("  FAIL mel spectrogram max_abs_diff=\(maxAbsDiff) >= 1e-3\n", stderr)
            exit(1)
        }
        print("  [Check 2] PASS")

        // ============================================================
        // Cold Load + Warmup Timing
        // ============================================================
        print("\n[Load] Loading Qwen3-ASR-0.6B-4bit into MLX runtime...")
        let loadStart = CFAbsoluteTimeGetCurrent()
        try await runtime.ensureLoaded()
        let coldLoadMs = (CFAbsoluteTimeGetCurrent() - loadStart) * 1000.0

        let warmupStart = CFAbsoluteTimeGetCurrent()
        await runtime.prewarmInBackground()
        let warmupMs = (CFAbsoluteTimeGetCurrent() - warmupStart) * 1000.0
        let postLoadMem = await runtime.memorySnapshot()
        print(String(
            format: "  Cold load: %.1f ms | Warmup: %.1f ms | Active GPU: %.1f MB | Cache GPU: %.1f MB",
            coldLoadMs, warmupMs,
            Double(postLoadMem.activeBytes) / (1024 * 1024),
            Double(postLoadMem.cacheBytes) / (1024 * 1024)
        ))

        // ============================================================
        // CHECK 3: Tail-Chunk Edge Lengths + Silence Guard
        // ============================================================
        print("\n[Check 3] Tail-chunk edge lengths & silence guard...")
        let expectedLenCases: [(frames: Int, expectedTokens: Int)] = [
            (30, 4), (99, 13), (100, 13), (101, 14),
            (199, 26), (200, 26), (201, 27), (805, 105),
        ]
        var tailPassed = true
        for (frames, expected) in expectedLenCases {
            let got = getAudioEncoderOutputLengths(frames)
            if got != expected {
                fputs("  FAIL getAudioEncoderOutputLengths(\(frames)): expected \(expected), got \(got)\n", stderr)
                tailPassed = false
            }
        }

        // Silence guard checks.
        let tooShort = Array(repeating: Float(0.2), count: 4000) // 0.25s (< 0.3s)
        let zeroSilence = Array(repeating: Float(0.0), count: 16_000) // 1.0s zero RMS
        let quietNoise = (0..<16_000).map { Float(sin(Double($0) * 0.1)) * 0.0005 } // RMS ~0.00035 < 0.002

        for (name, buf) in [("too_short_0.25s", tooShort), ("zero_rms_1.0s", zeroSilence), ("quiet_rms_0.00035", quietNoise)] {
            let out = try await runtime.transcribe(samples: buf, context: focusedHints31.joined(separator: ", "))
            if !out.text.isEmpty {
                fputs("  FAIL silence guard (\(name)): expected empty string, got \(out.text.debugDescription)\n", stderr)
                tailPassed = false
            }
        }

        // Edge-length forward passes on real speech audio (sliced/looped to exact frame counts).
        let baseSpeech = audioById["pure_en_01_tech_names"] ?? melSamples
        func makeAudioOfFrames(_ frames: Int) -> [Float] {
            let count = frames * 160
            var out = [Float](repeating: 0, count: count)
            for i in 0..<count {
                out[i] = baseSpeech[i % baseSpeech.count]
            }
            return out
        }

        let edgeLengths: [(label: String, frames: Int)] = [
            ("0.3s (30f)", 30),
            ("1.0s (100f)", 100),
            ("100n-1 (199f)", 199),
            ("100n (200f)", 200),
            ("100n+1 (201f)", 201),
            ("multi-window (805f)", 805),
        ]
        for (label, frames) in edgeLengths {
            let clip = makeAudioOfFrames(frames)
            let out = try await runtime.transcribe(samples: clip)
            print("  Edge \(label) -> tokens=\(getAudioEncoderOutputLengths(frames)) lat=\(Int(out.processingSeconds * 1000))ms text=\(out.text.prefix(60).debugDescription)")
        }

        guard tailPassed else {
            fputs("Tail-chunk / silence guard check FAILED\n", stderr)
            exit(1)
        }
        print("  [Check 3] PASS")

        // ============================================================
        // CHECK 4: Full 36-Clip Corpus Benchmark (0 hints, 31 hints, cacheLimit 32 vs 64 MB)
        // ============================================================
        print("\n[Check 4] Running 36-clip corpus benchmarks...")
        let noHintsSummary = try await runCorpus(
            label: "qwen3_0.6b_4bit_no_hints",
            runtime: runtime,
            corpus: corpus,
            audioById: audioById,
            context: "",
            cacheLimitMB: 32
        )
        printRunSummary(noHintsSummary)

        let hintsContext = focusedHints31.joined(separator: ", ")
        let hints32Summary = try await runCorpus(
            label: "qwen3_0.6b_4bit_hints31_cache32",
            runtime: runtime,
            corpus: corpus,
            audioById: audioById,
            context: hintsContext,
            cacheLimitMB: 32
        )
        printRunSummary(hints32Summary)

        // Compare cacheLimit = 64 MB vs 32 MB on the full 36-clip corpus.
        let hints64Summary = try await runCorpus(
            label: "qwen3_0.6b_4bit_hints31_cache64",
            runtime: runtime,
            corpus: corpus,
            audioById: audioById,
            context: hintsContext,
            cacheLimitMB: 64
        )
        printRunSummary(hints64Summary)

        let cacheLimit32Vs64: [String: Double] = [
            "cache32_avg_latency_ms": hints32Summary.avgLatencyMs,
            "cache32_median_latency_ms": hints32Summary.medianLatencyMs,
            "cache32_p95_latency_ms": hints32Summary.p95LatencyMs,
            "cache32_peak_memory_mb": hints32Summary.peakMemoryMB,
            "cache64_avg_latency_ms": hints64Summary.avgLatencyMs,
            "cache64_median_latency_ms": hints64Summary.medianLatencyMs,
            "cache64_p95_latency_ms": hints64Summary.p95LatencyMs,
            "cache64_peak_memory_mb": hints64Summary.peakMemoryMB,
        ]

        // ============================================================
        // CHECK 5: real_06 Verbatim-Cue A/B Test Across All 36 Clips
        // ============================================================
        print("\n[Check 5] Running real_06 verbatim-cue A/B test across all 36 clips...")
        let verbatimContext = "\(verbatimCueLine)\n\(hintsContext)"
        let verbatimSummary = try await runCorpus(
            label: "qwen3_0.6b_4bit_hints31_verbatim_cue",
            runtime: runtime,
            corpus: corpus,
            audioById: audioById,
            context: verbatimContext,
            cacheLimitMB: 32
        )
        printRunSummary(verbatimSummary)

        let hintsById = Dictionary(uniqueKeysWithValues: hints32Summary.clips.map { ($0.id, $0) })
        let verbById = Dictionary(uniqueKeysWithValues: verbatimSummary.clips.map { ($0.id, $0) })
        let r06Hints = hintsById["real_06_clause_zh_to_en"]?.transcript ?? ""
        let r06Verb = verbById["real_06_clause_zh_to_en"]?.transcript ?? ""
        let clauseHintsMER = hints32Summary.byCategory["clause_switch"]?.mer ?? 0
        let clauseVerbMER = verbatimSummary.byCategory["clause_switch"]?.mer ?? 0
        var clauseRegressions: [String] = []
        for item in corpus where item.category == "clause_switch" || item.id.hasPrefix("real_06") || item.id.hasPrefix("real_07") || item.id.hasPrefix("real_08") {
            let h = hintsById[item.id]!
            let v = verbById[item.id]!
            if v.editDistance > h.editDistance {
                clauseRegressions.append("\(item.id): ed \(h.editDistance)->\(v.editDistance)")
            }
        }
        let abNote = """
        hints_only(MER=\(hints32Summary.overallMER), clause_MER=\(clauseHintsMER), avg_lat=\(hints32Summary.avgLatencyMs)ms, real_06='\(r06Hints)') vs \
        verbatim_cue(MER=\(verbatimSummary.overallMER), clause_MER=\(clauseVerbMER), avg_lat=\(verbatimSummary.avgLatencyMs)ms, real_06='\(r06Verb)'); \
        clause_regressions=\(clauseRegressions.isEmpty ? "none" : clauseRegressions.joined(separator: "; "))
        """
        print("  A/B comparison: \(abNote)")

        // ============================================================
        // CHECK 6: unload(reason:) Memory Drop + Parallel Reload Lease Test
        // ============================================================
        print("\n[Check 6] unload(reason:) memory drop & parallel reload lease test...")
        await runtime.unload(reason: "bench_unload_check")
        let loadedAfterUnload = await runtime.isLoaded
        let unloadedSnap = await runtime.memorySnapshot()
        let unloadedActiveMB = Double(unloadedSnap.activeBytes) / (1024 * 1024)
        let unloadPassed = !loadedAfterUnload && unloadedSnap.activeBytes < 16 * 1024 * 1024
        print(String(
            format: "  After unload: isLoaded=%@ active=%.2f MB cache=%.2f MB (< 16 MB: %@)",
            loadedAfterUnload ? "true" : "false",
            unloadedActiveMB,
            Double(unloadedSnap.cacheBytes) / (1024 * 1024),
            unloadPassed ? "PASS" : "FAIL"
        ))
        guard unloadPassed else {
            fputs("  FAIL unload active memory check: \(unloadedActiveMB) MB >= 16 MB\n", stderr)
            exit(1)
        }

        // Parallel reload while recording + simulated mid-recording pressure eviction.
        let shortClip = audioById["short_01_en"] ?? melSamples
        await runtime.beginRecordingSession()
        let reloadStart = CFAbsoluteTimeGetCurrent()
        let reloadTask = Task {
            try await runtime.ensureLoaded()
        }
        // Simulate speaking for 250ms while weights reload in parallel, and fire mid-recording unload.
        try await Task.sleep(nanoseconds: 250_000_000)
        await runtime.unload(reason: "simulated_mid_recording_pressure")
        try await reloadTask.value
        let parallelReloadMs = (CFAbsoluteTimeGetCurrent() - reloadStart) * 1000.0

        let stillLoadedDuringLease = await runtime.isLoaded
        let parallelOut = try await runtime.transcribe(samples: shortClip, context: hintsContext)
        await runtime.endRecordingSession()
        // Allow deferred eviction task triggered by endRecordingSession to complete.
        try await Task.sleep(nanoseconds: 300_000_000)
        let loadedAfterLeaseEnd = await runtime.isLoaded
        let postLeaseSnap = await runtime.memorySnapshot()
        let postLeaseActiveMB = Double(postLeaseSnap.activeBytes) / (1024 * 1024)

        let parallelReloadPassed = stillLoadedDuringLease
            && !parallelOut.text.isEmpty
            && !loadedAfterLeaseEnd
            && postLeaseSnap.activeBytes < 16 * 1024 * 1024

        print(String(
            format: "  Parallel reload: %.1f ms | keptLoadedDuringLease=%@ | transcript=%@ | evictedAfterLease=%@ (active=%.2f MB)",
            parallelReloadMs,
            stillLoadedDuringLease ? "true" : "false",
            parallelOut.text.debugDescription,
            (!loadedAfterLeaseEnd) ? "true" : "false",
            postLeaseActiveMB
        ))
        guard parallelReloadPassed else {
            fputs("  FAIL parallel reload / session lease check\n", stderr)
            exit(1)
        }

        // Regression checks: parseASROutput("language None"), unload before first load, pressure-generation ordering.
        let cfg = Qwen3ASRConfig()
        let parsedBareNone = cfg.parseASROutput("language None")
        let parsedWhitespaceNone = cfg.parseASROutput("  language none \n")
        let parsedLeadingSpace = cfg.parseASROutput("  language English<asr_text>Hello world")
        let parsedNoneWithMarker = cfg.parseASROutput("language None<asr_text>")
        let parsedChinese = cfg.parseASROutput("language Chinese<asr_text>你好")
        let parseChecksPassed =
            parsedBareNone.language == nil && parsedBareNone.text.isEmpty
            && parsedWhitespaceNone.language == nil && parsedWhitespaceNone.text.isEmpty
            && parsedLeadingSpace.language == "English" && parsedLeadingSpace.text == "Hello world"
            && parsedNoneWithMarker.language == nil && parsedNoneWithMarker.text.isEmpty
            && parsedChinese.language == "Chinese" && parsedChinese.text == "你好"

        let probeRuntime = Qwen3ASRRuntime(
            modelDirectoryProvider: { cli.modelDir },
            metallibURL: cli.metallibURL
        )
        await probeRuntime.unload(reason: "before_first_load")
        let probeUninitializedAfterUnload = !(await probeRuntime.isMLXInitialized())

        // Out-of-order pressure generations must not overwrite newer pressure levels or initialize MLX.
        await probeRuntime.handleMemoryPressure(.normal, generation: 2)
        let levelAfterGen2 = await probeRuntime.currentMemoryPressureLevel
        await probeRuntime.handleMemoryPressure(.warning, generation: 1) // stale
        let levelAfterStaleGen1 = await probeRuntime.currentMemoryPressureLevel
        await probeRuntime.handleMemoryPressure(.critical, generation: 3)
        let levelAfterGen3 = await probeRuntime.currentMemoryPressureLevel
        let probeStillUninitializedAfterCritical = !(await probeRuntime.isMLXInitialized())
        await probeRuntime.handleMemoryPressure(.warning, generation: 2) // stale
        let levelAfterStaleGen2 = await probeRuntime.currentMemoryPressureLevel
        await probeRuntime.handleMemoryPressure(.normal, generation: 4)
        let levelAfterGen4 = await probeRuntime.currentMemoryPressureLevel

        let pressureOrderingPassed =
            levelAfterGen2 == .normal
            && levelAfterStaleGen1 == .normal
            && levelAfterGen3 == .critical
            && probeStillUninitializedAfterCritical
            && levelAfterStaleGen2 == .critical
            && levelAfterGen4 == .normal

        let regressionChecksPassed =
            !initializedAfterPreLoadUnload
            && parseChecksPassed
            && probeUninitializedAfterUnload
            && pressureOrderingPassed

        print(String(
            format: "  Regression checks: parseASROutput=%@ unloadBeforeInit=%@ pressureGeneration=%@",
            parseChecksPassed ? "PASS" : "FAIL",
            (!initializedAfterPreLoadUnload && probeUninitializedAfterUnload) ? "PASS" : "FAIL",
            pressureOrderingPassed ? "PASS" : "FAIL"
        ))
        guard regressionChecksPassed else {
            fputs("  FAIL regression checks (parse=\(parseChecksPassed), unloadBeforeInit=\(!initializedAfterPreLoadUnload && probeUninitializedAfterUnload), pressure=\(pressureOrderingPassed))\n", stderr)
            exit(1)
        }
        print("  [Check 6] PASS")

        // ============================================================
        // Write JSON Report
        // ============================================================
        let report = BenchReport(
            tokenizerParityPassed: tokenizerPassed,
            tokenizerPythonVerified: tokenizerPythonVerified,
            melMaxAbsDiff: maxAbsDiff,
            melParityPassed: melPassed,
            melPythonVerified: melPythonVerified,
            tailChunkAndSilencePassed: tailPassed,
            coldLoadMs: (coldLoadMs * 10).rounded() / 10,
            warmupMs: (warmupMs * 10).rounded() / 10,
            unloadActiveMemoryMB: (unloadedActiveMB * 100).rounded() / 100,
            unloadCheckPassed: unloadPassed,
            parallelReloadMs: (parallelReloadMs * 10).rounded() / 10,
            parallelReloadPassed: parallelReloadPassed,
            cacheLimit32Vs64: cacheLimit32Vs64,
            runs: [
                "no_hints": noHintsSummary,
                "hints31_cache32": hints32Summary,
                "hints31_cache64": hints64Summary,
                "hints31_verbatim_cue": verbatimSummary,
            ],
            real06ABNote: abNote
        )

        if let outURL = cli.outPath {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let jsonData = try encoder.encode(report)
            try FileManager.default.createDirectory(
                at: outURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try jsonData.write(to: outURL)
            print("\nWrote benchmark report to \(outURL.path)")
        }

        print("\nALL 6 VERIFICATION CHECKS PASSED!")
    }
}

do {
    try await SayTypeQwenBenchMain.run()
} catch {
    fputs("ERROR: \(error)\n", stderr)
    exit(1)
}
