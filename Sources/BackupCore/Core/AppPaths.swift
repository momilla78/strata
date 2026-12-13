import Foundation

/// Where the tool keeps its own files. Everything lives outside the repo and outside
/// iCloud/Drive: config, state, history, staging for archives.
public struct AppPaths: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// `BACKUPTOOL_HOME` moves everything elsewhere: a demo, or a second configuration,
    /// without touching the real one.
    public static var standard: AppPaths {
        if let home = ProcessInfo.processInfo.environment["BACKUPTOOL_HOME"], home.hasPrefix("/") {
            return AppPaths(root: URL(fileURLWithPath: home, isDirectory: true))
        }
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/BackupTool", isDirectory: true)
        return AppPaths(root: base)
    }

    public var config: URL { root.appendingPathComponent("config.json") }
    public var state: URL { root.appendingPathComponent("state.json") }
    public var history: URL { root.appendingPathComponent("history.jsonl") }
    /// The last look at what is stored on AWS (the app's AWS storage tab).
    public var storageSummary: URL { root.appendingPathComponent("aws-storage.json") }
    /// Held by the Critico and Attivo backups, the monthly check and the monthly copy.
    public var lock: URL { root.appendingPathComponent("run.lock") }
    /// Held by the Archivio jobs, which can run for hours: they never hold up the daily backups.
    public var archiveLock: URL { root.appendingPathComponent("run-archive.lock") }
    public var logs: URL { root.appendingPathComponent("logs", isDirectory: true) }
    public var staging: URL { root.appendingPathComponent("staging", isDirectory: true) }
    public var exports: URL { root.appendingPathComponent("exports", isDirectory: true) }
    /// One file per running job, read by the app (see `ProgressFile`).
    public var progress: URL { root.appendingPathComponent("progress", isDirectory: true) }
    public func progressFile(_ job: String) -> URL { progress.appendingPathComponent("\(job).json") }

    /// Per-job folder for archive plans, upload journals and the local manifest catalog.
    public func jobDirectory(_ job: String) -> URL {
        root.appendingPathComponent("jobs", isDirectory: true)
            .appendingPathComponent(job, isDirectory: true)
    }

    public func ensureExists() throws {
        for dir in [root, logs, staging, exports] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
    }
}

extension FileManager {
    func ensureDirectory(_ url: URL) throws {
        try createDirectory(at: url, withIntermediateDirectories: true,
                            attributes: [.posixPermissions: 0o700])
    }
}

/// Writes through a temporary file and renames it, so a crash mid-write never leaves a
/// truncated state or journal behind: losing the journal means re-uploading gigabytes.
func writeAtomically(_ data: Data, to url: URL) throws {
    try FileManager.default.ensureDirectory(url.deletingLastPathComponent())
    try data.write(to: url, options: [.atomic])
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
}

extension JSONEncoder {
    static var backup: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

extension JSONDecoder {
    static var backup: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
