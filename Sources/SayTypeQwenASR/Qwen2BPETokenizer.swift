import Foundation

public enum Qwen2TokenizerError: Error, LocalizedError {
    case invalidVocabFile(URL)
    case invalidMergesFile(URL)
    case invalidRegex(String)

    public var errorDescription: String? {
        switch self {
        case .invalidVocabFile(let url):
            return "Failed to decode vocab.json at \(url.path)"
        case .invalidMergesFile(let url):
            return "Failed to decode merges.txt at \(url.path)"
        case .invalidRegex(let detail):
            return "Failed to compile Qwen2 pre-tokenization regex: \(detail)"
        }
    }
}

/// Byte-level Qwen2 BPE tokenizer using raw `[UInt8]` tables so Unicode canonical equivalence
/// never collides distinct byte-encoded tokens and multi-token UTF-8 CJK sequences decode cleanly.
public final class Qwen2BPETokenizer: Sendable {
    private struct BytePair: Hashable, Sendable {
        let left: [UInt8]
        let right: [UInt8]
    }

    private struct AddedTokenEntry: Sendable {
        let content: String
        let id: Int
        let isSpecial: Bool
    }

    private let idToBytes: [[UInt8]]
    private let bytesToId: [[UInt8]: Int]
    private let mergeRanks: [BytePair: Int]
    private let addedTokenByContent: [String: Int]
    private let addedTokenById: [Int: AddedTokenEntry]
    private let specialTokenIds: Set<Int>
    private let addedTokenRegex: NSRegularExpression?
    private let preTokenizeRegex: NSRegularExpression
    public let eosTokenIds: Set<Int>

    private static let qwen2PreTokenizePattern =
        #"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+"#

    private static let unicodeScalarToByte: [UInt32: UInt8] = {
        var byteToScalar: [UInt8: UInt32] = [:]
        var bs: [UInt8] = []
        for b in UInt8(33)...UInt8(126) { bs.append(b) }
        for b in UInt8(161)...UInt8(172) { bs.append(b) }
        for b in UInt8(174)...UInt8(255) { bs.append(b) }
        for b in bs {
            byteToScalar[b] = UInt32(b)
        }
        var n: UInt32 = 0
        for raw in 0..<256 {
            let b = UInt8(raw)
            if byteToScalar[b] == nil {
                byteToScalar[b] = 256 + n
                n += 1
            }
        }
        var inverse: [UInt32: UInt8] = [:]
        inverse.reserveCapacity(256)
        for (b, scalar) in byteToScalar {
            inverse[scalar] = b
        }
        return inverse
    }()

    private struct RawTokenizerConfig: Decodable {
        struct AddedToken: Decodable {
            let content: String
            let special: Bool?
        }
        let addedTokensDecoder: [String: AddedToken]?

        enum CodingKeys: String, CodingKey {
            case addedTokensDecoder = "added_tokens_decoder"
        }
    }

