import Foundation

/// Curated in-memory emoji lookup for Bilingual mode post-processing.
/// Aims for practical Apple Dictation emoji parity without external JSON resources;
/// minor alias coverage gaps or drift relative to macOS native Dictation are expected.
public enum CompactEmojiCatalog {
    private static let maximumWordWindow = 5

    // ~165 curated everyday emojis: faces, gestures, hearts/symbols, work/dev, celebrations, food/drink, nature/travel, flags.
    private static let coreEntries: [(String, [String])] = [
        ("😊", ["smiley", "blush", "开心", "微笑", "笑脸"]), ("🙂", ["smiling", "smile", "slightly smiling"]),
        ("😀", ["grinning", "grin"]), ("😁", ["beaming", "happy"]), ("😆", ["laughing", "grinning squinting", "大笑"]),
        ("😂", ["face with tears of joy", "tears of joy", "joy", "laughing crying", "crying laughing", "笑哭", "破涕为笑"]),
        ("🤣", ["rofl", "rolling on the floor laughing"]), ("😉", ["wink", "winking"]), ("😍", ["heart eyes", "in love"]),
        ("🥰", ["smiling face with hearts", "loved"]), ("😘", ["kiss", "blowing a kiss", "kissing"]), ("😋", ["yum", "delicious"]),
        ("😜", ["tongue out", "winking tongue"]), ("🤔", ["thinking", "thinking face", "思考"]), ("🤨", ["raised eyebrow", "skeptical"]),
        ("😐", ["neutral", "neutral face"]), ("🙄", ["rolling eyes", "eye roll"]), ("😏", ["smirk", "smirking"]),
        ("😌", ["relieved"]), ("😴", ["sleepy", "sleeping"]), ("😎", ["sunglasses", "cool", "墨镜"]),
        ("🤓", ["nerd", "nerd face"]), ("😕", ["confused"]), ("😟", ["worried"]), ("🙁", ["frowning", "slightly frowning", "sad"]),
        ("😢", ["crying", "cry", "哭泣", "流泪"]), ("😭", ["sobbing", "loudly crying", "大哭"]), ("😱", ["scream", "screaming"]),
        ("😲", ["shocked", "astonished", "surprised"]), ("😳", ["flushed", "embarrassed"]), ("🥺", ["pleading", "puppy eyes"]),
        ("😠", ["angry", "mad"]), ("😡", ["rage", "furious"]), ("🤯", ["exploding head", "mind blown"]),
        ("🥳", ["partying", "party face"]), ("🫠", ["melting", "melting face"]), ("🫡", ["salute", "saluting"]),
        ("🤫", ["shushing", "shh"]), ("😅", ["sweat smile", "nervous", "awkward"]), ("🙃", ["upside down"]),
        ("💀", ["skull", "dead"]), ("👻", ["ghost"]), ("🤖", ["robot"]), ("💩", ["poop"]), ("🤡", ["clown"]),
        ("👍", ["thumbs up", "thumb up", "点赞", "大拇指"]), ("👎", ["thumbs down", "thumb down"]),
        ("👏", ["clap", "clapping", "clapping hands", "鼓掌"]), ("🙌", ["raised hands", "hooray"]),
        ("🙏", ["pray", "praying", "folded hands", "thank you", "祈祷", "拜托", "合十"]), ("👋", ["wave", "waving", "waving hand"]),
        ("👌", ["ok hand", "okay hand"]), ("✌️", ["peace", "victory", "peace sign"]), ("🤞", ["crossed fingers", "fingers crossed"]),
        ("👊", ["fist bump", "punch"]), ("✊", ["raised fist", "fist"]), ("🤝", ["handshake"]),
        ("💪", ["muscle", "flex", "bicep", "加油", "肌肉"]), ("👉", ["pointing right"]), ("👈", ["pointing left"]),
        ("☝️", ["pointing up"]), ("🤷", ["shrug", "shrugging"]), ("🤦", ["facepalm"]), ("👀", ["eyes"]), ("🧠", ["brain"]),
        ("❤️", ["heart", "red heart", "爱心", "红心", "比心"]), ("🧡", ["orange heart"]), ("💛", ["yellow heart"]),
        ("💚", ["green heart"]), ("💙", ["blue heart"]), ("💜", ["purple heart"]), ("🖤", ["black heart"]),
        ("🤍", ["white heart"]), ("🩷", ["pink heart"]), ("💔", ["broken heart"]), ("💖", ["sparkling heart"]),
        ("💕", ["two hearts"]), ("🔥", ["fire", "flame", "lit", "火焰"]), ("✨", ["sparkles", "sparkle"]),
        ("⭐", ["star", "星星"]), ("🌟", ["glowing star"]), ("💯", ["hundred", "100"]),
        ("✅", ["check mark", "checkmark", "white check mark", "对勾", "打勾"]), ("❌", ["cross mark", "red x"]),
        ("⚠️", ["warning"]), ("⚡", ["lightning", "zap"]), ("💥", ["boom", "explosion"]),
        ("🚀", ["rocket", "火箭"]), ("💻", ["laptop", "computer"]), ("🖥️", ["desktop"]), ("⌨️", ["keyboard"]),
        ("📱", ["phone", "mobile phone", "smartphone"]), ("💡", ["lightbulb", "light bulb", "idea", "灯泡"]),
        ("⚙️", ["gear", "settings"]), ("🔧", ["wrench"]), ("🔨", ["hammer"]), ("🐛", ["bug"]),
        ("🔒", ["lock", "locked"]), ("🔓", ["unlock", "unlocked"]), ("🔑", ["key"]), ("🔍", ["magnifying glass", "search"]),
        ("📅", ["calendar"]), ("⏰", ["clock", "alarm clock"]), ("⏳", ["hourglass"]), ("📝", ["memo", "note"]),
        ("📌", ["pin", "pushpin"]), ("📎", ["paperclip"]), ("✉️", ["envelope", "email", "mail"]), ("📦", ["package", "box"]),
        ("📈", ["chart", "chart increasing"]), ("🔗", ["link"]), ("🛡️", ["shield"]), ("🔔", ["bell"]),
        ("🎤", ["microphone", "mic"]), ("🎧", ["headphones"]), ("📷", ["camera"]), ("📚", ["books", "book"]),
        ("🎉", ["party", "party popper", "tada", "庆祝", "派对", "撒花"]), ("🎊", ["confetti", "confetti ball"]),
        ("🎈", ["balloon"]), ("🎁", ["gift", "present"]), ("🏆", ["trophy"]), ("🥇", ["medal", "gold medal"]),
        ("👑", ["crown"]), ("🎂", ["birthday", "birthday cake"]), ("🥂", ["champagne", "clinking glasses", "cheers"]),
        ("🎆", ["fireworks"]), ("☕", ["coffee", "咖啡"]), ("🍵", ["tea", "green tea"]), ("🧋", ["bubble tea", "boba"]),
        ("🍺", ["beer"]), ("🍷", ["wine"]), ("🍕", ["pizza"]), ("🍔", ["burger", "hamburger"]), ("🌮", ["taco"]),
        ("🍣", ["sushi"]), ("🍜", ["ramen", "noodles"]), ("🥟", ["dumpling"]), ("🍰", ["cake"]), ("🍪", ["cookie"]),
        ("🍎", ["apple", "red apple"]), ("🥑", ["avocado"]), ("☀️", ["sun", "sunny"]), ("🌙", ["moon", "crescent moon"]),
        ("☁️", ["cloud"]), ("🌧️", ["rain", "rain cloud"]), ("🌈", ["rainbow"]), ("❄️", ["snowflake", "snow"]),
        ("🌍", ["earth", "globe", "world"]), ("🌳", ["tree"]), ("🌸", ["flower", "cherry blossom"]), ("🌹", ["rose"]),
        ("🌻", ["sunflower"]), ("🐶", ["dog", "puppy"]), ("🐱", ["cat", "kitty"]), ("🐻", ["bear"]), ("🐼", ["panda"]),
        ("✈️", ["airplane", "plane"]), ("🚗", ["car"]), ("🚆", ["train"]), ("🏠", ["house", "home"]), ("🏖️", ["beach"]),
    ]

