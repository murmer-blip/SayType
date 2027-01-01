import Foundation

/// Version and source revision stamped into `Info.plist` by `scripts/build-app.sh`.
public struct BuildMetadata: Codable, Equatable, Sendable {
    public static let gitSHAInfoKey = "SayTypeGitSHA"
    public static let gitDirtyInfoKey = "SayTypeGitDirty"

    public let version: String
    public let build: String
    public let gitSHA: String?
    public let gitDirty: Bool?

    public init(version: String, build: String, gitSHA: String?, gitDirty: Bool?) {
        self.version = version
        self.build = build
        self.gitSHA = gitSHA
        self.gitDirty = gitDirty
    }

    public init(infoDictionary: [String: Any]?) {
        let sha = (infoDictionary?[Self.gitSHAInfoKey] as? String).flatMap(Self.validatedSHA)
        self.init(
            version: infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
            build: infoDictionary?["CFBundleVersion"] as? String ?? "unknown",
            gitSHA: sha,
            gitDirty: sha == nil ? nil : infoDictionary?[Self.gitDirtyInfoKey] as? Bool
        )
    }

    public static let current = BuildMetadata(infoDictionary: Bundle.main.infoDictionary)

    public var logDescription: String {
        "version=\(version) build=\(build) git=\(gitSHA ?? "unknown") dirty=\(gitDirty.map(String.init) ?? "unknown")"
    }

    private static func validatedSHA(_ raw: String) -> String? {
        (7...64).contains(raw.utf8.count) && raw.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            ? raw : nil
    }
}