    public init(directory: URL) throws {
        let vocabURL = directory.appendingPathComponent("vocab.json", isDirectory: false)
        let mergesURL = directory.appendingPathComponent("merges.txt", isDirectory: false)
        let configURL = directory.appendingPathComponent("tokenizer_config.json", isDirectory: false)

        let vocabData = try Data(contentsOf: vocabURL)
        guard let rawVocab = try JSONSerialization.jsonObject(with: vocabData) as? [String: Int] else {
            throw Qwen2TokenizerError.invalidVocabFile(vocabURL)
        }

        var maxId = rawVocab.values.max() ?? 0
        var addedEntries: [AddedTokenEntry] = []

        if FileManager.default.fileExists(atPath: configURL.path) {
            let configData = try Data(contentsOf: configURL)
            let parsed = try JSONDecoder().decode(RawTokenizerConfig.self, from: configData)
            if let decoderMap = parsed.addedTokensDecoder {
                for (idStr, entry) in decoderMap {
                    guard let id = Int(idStr) else { continue }
                    maxId = max(maxId, id)
                    addedEntries.append(
                        AddedTokenEntry(
                            content: entry.content,
                            id: id,
                            isSpecial: entry.special ?? false
                        )
                    )
                }
            }
        }

        // Ensure core Qwen3-ASR special/control tokens exist even if tokenizer_config is minimal.
        let fallbackAdded: [(String, Int, Bool)] = [
            ("<|endoftext|>", 151_643, true),
            ("<|im_start|>", 151_644, true),
            ("<|im_end|>", 151_645, true),
            ("<|audio_start|>", 151_669, true),
            ("<|audio_end|>", 151_670, true),
            ("<|audio_pad|>", 151_676, true),
            ("<asr_text>", 151_704, false),
        ]
        let existingAddedIds = Set(addedEntries.map(\.id))
        for (content, id, isSpecial) in fallbackAdded where !existingAddedIds.contains(id) {
            maxId = max(maxId, id)
            addedEntries.append(AddedTokenEntry(content: content, id: id, isSpecial: isSpecial))
        }

        var idToBytes = Array(repeating: [UInt8](), count: maxId + 1)
        var bytesToId: [[UInt8]: Int] = [:]
        bytesToId.reserveCapacity(rawVocab.count)

        let scalarToByte = Self.unicodeScalarToByte
        for (tokenString, id) in rawVocab where id >= 0 && id <= maxId {
            var bytes: [UInt8] = []
            bytes.reserveCapacity(tokenString.unicodeScalars.count)
            var valid = true
            for scalar in tokenString.unicodeScalars {
                if let byte = scalarToByte[scalar.value] {
                    bytes.append(byte)
                } else {
                    valid = false
                    break
                }
            }
            if valid {
                idToBytes[id] = bytes
                bytesToId[bytes] = id
            }
        }

        var addedByContent: [String: Int] = [:]
        var addedById: [Int: AddedTokenEntry] = [:]
        var specialIds: Set<Int> = []
        for entry in addedEntries {
            addedByContent[entry.content] = entry.id
            addedById[entry.id] = entry
            if entry.isSpecial {
                specialIds.insert(entry.id)
            }
        }

        let mergesText = try String(contentsOf: mergesURL, encoding: .utf8)
        var mergeRanks: [BytePair: Int] = [:]
        mergeRanks.reserveCapacity(160_000)
        var rank = 0
        for lineSub in mergesText.split(whereSeparator: \.isNewline) {
            if lineSub.hasPrefix("#") || lineSub.isEmpty {
                continue
            }
            guard let spaceIndex = lineSub.firstIndex(of: " ") else { continue }
            let leftSub = lineSub[..<spaceIndex]
            let rightSub = lineSub[lineSub.index(after: spaceIndex)...]
            guard !leftSub.isEmpty, !rightSub.isEmpty else { continue }

            var leftBytes: [UInt8] = []
            leftBytes.reserveCapacity(leftSub.unicodeScalars.count)
            var ok = true
            for scalar in leftSub.unicodeScalars {
                if let b = scalarToByte[scalar.value] {
                    leftBytes.append(b)
                } else {
                    ok = false
                    break
                }
            }
            guard ok else { continue }

            var rightBytes: [UInt8] = []
            rightBytes.reserveCapacity(rightSub.unicodeScalars.count)
            for scalar in rightSub.unicodeScalars {
                if let b = scalarToByte[scalar.value] {
                    rightBytes.append(b)
                } else {
                    ok = false
                    break
                }
            }
            guard ok else { continue }

            mergeRanks[BytePair(left: leftBytes, right: rightBytes)] = rank
            rank += 1
        }

        do {
            self.preTokenizeRegex = try NSRegularExpression(pattern: Self.qwen2PreTokenizePattern)
        } catch {
            throw Qwen2TokenizerError.invalidRegex(error.localizedDescription)
        }

        if addedEntries.isEmpty {
            self.addedTokenRegex = nil
        } else {
            // Longest-first alternation ensures prefixes never shadow longer added tokens.
            let escaped = addedEntries
                .map(\.content)
                .sorted { $0.count > $1.count }
                .map { NSRegularExpression.escapedPattern(for: $0) }
                .joined(separator: "|")
            self.addedTokenRegex = try? NSRegularExpression(pattern: escaped)
        }

        self.idToBytes = idToBytes
        self.bytesToId = bytesToId
        self.mergeRanks = mergeRanks
        self.addedTokenByContent = addedByContent
        self.addedTokenById = addedById
        self.specialTokenIds = specialIds

        var eos: Set<Int> = [Qwen3ASRConfig.imEndTokenId, Qwen3ASRConfig.endoftextTokenId]
        if let imEnd = addedByContent["<|im_end|>"] { eos.insert(imEnd) }
        if let eot = addedByContent["<|endoftext|>"] { eos.insert(eot) }
        self.eosTokenIds = eos
    }

