import Foundation

/// Clause-bounded spoken formatting & punctuation formatter for Bilingual mode.
/// Commands only rewrite when bounded on both sides by start/end of text, newlines,
/// or clause/sentence punctuation (plus a preceding emoji or prior command on the left)
/// so ordinary prose is never corrupted.
public enum SpokenCommandFormatter {
    private enum CommandKind {
        case whitespace(String)
        case terminal(ascii: String, cjk: String)
        case opening(ascii: String, cjk: String)
        case closing(ascii: String, cjk: String)
    }

    private static let specs: [([String], CommandKind)] = [
        (["new paragraph", "next paragraph", "另起一段", "新段落"], .whitespace("\n\n")),
        (["new line", "newline", "next line", "换行"], .whitespace("\n")),
        (["tab key"], .whitespace("\t")),
        (["exclamation point", "exclamation mark", "感叹号"], .terminal(ascii: "!", cjk: "！")),
        (["question mark", "问号"], .terminal(ascii: "?", cjk: "？")),
        (["semicolon", "分号"], .terminal(ascii: ";", cjk: "；")),
        (["ellipsis", "省略号"], .terminal(ascii: "...", cjk: "……")),
        (["full stop"], .terminal(ascii: ".", cjk: "。")),
        (["open parenthesis", "左括号"], .opening(ascii: "(", cjk: "（")),
        (["close parenthesis", "右括号"], .closing(ascii: ")", cjk: "）")),
        (["open bracket"], .opening(ascii: "[", cjk: "[")),
        (["close bracket"], .closing(ascii: "]", cjk: "]")),
        (["open quote"], .opening(ascii: "\"", cjk: "\"")),
        (["close quote"], .closing(ascii: "\"", cjk: "\"")),
    ]

    private static let table: (lookup: [String: CommandKind], regex: NSRegularExpression) = {
        var lookup: [String: CommandKind] = [:]
        var phrases: [String] = []
        for (list, kind) in specs {
            for phrase in list {
                lookup[phrase.lowercased()] = kind
                phrases.append(phrase)
            }
        }
        phrases.sort { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }
        let pattern = phrases.map {
            $0.split(separator: " ").map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"\p{Zs}+"#)
        }.joined(separator: "|")
        return (lookup, try! NSRegularExpression(pattern: "(?i)(?:\(pattern))"))
    }()

    private static let literalEmojiSuffixRegex = try! NSRegularExpression(
        pattern: "(?i)(?:\\p{Zs}+emojis?(?!\(DomainVocabulary.nonCJKWordCharacterClass))|\\p{Zs}*(?:表情符号|表情))"
    )
    private static let clausePunctuation: Set<Character> = [",", ".", "!", "?", ";", ":", "，", "。", "！", "？", "；", "："]
    private static let noSpaceBeforeOpening: Set<Character> = [
        "\n", "\r", "\t", " ", "(", "[", "（", "\"", "“", "‘", "「", "『", "《", "【", "，", "。", "！", "？", "；", "：",
    ]

