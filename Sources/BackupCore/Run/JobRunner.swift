import Foundation

public enum RunTrigger: String, Codable, Sendable {
    /// Started by the launchd agent: silent when there is nothing to do.
    case scheduled
    /// Started by hand from the CLI or the app.
    case manual
}

public struct RunProgress: Codable, Equatable, Sendable {
    public let job: String
    public let message: String
    /// The current step (an Archivio bundle, or the whole restic run), 0…1 when known.
    public let fraction: Double?
    /// The whole run: source bytes done and to do. Nil when not known (Critico, restic).
    public var overallDone: Int64?
    public var overallTotal: Int64?
    /// The whole run, 0…1, when only a percentage is known (restic).
    public var overallFraction: Double?
    /// What the current step is doing (an Archivio bundle: "encrypting", "uploading"…).
    public var phase: String?
    /// Archivio: bundles and source bytes archived before this plan, and bundles still to do.
    public var archivedBundles: Int?
    public var archivedBytes: Int64?
    public var bundlesLeft: Int?
    /// Filled in by `ProgressFile`: when the run started, by which process, and how much of
    /// the total was already done then (an Archivio run that resumes), for the time estimate.
    public var startedAt: Date?
    public var pid: Int32?
    public var overallDoneAtStart: Int64?

    public init(job: String, message: String, fraction: Double?, overallDone: Int64? = nil,
                overallTotal: Int64? = nil, overallFraction: Double? = nil, phase: String? = nil,
                archivedBundles: Int? = nil, archivedBytes: Int64? = nil, bundlesLeft: Int? = nil) {
        self.job = job
        self.message = message
        self.fraction = fraction
        self.overallDone = overallDone
        self.overallTotal = overallTotal
        self.overallFraction = overallFraction
        self.phase = phase
        self.archivedBundles = archivedBundles
        self.archivedBytes = archivedBytes
        self.bundlesLeft = bundlesLeft
    }

    /// The whole run, 0…1, from bytes when known, else from the percentage.
    public var overall: Double? {
        if let done = overallDone, let total = overallTotal, total > 0 { return min(1, Double(done) / Double(total)) }
        return overallFraction
    }

    /// Seconds left at the speed of this run so far; nil in the first five minutes, when the
    /// speed says little (Drive files fetched one by one can crawl, then race).
    public func secondsLeft(now: Date = Date()) -> TimeInterval? {
        guard let startedAt, let done = overallDone, let total = overallTotal else { return nil }
        let elapsed = now.timeIntervalSince(startedAt)
        let gained = done - (overallDoneAtStart ?? 0)
        guard elapsed >= 300, gained > 0, total > done else { return nil }
        return Double(total - done) / (Double(gained) / elapsed)
    }
}

/// Runs one job end to end: preconditions, exports, guard, engine, retention, state,
/// history, notifications. Every outcome lands in the history, including failures.
public final class JobRunner: @unchecked Sendable {
    public let config: Configuration
    public let paths: AppPaths
    public let stateStore: StateStore
    public let history: RunHistory
    private let credentials: CredentialStore
    private let system: SystemNotifier?
    private let slackOverride: MessageSender?
    private let isOnBattery: () -> Bool
    /// Tests only: a literal restic password instead of the Keychain command.
    var resticPasswordForTests: String?

    public init(config: Configuration, paths: AppPaths = .standard, credentials: CredentialStore = Keychain(),
                system: SystemNotifier? = AppleScriptNotifier(), slack: MessageSender? = nil,
                isOnBattery: @escaping () -> Bool = { PowerSource.isOnBattery }) {
        self.config = config
        self.paths = paths
        self.stateStore = StateStore(url: paths.state)
        self.history = RunHistory(url: paths.history)
        self.credentials = paths.allowed(credentials)
        self.system = paths.allowed(system)
        self.slackOverride = slack
        self.isOnBattery = isOnBattery
    }

    // MARK: Entry points

    /// What the agent calls every 15 minutes.
    public func runDue(now: Date = Date()) async -> [RunRecord] {
        var records: [RunRecord] = recoverInterruptedRuns()
        let state = stateStore.load()
        // Approved again: the same problem, if it comes back, is news.
        if state.blocked != nil { try? stateStore.update { $0.blocked = nil } }
        for job in config.jobs where Scheduler.isDue(job, state: state[job: job.name], now: now) {
            if let record = await run(job: job.name, trigger: .scheduled) { records.append(record) }
        }
        records += await monthlyMaintenance(now: now)
        records += await monthlyHistory(now: now)
        checkCoverage(now: now)
        await notify()
        return records
    }

