import AppKit
import BackupCore
import Foundation
import Observation

/// What a job looks like at a glance. Each case has a symbol, a colour and a label, so
/// the state is never conveyed by colour alone.
enum JobStatus: Equatable {
    case running(String, Double?)
    case guardTripped
    case failure
    case stale
    case warning
    case ok
    case never

    var symbol: String {
        switch self {
        case .running: return "arrow.triangle.2.circlepath"
        case .guardTripped: return "exclamationmark.octagon.fill"
        case .failure: return "xmark.octagon.fill"
        case .stale: return "clock.badge.exclamationmark"
        case .warning: return "exclamationmark.triangle.fill"
        case .ok: return "checkmark.circle.fill"
        case .never: return "circle.dashed"
        }
    }

    var label: String {
        switch self {
        case .running(let message, _): return message
        case .guardTripped: return "Guard tripped"
        case .failure: return "Last backup failed"
        case .stale: return "Backup overdue"
        case .warning: return "Succeeded with warnings"
        case .ok: return "All good"
        case .never: return "Never run"
        }
    }

    var isAlarm: Bool {
        switch self {
        case .guardTripped, .failure, .stale: return true
        default: return false
        }
    }
}

@Observable @MainActor
final class AppModel {
    let paths = AppPaths.standard
    private(set) var config: Configuration?
    private(set) var configError: String?
    private(set) var state = AppState()
    private(set) var history: [RunRecord] = []
    /// Runs started from this app; quitting the app stops them.
    private(set) var progress: [String: RunProgress] = [:]
    /// Every run in progress, from the progress files: this app's and the agent's.
    private(set) var running: [String: RunProgress] = [:]
    var banner: String?
    /// The last look at AWS, kept on disk: read when asked, never in the background.
    private(set) var storageSummary: StorageSummary?
    private(set) var checkingStorage = false
    private var runner: JobRunner?
    private var timer: Timer?
    private var progressTimer: Timer?

