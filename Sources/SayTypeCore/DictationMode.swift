import Foundation

public enum DictationMode: String, Codable, Equatable, Sendable, CaseIterable {
    case appleFollowKeyboard
    case bilingual

    public static let `default`: DictationMode = .appleFollowKeyboard
}

public enum DictationModePreferences {
    public static let modeKey = "saytype.dictationMode"

    public static func current(in defaults: UserDefaults = .standard) -> DictationMode {
        guard let rawValue = defaults.string(forKey: modeKey),
              let mode = DictationMode(rawValue: rawValue) else {
            return .default
        }
        return mode
    }

    public static func set(_ mode: DictationMode, in defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: modeKey)
    }
}

public struct Qwen3ModelFileSpec: Equatable, Sendable {
    public let filename: String
    public let expectedBytes: Int64
    public let sha256: String

    public init(filename: String, expectedBytes: Int64, sha256: String) {
        self.filename = filename
        self.expectedBytes = expectedBytes
        self.sha256 = sha256
    }
}

public enum Qwen3ModelManifest {
    public static let modelDirectoryName = "qwen3-asr-0.6b-4bit"
    public static let stagingDirectoryName = ".qwen3-asr-0.6b-4bit.downloading"
    public static let pinnedCommit = "313d850181767edf09f00a9c289becca70e58cd0"
    public static let defaultBaseURLString =
        "https://huggingface.co/mlx-community/Qwen3-ASR-0.6B-4bit/resolve/\(pinnedCommit)"
    public static let defaultBaseURL = URL(string: defaultBaseURLString)!
    public static let modelBaseURLOverrideKey = "saytype.modelBaseURL"

    public static let files: [Qwen3ModelFileSpec] = [
        Qwen3ModelFileSpec(
            filename: "config.json",
            expectedBytes: 7_187,
            sha256: "923618cf5ca452fda0253a6be5c1a17f94a2e4851d3b98beb45848565587bd72"
        ),
        Qwen3ModelFileSpec(
            filename: "tokenizer_config.json",
            expectedBytes: 12_487,
            sha256: "4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c"
        ),
        Qwen3ModelFileSpec(
            filename: "vocab.json",
            expectedBytes: 2_776_833,
            sha256: "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910"
        ),
        Qwen3ModelFileSpec(
            filename: "merges.txt",
            expectedBytes: 1_671_853,
            sha256: "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5"
        ),
        Qwen3ModelFileSpec(
            filename: "model.safetensors",
            expectedBytes: 708_236_945,
            sha256: "70c7e67e588062adce4f10796e47ad42ead51c6671eda61a0987eae38ca95ddf"
        ),
    ]

    public static let totalBytes: Int64 = 712_705_305
    public static let minimumFreeDiskBytes: Int64 = 1_500_000_000

    public static func baseURL(in defaults: UserDefaults = .standard) -> URL {
        guard let rawOverride = defaults.string(forKey: modelBaseURLOverrideKey),
              let validated = validatedBaseURL(from: rawOverride) else {
            return defaultBaseURL
        }
        return validated
    }

    public static func validatedBaseURL(from rawValue: String) -> URL? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              let url = components.url else {
            return nil
        }
        return url
    }

    public static func downloadURL(
        for file: Qwen3ModelFileSpec,
        in defaults: UserDefaults = .standard
    ) -> URL {
        baseURL(in: defaults).appendingPathComponent(file.filename, isDirectory: false)
    }

    public static func defaultModelsDirectory(fileManager: FileManager = .default) -> URL {
        let appSupport =
            fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent(
                "Library/Application Support",
                isDirectory: true
            )
        return appSupport
            .appendingPathComponent("SayType", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
    }

    public static func defaultModelDirectory(fileManager: FileManager = .default) -> URL {
        defaultModelsDirectory(fileManager: fileManager)
            .appendingPathComponent(modelDirectoryName, isDirectory: true)
    }

    public static func defaultStagingDirectory(fileManager: FileManager = .default) -> URL {
        defaultModelsDirectory(fileManager: fileManager)
            .appendingPathComponent(stagingDirectoryName, isDirectory: true)
    }

    public static func isModelInstalled(
        at directory: URL? = nil,
        fileManager: FileManager = .default
    ) -> Bool {
        let targetDirectory = directory ?? defaultModelDirectory(fileManager: fileManager)
        return files.allSatisfy { spec in
            let fileURL = targetDirectory.appendingPathComponent(spec.filename, isDirectory: false)
            guard let attributes = try? fileManager.attributesOfItem(atPath: fileURL.path),
                  let fileType = attributes[.type] as? FileAttributeType,
                  fileType == .typeRegular,
                  let fileSize = attributes[.size] as? NSNumber else {
                return false
            }
            return fileSize.int64Value == spec.expectedBytes
        }
    }
}
