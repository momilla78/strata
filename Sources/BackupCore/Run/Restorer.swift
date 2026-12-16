import Foundation

/// One version of a file in a backup: the same path, size and date in every point that
/// holds it, restored from the newest of them.
public struct FileVersion: Sendable, Equatable, Identifiable {
    public let job: String
    public let path: String
    public let size: Int64
    public let modified: Date?
    /// The newest point that holds this version, and (Archivio) its bundle.
    public let point: String
    public let bundleId: String?
    /// When the first and the last point holding it were made, and how many do.
    public let firstSaved: Date?
    public let lastSaved: Date?
    public let points: Int
    public var id: String { "\(job)|\(point)|\(path)" }
}

/// A file found in a point, before versions are grouped.
public struct FoundFile: Sendable, Equatable {
    public let job: String
    public let point: String
    public let saved: Date?
    public let path: String
    public let size: Int64
    public let modified: Date?
    public var bundleId: String? = nil
}

public struct RestorePoint: Sendable, Identifiable, Equatable {
    public let id: String
    public let date: Date?
    public let detail: String
}

/// One entry point to list and restore backups for any profile, shared by the CLI and
/// the app.
public struct Restorer {
    /// Asks the person at the Mac for the age private key. It is not stored on this Mac:
    /// reading Critico and Archivio data back needs someone who has it.
    public typealias AgeKeyPrompt = @Sendable () async throws -> String

    let runner: JobRunner
    private let askAgeKey: AgeKeyPrompt

    /// Without `askAgeKey` nothing encrypted with age can be read: that is how the scheduled
    /// runs work, with no one there to answer.
    public init(runner: JobRunner, askAgeKey: @escaping AgeKeyPrompt = {
        throw CipherError(message: "this needs the age key, which is not stored on this Mac")
    }) {
        self.runner = runner
        self.askAgeKey = askAgeKey
    }

    /// The age key, asked for only where data is about to be decrypted and checked before use.
    private func identity() async throws -> String {
        let identity = try await askAgeKey()
        try AgeCipher.check(identity: identity, opens: runner.config.ageRecipient)
        return identity
    }

    private func context(_ name: String) throws -> (Job, ResolvedDestination) {
        guard let job = runner.config.job(named: name),
              let destination = runner.config.destination(named: job.destination) else {
            throw ConfigurationError(["unknown job \"\(name)\""])
        }
        guard DestinationResolver.isAvailable(destination) else {
            throw StorageError("destination \(destination.name) is not connected")
        }
        return (job, try DestinationResolver.resolve(destination))
    }

    private func restic(_ job: Job, _ resolved: ResolvedDestination) throws -> ResticRepository {
        try ResticRepository(repository: resolved.resticRepository(job: job.name),
                             cacheDirectory: runner.paths.root.appendingPathComponent("restic-cache"),
                             credentials: resolved.credentials, password: runner.resticPasswordForTests)
    }

    private func job(_ name: String) throws -> Job {
        guard let job = runner.config.job(named: name) else { throw ConfigurationError(["unknown job \"\(name)\""]) }
        return job
    }

    /// An archive job's local catalog and manifests, read without its destination: browsing,
    /// searching and the restore estimate work with AWS unreachable or credentials expired.
    /// These reads never touch the store, so it is a placeholder (as in `backuptool find`).
    private func localArchive(_ job: Job) throws -> ArchiveEngine {
        ArchiveEngine(job: job, store: LocalDirectoryStore(root: runner.paths.root),
                      cipher: try AgeCipher(recipient: runner.config.ageRecipient), paths: runner.paths)
    }

    public func points(job name: String) async throws -> [RestorePoint] {
        let job = try job(name)
        switch job.profile {
        case .attivo:
            let resolved = try context(name).1
            return try restic(job, resolved).snapshots(tag: job.name).reversed().map {
                RestorePoint(id: $0.shortId, date: $0.time, detail: $0.paths.joined(separator: ", "))
            }
        case .critico:
            let resolved = try context(name).1
            let engine = CriticoEngine(job: job, store: resolved.store, cipher: try AgeCipher(recipient: runner.config.ageRecipient),
                                       paths: runner.paths, keyPrefix: resolved.keyPrefix)
            return try await engine.snapshots().map {
                RestorePoint(id: $0.stamp, date: $0.date, detail: ByteCountFormatter.string(fromByteCount: $0.size, countStyle: .file))
            }
        case .archivio:
            return try localArchive(job).localManifests().reversed().map {
                RestorePoint(id: $0.bundleId, date: $0.createdAt,
                             detail: count($0.entries.count, "file") + ", " + ByteCountFormatter.string(fromByteCount: $0.bundleSize, countStyle: .file))
            }
        }
    }