    /// Records the watched folders that no backup saves, for the alert and the app. A few
    /// directory listings: cheap enough for every agent run.
    public func checkCoverage(now: Date = Date()) {
        let found = Coverage(jobs: config.jobs)
            .uncovered(in: config.watchedFolders ?? [], ignoring: config.ignoredFolders ?? [], now: now)
        try? stateStore.update { $0.uncovered = found.isEmpty ? nil : found }
    }

    public static let maintenanceInterval: TimeInterval = 30 * 86_400
    static var queuePollNanoseconds: UInt64 = 5_000_000_000

    /// Once a month per job: read back part of the stored data, within the download limit
    /// (`verifyMonthlyGiB`); then refresh the recovery kit. Runs after the backups, so it
    /// never delays one, and holds the run lock like a backup.
    func monthlyMaintenance(now: Date = Date()) async -> [RunRecord] {
        guard let lock = RunLock.acquire(paths.lock) else { return [] }
        defer { withExtendedLifetime(lock) {} }
        var records: [RunRecord] = []
        let budget = Int64(config.effectiveVerifyMonthlyGiB) * 1_073_741_824
        let month = Self.monthKey(now)
        var state = stateStore.load()
        var used = state.verifyUsage?.month == month ? state.verifyUsage!.bytes : 0

        let due = config.jobs.filter { job in
            let s = state[job: job.name]
            return budget > 0 && s.lastSuccess != nil
                && now.timeIntervalSince(s.lastVerify ?? .distantPast) >= Self.maintenanceInterval
        }
        let restorer = Restorer(runner: self)
        for (index, job) in due.enumerated() {
            guard let destination = config.destination(named: job.destination),
                  DestinationResolver.isAvailable(destination) else { continue }
            // An Archivio job still uploading is checked on a later run, not under its feet.
            let archiveLock = job.profile == .archivio ? RunLock.acquire(paths.archiveLock) : nil
            if job.profile == .archivio && archiveLock == nil { continue }
            defer { withExtendedLifetime(archiveLock) {} }
            let metered = destination.kind == .s3
            var cap: Int64?
            if metered {
                let remainingJobs = due[index...].filter { config.destination(named: $0.destination)?.kind == .s3 }.count
                guard let share = Self.downloadCap(budget: budget, used: used, meteredJobsLeft: remainingJobs) else {
                    continue  // limit reached: the check waits for next month
                }
                cap = share
            }
            var record = RunRecord(job: job, startedAt: now)
            do {
                let result = try await restorer.verify(job: job.name, maxDownloadBytes: cap)
                if metered { used += result.bytesRead }
                record.summary = "Monthly check: \(result.message)"
                try? stateStore.update {
                    $0[job: job.name].lastVerify = now
                    $0[job: job.name].verifyProblem = nil
                }
            } catch {
                record.outcome = .failure
                record.failureCategory = "check of the stored data failed"
                record.summary = "Monthly check failed"
                record.problems.append(String(describing: error))
                let problem = String(describing: error)
                try? stateStore.update {
                    $0[job: job.name].lastVerify = now
                    $0[job: job.name].verifyProblem = problem
                }
            }
            record.finishedAt = Date()
            try? history.append(record)
            records.append(record)
        }
        let usage = VerifyUsage(month: month, bytes: used)
        try? stateStore.update { $0.verifyUsage = usage }

        state = stateStore.load()
        if now.timeIntervalSince(state.recoveryKitSynced ?? .distantPast) >= Self.maintenanceInterval {
            await syncRecoveryKit(now: now)
        }
        return records
    }

