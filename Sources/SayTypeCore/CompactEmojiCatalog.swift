import Foundation

/// Curated in-memory emoji lookup for Bilingual mode post-processing.
/// Aims for practical Apple Dictation emoji parity without external JSON resources;
/// minor alias coverage gaps or drift relative to macOS native Dictation are expected.
public enum CompactEmojiCatalog {
    private static let maximumWordWindow = 5

    // ~325 curated everyday emojis: faces, gestures, hearts/symbols, work/dev, celebrations, food/drink, animals, nature/travel, activities, flags.
    private static let coreEntries: [(String, [String])] = [
        ("😊", ["smiley", "blush", "开心", "微笑", "笑脸"]), ("🙂", ["smiling", "smile", "slightly smiling"]),
        ("😀", ["grinning", "grin"]), ("😁", ["beaming", "happy"]), ("😆", ["laughing", "grinning squinting", "大笑"]),
        ("😂", ["face with tears of joy", "tears of joy", "joy", "laughing crying", "crying laughing", "笑哭", "破涕为笑"]),
        ("🤣", ["rofl", "rolling on the floor laughing"]), ("😉", ["wink", "winking"]), ("😍", ["heart eyes", "in love"]),
        ("🥰", ["smiling face with hearts", "loved"]), ("😘", ["kiss", "blowing a kiss", "kissing"]), ("😋", ["yum", "delicious"]),
        ("😜", ["tongue out", "winking tongue"]), ("🤪", ["zany", "crazy", "goofy"]), ("🤩", ["star struck", "starstruck"]),
        ("🤗", ["hugging", "hug", "抱抱"]), ("🤭", ["hand over mouth", "giggling"]), ("🤔", ["thinking", "thinking face", "思考"]),
        ("🤨", ["raised eyebrow", "skeptical"]), ("😐", ["neutral", "neutral face"]), ("😶", ["speechless", "no mouth"]),
        ("🤐", ["zipper mouth", "zipped"]), ("🙄", ["rolling eyes", "eye roll"]), ("😒", ["unamused"]),
        ("😏", ["smirk", "smirking"]), ("😌", ["relieved"]), ("😔", ["pensive"]), ("😞", ["disappointed"]),
        ("😴", ["sleepy", "sleeping", "好困"]), ("🥱", ["yawning", "yawn"]), ("😎", ["sunglasses", "cool", "墨镜"]),
        ("🤓", ["nerd", "nerd face"]), ("😕", ["confused"]), ("😟", ["worried"]), ("🙁", ["frowning", "slightly frowning", "sad", "难过"]),
        ("😢", ["crying", "cry", "哭泣", "流泪"]), ("😭", ["sobbing", "loudly crying", "大哭"]), ("😱", ["scream", "screaming"]),
        ("😨", ["fearful", "scared"]), ("😰", ["anxious", "cold sweat"]), ("😲", ["shocked", "astonished", "surprised"]),
        ("😳", ["flushed", "embarrassed"]), ("🥺", ["pleading", "puppy eyes"]), ("😬", ["grimacing", "awkward", "awkward face"]),
        ("😩", ["weary"]), ("😫", ["tired", "exhausted"]), ("😤", ["huffing", "steam from nose"]),
        ("😠", ["angry", "mad", "生气"]), ("😡", ["rage", "furious"]), ("🤬", ["cursing", "swearing"]),
        ("🤯", ["exploding head", "mind blown"]), ("🥵", ["hot", "hot face"]), ("🥶", ["freezing", "cold", "cold face"]),
        ("🤢", ["nauseated", "sick"]), ("🤮", ["vomiting", "puking"]), ("🤧", ["sneezing", "sneeze"]),
        ("🤒", ["fever", "sick face"]), ("🤕", ["hurt", "injured"]), ("😵", ["dizzy"]),
        ("🥳", ["partying", "party face"]), ("🫠", ["melting", "melting face"]), ("🫡", ["salute", "saluting"]),
        ("🤫", ["shushing", "shh"]), ("😅", ["sweat smile", "nervous"]), ("🙃", ["upside down"]),
        ("😇", ["angel", "halo"]), ("😈", ["devil", "smiling devil"]), ("🤠", ["cowboy"]), ("🥸", ["disguised"]),
        ("💀", ["skull", "dead"]), ("👻", ["ghost"]), ("🤖", ["robot"]), ("💩", ["poop"]), ("🤡", ["clown"]),
        ("👍", ["thumbs up", "thumb up", "点赞", "大拇指"]), ("👎", ["thumbs down", "thumb down"]),
        ("👏", ["clap", "clapping", "clapping hands", "鼓掌"]), ("🙌", ["raised hands", "hooray"]),
        ("🙏", ["pray", "praying", "folded hands", "thank you", "祈祷", "拜托", "合十"]), ("👋", ["wave", "waving", "waving hand"]),
        ("👌", ["ok hand", "okay hand"]), ("✌️", ["peace", "victory", "peace sign"]), ("🤞", ["crossed fingers", "fingers crossed"]),
        ("🫶", ["heart hands"]), ("🤌", ["pinched fingers", "chefs kiss"]), ("🤙", ["call me", "shaka"]),
        ("🤘", ["rock on"]), ("✋", ["stop hand"]), ("✍️", ["writing hand"]),
        ("👊", ["fist bump", "punch"]), ("✊", ["raised fist", "fist"]), ("🤝", ["handshake"]),
        ("💪", ["muscle", "flex", "bicep", "加油", "肌肉"]), ("👉", ["pointing right"]), ("👈", ["pointing left"]),
        ("☝️", ["pointing up"]), ("🤷", ["shrug", "shrugging"]), ("🤦", ["facepalm"]), ("🫂", ["people hugging"]),
        ("💅", ["nail polish"]), ("💃", ["dancing", "dancer"]), ("🏃", ["running", "runner"]), ("🧘", ["yoga", "meditating"]),
        ("👀", ["eyes"]), ("🧠", ["brain"]),
        ("❤️", ["heart", "red heart", "爱心", "红心", "比心"]), ("🧡", ["orange heart"]), ("💛", ["yellow heart"]),
        ("💚", ["green heart"]), ("💙", ["blue heart"]), ("💜", ["purple heart"]), ("🖤", ["black heart"]),
        ("🤍", ["white heart"]), ("🩷", ["pink heart"]), ("💔", ["broken heart"]), ("💖", ["sparkling heart"]),
        ("💕", ["two hearts"]), ("🔥", ["fire", "flame", "lit", "火焰"]), ("✨", ["sparkles", "sparkle"]),
        ("⭐", ["star", "星星"]), ("🌟", ["glowing star"]), ("💯", ["hundred", "100"]), ("💤", ["zzz", "sleep"]),
        ("✅", ["check mark", "checkmark", "white check mark", "对勾", "打勾"]), ("❌", ["cross mark", "red x"]),
        ("⚠️", ["warning"]), ("⚡", ["lightning", "zap"]), ("💥", ["boom", "explosion"]), ("♻️", ["recycle", "recycling"]),
        ("🚀", ["rocket", "火箭"]), ("💻", ["laptop", "computer"]), ("🖥️", ["desktop"]), ("⌨️", ["keyboard"]),
        ("📱", ["phone", "mobile phone", "smartphone"]), ("💡", ["lightbulb", "light bulb", "idea", "灯泡"]),
        ("⚙️", ["gear", "settings"]), ("🔧", ["wrench"]), ("🔨", ["hammer"]), ("🐛", ["bug"]),
        ("🔒", ["lock", "locked"]), ("🔓", ["unlock", "unlocked"]), ("🔑", ["key"]), ("🔍", ["magnifying glass", "search"]),
        ("📅", ["calendar"]), ("⏰", ["clock", "alarm clock"]), ("⏳", ["hourglass"]), ("📝", ["memo", "note"]),
        ("📌", ["pin", "pushpin"]), ("📎", ["paperclip"]), ("✉️", ["envelope", "email", "mail"]), ("📦", ["package", "box"]),
        ("📈", ["chart", "chart increasing"]), ("🔗", ["link"]), ("🛡️", ["shield"]), ("🔔", ["bell"]),
        ("💰", ["money", "money bag"]), ("💵", ["dollar", "cash"]), ("💳", ["credit card"]), ("💎", ["gem", "diamond"]),
        ("🎯", ["target", "bullseye"]), ("🎮", ["video game", "controller", "gaming"]), ("🎲", ["dice"]),
        ("🎵", ["music", "musical note"]), ("🎶", ["musical notes"]), ("🎸", ["guitar"]), ("🎹", ["piano"]),
        ("🎬", ["movie", "clapper board"]), ("⚽", ["soccer", "soccer ball"]), ("🏀", ["basketball"]),
        ("🎾", ["tennis"]), ("🏈", ["football", "american football"]), ("🏋️", ["gym", "weightlifting", "weight lifting"]), ("💊", ["pill", "medicine"]),
        ("🎤", ["microphone", "mic"]), ("🎧", ["headphones"]), ("📷", ["camera"]), ("📚", ["books", "book"]),
        ("🎉", ["party", "party popper", "tada", "庆祝", "派对", "撒花"]), ("🎊", ["confetti", "confetti ball"]),
        ("🎈", ["balloon"]), ("🎁", ["gift", "present"]), ("🏆", ["trophy"]), ("🥇", ["medal", "gold medal"]),
        ("👑", ["crown"]), ("🎂", ["birthday", "birthday cake"]), ("🥂", ["champagne", "clinking glasses", "cheers"]),
        ("🎆", ["fireworks"]), ("☕", ["coffee", "咖啡"]), ("🍵", ["tea", "green tea"]), ("🧋", ["bubble tea", "boba"]),
        ("🍺", ["beer"]), ("🍷", ["wine"]), ("🍸", ["cocktail"]), ("🥤", ["soda"]),
        ("🍕", ["pizza"]), ("🍔", ["burger", "hamburger"]), ("🍟", ["fries", "french fries"]), ("🌮", ["taco"]),
        ("🍣", ["sushi"]), ("🍜", ["ramen", "noodles"]), ("🥟", ["dumpling"]), ("🍚", ["rice"]), ("🍲", ["hotpot", "hot pot", "stew", "火锅"]),
        ("🥩", ["steak"]), ("🍗", ["chicken leg"]), ("🥐", ["croissant"]), ("🍰", ["cake"]), ("🍪", ["cookie"]),
        ("🍦", ["ice cream"]), ("🍫", ["chocolate"]), ("🍩", ["donut", "doughnut"]),
        ("🍎", ["apple", "red apple"]), ("🍌", ["banana"]), ("🍓", ["strawberry"]), ("🍇", ["grapes"]),
        ("🍉", ["watermelon"]), ("🍑", ["peach"]), ("🍋", ["lemon"]), ("🍒", ["cherries", "cherry"]),
        ("🥑", ["avocado"]), ("🌶️", ["chili", "hot pepper"]), ("🥦", ["broccoli"]),
        ("☀️", ["sun", "sunny"]), ("🌙", ["moon", "crescent moon"]),
        ("☁️", ["cloud"]), ("🌧️", ["rain", "rain cloud"]), ("🌈", ["rainbow"]), ("❄️", ["snowflake", "snow"]),
        ("🌍", ["earth", "globe", "world"]), ("🌳", ["tree"]), ("🌸", ["flower", "cherry blossom"]), ("🌹", ["rose"]),
        ("🌻", ["sunflower"]),
        ("🐶", ["dog", "puppy", "小狗", "狗狗"]), ("🐱", ["cat", "kitty", "小猫", "猫咪"]), ("🐻", ["bear"]), ("🐼", ["panda", "熊猫"]),
        ("🦊", ["fox"]), ("🦁", ["lion"]), ("🐯", ["tiger"]), ("🐵", ["monkey"]), ("🙈", ["see no evil"]),
        ("🙉", ["hear no evil"]), ("🙊", ["speak no evil"]), ("🐰", ["rabbit", "bunny"]), ("🐭", ["mouse"]),
        ("🐷", ["pig"]), ("🐮", ["cow"]), ("🐔", ["chicken"]), ("🐧", ["penguin"]), ("🐦", ["bird"]),
        ("🦅", ["eagle"]), ("🦆", ["duck"]), ("🦉", ["owl"]), ("🐸", ["frog"]), ("🐢", ["turtle"]),
        ("🐍", ["snake"]), ("🐉", ["dragon", "中国龙"]), ("🦄", ["unicorn"]), ("🐝", ["bee"]), ("🦋", ["butterfly"]),
        ("🐙", ["octopus"]), ("🐳", ["whale"]), ("🐬", ["dolphin"]), ("🦈", ["shark"]), ("🐟", ["fish"]),
        ("✈️", ["airplane", "plane"]), ("🚗", ["car"]), ("🚆", ["train"]), ("🚲", ["bike", "bicycle"]),
        ("⛵", ["sailboat", "boat"]), ("🏠", ["house", "home"]), ("🏢", ["office", "office building"]),
        ("🏥", ["hospital"]), ("🏖️", ["beach"]), ("🧭", ["compass"]), ("🗺️", ["map"]),
        ("🚩", ["red flag"]), ("🏁", ["checkered flag"]), ("🏴‍☠️", ["pirate flag"]),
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
        ("🇦🇷", ["argentina"]), ("🇨🇴", ["colombia"]), ("🇿🇦", ["south africa"]), ("🇳🇬", ["nigeria"]),
        ("🇸🇦", ["saudi arabia"]), ("🇦🇪", ["uae", "united arab emirates"]), ("🇬🇷", ["greece"]),
        ("🇧🇪", ["belgium"]), ("🇦🇹", ["austria"]), ("🇩🇰", ["denmark"]), ("🇫🇮", ["finland"]),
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
            if alias.unicodeScalars.contains(where: isCJKScriptScalar) {
                precondition(chinese[alias] == nil, "Duplicate Chinese emoji alias: \(alias)")
                chinese[alias] = emoji
            } else {
                precondition(english[alias] == nil, "Duplicate English emoji alias: \(alias)")
                english[alias] = emoji
            }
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
        text.lowercased()
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "’", with: "")
            .replacingOccurrences(of: "-", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private static func isBoundary(_ char: Character) -> Bool {
        char.isNewline || isEmojiCharacter(char) || ",.!?;:，。！？；：()[]\"“”（）".contains(char)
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
