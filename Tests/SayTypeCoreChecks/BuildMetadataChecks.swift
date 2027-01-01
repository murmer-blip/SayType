import SayTypeCore

enum BuildMetadataChecks {
    static func run() {
        checkFullValues()
        checkMissingValues()
        checkMalformedValues()
    }

    private static func checkFullValues() {
        let dirty = BuildMetadata(infoDictionary: info(sha: "0123456789ab", dirty: true))
        expect(dirty == BuildMetadata(version: "1.2.3", build: "45", gitSHA: "0123456789ab", gitDirty: true))
        expect(dirty.logDescription == "version=1.2.3 build=45 git=0123456789ab dirty=true")

        let clean = BuildMetadata(infoDictionary: info(sha: "0123456789ab", dirty: false))
        expect(clean.gitDirty == false)
        expect(clean.logDescription == "version=1.2.3 build=45 git=0123456789ab dirty=false")

        // Shortest and longest accepted revisions.
        for sha in ["abcdef0", String(repeating: "f", count: 64)] {
            expect(BuildMetadata(infoDictionary: info(sha: sha, dirty: false)).gitSHA == sha)
        }
    }

    private static func checkMissingValues() {
        let unknown = BuildMetadata(version: "unknown", build: "unknown", gitSHA: nil, gitDirty: nil)
        expect(BuildMetadata(infoDictionary: nil) == unknown)
        expect(BuildMetadata(infoDictionary: [:]) == unknown)
        expect(unknown.logDescription == "version=unknown build=unknown git=unknown dirty=unknown")

        let unstamped = BuildMetadata(infoDictionary: info(sha: nil, dirty: nil))
        expect(unstamped.logDescription == "version=1.2.3 build=45 git=unknown dirty=unknown")

        let withoutDirty = BuildMetadata(infoDictionary: info(sha: "0123456789ab", dirty: nil))
        expect(withoutDirty.gitDirty == nil)
        expect(withoutDirty.logDescription == "version=1.2.3 build=45 git=0123456789ab dirty=unknown")

        // The dirty flag means nothing without a revision.
        expect(BuildMetadata(infoDictionary: info(sha: nil, dirty: true)).gitDirty == nil)
    }

    private static func checkMalformedValues() {
        let malformed: [Any] = [
            "",
            "abcdef",
            String(repeating: "a", count: 65),
            "0123456789AB",
            "0123456789ag",
            "0123456 789a",
            "0123456789ab\n",
            "０１２３４５６",
            123_456_789,
        ]
        for sha in malformed {
            let metadata = BuildMetadata(infoDictionary: info(sha: sha, dirty: true))
            expect(metadata.gitSHA == nil)
            expect(metadata.gitDirty == nil)
            expect(metadata.logDescription == "version=1.2.3 build=45 git=unknown dirty=unknown")
        }

        expect(BuildMetadata(infoDictionary: info(sha: "0123456789ab", dirty: "yes")).gitDirty == nil)
        let wrongTypes = BuildMetadata(infoDictionary: ["CFBundleShortVersionString": 1, "CFBundleVersion": 2])
        expect(wrongTypes.version == "unknown" && wrongTypes.build == "unknown")
    }

    private static func info(sha: Any?, dirty: Any?) -> [String: Any] {
        var info: [String: Any] = ["CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "45"]
        info[BuildMetadata.gitSHAInfoKey] = sha
        info[BuildMetadata.gitDirtyInfoKey] = dirty
        return info
    }
}