    /// Once a month, a full compressed copy of every Attivo and Critico job to Deep Archive
    /// (`historyDestination`), independent of restic and of the Critico archives. December's
    /// copy goes to `history/yearly`, kept for ever; the others to `history/monthly`, which
    /// the bucket's lifecycle rule deletes after a year: the Mac cannot delete there.
    func monthlyHistory(now: Date = Date()) async -> [RunRecord] {
        guard let name = config.historyDestination, let destination = config.destination(named: name),
              DestinationResolver.isAvailable(destination) else { return [] }
        let state = stateStore.load()
        let due = config.jobs.filter { Self.historyDue($0, state: state[job: $0.name], now: now) }
        guard !due.isEmpty, let lock = RunLock.acquire(paths.lock) else { return [] }
        defer { withExtendedLifetime(lock) {} }
        let awake = SleepGuard(reason: "BackupTool is making the monthly history copy")
        defer { withExtendedLifetime(awake) {} }
        let area = Self.historyArea(now)
        var records: [RunRecord] = []
        for job in due {
            var record = RunRecord(job: job, startedAt: now)
            record.trigger = .scheduled
            record.monthlyHistory = true
            try? stateStore.update { $0[job: job.name].historyAttempt = now }
            do {
                let resolved = try DestinationResolver.resolve(destination)
                let engine = CriticoEngine(job: job, store: resolved.store,
                                           cipher: try AgeCipher(recipient: config.ageRecipient), paths: paths,
                                           keyPrefix: resolved.keyPrefix, area: area,
                                           storageClass: .deepArchive, compress: true)
                let skipped = Set(state[job: job.name].skippedLarge?.keys.map { $0 } ?? [])
                let report = try await engine.run(sources: historySources(job), now: now, skipping: skipped)
                record.bytesUploaded = report.bytesUploaded
                record.filesSaved = report.filesArchived
                record.problems = report.problems
                record.outcome = report.problems.isEmpty ? .success : .warning
                let kept = area == "history/yearly" ? "the yearly one, kept for ever" : "kept for a year"
                record.summary = "Monthly full copy (expected): all \(count(report.filesArchived, "file")), \(kept)"
                try? stateStore.update {
                    $0[job: job.name].lastHistory = now
                    $0[job: job.name].historyProblem = nil
                }
            } catch {
                record.outcome = .failure
                record.failureCategory = "monthly copy failed"
                record.summary = "Monthly copy to Deep Archive failed"
                record.problems.append(String(describing: error))
                let problem = String(describing: error)
                try? stateStore.update { $0[job: job.name].historyProblem = problem }
            }
            record.finishedAt = Date()
            try? history.append(record)
            records.append(record)
        }
        return records
    }

    /// Attivo and Critico jobs that have a backup, no copy yet this month, and no attempt in
    /// the last day (a failure is retried the next day, not every 15 minutes).
    static func historyDue(_ job: Job, state: JobState, now: Date) -> Bool {
        guard job.profile != .archivio, state.lastSuccess != nil else { return false }
        if let last = state.lastHistory, monthKey(last) == monthKey(now) { return false }
        if let attempt = state.historyAttempt, now.timeIntervalSince(attempt) < 86_400 { return false }
        return true
    }

    /// The job's sources plus the exports its backup adds (contacts, birthdays).
    private func historySources(_ job: Job) -> [String] {
        var sources = job.sources
        if job.exportContacts || job.exportBirthdays {
            sources.append(paths.exports.appendingPathComponent(job.name, isDirectory: true).path)
        }
        return sources
    }

    /// Uploads what changed in the recovery kit and returns the names uploaded. A problem is
    /// kept in the state and raises an alert; the next attempt is the next scheduled run.
    @discardableResult
    public func syncRecoveryKit(now: Date = Date(), resources: URL? = Bundle.main.resourceURL) async -> [String] {
        guard let name = config.recoveryKit, let destination = config.destination(named: name),
              DestinationResolver.isAvailable(destination) else { return [] }
        var problem: String?
        var uploaded: [String] = []
        do {
            let local = RecoveryKit.localFiles(resources: resources)
            let resolved = try DestinationResolver.resolve(destination)
            uploaded = try await RecoveryKit.sync(files: local.files, store: resolved.store, keyPrefix: resolved.keyPrefix)
            if !local.problems.isEmpty { problem = local.problems.joined(separator: "; ") }
        } catch {
            problem = String(describing: error)
        }
        let finalProblem = problem
        try? stateStore.update {
            $0.recoveryKitProblem = finalProblem
            if finalProblem == nil { $0.recoveryKitSynced = now }
        }
        return uploaded
    }

    /// What is left of the month's limit, split evenly between the S3 jobs still to
    /// check; nil when less than 1 MiB each is left.
    static func downloadCap(budget: Int64, used: Int64, meteredJobsLeft: Int) -> Int64? {
        let share = (budget - used) / Int64(max(1, meteredJobsLeft))
        return share >= 1_048_576 ? share : nil
    }

