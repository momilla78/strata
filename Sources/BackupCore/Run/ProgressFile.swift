import Foundation

/// Where a running backup says how far it is, so the app can show it whichever process runs
/// it: the app itself, or the launchd agent at night. One small JSON per job in
/// `progress/`, rewritten every few seconds and removed when the run ends.
public final class ProgressFile: @unchecked Sendable {
    public static let interval: TimeInterval = 3

    private let url: URL
    private let startedAt: Date
    private let lock = NSLock()
    private var lastWrite = Date.distantPast
    private var lastMessage = ""
    private var doneAtStart: Int64?

    public init(paths: AppPaths, job: String, startedAt: Date = Date()) {
        url = paths.progressFile(job)
        self.startedAt = startedAt
    }

    /// Writes at most every `interval` seconds, or at once when the step changes.
    public func write(_ update: RunProgress, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        if doneAtStart == nil, let done = update.overallDone { doneAtStart = done }
        guard update.message != lastMessage || now.timeIntervalSince(lastWrite) >= Self.interval else { return }
        lastWrite = now
        lastMessage = update.message
        var record = update
        record.startedAt = startedAt
        record.pid = getpid()
        record.overallDoneAtStart = doneAtStart
        guard let data = try? JSONEncoder.backup.encode(record) else { return }
        try? FileManager.default.ensureDirectory(url.deletingLastPathComponent())
        try? writeAtomically(data, to: url)
    }

    public func remove() {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.removeItem(at: url)
    }

    /// Runs in progress, by job. A file left by a process that no longer exists (killed,
    /// Mac shut down) is ignored and removed.
    public static func running(paths: AppPaths) -> [String: RunProgress] {
        let folder = paths.progress
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var result: [String: RunProgress] = [:]
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let progress = try? JSONDecoder.backup.decode(RunProgress.self, from: data) else { continue }
            guard let pid = progress.pid, isAlive(pid) else {
                try? FileManager.default.removeItem(at: file)
                continue
            }
            result[progress.job] = progress
        }
        return result
    }

    static func isAlive(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }
}