    // Country/region flags register both "<name>" and "<name> flag" for English names; explicitFlags register exact aliases.
    private static let countryFlags: [(String, [String])] = [
        ("🇹🇼", ["taiwan", "台湾"]), ("🇺🇸", ["united states", "usa", "美国"]), ("🇨🇳", ["china", "中国"]),
        ("🇯🇵", ["japan", "日本"]), ("🇰🇷", ["south korea", "korea"]), ("🇬🇧", ["united kingdom", "britain"]),
        ("🇨🇦", ["canada"]), ("🇦🇺", ["australia"]), ("🇫🇷", ["france"]), ("🇩🇪", ["germany"]), ("🇮🇹", ["italy"]),
        ("🇪🇸", ["spain"]), ("🇧🇷", ["brazil"]), ("🇲🇽", ["mexico"]), ("🇮🇳", ["india"]), ("🇸🇬", ["singapore"]),
        ("🇭🇰", ["hong kong"]), ("🇨🇭", ["switzerland"]), ("🇸🇪", ["sweden"]), ("🇳🇱", ["netherlands"]),
        ("🇮🇪", ["ireland"]), ("🇳🇿", ["new zealand"]), ("🇻🇳", ["vietnam"]), ("🇹🇭", ["thailand"]),
        ("🇵🇭", ["philippines"]), ("🇮🇩", ["indonesia"]), ("🇲🇾", ["malaysia"]), ("🇺🇦", ["ukraine"]),
        ("🇵🇱", ["poland"]), ("🇹🇷", ["turkey"]), ("🇵🇹", ["portugal"]), ("🇳🇴", ["norway"]),
    ]