    /// From the same UTC month as `historyDue`: with the local month, the first hour of
    /// December in Italy would still be November for one and December for the other.
    static func historyArea(_ date: Date) -> String {
        monthKey(date).hasSuffix("-12") ? "history/yearly" : "history/monthly"
    }

    static func monthKey(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let c = calendar.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", c.year ?? 0, c.month ?? 0)
    }

    /// Archivio jobs have their own lock, so an archive upload that lasts all night does not
    /// stop the Critico and Attivo backups.
    func lockURL(for job: Job) -> URL {
        job.profile == .archivio ? paths.archiveLock : paths.lock
    }

    /// Returns nil when a scheduled run is skipped quietly (battery, disk absent, busy).
    @discardableResult
    public func run(job name: String, trigger: RunTrigger,
                    progress: @escaping (RunProgress) -> Void = { _ in }) async -> RunRecord? {
        guard let job = config.job(named: name), let destination = config.destination(named: job.destination) else {
            return nil
        }
        var record = RunRecord(job: job)
        record.trigger = trigger
        func skip(_ reason: String) -> RunRecord? {
            guard trigger == .manual else { return nil }
            record.outcome = .skipped
            record.summary = reason
            record.finishedAt = Date()
            try? history.append(record)
            return record
        }
        // A backup started by hand waits for its turn; the agent just tries again in 15 minutes.
        let lockURL = lockURL(for: job)
        var acquired = RunLock.acquire(lockURL)
        if acquired == nil && trigger == .manual {
            progress(RunProgress(job: name, message: "Queued: waiting for the running backup to finish", fraction: nil))
            while acquired == nil {
                try? await Task.sleep(nanoseconds: Self.queuePollNanoseconds)
                acquired = RunLock.acquire(lockURL)
            }
            progress(RunProgress(job: name, message: "Starting", fraction: nil))
        }
        guard let lock = acquired else {
            // Lands in the agent's log: a backup that keeps waiting is visible there.
            FileHandle.standardError.write(Data("[waiting] \(name) · another backup holds the lock, next try in 15 minutes\n".utf8))
            return skip("another backup is in progress")
        }
        defer { withExtendedLifetime(lock) {} }
        let awake = SleepGuard(reason: "BackupTool is backing up \(name)")
        defer { withExtendedLifetime(awake) {} }
        if trigger == .scheduled && job.pauseOnBattery && isOnBattery() { return skip("Mac on battery") }
        guard DestinationResolver.isAvailable(destination) else {
            return skip("destination \(destination.name) not connected")
        }

        _ = recordInterruptedRuns(holding: lockURL)
        let started = record.startedAt
        try? stateStore.update {
            $0[job: name].lastAttempt = started
            $0[job: name].runningSince = started
        }
        // Also written to a file, so the app sees runs of the agent too.
        let progressFile = ProgressFile(paths: paths, job: name, startedAt: started)
        defer { progressFile.remove() }
        let report: (RunProgress) -> Void = { update in
            progress(update)
            progressFile.write(update)
        }
        report(RunProgress(job: name, message: "Starting", fraction: nil))
        do {
            try await execute(job, destination: destination, record: &record, progress: report)
        } catch {
            record.outcome = .failure
            record.failureCategory = failureCategory(error)
            record.summary = "Failed: \(record.failureCategory ?? "")"
            record.problems.append(String(describing: error))
        }
        record.finishedAt = Date()
        let finished = record
        try? stateStore.update { state in
            state[job: name].lastOutcome = finished.outcome
            state[job: name].runningSince = nil
            if finished.outcome == .success || finished.outcome == .warning {
                state[job: name].lastSuccess = finished.finishedAt
                if state[job: name].firstSuccess == nil {
                    state[job: name].firstSuccess = finished.finishedAt
                }
            }
        }
        try? history.append(record)
        if trigger == .manual { await notify() }
        return record
    }

    /// Runs that were killed halfway (app quit, Mac shut down) leave `runningSince` behind and
    /// no record. They are written to the history as interrupted, so they are seen and
    /// notified instead of vanishing. Safe to call any time: it does nothing while a run holds
    /// the job's lock.
    @discardableResult
    public func recoverInterruptedRuns() -> [RunRecord] {
        var records: [RunRecord] = []
        for url in [paths.lock, paths.archiveLock] {
            guard let lock = RunLock.acquire(url) else { continue }
            withExtendedLifetime(lock) { records += recordInterruptedRuns(holding: url) }
        }
        return records
    }