    // MARK: Finding a file

    /// Names this short match too much to be useful, and restic would list half a mailbox.
    public static let shortestSearch = 3
    /// Files listed at most per backup: enough to see that the search is too broad.
    public static let mostFiles = 300

    /// Files whose name contains `text` (case-insensitive) in every version kept by each of
    /// `jobs`, grouped into versions. Attivo asks restic, Critico reads each point's manifest
    /// (small, in S3 Standard), Archivio its local manifests. A backup that cannot be read
    /// (destination away, key missing) is a problem, not a failure of the whole search.
    /// Each destination is reached once: one that cannot be is one problem naming the backups
    /// it holds, which are not searched. Archivio needs no destination to be searched.
    public func find(_ text: String, in jobs: [String]) async -> (versions: [FileVersion], problems: [String]) {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard text.count >= Self.shortestSearch else { return ([], []) }
        var searchable: [(Job, ResolvedDestination?)] = []
        var problems: [String] = []
        var reached: [String: Swift.Result<ResolvedDestination, Error>] = [:]
        var held: [String: [String]] = [:]
        for name in jobs {
            guard let job = runner.config.job(named: name) else { problems.append("\(name): unknown job"); continue }
            if job.profile == .archivio { searchable.append((job, nil)); continue }
            let result = reached[job.destination] ?? Swift.Result { try context(name).1 }
            reached[job.destination] = result
            switch result {
            case .success(let resolved): searchable.append((job, resolved))
            case .failure: held[job.destination, default: []].append(job.displayName)
            }
        }
        for (destination, names) in held.sorted(by: { $0.key < $1.key }) {
            if case .failure(let error) = reached[destination] {
                problems.append("\(destination) not reachable, not searched: \(names.joined(separator: ", ")) (\(error))")
            }
        }
        // Asked once, before the searches start: every Critico backup opens with the same key.
        var key: Swift.Result<String, Error>?
        if searchable.contains(where: { $0.0.profile == .critico }) {
            do { key = .success(try await identity()) } catch { key = .failure(error) }
        }
        let ageKey = key
        // All backups at once: restic reads one repository per process, the slowest sets the pace.
        // Plain tasks awaited in turn, not a task group: in the app (not the CLI) a group crashed
        // in TaskGroup::offer, every time, when the archives answered at once.
        let tasks = searchable.map { job, resolved in
            (job.name, Task { () -> Swift.Result<[FoundFile], Error> in
                do { return .success(try await self.find(text, job: job, resolved: resolved, ageKey: ageKey)) } catch { return .failure(error) }
            })
        }
        var results: [(String, Swift.Result<[FoundFile], Error>)] = []
        for (name, task) in tasks { results.append((name, await task.value)) }
        var found: [FoundFile] = []
        for (name, result) in results.sorted(by: { $0.0 < $1.0 }) {
            switch result {
            case .success(let files): found += files
            case .failure(let error): problems.append("\(runner.config.job(named: name)?.displayName ?? name): \(error)")
            }
        }
        return (Self.versions(of: found), problems)
    }