    private static let explicitFlagAliases: [(String, [String])] = [
        ("🇹🇼", ["taiwanese flag", "台湾国旗"]), ("🇺🇸", ["us flag", "american flag", "美国国旗"]),
        ("🇨🇳", ["chinese flag", "中国国旗"]), ("🇯🇵", ["japanese flag", "日本国旗"]), ("🇰🇷", ["korean flag"]),
        ("🇬🇧", ["uk flag", "british flag"]), ("🇨🇦", ["canadian flag"]), ("🇦🇺", ["australian flag"]),
        ("🇫🇷", ["french flag"]), ("🇩🇪", ["german flag"]), ("🇮🇹", ["italian flag"]), ("🇪🇸", ["spanish flag"]),
        ("🇧🇷", ["brazilian flag"]), ("🇲🇽", ["mexican flag"]), ("🇮🇳", ["indian flag"]),
        ("🇪🇺", ["eu flag", "european union", "european union flag"]), ("🏳️‍🌈", ["pride", "pride flag", "rainbow flag"]),
    ]

    private static let tables: (english: [String: String], chinese: [(alias: String, emoji: String)], distinctCount: Int) = {
        var english: [String: String] = [:], chinese: [String: String] = [:], distinct: Set<String> = []
        func register(_ emoji: String, _ alias: String) {
            distinct.insert(emoji)
            if alias.unicodeScalars.contains(where: isCJKScriptScalar) { chinese[alias] = emoji } else { english[alias] = emoji }
        }
        for (emoji, aliases) in coreEntries + explicitFlagAliases { aliases.forEach { register(emoji, $0) } }
        for (emoji, aliases) in countryFlags {
            for alias in aliases {
                register(emoji, alias)
                if !alias.unicodeScalars.contains(where: isCJKScriptScalar) { register(emoji, "\(alias) flag") }
            }
        }
        let sortedChinese = chinese.map { (alias: $0.key, emoji: $0.value) }
            .sorted { $0.alias.count != $1.alias.count ? $0.alias.count > $1.alias.count : $0.alias < $1.alias }
        return (english, sortedChinese, distinct.count)
    }()

    private static let triggerRegex = try! NSRegularExpression(
        pattern: "(?i)(?:表情符号|表情|(?<!\(DomainVocabulary.nonCJKWordCharacterClass))emojis?(?!\(DomainVocabulary.nonCJKWordCharacterClass)))"
    )

    public static var emojiCount: Int { tables.distinctCount }

    public static func lookup(_ phrase: String) -> String? {
        if let emoji = tables.english[normalizeEnglishKey(phrase)] { return emoji }
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        return tables.chinese.first(where: { $0.alias == trimmed })?.emoji
    }