    /// Only the jobs that use `lock`, which the caller holds: a run under the other lock is alive.
    private func recordInterruptedRuns(holding lock: URL) -> [RunRecord] {
        var records: [RunRecord] = []
        let state = stateStore.load()
        for job in config.jobs where lockURL(for: job) == lock {
            guard let since = state[job: job.name].runningSince else { continue }
            var record = RunRecord(job: job, startedAt: since)
            record.outcome = .failure
            record.failureCategory = "interrupted"
            record.summary = "Interrupted: the app was closed or the Mac shut down during the backup"
            record.problems = ["The run started at \(since) never finished. Nothing is lost: run it again "
                               + "and it continues from what was already uploaded."]
            try? history.append(record)
            records.append(record)
        }
        guard !records.isEmpty else { return [] }
        try? stateStore.update { state in
            for record in records {
                state[job: record.job].runningSince = nil
                state[job: record.job].lastOutcome = .failure
            }
        }
        return records
    }

    /// You confirm from the app that a drop or a mass change was intended: the new
    /// value becomes the baseline and retention runs again from the next backup.
    public func acknowledgeGuard(job name: String) throws {
        guard let job = config.job(named: name) else { return }
        var trip: GuardTrip?
        try stateStore.update { state in
            trip = state[job: name].guardTrip
            if let trip, !trip.isChanges { state[job: name].counters[trip.counter] = trip.current }
            state[job: name].guardTrip = nil
        }
        guard let trip else { return }
        var record = RunRecord(job: job)
        record.summary = "Guard released by hand: \(trip.description)"
        try history.append(record)
    }

    public func markRestoreTested(job name: String) {
        try? stateStore.update { $0[job: name].lastRestoreTest = Date() }
    }

    public func notify() async {
        var slack = slackOverride
        if slack == nil, config.notifications.slack, let webhook = try? credentials.read(.slackWebhook) {
            slack = try? SlackWebhookSender(webhook: webhook)
        }
        if config.notifications.slack && slack == nil {
            try? stateStore.update {
                $0.notifications.lastError = "Slack webhook missing or invalid in the Keychain"
            }
        }
        await NotificationDispatcher(config: config, stateStore: stateStore, slack: slack, system: system,
                                     history: history).dispatch()
    }

    // MARK: Execution