    /// `resolved` is nil for Archivio only, which reads its local manifests.
    private func find(_ text: String, job: Job, resolved: ResolvedDestination?,
                      ageKey: Swift.Result<String, Error>?) async throws -> [FoundFile] {
        let name = job.name
        if job.profile != .archivio, resolved == nil { throw StorageError("destination \(job.destination) not reached") }
        func matches(_ path: String) -> Bool { (path as NSString).lastPathComponent.localizedCaseInsensitiveContains(text) }
        var found: [FoundFile]
        switch job.profile {
        case .attivo:
            let repository = try restic(job, resolved!)
            let dates = Dictionary(try repository.snapshots(tag: job.name).map { ($0.id, $0.time) },
                                   uniquingKeysWith: { first, _ in first })
            found = try repository.find(ResticRepository.containsPattern(text), tag: job.name).flatMap { hit in
                hit.files.map { FoundFile(job: name, point: hit.snapshot, saved: dates[hit.snapshot] ?? nil,
                                          path: $0.path, size: $0.size, modified: $0.modified) }
            }
        case .critico:
            let engine = CriticoEngine(job: job, store: resolved!.store, cipher: try AgeCipher(recipient: runner.config.ageRecipient),
                                       paths: runner.paths, keyPrefix: resolved!.keyPrefix)
            guard let identity = try ageKey?.get() else { throw CipherError(message: "no age key") }
            found = []
            for snapshot in try await engine.snapshots() {
                let manifest = try await engine.manifest(stamp: snapshot.stamp, identity: identity)
                found += manifest.entries.filter { $0.problem == nil && matches($0.path) }.map {
                    FoundFile(job: name, point: snapshot.stamp, saved: snapshot.date, path: $0.path, size: $0.size,
                              modified: $0.modified)
                }
            }
        case .archivio:
            found = try localArchive(job).localManifests().flatMap { manifest in
                manifest.entries.filter { $0.problem == nil && matches($0.path) }.map {
                    FoundFile(job: name, point: manifest.bundleId, saved: manifest.createdAt, path: $0.path,
                              size: $0.size, modified: $0.modified, bundleId: manifest.bundleId)
                }
            }
        }
        // The files of a broad search, in the order of their names, then all their versions.
        let paths = Set(found.map(\.path).sorted().prefix(Self.mostFiles))
        return found.filter { paths.contains($0.path) }
    }

    /// A file saved unchanged in ten points is one version saved ten times: grouped by path,
    /// size and date, restored from the newest point. Newest version first, files by name.
    static func versions(of found: [FoundFile]) -> [FileVersion] {
        struct Key: Hashable { let job: String; let path: String; let size: Int64; let modified: Date? }
        return Dictionary(grouping: found) { Key(job: $0.job, path: $0.path, size: $0.size, modified: $0.modified) }
            .map { key, copies in
                let newest = copies.max { ($0.saved ?? .distantPast) < ($1.saved ?? .distantPast) }!
                return FileVersion(job: key.job, path: key.path, size: key.size, modified: key.modified,
                                   point: newest.point, bundleId: newest.bundleId,
                                   firstSaved: copies.compactMap(\.saved).min(), lastSaved: copies.compactMap(\.saved).max(),
                                   points: copies.count)
            }
            .sorted { lhs, rhs in
                if lhs.path != rhs.path { return lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending }
                if lhs.job != rhs.job { return lhs.job < rhs.job }
                return (lhs.modified ?? .distantPast) > (rhs.modified ?? .distantPast)
            }
    }

    public enum Result: Equatable, Sendable {
        case restored(String)
        /// Deep Archive: the copy is being prepared, try again later.
        case waiting(String)
    }

    /// Restores into `destination`, never over the original files: the folder must be
    /// empty or new, so a restore cannot overwrite what it is meant to recover.
    public func restore(job name: String, point: String, to destination: URL, paths: [String] = []) async throws -> Result {
        if let existing = try? FileManager.default.contentsOfDirectory(atPath: destination.path), !existing.isEmpty {
            throw StorageError("\(destination.path) is not empty: restore into a new folder")
        }
        let (job, resolved) = try context(name)
        switch job.profile {
        case .attivo:
            try restic(job, resolved).restore(snapshot: point, to: destination, exactPaths: paths)
            runner.markRestoreTested(job: name)
            return .restored("Snapshot \(point) restored into \(destination.path)")
        case .critico:
            let identity = try await identity()
            let engine = CriticoEngine(job: job, store: resolved.store, cipher: try AgeCipher(recipient: runner.config.ageRecipient),
                                       paths: runner.paths, keyPrefix: resolved.keyPrefix)
            let count = try await engine.restore(stamp: point, to: destination, identity: identity, paths: paths)
            runner.markRestoreTested(job: name)
            return .restored("\(count) files restored into \(destination.path)")
        case .archivio:
            let engine = ArchiveEngine(job: job, store: resolved.store, cipher: try AgeCipher(recipient: runner.config.ageRecipient),
                                       paths: runner.paths, keyPrefix: resolved.keyPrefix)
            switch try await engine.restore(bundleId: point, to: destination, identity: try await identity(), paths: paths) {
            case .requested:
                return .waiting("Request sent to Deep Archive: the bundle will be ready within 48 hours. Run the restore again later.")
            case .pending:
                return .waiting("The bundle is still being prepared by Deep Archive. Try again later.")
            case .restored(let count):
                runner.markRestoreTested(job: name)
                return .restored("\(count) files restored into \(destination.path)")
            }
        }
    }

