import Foundation

public struct ResticSnapshot: Codable, Equatable, Sendable {
    public let id: String
    public let shortId: String
    public let time: Date
    public let paths: [String]
    public let tags: [String]?

    enum CodingKeys: String, CodingKey {
        case id, time, paths, tags
        case shortId = "short_id"
    }
}

public struct ResticBackupSummary: Sendable {
    public var snapshotId: String?
    public var filesNew = 0
    public var filesChanged = 0
    public var filesProcessed = 0
    public var bytesAdded: Int64 = 0
    /// Files restic could not read. The snapshot exists, but it is incomplete.
    public var problems: [String] = []
}

/// The destination no longer holds the repository of a job that already had backups.
public struct BackupsGone: Error, CustomStringConvertible {
    public var description: String {
        "the earlier backups are no longer on the destination, so nothing was saved: see "
            + "\"If the backups were deleted\" in RECOVERY.md. If you removed them yourself, "
            + "create a new backup with another name"
    }
}

public struct ResticEntry: Codable, Equatable, Sendable {
    public let path: String
    public let type: String
    public let size: Int64?
}

/// The Attivo profile, done by restic: incremental, deduplicated, encrypted. restic is
/// called as a separate process with its JSON output; the repository password comes from
/// the Keychain through RESTIC_PASSWORD_COMMAND and never passes through this process.
public final class ResticRepository {
    public let repository: String
    private let binary: URL
    private let environment: [String: String]

    /// - Parameters:
    ///   - repository: `s3:https://…/bucket/prefix` or an absolute folder.
    ///   - passwordCommand: how restic gets the password (default: the Keychain).
    ///   - password: tests only, instead of the command.
    public init(repository: String, cacheDirectory: URL, credentials: AWSCredentials? = nil,
                passwordCommand: String? = Keychain.resticPasswordCommand, password: String? = nil,
                binary: URL? = nil) throws {
        self.repository = repository
        self.binary = try binary ?? HelperTool.restic.url()
        var env = ["RESTIC_REPOSITORY": repository, "RESTIC_CACHE_DIR": cacheDirectory.path,
                   "RESTIC_PROGRESS_FPS": "0.2"]
        if let password { env["RESTIC_PASSWORD"] = password } else if let passwordCommand {
            env["RESTIC_PASSWORD_COMMAND"] = passwordCommand
        }
        for (key, value) in credentials?.environment ?? [:] { env[key] = value }
        self.environment = env
    }

    private func run(_ arguments: [String], onLine: ((String) -> Void)? = nil) throws -> ProcessResult {
        try ProcessRunner.run(binary, arguments, environment: environment, onStdoutLine: onLine)
    }

    @discardableResult
    private func check(_ arguments: [String]) throws -> ProcessResult {
        let result = try run(arguments)
        guard result.status == 0 else {
            throw ProcessError(tool: "restic \(arguments.first ?? "")", status: result.status, stderr: result.stderrText)
        }
        return result
    }

    /// Creates the repository the first time. With `hadBackups` a missing repository is not a
    /// first time: somebody removed it, and a new empty one would hide that all backups are gone.
    public func initializeIfNeeded(hadBackups: Bool = false) throws {
        let probe = try run(["cat", "config"])
        if probe.status == 0 { return }
        // Status 10 means "repository does not exist" since restic 0.17; older versions say it in stderr.
        guard probe.status == 10 || probe.stderrText.contains("does not exist")
                || probe.stderrText.contains("Is there a repository at") else {
            throw ProcessError(tool: "restic cat config", status: probe.status, stderr: probe.stderrText)
        }
        guard !hadBackups else {
            throw BackupsGone()
        }
        try check(["init"])
    }

    /// A backup that was killed leaves its lock in the repository. Plain `restic unlock`
    /// removes only stale locks (dead process on this Mac, or older than 30 minutes), never a
    /// live one, so it is safe before every run. Failing to unlock is not an error here: if
    /// a lock is still there, the backup itself reports it.
    public func removeStaleLocks() {
        _ = try? run(["unlock"])
    }

    /// - Parameter excludeFile: extra exact paths to leave out (the files over the size limit).
    public func backup(sources: [String], excludes: [String], tag: String, limitUploadKiB: Int?,
                       excludeFile: URL? = nil,
                       progress: @escaping (Double) -> Void = { _ in }) throws -> ResticBackupSummary {
        var arguments = ["backup", "--json", "--tag", tag, "--one-file-system",
                         "--exclude-caches", "--exclude-if-present", FileScanner.noBackupMarker]
        for exclude in FileScanner.patterns(excludes) { arguments += ["--exclude", exclude] }
        if let excludeFile { arguments += ["--exclude-file", excludeFile.path] }
        if let limitUploadKiB { arguments += ["--limit-upload", String(limitUploadKiB)] }
        arguments.append("--")
        arguments += sources.map(expandTilde)

        var summary = ResticBackupSummary()
        let result = try run(arguments) { line in
            guard let data = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = json["message_type"] as? String else { return }
            switch type {
            case "status":
                if let percent = json["percent_done"] as? Double { progress(percent) }
            case "summary":
                summary.snapshotId = json["snapshot_id"] as? String
                summary.filesNew = json["files_new"] as? Int ?? 0
                summary.filesChanged = json["files_changed"] as? Int ?? 0
                summary.filesProcessed = json["total_files_processed"] as? Int ?? 0
                summary.bytesAdded = (json["data_added"] as? NSNumber)?.int64Value ?? 0
            default:
                break
            }
        }
        // 3 = snapshot created but some files could not be read: reported, not fatal.
        guard result.status == 0 || (result.status == 3 && summary.snapshotId != nil) else {
            throw ProcessError(tool: "restic backup", status: result.status, stderr: result.stderrText)
        }
        summary.problems = Self.problems(inStderr: result.stderrText)
        if result.status == 3, summary.problems.isEmpty {
            summary.problems = ["restic could not read some files: the snapshot is incomplete"]
        }
        return summary
    }