    init() {
        reload()
        // A run killed last time (app quit, Mac shut down) goes into the history now.
        if let runner, !runner.recoverInterruptedRuns().isEmpty { reload() }
        // The agent runs in its own process: re-read its state now and then.
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.reload() }
        }
        refreshRunning()
        progressTimer = Timer.scheduledTimer(withTimeInterval: ProgressFile.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshRunning() }
        }
    }

    /// Re-reads the progress files; when a run starts or ends, the state and history too.
    func refreshRunning() {
        let now = ProgressFile.running(paths: paths)
        let changed = Set(now.keys) != Set(running.keys)
        if now != running { running = now }
        if changed { reload() }
    }

    /// The freshest view of a run: its progress file, or the app's own update until the
    /// first file is written.
    func live(_ job: Job) -> RunProgress? { running[job.name] ?? progress[job.name] }

    func isRunning(_ job: Job) -> Bool { live(job) != nil }

    /// Run by the launchd agent (or the CLI), not by this app.
    func isBackground(_ job: Job) -> Bool { progress[job.name] == nil && running[job.name] != nil }

    func reload() {
        do {
            let config = try Configuration.load(from: paths.config)
            self.config = config
            configError = nil
            if runner?.config != config { runner = JobRunner(config: config, paths: paths) }
        } catch {
            config = nil
            runner = nil
            configError = String(describing: error)
        }
        state = StateStore(url: paths.state).load()
        history = RunHistory(url: paths.history).records(limit: 500)
    }

    var jobs: [Job] { config?.jobs ?? [] }

    func jobState(_ job: Job) -> JobState { state[job: job.name] }

    func status(_ job: Job) -> JobStatus {
        if let p = live(job) { return .running(p.message, p.fraction) }
        let s = jobState(job)
        if s.guardTrip != nil { return .guardTripped }
        if s.lastOutcome == .failure || s.verifyProblem != nil { return .failure }
        if let last = s.lastSuccess, job.schedule.kind != .manual,
           Date().timeIntervalSince(last) > Double(config?.notifications.staleAfterDays ?? 2) * 86_400 {
            return .stale
        }
        if s.lastOutcome == .warning { return .warning }
        return s.lastSuccess == nil ? .never : .ok
    }

    var overall: JobStatus {
        let statuses = jobs.map(status)
        // An alarm comes first: a run in progress must not hide a tripped guard or a failure.
        if let alarm = statuses.first(where: \.isAlarm) { return alarm }
        if let running = statuses.first(where: { if case .running = $0 { return true } else { return false } }) { return running }
        return statuses.first(where: { $0 == .warning }) ?? (statuses.isEmpty ? .never : .ok)
    }

    func records(for job: Job) -> [RunRecord] { history.filter { $0.job == job.name } }

    /// The last run that did something, when it ended with warnings or failed. A skipped run
    /// (on battery, disk away) does not hide the problems of the one before it.
    func lastProblemRecord(_ job: Job) -> RunRecord? {
        guard let record = records(for: job).first(where: { $0.outcome != .skipped }),
              record.outcome == .warning || record.outcome == .failure else { return nil }
        return record
    }

    func nextRun(_ job: Job) -> String {
        switch job.schedule.kind {
        case .manual: return "manual only"
        case .interval: return "every \(job.schedule.everyHours ?? 0) hours"
        case .daily: return String(format: "daily at %02d:%02d", job.schedule.hour ?? 0, job.schedule.minute ?? 0)
        case .weekly:
            let day = Calendar(identifier: .gregorian).weekdaySymbols[((job.schedule.weekday ?? 1) - 1) % 7]
            return String(format: "every %@ at %02d:%02d", day, job.schedule.hour ?? 0, job.schedule.minute ?? 0)
        }
    }

    // MARK: Actions

    func runNow(_ job: Job) {
        guard let runner, !isRunning(job) else { return }
        progress[job.name] = RunProgress(job: job.name, message: "Starting", fraction: nil)
        Task {
            let record = await runner.run(job: job.name, trigger: .manual) { update in
                Task { @MainActor in self.progress[update.job] = update }
            }
            progress[job.name] = nil
            if let record { banner = "\(job.displayName): \(record.summary)" }
            reload()
        }
    }

    func acknowledgeGuard(_ job: Job) {
        do {
            try runner?.acknowledgeGuard(job: job.name)
            banner = "Guard released for \(job.displayName)"
        } catch {
            banner = "Error: \(error)"
        }
        reload()
    }

    /// Returns the problems that kept the change from being saved; empty means saved.
    func saveJob(_ job: Job, replacing original: String?) -> [String] {
        do {
            try ConfigEditing.save(job, replacing: original, at: paths.config)
            banner = original == nil ? "Backup \(job.displayName) added" : "Backup \(job.displayName) saved"
            reload()
            return []
        } catch let error as ConfigurationError {
            return error.problems
        } catch {
            return [String(describing: error)]
        }
    }

    func removeJob(_ job: Job) -> Bool {
        do {
            try ConfigEditing.remove(job: job.name, at: paths.config)
            banner = "Backup \(job.displayName) removed from the configuration; its stored data is untouched"
            reload()
            return true
        } catch {
            banner = "Error: \(error)"
            return false
        }
    }

    /// Not reported again as a folder in no backup: left out of every backup on purpose.
    func ignoreFolder(_ path: String) {
        do {
            var config = try Configuration.load(from: paths.config)
            config.ignoredFolders = (config.ignoredFolders ?? []) + [path]
            try config.save(to: paths.config)
            banner = "\((path as NSString).lastPathComponent) will not be reported again"
            reload()
            runner?.checkCoverage()
        } catch {
            banner = "Error: \(error)"
        }
        reload()
    }

    func allowLargeFile(_ path: String, in job: Job) {
        do {
            try JobRunner.allowLargeFile(path, job: job.name, configURL: paths.config)
            banner = "\((path as NSString).lastPathComponent) will be backed up from the next run"
        } catch {
            banner = "Error: \(error)"
        }
        reload()
    }

    func points(_ job: Job) async throws -> [RestorePoint] {
        guard let runner else { return [] }
        return try await Restorer(runner: runner).points(job: job.name)
    }

    /// What a restore point holds, as a tree. Built off the main thread: a mail backup lists
    /// hundreds of thousands of files.
    func contents(_ job: Job, point: String) async throws -> FileTree {
        guard let runner else { throw ConfigurationError(["configuration not loaded"]) }
        let items = try await Restorer(runner: runner).contents(job: job.name, point: point)
        return await Task.detached { FileTree(items: items) }.value
    }

    func bundleSizes(_ job: Job) async throws -> [String: Int64] {
        guard let runner else { throw ConfigurationError(["configuration not loaded"]) }
        let restorer = Restorer(runner: runner)
        return try await Task.detached { try restorer.bundleSizes(job: job.name) }.value
    }

    func restore(_ job: Job, point: String, selection: TreeSelection, in tree: FileTree, to folder: URL,
                 isTest: Bool) async throws -> Restorer.Result {
        guard let runner else { throw ConfigurationError(["configuration not loaded"]) }
        let result = try await Restorer(runner: runner).restore(job: job.name, point: point, items: selection.items(in: tree),
                                                                paths: selection.coveringPaths(in: tree),
                                                                to: folder, isTest: isTest)
        reload()
        return result
    }

    /// Files named like `text` in every backup and version. restic and the manifests are
    /// read off the main thread.
    func findFiles(_ text: String) async -> (versions: [FileVersion], problems: [String]) {
        guard let runner else { return ([], ["configuration not loaded"]) }
        let restorer = Restorer(runner: runner)
        let names = jobs.map(\.name)
        return await Task.detached { await restorer.find(text, in: names) }.value
    }

    /// Restores one version into its own folder in ~/Restore, named after the backup, the
    /// point and the file: the same folder again while Deep Archive prepares the bundle.
    func restoreVersion(_ version: FileVersion) async throws -> (Restorer.Result, URL) {
        guard let runner else { throw ConfigurationError(["configuration not loaded"]) }
        let name = (version.path as NSString).lastPathComponent
        var folder = SyncedFolders.safeRestoreRoot()
            .appendingPathComponent("\(version.job)-\(version.point.prefix(12))-\(name)", isDirectory: true)
        if let inside = try? FileManager.default.contentsOfDirectory(atPath: folder.path), !inside.isEmpty {
            folder = folder.deletingLastPathComponent()
                .appendingPathComponent(folder.lastPathComponent + "-\(Int(Date().timeIntervalSince1970))", isDirectory: true)
        }
        let item = BackupItem(path: version.path, size: version.size, bundleId: version.bundleId)
        let result = try await Restorer(runner: runner).restore(job: version.job, point: version.point, items: [item],
                                                                paths: [version.path], to: folder, isTest: false)
        reload()
        return (result, folder)
    }

    /// A folder on disk as a tree, for the coverage explorer. Listed off the main thread;
    /// cancelling the calling task stops the listing.
    func scanFolder(_ folder: URL, progress: @escaping @Sendable (Int) -> Void) async throws -> FileTree {
        let task = Task.detached { try FileTree.scan(folder, progress: progress) }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    func loadStorageSummary() {
        storageSummary = StorageSummary.load(from: paths.storageSummary)
    }

    /// Lists the S3 buckets again (a few LIST requests per 1,000 objects) and keeps the
    /// result. Returns why it could not be saved, if so.
    func refreshStorage() async -> String? {
        guard let config, !checkingStorage else { return nil }
        checkingStorage = true
        defer { checkingStorage = false }
        let summary = await Task.detached { await StorageSummary.check(config) }.value
        storageSummary = summary
        do {
            try summary.save(to: paths.storageSummary)
            return nil
        } catch {
            return "Checked, but not saved for next time: \(error.localizedDescription)"
        }
    }

    /// The files of one backup's sources, listed for its Contents tab; kept while the app
    /// runs, one backup at a time, so coming back to the tab does not list them again.
    struct ContentsListing {
        let job: String
        let tree: FileTree
        let map: CoverageMap
        /// By node: the bytes this backup saves.
        let saved: [Int64]
        let listedAt: Date
    }

    private(set) var contents: ContentsListing?

    /// Lists the sources of `job` that are there now; the others are returned as missing.
    func listContents(_ job: Job, progress: @escaping @Sendable (Int) -> Void) async throws -> [String] {
        let sources = job.sources.map { URL(fileURLWithPath: expandTilde($0)).standardizedFileURL }
        let present = sources.filter { FileManager.default.fileExists(atPath: $0.path) }
        let coverage = Coverage(jobs: jobs)
        let task = Task.detached { () throws -> (FileTree, CoverageMap, [Int64]) in
            let tree = try FileTree.scan(present, progress: progress)
            let map = try CoverageMap(tree: tree, coverage: coverage)
            let saved = map.kind(ofJob: job.name).map { map.bytes(of: $0, in: tree) } ?? []
            return (tree, map, saved)
        }
        let (tree, map, saved) = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        contents = ContentsListing(job: job.name, tree: tree, map: map, saved: saved, listedAt: Date())
        return sources.filter { !present.contains($0) }.map(\.path)
    }

    /// The kinds of backup under every node of a scanned tree, off the main thread.
    func coverageMap(_ tree: FileTree, _ coverage: Coverage) async throws -> CoverageMap {
        let task = Task.detached { try CoverageMap(tree: tree, coverage: coverage) }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// Adds folders and files to an existing backup. Returns what happened to each, and the
    /// problems that kept the change from being saved (empty means saved, or nothing to do).
    func add(_ picks: [Pick], to job: Job) -> (addition: ConfigEditing.Addition, problems: [String]) {
        let addition = ConfigEditing.adding(picks, to: job)
        guard !addition.added.isEmpty else { return (addition, []) }
        return (addition, saveJob(addition.job, replacing: job.name))
    }

    func verify(_ job: Job) async throws -> String {
        guard let runner else { throw ConfigurationError(["configuration not loaded"]) }
        return try await Restorer(runner: runner).verify(job: job.name)
    }

    func openConfig() {
        NSWorkspace.shared.open(paths.config)
    }

    func revealSupportFolder() {
        NSWorkspace.shared.activateFileViewerSelecting([paths.root])
    }
}

extension Date {
    var relative: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        return formatter.localizedString(for: self, relativeTo: Date())
    }

    var medium: String {
        formatted(.dateTime.locale(Locale(identifier: "en_GB")).day().month(.abbreviated).year().hour().minute())
    }
}