    /// What a restore point holds, for browsing. Attivo asks restic, Critico reads the
    /// point's manifest (small, in S3 Standard). Archivio has no versions to choose: it is
    /// the whole archive, read from the local catalog, with the bundle of each file.
    public func contents(job name: String, point: String) async throws -> [BackupItem] {
        let job = try job(name)
        switch job.profile {
        case .attivo:
            return try restic(job, try context(name).1).list(snapshot: point).compactMap { entry in
                switch entry.type {
                case "dir": return BackupItem(path: entry.path, size: 0, isDirectory: true)
                case "file", "symlink": return BackupItem(path: entry.path, size: entry.size ?? 0)
                default: return nil
                }
            }
        case .critico:
            let resolved = try context(name).1
            let engine = CriticoEngine(job: job, store: resolved.store, cipher: try AgeCipher(recipient: runner.config.ageRecipient),
                                       paths: runner.paths, keyPrefix: resolved.keyPrefix)
            return try await engine.manifest(stamp: point, identity: try await identity())
                .entries.filter { $0.problem == nil }.map { BackupItem(path: $0.path, size: $0.size) }
        case .archivio:
            let catalog = try localArchive(job).catalog()
            guard !catalog.items.isEmpty else {
                throw StorageError("the archive catalog of \(name) is empty: on a new Mac, run `backuptool catalog rebuild \(name)`")
            }
            return catalog.items.map { BackupItem(path: $0.key, size: $0.value.size, bundleId: $0.value.bundleId) }
        }
    }

    private func archiveEngine(_ job: Job, _ resolved: ResolvedDestination) throws -> ArchiveEngine {
        ArchiveEngine(job: job, store: resolved.store, cipher: try AgeCipher(recipient: runner.config.ageRecipient),
                      paths: runner.paths, keyPrefix: resolved.keyPrefix)
    }

    /// The size of each archived bundle, by id. Restoring a file from Deep Archive
    /// retrieves its whole bundle, so this is what a selection costs and takes on disk.
    public func bundleSizes(job name: String) throws -> [String: Int64] {
        Dictionary(try localArchive(try job(name)).localManifests().map { ($0.bundleId, $0.bundleSize) },
                          uniquingKeysWith: { first, _ in first })
    }

    /// Restores the files ticked in the browser. Paths are exact (a folder brings everything
    /// in it), never patterns, so names with `[` or `*` work.
    /// - Parameter isTest: counts as the periodic test restore, which silences the reminder.
    public func restore(job name: String, point: String, items: [BackupItem], paths: [String],
                        to destination: URL, isTest: Bool) async throws -> Result {
        if let existing = try? FileManager.default.contentsOfDirectory(atPath: destination.path), !existing.isEmpty {
            throw StorageError("\(destination.path) is not empty: restore into a new folder")
        }
        let (job, resolved) = try context(name)
        let everything = paths == ["/"]
        try await ensureRoom(job, resolved, point: point, items: items, at: destination)
        let result: Result
        switch job.profile {
        case .attivo:
            try restic(job, resolved).restore(snapshot: point, to: destination, exactPaths: everything ? [] : paths)
            result = .restored("\(items.count) files restored into \(destination.path)")
        case .critico:
            let engine = CriticoEngine(job: job, store: resolved.store, cipher: try AgeCipher(recipient: runner.config.ageRecipient),
                                       paths: runner.paths, keyPrefix: resolved.keyPrefix)
            _ = try await engine.restore(stamp: point, to: destination, identity: try await identity(),
                                         paths: everything ? [] : paths)
            result = .restored("\(items.count) files restored into \(destination.path)")
        case .archivio:
            result = try await restoreArchived(job, resolved, items: items, to: destination)
        }
        if isTest, case .restored = result { runner.markRestoreTested(job: name) }
        return result
    }

