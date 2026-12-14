import Foundation

public enum RunOutcome: String, Codable, Sendable {
    case success
    /// Backup done, with problems worth looking at (unreadable files, guard tripped).
    case warning
    case failure
    /// Not run: on battery, destination not connected, another run in progress.
    case skipped
}

public struct RunRecord: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let job: String
    public let profile: ProfileKind
    public let destination: String
    public let startedAt: Date
    public var finishedAt: Date
    public var outcome: RunOutcome
    /// One line for the history list. Local only: it may name files.
    public var summary: String
    public var problems: [String]
    public var bytesUploaded: Int64
    /// restic snapshot id, Critico stamp or Archivio bundle ids.
    public var reference: String?
    /// Short, path-free reason for a failure, safe to send to Slack.
    public var failureCategory: String?
    /// Files saved by this run: new or changed ones for Attivo, all of them for a full
    /// Critico archive, the archived ones for Archivio. nil in older records.
    public var filesSaved: Int?
    /// What the job occupies on its destination after this run. nil when it could not be
    /// listed, and in older records.
    public var storedBytes: Int64?
    /// Who started it. nil in older records.
    public var trigger: RunTrigger?
    /// The monthly copy to Deep Archive, not the job's own backup.
    public var monthlyHistory: Bool?
    /// Attivo: files new in this run, and all the files it processed. nil otherwise and in
    /// older records.
    public var filesNew: Int?
    public var filesTotal: Int?

    public init(job: Job, startedAt: Date = Date()) {
        id = UUID()
        self.job = job.name
        profile = job.profile
        destination = job.destination
        self.startedAt = startedAt
        finishedAt = startedAt
        outcome = .success
        summary = ""
        problems = []
        bytesUploaded = 0
    }
}

/// history.jsonl: one record per line, appended. Never rewritten, so a crash loses at
/// most the run in progress.
public final class RunHistory: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()

    public init(url: URL) {
        self.url = url
    }

    public func append(_ record: RunRecord) throws {
        lock.lock(); defer { lock.unlock() }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var line = try encoder.encode(record)
        line.append(0x0A)
        try FileManager.default.ensureDirectory(url.deletingLastPathComponent())
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        // Another process may be appending too: whole lines, one at a time.
        flock(handle.fileDescriptor, LOCK_EX)
        defer { flock(handle.fileDescriptor, LOCK_UN) }
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
    }

    /// Newest first.
    public func records(job: String? = nil, limit: Int = 200) -> [RunRecord] {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder.backup
        let all = data.split(separator: 0x0A).compactMap { try? decoder.decode(RunRecord.self, from: Data($0)) }
        return Array(all.reversed().filter { job == nil || $0.job == job }.prefix(limit))
    }
}