    /// What restic could not read. Even with --json it says so on stderr, one JSON object per
    /// file or folder. A file can fail twice (scan and backup): each path is reported once.
    static func problems(inStderr text: String) -> [String] {
        var seen = Set<String>(), problems: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            if let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] {
                guard json["message_type"] as? String == "error" else { continue }
                let item = json["item"] as? String ?? "?"
                let message = (json["error"] as? [String: Any])?["message"] as? String ?? "error"
                if seen.insert(item).inserted { problems.append("\(item): \(message)") }
            }
        }
        return problems
    }

    public func snapshots(tag: String? = nil) throws -> [ResticSnapshot] {
        var arguments = ["snapshots", "--json"]
        if let tag { arguments += ["--tag", tag] }
        let result = try check(arguments)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = Self.parseResticDate(text) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "bad date \(text)"))
        }
        return try decoder.decode([ResticSnapshot]?.self, from: result.stdout) ?? []
    }

    /// Applies retention and prunes unreferenced data. Never called while the
    /// anti-emptying guard is tripped.
    public func forget(tag: String, retention: Retention) throws {
        try check(["forget", "--prune", "--tag", tag, "--group-by", "tags"] + RetentionPolicy.resticFlags(retention))
    }

    /// Reads back a random part of the stored data and verifies it.
    public func verify(readDataSubset: String = "5%") throws {
        try check(["check", "--read-data-subset=\(readDataSubset)"])
    }

    /// Restores exact paths (a folder brings everything under it). restic reads includes as
    /// patterns, so glob characters are escaped; the list goes through a file, because a
    /// selection can hold thousands of paths. Empty means the whole snapshot.
    public func restore(snapshot: String, to destination: URL, exactPaths: [String] = []) throws {
        let restore = ["restore", snapshot, "--target", destination.path]
        guard !exactPaths.isEmpty else { try check(restore); return }
        let list = FileManager.default.temporaryDirectory.appendingPathComponent("backuptool-include-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: list) }
        let lines = exactPaths.map(ConfigEditing.resticLine)
        guard !lines.contains(nil) else {
            throw StorageError("a selected name contains a line break: restore the folder that holds it")
        }
        try Data(lines.map { $0! + "\n" }.joined().utf8).write(to: list)
        try check(restore + ["--include-file", list.path])
    }

    public func list(snapshot: String) throws -> [ResticEntry] {
        let result = try check(["ls", "--json", snapshot])
        return result.stdoutText.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["struct_type"] as? String == "node",
                  let path = json["path"] as? String, let type = json["type"] as? String else { return nil }
            return ResticEntry(path: path, type: type, size: (json["size"] as? NSNumber)?.int64Value)
        }
    }

    /// Files whose name matches `pattern` (a glob, case-insensitive) in every snapshot of
    /// `tag`: snapshot id → the matching files with their size and date.
    public func find(_ pattern: String, tag: String) throws -> [(snapshot: String, files: [(path: String, size: Int64, modified: Date?)])] {
        let result = try check(["find", "--json", "-i", "--tag", tag, pattern])
        guard let groups = try JSONSerialization.jsonObject(with: result.stdout) as? [[String: Any]] else { return [] }
        return groups.compactMap { group in
            guard let snapshot = group["snapshot"] as? String,
                  let matches = group["matches"] as? [[String: Any]] else { return nil }
            let files = matches.compactMap { match -> (path: String, size: Int64, modified: Date?)? in
                guard match["type"] as? String == "file", let path = match["path"] as? String else { return nil }
                return (path, (match["size"] as? NSNumber)?.int64Value ?? 0,
                        (match["mtime"] as? String).flatMap(Self.parseResticDate))
            }
            return (snapshot, files)
        }
    }

    /// `text` as a glob that matches it anywhere in a name, its glob characters taken literally.
    static func containsPattern(_ text: String) -> String {
        "*" + text.map { "*?[]\\".contains($0) ? "\\\($0)" : String($0) }.joined() + "*"
    }

    static func parseResticDate(_ text: String) -> Date? {
        // restic prints nanoseconds and a zone offset: 2026-11-06T03:00:01.123456789+01:00
        var trimmed = text
        if let dot = text.firstIndex(of: "."),
           let zone = text[dot...].firstIndex(where: { $0 == "+" || $0 == "-" || $0 == "Z" }) {
            let fraction = text[text.index(after: dot)..<zone].prefix(3)
            trimmed = String(text[..<dot]) + "." + fraction + String(text[zone...])
        }
        return ISO8601DateFormatter.withFractions.date(from: trimmed)
            ?? ISO8601DateFormatter().date(from: text)
    }
}