    private func execute(_ job: Job, destination: Destination, record: inout RunRecord,
                         progress: @escaping (RunProgress) -> Void) async throws {
        try paths.ensureExists()
        let resolved = try DestinationResolver.resolve(destination)
        let throttle = Throttle(kibPerSecond: job.bandwidthKiBps)
        var sources = job.sources
        var counts: [String: Int] = [:]

        if job.exportContacts || job.exportBirthdays {
            let folder = paths.exports.appendingPathComponent(job.name, isDirectory: true)
            try FileManager.default.ensureDirectory(folder)
            sources.append(folder.path)
            if job.exportContacts {
                progress(RunProgress(job: job.name, message: "Exporting contacts", fraction: nil))
                do {
                    counts[GuardCounter(kind: .contacts).id] = try await PersonalDataExporter
                        .exportContacts(to: folder.appendingPathComponent("contacts.vcf"))
                } catch {
                    record.problems.append("Contacts: \(error)")
                }
            }
            if job.exportBirthdays {
                do {
                    _ = try await PersonalDataExporter.exportBirthdays(to: folder.appendingPathComponent("birthdays.ics"))
                } catch {
                    record.problems.append("Birthdays: \(error)")
                }
            }
        }

        for counter in job.guardCounters {
            switch counter.kind {
            case .mailMessages: counts[counter.id] = Counters.mailMessages(under: counter.path ?? "")
            case .files: counts[counter.id] = Counters.files(under: counter.path ?? "")
            case .contacts: break
            }
        }
        let verdict = ShrinkGuard.evaluate(current: counts, state: stateStore.load()[job: job.name])
        var retentionAllowed = true
        switch verdict {
        case .ok(let accepted):
            try stateStore.update { $0[job: job.name].counters = accepted }
        case .tripped(let trip, let isNew):
            retentionAllowed = false
            if isNew { try stateStore.update { $0[job: job.name].guardTrip = trip } }
            record.problems.append("Guard: \(trip.description). Deleting old backups is on hold.")
        }
        // One scan serves the mass-change guard, the size limit and the large-file list.
        // The archive needs none of them: it keeps everything and never deletes.
        var oversized: [FileEntry] = []
        if job.profile != .archivio {
            let scan = FileScanner.scan(sources: sources, excludes: job.excludes)
            // A source that is not there today must not age out of the backups while it is away.
            let unusable = sources.compactMap(FileScanner.unusable)
            if !unusable.isEmpty {
                retentionAllowed = false
                record.problems.append("\(count(unusable.count, "source")) not backed up. Deleting old backups is on hold.")
                if job.profile == .attivo { record.problems += unusable }   // Critico reports its own scan
            }
            oversized = LargeFiles.oversized(scan.files, job: job)
            let skipped = Set(oversized.map(\.path))
            let kept = scan.files.filter { !skipped.contains($0.path) }
            if try checkChanges(job, files: kept, record: &record) { retentionAllowed = false }
            try recordLargeFiles(job, kept: kept, oversized: oversized)
        }
        let skipping = Set(oversized.map(\.path))

        switch job.profile {
        case .attivo:
            let repository = try ResticRepository(repository: resolved.resticRepository(job: job.name),
                                                  cacheDirectory: paths.root.appendingPathComponent("restic-cache"),
                                                  credentials: resolved.credentials,
                                                  password: resticPasswordForTests)
            progress(RunProgress(job: job.name, message: "Preparing the repository", fraction: nil))
            try repository.initializeIfNeeded(hadBackups: stateStore.load()[job: job.name].lastSuccess != nil)
            repository.removeStaleLocks()
            let excludeFile = paths.jobDirectory(job.name).appendingPathComponent("oversized-excludes.txt")
            try FileManager.default.ensureDirectory(excludeFile.deletingLastPathComponent())
            try writeAtomically(Data(oversized.compactMap { LargeFiles.resticExcludeLine($0.path) }
                                        .joined(separator: "\n").utf8), to: excludeFile)
            let summary = try repository.backup(sources: sources, excludes: job.excludes, tag: job.name,
                                                limitUploadKiB: job.bandwidthKiBps,
                                                excludeFile: excludeFile) { fraction in
                progress(RunProgress(job: job.name, message: "Backing up", fraction: fraction, overallFraction: fraction))
            }
            record.reference = summary.snapshotId
            record.bytesUploaded = summary.bytesAdded
            record.problems += summary.problems
            record.filesSaved = summary.filesNew + summary.filesChanged
            record.filesNew = summary.filesNew
            record.filesTotal = summary.filesProcessed
            record.summary = "\(summary.filesNew) new, \(summary.filesChanged) changed of \(count(summary.filesProcessed, "file"))"
            if retentionAllowed {
                progress(RunProgress(job: job.name, message: "Applying retention", fraction: nil))
                try repository.forget(tag: job.name, retention: job.effectiveRetention)
            }

        case .critico:
            let engine = CriticoEngine(job: job, store: resolved.store,
                                       cipher: try AgeCipher(recipient: config.ageRecipient),
                                       paths: paths, keyPrefix: resolved.keyPrefix)
            progress(RunProgress(job: job.name, message: "Creating the full archive", fraction: nil))
            let report = try await engine.run(sources: sources, throttle: throttle, skipping: skipping)
            record.reference = report.snapshot?.stamp
            record.bytesUploaded = report.bytesUploaded
            record.problems += report.problems
            record.filesSaved = report.filesArchived
            record.summary = "Full archive of \(count(report.filesArchived, "file"))"
            if retentionAllowed {
                let deleted = try await engine.applyRetention(job.effectiveRetention)
                if !deleted.isEmpty { record.summary += ", \(count(deleted.count, "old archive")) removed" }
            }

        case .archivio:
            let engine = ArchiveEngine(job: job, store: resolved.store,
                                       cipher: try AgeCipher(recipient: config.ageRecipient),
                                       paths: paths, keyPrefix: resolved.keyPrefix)
            let report = try await engine.run(throttle: throttle) { p in
                let fraction = p.bytesTotal > 0 ? Double(p.bytesSent) / Double(p.bytesTotal) : nil
                progress(RunProgress(job: job.name, message: "Bundle \(p.bundleIndex)/\(p.bundleCount): \(p.phase)",
                                     fraction: fraction, overallDone: p.planDoneBytes, overallTotal: p.planTotalBytes,
                                     phase: p.phase, archivedBundles: p.bundlesBefore,
                                     archivedBytes: p.bytesBefore, bundlesLeft: p.bundlesLeft))
            }
            record.bytesUploaded = report.bytesUploaded
            record.filesSaved = report.filesArchived
            record.problems += report.problems
            record.reference = engine.localManifests().last?.bundleId
            record.summary = report.bundlesPlanned == 0
                ? "Nothing new to archive"
                : "\(count(report.bundlesUploaded, "bundle")) uploaded, \(count(report.filesArchived, "file"))"
        }
        if !oversized.isEmpty {
            record.summary += ", \(count(oversized.count, "large file")) not backed up (over \(job.maxFileMiB ?? 0) MB)"
        }
        record.storedBytes = await Self.storedBytes(job, store: resolved.store, keyPrefix: resolved.keyPrefix)
        record.outcome = record.problems.isEmpty ? .success : .warning
    }

