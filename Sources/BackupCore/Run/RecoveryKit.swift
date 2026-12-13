import Foundation

/// The recovery kit: the instructions and the programs needed to read the backups,
/// stored next to them. On a new Mac, or years from now without this tool, the kit is
/// enough to get the data back (see docs/RECOVERY.md).
public enum RecoveryKit {
    public static let folder = "recovery-kit/"

    /// The local files of the kit: the instructions shipped in the app bundle plus the
    /// restic and age binaries this Mac uses. Missing pieces are returned as problems.
    public static func localFiles(instructions: URL? = defaultInstructions)
        -> (files: [(name: String, url: URL)], problems: [String]) {
        var files: [(String, URL)] = []
        var problems: [String] = []
        if let instructions, FileManager.default.fileExists(atPath: instructions.path) {
            files.append(("RECOVERY.md", instructions))
        } else {
            problems.append("recovery instructions not found in the app bundle")
        }
        for tool in ["restic", "age", "age-keygen"] {
            if let path = ProcessRunner.locate(tool) {
                // Homebrew installs symlinks: upload the program, not the link.
                files.append((tool, path.resolvingSymlinksInPath()))
            } else {
                problems.append("\(tool) is not installed")
            }
        }
        return (files, problems)
    }

    /// RECOVERY.md inside BackupTool.app/Contents/Resources (copied by build-app.sh).
    public static var defaultInstructions: URL? {
        Bundle.main.url(forResource: "RECOVERY", withExtension: "md")
    }

    /// Uploads every file whose checksum differs from the stored copy. Returns the names
    /// uploaded; an unchanged kit costs only one HEAD request per file.
    @discardableResult
    public static func sync(files: [(name: String, url: URL)], store: ObjectStore,
                            keyPrefix: String?) async throws -> [String] {
        var uploaded: [String] = []
        for file in files {
            let key = joinKey(keyPrefix, folder + file.name)
            let digest = try BundleBuilder.fileDigest(file.url)
            if try await store.head(key: key)?.metadata["sha256"] == digest.sha256 { continue }
            try await ResumableUploader.upload(file: file.url, to: key, store: store, storageClass: .standard,
                                               metadata: ["sha256": digest.sha256], checkpoint: nil,
                                               throttle: Throttle(kibPerSecond: nil),
                                               save: { _ in }, progress: { _, _ in })
            uploaded.append(file.name)
        }
        return uploaded
    }
}