    /// Checks the free space before anything is downloaded: the restored files, plus the
    /// largest encrypted copy held at once (one Critico archive, or one Archivio bundle, which
    /// comes whole), plus the same 10 GB margin as backups.
    private func ensureRoom(_ job: Job, _ resolved: ResolvedDestination, point: String, items: [BackupItem],
                            at destination: URL) async throws {
        var download: Int64 = 0
        switch job.profile {
        case .attivo:
            break
        case .critico:
            let engine = CriticoEngine(job: job, store: resolved.store, cipher: try AgeCipher(recipient: runner.config.ageRecipient),
                                       paths: runner.paths, keyPrefix: resolved.keyPrefix)
            download = try await engine.snapshots().first(where: { $0.stamp == point })?.size ?? 0
        case .archivio:
            let needed = Set(items.compactMap(\.bundleId))
            download = try archiveEngine(job, resolved).localManifests()
                .filter { needed.contains($0.bundleId) }.map(\.bundleSize).max() ?? 0
        }
        var folder = destination
        while !FileManager.default.fileExists(atPath: folder.path), folder.path != "/" { folder = folder.deletingLastPathComponent() }
        let needed = items.reduce(0) { $0 + $1.size } + download + ArchiveEngine.freeSpaceMargin
        guard let free = ArchiveEngine.freeBytes(at: folder), free < needed else { return }
        let gb = { (bytes: Int64) in String(format: "%.1f GB", Double(bytes) / 1e9) }
        throw StorageError("Not enough free space for this restore: it needs \(gb(needed)) "
                           + "(with a 10 GB margin), \(gb(free)) are free. Tick fewer files, or free up space.")
    }

    /// Asks Deep Archive for every bundle needed, and extracts only when all are ready, so a
    /// restore never stops half done. The destination stays empty until then.
    private func restoreArchived(_ job: Job, _ resolved: ResolvedDestination, items: [BackupItem],
                                 to destination: URL) async throws -> Result {
        let engine = try archiveEngine(job, resolved)
        let byBundle = Dictionary(grouping: items.filter { $0.bundleId != nil }, by: { $0.bundleId! })
        var requested = 0, preparing = 0
        for bundle in byBundle.keys.sorted() {
            guard let info = try await resolved.store.head(key: engine.bundleKey(bundle)) else {
                throw StorageError("bundle \(bundle) not found on \(resolved.store.label)")
            }
            switch info.restore {
            case .archived:
                try await resolved.store.requestRestore(key: engine.bundleKey(bundle), days: 7)
                requested += 1
            case .inProgress:
                preparing += 1
            case .online, .restored:
                break
            }
        }
        if requested + preparing > 0 {
            return .waiting("Deep Archive is preparing \(requested + preparing) of \(byBundle.count) bundles "
                            + "(\(requested) asked now). They are ready within 48 hours: restore the same files again then.")
        }
        let identity = try await identity()
        var count = 0
        for (bundle, files) in byBundle.sorted(by: { $0.key < $1.key }) {
            guard case .restored(let restored) = try await engine.restore(bundleId: bundle, to: destination, identity: identity,
                                                                          paths: files.map(\.path)) else {
                throw StorageError("bundle \(bundle) is no longer available: restore again to ask for it")
            }
            count += restored
        }
        return .restored("\(count) files restored into \(destination.path)")
    }

    /// On a new Mac the local catalog of an archivio job is empty: rebuilds it from the
    /// manifests stored next to the bundles (small, in S3 Standard, readable at once).
    public func rebuildCatalog(job name: String) async throws -> Int {
        let (job, resolved) = try context(name)
        guard job.profile == .archivio else { throw ConfigurationError(["\(name) is not an archivio job"]) }
        let engine = ArchiveEngine(job: job, store: resolved.store, cipher: try AgeCipher(recipient: runner.config.ageRecipient),
                                   paths: runner.paths, keyPrefix: resolved.keyPrefix)
        return try await engine.rebuildCatalog(identity: try await identity())
    }

    /// What a check found, and how much it downloaded (to keep within the free transfer).
    public struct VerifyResult: Sendable {
        public let message: String
        public let bytesRead: Int64
    }

    /// Reads back part of the stored data to check it is intact.
    /// - Parameter maxDownloadBytes: cap on what may be read back; nil means no cap
    ///   (5% of a restic repository, the whole latest Critico archive).
    public func verify(job name: String) async throws -> String {
        try await verify(job: name, maxDownloadBytes: nil).message
    }

