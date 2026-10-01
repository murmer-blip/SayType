import Foundation

/// Offline English names and keywords from Unicode Emoji 16.0 and CLDR 46.
public struct EmojiCatalog: Sendable {
    private struct Entry: Decodable, Sendable {
        let emoji: String
        let name: String
        let keywords: [String]
    }

    private struct SearchEntry: Sendable {
        let emoji: String
        let words: Set<String>
        let nameWordCount: Int
    }

    public static let bundled: EmojiCatalog = {
        // A missing or invalid shipped catalog is a packaging error, caught by core checks.
        let url = Bundle.module.url(forResource: "emoji-catalog", withExtension: "json", subdirectory: "Resources")!
        let entries = try! JSONDecoder().decode([Entry].self, from: Data(contentsOf: url))
        return EmojiCatalog(entries: entries)
    }()

    private let entries: [SearchEntry]
    private let exactNames: [String: String]
    private let exactKeywords: [String: String]
    private let aliases: [String: String]
    private let fuzzyNames: [(name: String, emoji: String)]

    public var count: Int { entries.count }

    private init(entries: [Entry]) {
        self.entries = entries.map { entry in
            let labels = ([entry.name] + entry.keywords).map(Self.searchText)
            return SearchEntry(
                emoji: entry.emoji,
                words: Set(labels.flatMap { $0.split(separator: " ").map(String.init) }),
                nameWordCount: max(1, labels[0].split(separator: " ").count)
            )
        }
        var names: [String: String] = [:]
        for entry in entries {
            names[Self.searchText(entry.name)] = entry.emoji
        }
        // Country requests should select their flag, ahead of other country keywords
        // (e.g. "Japan" also annotates the map-of-Japan emoji).
        for entry in entries where entry.name.hasPrefix("flag: ") {
            let country = Self.searchText(String(entry.name.dropFirst("flag: ".count)))
            names[country] = entry.emoji
            names[country + " flag"] = entry.emoji
        }
        exactNames = names
        var keywords: [String: String] = [:]
        for entry in entries {
            for keyword in entry.keywords {
                let key = Self.searchText(keyword)
                if keywords[key] == nil { keywords[key] = entry.emoji }
            }
        }
        exactKeywords = keywords

        // Product defaults for broad requests; these are independent of personal vocabulary.
        let defaults: [String: String] = [
            "happy": "😊", "smile": "😊", "smiley": "😊", "smiley face": "😊",
            "sad": "😢", "cry": "😢", "crying": "😢", "laugh": "😂", "laughing": "😂",
            "angry": "😠", "swearing": "🤬", "cussing": "🤬", "cursing": "🤬",
            "laughing with tears": "😂", "laughing face with tears": "😂",
            "face laughing with tears": "😂", "lol": "😂",
            "celebration": "🎉", "celebrate": "🎉", "party": "🎉", "congratulations": "🎉",
            "birthday": "🎂", "happy birthday": "🎂", "love": "❤️", "heart": "❤️", "cafe": "☕",
            "dessert": "🍰", "rice": "🍚", "milk tea": "🧋", "boba": "🧋", "boba tea": "🧋",
            "like": "👍", "thumb up": "👍", "thumbs app": "👍", "thumbs down": "👎",
            "thank you": "🙏", "thanks": "🙏", "please": "🙏", "prayer": "🙏",
            "clap": "👏", "applause": "👏", "hello": "👋", "bye": "👋", "wave": "👋",
            "okay": "👌", "ok": "👌", "check": "✅", "check mark": "✅",
            "cross": "❌", "flag": "🏳️", "country flag": "🏳️",
            "usa": "🇺🇸", "us flag": "🇺🇸", "american flag": "🇺🇸",
            "uk": "🇬🇧", "british flag": "🇬🇧", "taiwanese flag": "🇹🇼",
        ]
        aliases = Dictionary(uniqueKeysWithValues: defaults.map { (Self.searchText($0.key), $0.value) })
        fuzzyNames = names.merging(aliases, uniquingKeysWith: { original, _ in original })
            .sorted { $0.key < $1.key }.map { (name: $0.key, emoji: $0.value) }
    }

    /// Picks a deterministic best match; broad requests never require a selection UI.
    public func bestMatch(for description: String) -> String? {
        let query = Self.searchText(description)
        guard !query.isEmpty else { return nil }
        if let emoji = exactNames[query] { return emoji }
        if let emoji = aliases[query] { return emoji }
        if let emoji = exactKeywords[query] { return emoji }

        // Prefer a slightly misheard whole name over a loosely related keyword.
        // For example "taiwon" should select Taiwan, not an emoji tagged "tail".
        if query.count >= 4 {
            var closest: (emoji: String, similarity: Double)?
            let limit = query.count >= 6 ? 2 : 1
            for candidate in fuzzyNames {
                guard let distance = Self.editDistance(query, candidate.name, limit: limit) else { continue }
                let similarity = 1 - Double(distance) / Double(max(query.count, candidate.name.count))
                if similarity >= 0.75, similarity > (closest?.similarity ?? 0) {
                    closest = (candidate.emoji, similarity)
                }
            }
            if let closest { return closest.emoji }
        }

        let queryWords = Set(query.split(separator: " ").map(String.init))
        var best: (emoji: String, score: Double)?
        for entry in entries {
            var matched = 0.0
            for word in queryWords {
                if entry.words.contains(word) {
                    matched += 1
                } else if word.count >= 4, entry.words.contains(where: { Self.isClose(word, to: $0) }) {
                    matched += 0.8
                }
            }
            let coverage = matched / Double(queryWords.count)
            guard coverage >= 0.6 else { continue }
            let precision = min(1, Double(queryWords.count) / Double(entry.nameWordCount))
            let score = coverage * 0.75 + precision * 0.15
            // Unicode's catalog order breaks ties, keeping results stable between sessions.
            if score > (best?.score ?? 0) {
                best = (entry.emoji, score)
            }
        }
        return best?.emoji
    }

    private static func searchText(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        let words = folded.components(separatedBy: CharacterSet.alphanumerics.inverted)
        let filler: Set<String> = ["a", "an", "the", "of", "with"]
        return words.filter { !$0.isEmpty && !filler.contains($0) }.joined(separator: " ")
    }

    private static func isClose(_ query: String, to candidate: String) -> Bool {
        // Token-level correction is narrower than whole-name correction.
        editDistance(query, candidate, limit: 1) != nil
    }

    private static func editDistance(_ query: String, _ candidate: String, limit: Int) -> Int? {
        guard abs(query.count - candidate.count) <= limit else { return nil }
        let left = Array(query)
        let right = Array(candidate)
        var previous = Array(0...right.count)
        for (i, character) in left.enumerated() {
            var row = [i + 1]
            for (j, other) in right.enumerated() {
                row.append(min(row[j] + 1, previous[j + 1] + 1, previous[j] + (character == other ? 0 : 1)))
            }
            if row.min()! > limit { return nil }
            previous = row
        }
        let distance = previous.last!
        return distance <= limit ? distance : nil
    }
}