    public static func replaceEmojiCommands(in text: String) -> String {
        guard !text.isEmpty else { return text }
        let matches = triggerRegex.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text))
        guard !matches.isEmpty else { return text }

        var output = ""
        var cursor = text.startIndex
        for match in matches {
            guard let range = Range(match.range, in: text), range.lowerBound >= cursor else { continue }
            output.append(contentsOf: text[cursor..<range.lowerBound])

            if let resolved = resolveSuffixMatch(in: output) {
                let before = output[..<resolved.start].dropLastWhile { $0 == " " || $0 == "\t" }
                let ownClause = before.isEmpty || isBoundary(before.last!)
                output.replaceSubrange(resolved.start..<output.endIndex, with: resolved.emoji)
                cursor = ownClause ? consumeStandalonePeriod(in: text, from: range.upperBound) : range.upperBound
            } else {
                output.append(contentsOf: text[range])
                cursor = range.upperBound
            }
        }
        output.append(contentsOf: text[cursor...])
        return output
    }

    static func matchLiteralEmojiCommand(in text: String, startingAt start: String.Index) -> String.Index? {
        let slice = text[start...]
        for entry in tables.chinese where slice.hasPrefix(entry.alias) {
            let after = text[text.index(start, offsetBy: entry.alias.count)...].drop { $0 == " " || $0 == "\t" }.startIndex
            if let trig = triggerRegex.firstMatch(in: text, options: [.anchored], range: NSRange(after..<text.endIndex, in: text)),
               let trigRange = Range(trig.range, in: text) {
                return trigRange.upperBound
            }
        }
        let clauseEnd = slice.firstIndex(where: isBoundary) ?? text.endIndex
        let tokens = wordRanges(in: text, range: start..<clauseEnd)
        guard !tokens.isEmpty else { return nil }
        for count in stride(from: min(maximumWordWindow, tokens.count), through: 1, by: -1) {
            let afterWords = text[tokens[count - 1].upperBound...].drop { $0 == " " || $0 == "\t" }.startIndex
            guard let trig = triggerRegex.firstMatch(in: text, options: [.anchored], range: NSRange(afterWords..<text.endIndex, in: text)),
                  let trigRange = Range(trig.range, in: text) else { continue }
            let key = normalizeEnglishKey(tokens[0..<count].map { String(text[$0]) }.joined(separator: " "))
            if tables.english[key] != nil { return trigRange.upperBound }
        }
        return nil
    }

    static func isEmojiCharacter(_ character: Character) -> Bool {
        let s = character.unicodeScalars
        if s.contains(where: { $0.properties.isEmojiPresentation }) { return true }
        if s.contains(where: { $0.value == 0xFE0F }) && s.contains(where: { $0.properties.isEmoji }) { return true }
        return s.count == 2 && s.allSatisfy { (0x1F1E6...0x1F1FF).contains($0.value) }
    }

    private static func resolveSuffixMatch(in output: String) -> (start: String.Index, emoji: String)? {
        let trimmed = output[...].dropLastWhile { $0 == " " || $0 == "\t" }
        for entry in tables.chinese where trimmed.hasSuffix(entry.alias) {
            return (output.index(trimmed.endIndex, offsetBy: -entry.alias.count), entry.emoji)
        }
        let clauseStart = trimmed.lastIndex(where: isBoundary).map { output.index(after: $0) } ?? output.startIndex
        let tokens = wordRanges(in: output, range: clauseStart..<trimmed.endIndex)
        for count in stride(from: min(maximumWordWindow, tokens.count), through: 1, by: -1) {
            let idx = tokens.count - count
            let key = normalizeEnglishKey(tokens[idx...].map { String(output[$0]) }.joined(separator: " "))
            if let emoji = tables.english[key] { return (tokens[idx].lowerBound, emoji) }
        }
        return nil
    }

    private static func normalizeEnglishKey(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: "-", with: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func isBoundary(_ char: Character) -> Bool {
        char == "\n" || char == "\r" || isEmojiCharacter(char) || ",.!?;:，。！？；：()[]\"“”（）".contains(char)
    }

    private static func wordRanges(in text: String, range: Range<String.Index>) -> [Range<String.Index>] {
        text[range].split(whereSeparator: { $0 == " " || $0 == "\t" }).map { $0.startIndex..<$0.endIndex }
    }

    private static func consumeStandalonePeriod(in text: String, from index: String.Index) -> String.Index {
        guard index < text.endIndex else { return index }
        if text[index] == "。" { return text.index(after: index) }
        if text[index] == "." {
            let next = text.index(after: index)
            if next == text.endIndex || text[next] != "." { return next }
        }
        return index
    }
}

private extension Substring {
    func dropLastWhile(_ predicate: (Character) -> Bool) -> Substring {
        var end = endIndex
        while end > startIndex {
            let prev = index(before: end)
            guard predicate(self[prev]) else { break }
            end = prev
        }
        return self[..<end]
    }
}
