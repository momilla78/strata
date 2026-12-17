import Foundation

/// Where the tool keeps its own files. Everything lives outside the repo and outside
/// iCloud/Drive: config, state, history, staging for archives.
public struct AppPaths: Sendable {
    public let root: URL
    /// Where the approved configuration is. Nil only in tests and in the demo of a debug
    /// build: then config.json is used as it is.
    let protected: ProtectedFolder?
    /// The real data folder of this user, not a test or a demo. Only then the real Slack
    /// webhook and the macOS notifications are used: a test once sent real alerts.
    public let isInstalled: Bool

    public init(root: URL) {
        self.init(root: root, protected: nil)
    }

    init(root: URL, protected: ProtectedFolder?, isInstalled: Bool = false) {
        self.root = root
        self.protected = protected
        self.isInstalled = isInstalled
    }

    func allowed(_ credentials: CredentialStore) -> CredentialStore {
        isInstalled || !(credentials is Keychain) ? credentials : MemoryCredentialStore()
    }

    func allowed(_ system: SystemNotifier?) -> SystemNotifier? {
        isInstalled || !(system is AppleScriptNotifier) ? system : nil
    }

    /// In debug builds `BACKUPTOOL_HOME` moves everything elsewhere: a demo, or a second
    /// configuration, without touching the real one. The installed app ignores it: it has Full
    /// Disk Access, and any process could start it on a config.json of its own.
    /// scripts/check-release-build.sh fails if this code gets into a release build.
    public static let standard: AppPaths = {
        #if DEBUG
        if let home = ProcessInfo.processInfo.environment["BACKUPTOOL_HOME"], home.hasPrefix("/") {
            FileHandle.standardError.write(Data("debug build: BACKUPTOOL_HOME replaces the real data folder\n".utf8))
            // BACKUPTOOL_PROTECTED: a folder of yours in place of the administrator's, to try approvals.
            let protected = ProcessInfo.processInfo.environment["BACKUPTOOL_PROTECTED"].map {
                ProtectedFolder(url: URL(fileURLWithPath: $0, isDirectory: true), owner: getuid(), tools: [])
            }
            return AppPaths(root: URL(fileURLWithPath: home, isDirectory: true), protected: protected)
        }
        let protected = ProtectedFolder(url: ProtectedFolder.system.url, owner: 0, tools: [])
        #else
        let protected = ProtectedFolder.system
        #endif
        return AppPaths(root: URL(fileURLWithPath: UserAccount.home, isDirectory: true)
            .appendingPathComponent("Library/Application Support/BackupTool", isDirectory: true),
            protected: protected, isInstalled: true)
    }()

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

/// The account this process runs as, from the system's user database. Foundation's answers
/// (`homeDirectoryForCurrentUser`, `NSHomeDirectory`, `~`) follow the `CFFIXED_USER_HOME`
/// variable, which moves the configuration just like `BACKUPTOOL_HOME`.
public enum UserAccount {
    public static let home = entry.map { String(cString: $0.pointee.pw_dir) } ?? "/var/empty"
    static let name = entry.map { String(cString: $0.pointee.pw_name) } ?? ""
    private static var entry: UnsafeMutablePointer<passwd>? { getpwuid(getuid()) }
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
