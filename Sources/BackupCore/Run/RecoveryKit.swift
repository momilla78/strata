import Foundation

/// The recovery kit: the instructions and the programs needed to read the backups,
/// stored next to them. On a new Mac, or years from now without this tool, the kit is
/// enough to get the data back (see docs/RECOVERY.md).
///
/// The programs are the official downloads of Support/helpers.lock, as they were published,
/// so that whoever restores can check them against the SHA-256 of the lock file kept
/// outside AWS. The Mac's credentials can overwrite the kit: the check is what makes it safe.
public enum RecoveryKit {
    public static let folder = "recovery-kit/"
    /// The programs of helpers.lock that a restore without the app needs.
    static let programs: Set<String> = ["restic", "age"]

    /// The local files of the kit, from the app's Resources folder (build-app.sh): the
    /// instructions, helpers.lock and, in `kit/`, the downloads it lists. A download whose
    /// SHA-256 differs from the lock is not uploaded. Missing pieces are returned as problems.
    public static func localFiles(resources: URL? = Bundle.main.resourceURL)
        -> (files: [(name: String, url: URL)], problems: [String]) {
        guard let resources else { return ([], ["the app has no Resources folder"]) }
        var files: [(String, URL)] = []
        var problems: [String] = []
        for name in ["RECOVERY.md", "helpers.lock"] {
            let url = resources.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) {
                files.append((name, url))
            } else {
                problems.append("\(name) not found in the app bundle")
            }
        }
        guard let lock = try? String(contentsOf: resources.appendingPathComponent("helpers.lock"), encoding: .utf8) else {
            return (files, problems)
        }
        var found: Set<String> = []
        for line in lock.split(separator: "\n") where !line.hasPrefix("#") {
            let fields = line.split(separator: " ").map(String.init)
            guard fields.count == 4, programs.contains(fields[0]),
                  let download = URL(string: fields[2])?.lastPathComponent, !download.isEmpty else { continue }
            found.insert(fields[0])
            let url = resources.appendingPathComponent("kit").appendingPathComponent(download)
            guard let digest = try? BundleBuilder.fileDigest(url) else {
                problems.append("\(download) not found in the app bundle")
                continue
            }
            guard digest.sha256 == fields[3] else {
                problems.append("\(download) does not match the SHA-256 of helpers.lock")
                continue
            }
            files.append((download, url))
        }
        for missing in programs.subtracting(found).sorted() {
            problems.append("helpers.lock does not list \(missing)")
        }
        return (files, problems)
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
