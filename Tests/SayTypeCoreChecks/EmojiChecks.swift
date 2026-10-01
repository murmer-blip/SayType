import Foundation
import SayTypeCore

enum EmojiChecks {
    static func run() {
        let catalog = EmojiCatalog.bundled
        expect(catalog.count == 3781)

        // Exact names, territory names, aliases and search keywords.
        let searches: [(String, String)] = [
            ("Taiwan", "🇹🇼"), ("Taiwan flag", "🇹🇼"), ("flag: Taiwan", "🇹🇼"),
            ("taiwanese flag", "🇹🇼"), ("United States", "🇺🇸"), ("Japan", "🇯🇵"),
            ("American flag", "🇺🇸"), ("France", "🇫🇷"), ("Canada", "🇨🇦"),
            ("Taiwan flag", "🇹🇼"), ("Japan flag", "🇯🇵"),
            ("happy", "😊"), ("celebration", "🎉"), ("party popper", "🎉"),
            ("thumbs up", "👍"), ("red heart", "❤️"), ("heart", "❤️"),
            ("face laughing with tears", "😂"), ("a rocket", "🚀"),
            ("  PARTY-POPPER  ", "🎉"), ("café", "☕"), ("coffee", "☕"),
            ("angry", "😠"), ("swearing", "🤬"), ("sad", "😢"),
            ("desert", "🏜️"), ("dessert", "🍰"), ("pizza", "🍕"),
            ("banana", "🍌"), ("rice", "🍚"), ("hamburger", "🍔"),
            ("milk tea", "🧋"), ("bubble tea", "🧋"), ("bubbble tea", "🧋"),
            ("boba tea", "🧋"), ("ice cream", "🍨"),
            ("thumbs up: medium skin tone", "👍🏽"),
            ("woman technologist", "👩‍💻"), ("flag: England", "🏴\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}"),
            ("taiwon", "🇹🇼"), ("roket", "🚀"), ("celebraton", "🎉"),
        ]
        for (query, expected) in searches {
            expect(catalog.bestMatch(for: query) == expected, "search: \(query) → \(catalog.bestMatch(for: query) ?? "nil")")
        }
        expect(catalog.bestMatch(for: "") == nil)
        expect(catalog.bestMatch(for: "quuxxyz") == nil)
        expect(catalog.bestMatch(for: "a the of") == nil)
        // Ambiguous searches are stable and return one result, never a prompt.
        let ambiguous = catalog.bestMatch(for: "animal")
        expect(ambiguous != nil)
        expect((0..<10).allSatisfy { _ in catalog.bestMatch(for: "animal") == ambiguous })

        let transcripts: [(String, String)] = [
            ("See you in Taiwan insert Taiwan emoji", "See you in Taiwan 🇹🇼"),
            ("Great work insert party popper emoji!", "Great work 🎉!"),
            ("Thanks INSERT HAPPY EMOJI.", "Thanks 😊."),
            ("insert celebration emoji insert thumbs up emoji", "🎉 👍"),
            ("你好 👋 insert Taiwan emoji, see you!", "你好 👋 🇹🇼, see you!"),
            ("Insert, Taiwan flag, emoji.", "🇹🇼."),
            ("insert woman technologist emoji", "👩‍💻"),
            ("insert thumbs up medium skin tone emoji", "👍🏽"),
            ("insert taiwon emoji", "🇹🇼"),
            ("insert American flag emoji", "🇺🇸"),
            ("insert Canada emoji insert Taiwan flag emoji", "🇨🇦 🇹🇼"),
            ("insert angry emoji insert swearing emoji", "😠 🤬"),
            ("insert desert emoji insert dessert emoji", "🏜️ 🍰"),
            ("Coffee insert coffee emoji and milk tea insert milk tea emoji.", "Coffee ☕ and milk tea 🧋."),
            ("insert bubble tea emoji insert bubbble tea emoji", "🧋 🧋"),
            ("Dinner insert pizza emoji insert hamburger emoji", "Dinner 🍕 🍔"),
            ("literal insert Taiwan emoji", "insert Taiwan emoji"),
            ("👋 Literal INSERT HAPPY EMOJI, insert heart emoji.", "👋 INSERT HAPPY EMOJI, ❤️."),
            ("insert quuxxyz emoji and insert happy emoji", "insert quuxxyz emoji and 😊"),
            ("insert unfinished then insert Taiwan emoji", "insert unfinished then 🇹🇼"),
            ("insert Taiwan emoji insert Japan emoji", "🇹🇼 🇯🇵"),
        ]
        for (input, expected) in transcripts {
            expect(TranscriptEmoji.rewrite(input) == expected, "transcript: \(input) → \(TranscriptEmoji.rewrite(input))")
            if !input.lowercased().contains("literal") {
                expect(TranscriptEmoji.rewrite(expected) == expected, "idempotent finalization")
            }
        }
        let unchanged = [
            "We discussed the Taiwan emoji today.", "emoji Taiwan", "insert Taiwan",
            "insert emoji", "reinsert Taiwan emoji", "insert Taiwan emojis",
            "insert something. Taiwan emoji", "insert unknownstuff emoji", "", "😀 中文 text",
            "insert " + Array(repeating: "happy", count: 17).joined(separator: " ") + " emoji",
        ]
        for text in unchanged {
            expect(TranscriptEmoji.rewrite(text) == text, "unchanged: \(text)")
        }

        // Final segments can split the command. Resolve only the assembled, finished text.
        var assembler = TranscriptAssembler()
        assembler.accept(text: "Thanks insert", isFinal: true)
        assembler.accept(text: "thumbs up emoji", isFinal: true)
        let resolved = TranscriptEmoji.rewrite(assembler.text)
        expect(resolved == "Thanks 👍")
        expect(TranscriptCapitalization.applyingCapsLock(to: resolved, enabled: true) == "THANKS 👍")
        print("EmojiChecks: catalog, search, parser and final-transcript integration passed")
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String = "", file: StaticString = #file, line: UInt = #line) {
        guard condition() else {
            fputs("Emoji check failed at \(file):\(line): \(message)\n", stderr)
            exit(1)
        }
    }
}