    public func tokenId(forAddedToken content: String) -> Int? {
        addedTokenByContent[content]
    }

    public func encode(_ text: String) -> [Int] {
        guard !text.isEmpty else { return [] }
        var ids: [Int] = []

        if let addedRegex = addedTokenRegex {
            let nsText = text as NSString
            let fullRange = NSRange(location: 0, length: nsText.length)
            let matches = addedRegex.matches(in: text, range: fullRange)
            var cursor = 0
            for match in matches {
                if match.range.location > cursor {
                    let segment = nsText.substring(
                        with: NSRange(location: cursor, length: match.range.location - cursor)
                    )
                    encodeRegularText(segment, into: &ids)
                }
                let tokenStr = nsText.substring(with: match.range)
                if let tokenId = addedTokenByContent[tokenStr] {
                    ids.append(tokenId)
                } else {
                    encodeRegularText(tokenStr, into: &ids)
                }
                cursor = match.range.location + match.range.length
            }
            if cursor < nsText.length {
                let tail = nsText.substring(
                    with: NSRange(location: cursor, length: nsText.length - cursor)
                )
                encodeRegularText(tail, into: &ids)
            }
        } else {
            encodeRegularText(text, into: &ids)
        }

        return ids
    }

    private func encodeRegularText(_ text: String, into ids: inout [Int]) {
        guard !text.isEmpty else { return }
        let normalized = text.precomposedStringWithCanonicalMapping
        let nsNormalized = normalized as NSString
        let fullRange = NSRange(location: 0, length: nsNormalized.length)
        let matches = preTokenizeRegex.matches(in: normalized, range: fullRange)
        for match in matches where match.range.length > 0 {
            let piece = nsNormalized.substring(with: match.range)
            bpeEncode(Array(piece.utf8), into: &ids)
        }
    }

    private func bpeEncode(_ bytes: [UInt8], into ids: inout [Int]) {
        guard !bytes.isEmpty else { return }
        if bytes.count == 1 {
            if let id = bytesToId[bytes] {
                ids.append(id)
            }
            return
        }

        var word: [[UInt8]] = bytes.map { [$0] }
        while word.count > 1 {
            var bestRank = Int.max
            var bestPair: BytePair?
            for i in 0..<(word.count - 1) {
                let pair = BytePair(left: word[i], right: word[i + 1])
                if let rank = mergeRanks[pair], rank < bestRank {
                    bestRank = rank
                    bestPair = pair
                }
            }
            guard let pairToMerge = bestPair else { break }

            var merged: [[UInt8]] = []
            merged.reserveCapacity(word.count)
            var i = 0
            while i < word.count {
                if i + 1 < word.count && word[i] == pairToMerge.left && word[i + 1] == pairToMerge.right {
                    var combined = word[i]
                    combined.append(contentsOf: word[i + 1])
                    merged.append(combined)
                    i += 2
                } else {
                    merged.append(word[i])
                    i += 1
                }
            }
            word = merged
        }

        for tokenBytes in word {
            if let id = bytesToId[tokenBytes] {
                ids.append(id)
            }
        }
    }

    public func decode(_ tokenIds: [Int], skipSpecialTokens: Bool = true) -> String {
        var allBytes: [UInt8] = []
        allBytes.reserveCapacity(tokenIds.count * 4)

        for id in tokenIds {
            if let added = addedTokenById[id] {
                if skipSpecialTokens && added.isSpecial {
                    continue
                }
                allBytes.append(contentsOf: added.content.utf8)
                continue
            }
            if skipSpecialTokens && specialTokenIds.contains(id) {
                continue
            }
            if id >= 0 && id < idToBytes.count {
                allBytes.append(contentsOf: idToBytes[id])
            }
        }

        return String(decoding: allBytes, as: UTF8.self)
    }
}
