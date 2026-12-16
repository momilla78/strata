import Foundation

/// A tripped guard: retention is frozen until you confirm from the app.
public struct GuardTrip: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// A counter went down (`previous` → `current`).
        case shrink
        /// `current` of the `previous` files changed in one run (see `ChangeGuard`).
        case changes
    }

    public let counter: String
    public let previous: Int
    public let current: Int
    public let at: Date
    /// nil in states written before the change guard existed: those are shrink trips.
    public var kind: Kind? = nil

    public var isChanges: Bool { kind == .changes }

    public var description: String {
        isChanges
            ? "\(current) of \(previous) files modified, renamed or deleted since the previous backup"
            : "\(counter) dropped from \(previous) to \(current)"
    }
}

public struct JobState: Codable, Equatable, Sendable {
    public var lastSuccess: Date?
    /// The first successful run: a job never tested is due for a test restore this long after
    /// it, not straight away. nil in states written before it existed.
    public var firstSuccess: Date?
    public var lastAttempt: Date?
    public var lastOutcome: RunOutcome?
    /// Last accepted value of each guard counter.
    public var counters: [String: Int] = [:]
    public var guardTrip: GuardTrip?
    public var lastRestoreTest: Date?
    /// Last automatic or manual check of the stored data, and why it failed if it did.
    public var lastVerify: Date?
    public var verifyProblem: String?
    /// Monthly history copy: the last one made, the last attempt, and why it failed.
    public var lastHistory: Date?
    public var historyAttempt: Date?
    public var historyProblem: String?
    /// Set while a run is in progress. Still set when no run holds the lock means the last
    /// run was killed: the app was quit, the Mac shut down or crashed.
    public var runningSince: Date?
    /// Last run: files not backed up because over `maxFileMiB` (path → bytes).
    public var skippedLarge: [String: Int64]?
    /// Last run: backed-up files at least `largeFileReportMiB` (path → bytes), and those of
    /// them that were not in the list the run before.
    public var largeFiles: [String: Int64]?
    public var newLargeFiles: [String]?

    public init() {}
}

/// What the monthly checks downloaded from S3 in one calendar month ("2026-11").
public struct VerifyUsage: Codable, Equatable, Sendable {
    public var month: String
    public var bytes: Int64
}

public struct NotificationState: Codable, Equatable, Sendable {
    /// Event id → when it was last sent, so the same alert is not repeated every run.
    public var sent: [String: Date] = [:]
    public var lastDigest: Date?
    /// The last failed Slack send. Shown in the app and the menu bar, because an alert
    /// that cannot leave the Mac must still be seen somewhere.
    public var lastError: String?
    /// Completed runs are reported up to this point (their `finishedAt`).
    public var runsReportedUntil: Date?
    /// Archive and manual runs, reported as soon as they end, up to this point. Separate
    /// from `runsReportedUntil`, which stops before a night run waiting for tomorrow's
    /// summary: with one mark, every archive run after it was sent again each time.
    public var immediateReportedUntil: Date?
    /// Day of the last morning summary of the night's backups.
    public var lastMorningSummary: Date?

    public init() {}
}

/// What `BlockedNotice` already reported.
public struct BlockedState: Codable, Equatable, Sendable {
    var situation: String
    var macOS: Bool?
    var slack: Bool?
}

public struct AppState: Codable, Equatable, Sendable {
    public var jobs: [String: JobState] = [:]
    public var notifications = NotificationState()
    // New fields are optional: a state.json written by an older version must still load.
    public var verifyUsage: VerifyUsage?
    public var recoveryKitSynced: Date?
    public var recoveryKitProblem: String?
    /// Folders under `watchedFolders` that no backup saves, from the agent's last check.
    public var uncovered: [String]?
    public var blocked: BlockedState?

    public init() {}

    public subscript(job name: String) -> JobState {
        get { jobs[name] ?? JobState() }
        set { jobs[name] = newValue }
    }
}

/// state.json: read at the start of a run, written after every change.
public final class StateStore: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()

    public init(url: URL) {
        self.url = url
    }

    public func load() -> AppState {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder.backup.decode(AppState.self, from: data) else { return AppState() }
        return state
    }

    /// The agent and the app can run at the same time (one archive, one daily backup): the
    /// file lock keeps one process from writing over the other's change.
    public func update(_ change: (inout AppState) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        try FileManager.default.ensureDirectory(url.deletingLastPathComponent())
        let fd = open(url.path + ".lock", O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw StorageError("cannot open \(url.lastPathComponent).lock") }
        defer { close(fd) }
        flock(fd, LOCK_EX)
        defer { flock(fd, LOCK_UN) }
        var state = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder.backup.decode(AppState.self, from: $0) } ?? AppState()
        change(&state)
        try writeAtomically(try JSONEncoder.backup.encode(state), to: url)
    }
}