    public static func format(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        let matches = table.regex.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text))
        guard !matches.isEmpty else { return text }

        var output = ""
        var cursor = text.startIndex
        var lastBoundaryCommandEnd: String.Index?

        for match in matches {
            guard let range = Range(match.range, in: text), range.lowerBound >= cursor else { continue }
            let between = text[cursor..<range.lowerBound]
            output.append(contentsOf: between)

            let afterBoundaryCmd = lastBoundaryCommandEnd == cursor && between.allSatisfy { $0 == " " || $0 == "\t" }
            guard let kind = table.lookup[normalize(String(text[range])).lowercased()],
                  afterBoundaryCmd || hasLeftBoundary(in: output),
                  hasRightBoundary(in: text, at: range.upperBound) else {
                output.append(contentsOf: text[range])
                cursor = range.upperBound
                lastBoundaryCommandEnd = nil
                continue
            }

            cursor = apply(kind, to: &output, source: text, after: range.upperBound)
            if case .opening = kind { lastBoundaryCommandEnd = nil } else { lastBoundaryCommandEnd = cursor }
        }
        output.append(contentsOf: text[cursor...])
        return output
    }

    static func matchLiteralSpokenCommand(in text: String, startingAt start: String.Index) -> String.Index? {
        guard let match = table.regex.firstMatch(in: text, options: [.anchored], range: NSRange(start..<text.endIndex, in: text)),
              let range = Range(match.range, in: text) else { return nil }
        if let last = text[range].unicodeScalars.last, !isCJKScriptScalar(last),
           range.upperBound < text.endIndex,
           let next = text[range.upperBound...].unicodeScalars.first,
           !isCJKScriptScalar(next), next == "_" || CharacterSet.alphanumerics.contains(next) {
            return nil
        }
        var end = range.upperBound
        if let suffix = literalEmojiSuffixRegex.firstMatch(in: text, options: [.anchored], range: NSRange(end..<text.endIndex, in: text)),
           let suffixRange = Range(suffix.range, in: text) {
            end = suffixRange.upperBound
        }
        return end
    }

    private static func apply(_ kind: CommandKind, to output: inout String, source: String, after end: String.Index) -> String.Index {
        trimTrailingHorizontalSpaces(&output)
        switch kind {
        case .whitespace(let value):
            consumeTrailingComma(&output)
            output.append(value)
            return skipHorizontalSpaces(in: source, from: consumeAutoTrailingPunctuation(in: source, from: end))

        case .terminal(let ascii, let cjk):
            let isDup = output.hasSuffix(ascii) || output.hasSuffix(cjk) || (ascii == "..." && output.hasSuffix("…"))
            if !isDup {
                if !consumeTrailingComma(&output) { consumeSingleTrailingPeriod(&output) }
                let precededByCJK = output.unicodeScalars.last.map(isCJKScriptScalar) ?? false
                output.append(precededByCJK ? cjk : ascii)
            }
            if let afterDup = consumeMatchingTerminal(in: source, from: end, ascii: ascii, cjk: cjk) { return afterDup }
            return consumeAutoTrailingPunctuation(in: source, from: end)

        case .opening(let ascii, let cjk):
            consumeTrailingComma(&output)
            let precededByCJK = output.unicodeScalars.last.map(isCJKScriptScalar) ?? false
            if let last = output.last, !precededByCJK, !noSpaceBeforeOpening.contains(last) { output.append(" ") }
            output.append(precededByCJK ? cjk : ascii)
            return skipHorizontalSpaces(in: source, from: consumeAutoTrailingPunctuation(in: source, from: end))

        case .closing(let ascii, let cjk):
            consumeTrailingComma(&output)
            let precededByCJK = output.unicodeScalars.last.map(isCJKScriptScalar) ?? false
            output.append(precededByCJK ? cjk : ascii)
            return consumeAutoTrailingPunctuation(in: source, from: end)
        }
    }

    private static func hasLeftBoundary(in output: String) -> Bool {
        guard let ch = output.last(where: { $0 != " " && $0 != "\t" }) else { return true }
        return ch == "\n" || ch == "\r" || clausePunctuation.contains(ch) || CompactEmojiCatalog.isEmojiCharacter(ch)
    }

    private static func hasRightBoundary(in text: String, at index: String.Index) -> Bool {
        let next = skipHorizontalSpaces(in: text, from: index)
        guard next < text.endIndex else { return true }
        let ch = text[next]
        return ch == "\n" || ch == "\r" || clausePunctuation.contains(ch)
    }

    private static func trimTrailingHorizontalSpaces(_ text: inout String) {
        while let last = text.last, last == " " || last == "\t" { text.removeLast() }
    }

    @discardableResult
    private static func consumeTrailingComma(_ text: inout String) -> Bool {
        guard let last = text.last, last == "," || last == "，" else { return false }
        text.removeLast()
        trimTrailingHorizontalSpaces(&text)
        return true
    }

    private static func consumeSingleTrailingPeriod(_ text: inout String) {
        if text.last == "。" || (text.last == "." && !text.hasSuffix("..")) {
            text.removeLast()
            trimTrailingHorizontalSpaces(&text)
        }
    }

    private static func consumeMatchingTerminal(in text: String, from index: String.Index, ascii: String, cjk: String) -> String.Index? {
        let slice = text[index...]
        if slice.hasPrefix(ascii) { return text.index(index, offsetBy: ascii.count) }
        if slice.hasPrefix(cjk) { return text.index(index, offsetBy: cjk.count) }
        if ascii == "..." && slice.hasPrefix("…") { return text.index(after: index) }
        return nil
    }

    private static func consumeAutoTrailingPunctuation(in text: String, from index: String.Index) -> String.Index {
        guard index < text.endIndex else { return index }
        let ch = text[index]
        if ch == "," || ch == "，" || ch == "。" { return text.index(after: index) }
        if ch == "." {
            let next = text.index(after: index)
            if next == text.endIndex || text[next] != "." { return next }
        }
        return index
    }

    private static func skipHorizontalSpaces(in text: String, from index: String.Index) -> String.Index {
        text[index...].drop { $0 == " " || $0 == "\t" }.startIndex
    }
}