    public func verify(job name: String, maxDownloadBytes: Int64?) async throws -> VerifyResult {
        let (job, resolved) = try context(name)
        switch job.profile {
        case .attivo:
            let mib = maxDownloadBytes.map { max(1, $0 / 1_048_576) }
            try restic(job, resolved).verify(readDataSubset: mib.map { "\($0)M" } ?? "5%")
            return VerifyResult(message: "restic check: repository intact ("
                                    + (mib.map { "up to \($0) MiB" } ?? "5% of the data") + " read back)",
                                bytesRead: (mib ?? 0) * 1_048_576)
        case .critico:
            let engine = CriticoEngine(job: job, store: resolved.store, cipher: try AgeCipher(recipient: runner.config.ageRecipient),
                                       paths: runner.paths, keyPrefix: resolved.keyPrefix)
            let snapshots = try await engine.snapshots()
            for snapshot in snapshots {
                guard let info = try await resolved.store.head(key: snapshot.bundleKey), info.metadata["sha256"] != nil else {
                    throw StorageError("archive \(snapshot.stamp) has no checksum on the destination")
                }
            }
            // The newest archive is downloaded whole and its checksum recomputed, unless
            // that would exceed the cap: then only its presence was checked.
            guard let latest = snapshots.first, latest.size <= (maxDownloadBytes ?? .max) else {
                return VerifyResult(message: "\(snapshots.count) archives present, with checksums"
                                        + (snapshots.isEmpty ? "" : " (latest not downloaded: over the monthly limit)"),
                                    bytesRead: 0)
            }
            try await engine.checkDownload(latest)
            return VerifyResult(message: "\(snapshots.count) archives present; latest downloaded and its checksum matches",
                                bytesRead: latest.size)
        case .archivio:
            let engine = ArchiveEngine(job: job, store: resolved.store, cipher: try AgeCipher(recipient: runner.config.ageRecipient),
                                       paths: runner.paths, keyPrefix: resolved.keyPrefix)
            var missing: [String] = []
            let manifests = engine.localManifests()
            for manifest in manifests {
                let info = try await resolved.store.head(key: engine.bundleKey(manifest.bundleId))
                if info?.size != manifest.bundleSize || info?.metadata["sha256"] != manifest.bundleSHA256 {
                    missing.append(manifest.bundleId)
                }
            }
            if !missing.isEmpty { throw StorageError("bundles missing or different on the destination: \(missing.joined(separator: ", "))") }
            // Deep Archive cannot be read without a restore: only presence is checked.
            return VerifyResult(message: "\(manifests.count) bundles present, sizes and checksums match", bytesRead: 0)
        }
    }
}

/// Folders a cloud service copies elsewhere. Restored files come out decrypted, so a
/// restore into one of them hands the backup, in clear, to that service. The app warns and
/// proposes `~/Restore`, and you may still choose the synced folder on purpose.
public enum SyncedFolders {
    /// The default place for restores: in the home folder, synced by nothing.
    public static func safeRestoreRoot(home: String = UserAccount.home) -> URL {
        URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent("Restore", isDirectory: true)
    }

    /// The service that syncs `url`, or nil when it stays on this Mac only.
    public static func service(for url: URL, home: String = UserAccount.home,
                               fileManager: FileManager = .default) -> String? {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        let cloudStorage = home + "/Library/CloudStorage/"
        if path.hasPrefix(cloudStorage) {
            let provider = String(path.dropFirst(cloudStorage.count).prefix { $0 != "/" })
            if provider.hasPrefix("GoogleDrive") { return "Google Drive" }
            if provider.hasPrefix("OneDrive") { return "OneDrive" }
            if provider.hasPrefix("Dropbox") { return "Dropbox" }
            if provider.hasPrefix("Box") { return "Box" }
            return provider.isEmpty ? "a cloud service" : provider
        }
        if path.hasPrefix(home + "/Library/Mobile Documents/") { return "iCloud Drive" }
        // The nearest folder that exists: a new restore folder is not there yet.
        var folder = URL(fileURLWithPath: path, isDirectory: true)
        while !fileManager.fileExists(atPath: folder.path), folder.path != "/" {
            folder = folder.deletingLastPathComponent()
        }
        // iCloud "Desktop & Documents" keeps ~/Desktop and ~/Documents in iCloud.
        if fileManager.isUbiquitousItem(at: folder) { return "iCloud Drive" }
        // Google Drive for Desktop, backing up a local folder such as the Desktop, keeps its
        // working folders at the top of it.
        while folder.path.hasPrefix(home + "/") {
            for marker in [".tmp.driveupload", ".tmp.drivedownload"]
            where fileManager.fileExists(atPath: folder.appendingPathComponent(marker).path) {
                return "Google Drive"
            }
            folder = folder.deletingLastPathComponent()
        }
        return nil
    }
}
