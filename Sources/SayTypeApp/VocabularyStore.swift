import Foundation
import SayTypeCore

enum VocabularyStore {
    private enum HintError: LocalizedError {
        case listFull

        var errorDescription: String? {
            "Your hint list is full (100 phrases). Remove old hints from the file before adding more."
        }
    }
    static func load() -> DomainVocabulary {
        do {
            let url = try vocabularyURL()
            if FileManager.default.fileExists(atPath: url.path) {
                let data = try Data(contentsOf: url)
                let vocabulary = try JSONDecoder().decode(DomainVocabulary.self, from: data)
                AppLog.write("loaded domain vocabulary terms=\(vocabulary.terms.count) path=\(url.path)")
                return vocabulary
            }

            let vocabulary = DomainVocabulary.builtIn
            try write(vocabulary, to: url)
            AppLog.write("created domain vocabulary terms=\(vocabulary.terms.count) path=\(url.path)")
            return vocabulary
        } catch {
            AppLog.write("domain vocabulary fallback: \(error.localizedDescription)")
            return .builtIn
        }
    }

    static func vocabularyURL() throws -> URL {
        guard let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw CocoaError(.fileNoSuchFile)
        }

        return applicationSupport
            .appendingPathComponent("SayType", isDirectory: true)
            .appendingPathComponent("dictionary.json", isDirectory: false)
    }

    @discardableResult
    static func ensureFile() throws -> URL {
        let url = try vocabularyURL()
        if !FileManager.default.fileExists(atPath: url.path) {
            try write(.builtIn, to: url)
        }
        return url
    }

    @discardableResult
    static func addHints(_ text: String) throws -> Int {
        let url = try ensureFile()
        return try addHints(text, to: url)
    }

    // Read strictly here: a malformed hand-edited file must never be overwritten.
    @discardableResult
    static func addHints(_ text: String, to url: URL) throws -> Int {
        var vocabulary = try JSONDecoder().decode(DomainVocabulary.self, from: Data(contentsOf: url))
        var seen = Set(vocabulary.terms.flatMap { [$0.text] + $0.hints }.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        })
        var additions: [DomainVocabulary.Term] = []
        for line in text.components(separatedBy: .newlines) {
            let phrase = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !phrase.isEmpty, seen.insert(phrase.lowercased()).inserted {
                additions.append(.init(text: phrase))
            }
        }
        if !additions.isEmpty {
            // Each mutation recompiles the replacement rules. Apply the entire batch once.
            vocabulary.terms.append(contentsOf: additions)
            let count = Set(vocabulary.terms.flatMap { [$0.text] + $0.hints }.map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }.filter { !$0.isEmpty }).count
            guard count <= DomainVocabulary.maximumRecognitionHints else { throw HintError.listFull }
            try write(vocabulary, to: url)
        }
        return additions.count
    }

    private static func write(_ vocabulary: DomainVocabulary, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        let data = try encoder.encode(vocabulary)
        try data.write(to: url, options: .atomic)
    }
}