    /// The size of everything the job keeps on its destination, from a listing of its
    /// folder. A few list requests per run; nil if the listing fails, which does not
    /// fail the backup.
    static func storedBytes(_ job: Job, store: ObjectStore, keyPrefix: String?) async -> Int64? {
        let folder: String
        switch job.profile {
        case .attivo: folder = "restic/\(job.name)/"
        case .critico: folder = "critico/\(job.name)/"
        case .archivio: folder = "archive/\(job.name)/"
        }
        guard let objects = try? await store.list(prefix: joinKey(keyPrefix, folder)) else { return nil }
        return objects.reduce(0) { $0 + $1.size }
    }

    /// Keeps, for the app, the files left out for their size and the big ones backed up.
    private func recordLargeFiles(_ job: Job, kept: [FileEntry], oversized: [FileEntry]) throws {
        let listed = LargeFiles.report(kept, threshold: config.effectiveLargeFileReportBytes)
        let large = Dictionary(listed.map { ($0.path, $0.size) }, uniquingKeysWith: { a, _ in a })
        let skipped = Dictionary(oversized.map { ($0.path, $0.size) }, uniquingKeysWith: { a, _ in a })
        try stateStore.update { state in
            // The first run lists what is there; only later appearances are news.
            let previous = state[job: job.name].largeFiles
            state[job: job.name].newLargeFiles = previous.map { old in large.keys.filter { old[$0] == nil }.sorted() } ?? []
            state[job: job.name].largeFiles = large
            state[job: job.name].skippedLarge = skipped
        }
    }

    /// You decide a big file must be backed up anyway: it joins the job's exceptions, and the
    /// next run includes it.
    public static func allowingLargeFile(_ path: String, job name: String, in current: Configuration) throws -> Configuration {
        guard let index = current.jobs.firstIndex(where: { $0.name == name }) else {
            throw ConfigurationError(["unknown job \"\(name)\""])
        }
        var config = current
        let standardized = URL(fileURLWithPath: expandTilde(path)).standardizedFileURL.path
        if !config.jobs[index].largeFileExceptions.contains(standardized) {
            config.jobs[index].largeFileExceptions.append(standardized)
        }
        return config
    }

    /// The mass-change guard. Compares this run's files with the previous run's and records
    /// a trip when too many changed. The baseline always moves to this run, so the next
    /// comparison is again one run against the one before; the trip stays until released.
    /// Returns true when a new trip was recorded (an older one already froze retention).
    private func checkChanges(_ job: Job, files: [FileEntry], record: inout RunRecord) throws -> Bool {
        let percent = job.effectiveChangeGuardPercent
        guard percent > 0 else { return false }
        let url = paths.jobDirectory(job.name).appendingPathComponent("fingerprint.json")
        let current = ChangeGuard.fingerprint(files)
        let trip = ChangeGuard.evaluate(baseline: ChangeGuard.load(url), current: current, percent: percent)
        try ChangeGuard.save(current, to: url)
        guard let trip else { return false }
        var recorded = false
        try stateStore.update { state in
            guard state[job: job.name].guardTrip == nil else { return }
            state[job: job.name].guardTrip = trip
            recorded = true
        }
        guard recorded else { return false }
        record.problems.append("Guard: \(trip.description). Deleting old backups is on hold.")
        return true
    }
}

/// "1 file", "2 files".
func count(_ n: Int, _ noun: String) -> String {
    "\(n) \(noun)\(n == 1 ? "" : "s")"
}
