import Foundation

public struct ArchiveProgress: Sendable {
    public let bundleIndex: Int
    public let bundleCount: Int
    public let bundleId: String
    public let phase: String
    public let bytesSent: Int64
    public let bytesTotal: Int64
    /// The whole plan, in source bytes: bundles already done plus this one's share.
    public var planDoneBytes: Int64 = 0
    public var planTotalBytes: Int64 = 0
    /// Archived by earlier plans, in source bytes, and this plan's bundles not done yet:
    /// a run that adds to an archive does not look like it starts from nothing.
    public var bundlesBefore = 0
    public var bytesBefore: Int64 = 0
    public var bundlesLeft = 0
}

public struct ArchiveRunReport: Sendable {
    public var bundlesPlanned = 0
    public var bundlesUploaded = 0
    public var filesArchived = 0
    public var bytesUploaded: Int64 = 0
    public var problems: [String] = []
}

public enum RestoreOutcome: Equatable, Sendable {
    /// Restore from Deep Archive requested now: retry in up to 48 hours.
    case requested
    /// Requested earlier, not ready yet.
    case pending
    /// Files extracted into the destination folder.
    case restored(files: Int)
}

/// The Archivio profile: files uploaded once, in encrypted bundles, to Deep Archive.
///
/// Every step is recorded in a journal before the next one starts, so the run can stop
/// anywhere (sleep, network, a dying disk) and resume where it was. A bundle counts as
/// archived only once its size and checksum on the destination match the local ones.
public final class ArchiveEngine {
    public let job: Job
    private let store: ObjectStore
    private let cipher: AgeCipher
    private let directory: URL
    private let staging: URL
    private let keyPrefix: String?
    private let storageClass: StorageClass
    private let partSize: Int
    private let evict: LocalCopyFreer.Evict

    public init(job: Job, store: ObjectStore, cipher: AgeCipher, paths: AppPaths,
                keyPrefix: String? = nil, storageClass: StorageClass = .deepArchive,
                partSize: Int = ResumableUploader.defaultPartSize,
                evict: @escaping LocalCopyFreer.Evict = LocalCopyFreer.evictFromCloudFolder) {
        self.job = job
        self.store = store
        self.cipher = cipher
        self.directory = paths.jobDirectory(job.name)
        self.staging = paths.staging.appendingPathComponent(job.name, isDirectory: true)
        self.keyPrefix = keyPrefix
        self.storageClass = storageClass
        self.partSize = partSize
        self.evict = evict
    }

    // MARK: Keys and local files

    func bundleKey(_ id: String) -> String { joinKey(keyPrefix, "archive/\(job.name)/bundles/\(id).tar.age") }
    func manifestKey(_ id: String) -> String { joinKey(keyPrefix, "archive/\(job.name)/manifests/\(id).json.age") }
    private var planURL: URL { directory.appendingPathComponent("plan.json") }
    private var journalURL: URL { directory.appendingPathComponent("journal.json") }
    private var catalogURL: URL { directory.appendingPathComponent("catalog.json") }
    /// Online-only files downloaded into a bundle and not given back to the cloud yet, with
    /// their size: written before they are handed to the freer, so a run that stops halfway,
    /// or a file that will not let go, is tried again on the next run.
    private var toFreeURL: URL { directory.appendingPathComponent("to-free.json") }
    private var manifestsDir: URL { directory.appendingPathComponent("manifests", isDirectory: true) }

    struct BundleState: Codable, Equatable {
        enum Phase: String, Codable { case pending, encrypted, uploaded, done }
        var phase: Phase = .pending
        var sha256: String?
        var size: Int64?
        var entries: [ManifestEntry]?
        var upload: UploadCheckpoint?
    }

    private func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder.backup.decode(type, from: data)
    }

    private func save<T: Encodable>(_ value: T, to url: URL) throws {
        try writeAtomically(try JSONEncoder.backup.encode(value), to: url)
    }

    public func catalog() -> ArchiveCatalog { load(ArchiveCatalog.self, from: catalogURL) ?? ArchiveCatalog() }

    public func localManifests() -> [Manifest] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: manifestsDir.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.sorted()
            .compactMap { load(Manifest.self, from: manifestsDir.appendingPathComponent($0)) }
    }

    // MARK: Plan

    /// The unfinished plan if there is one, otherwise a new plan with every file that is
    /// not archived yet (new, or changed since its archived version).
    /// Space left on the Mac once a bundle is written.
    static let freeSpaceMargin: Int64 = 10_000_000_000

    static func freeBytes(at url: URL) -> Int64? {
        try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }

    static func ensureRoom(for bytes: Int64, available: Int64?, label: String) throws {
        guard let available, available < bytes + freeSpaceMargin else { return }
        let gb = { (bytes: Int64) in String(format: "%.0f GB", Double(bytes) / 1e9) }
        throw StorageError("Not enough free space on the Mac for \(label): it needs "
                           + "\(gb(bytes + freeSpaceMargin)) (with a 10 GB margin), \(gb(available)) are free. "
                           + "Free up space, or leave the largest file out of the job, then run it again: "
                           + "what is already uploaded is kept.")
    }

    /// The encrypted copy of the files that are still there, plus the downloaded copy of the
    /// online-only ones until they are freed. A file deleted since the plan takes nothing.
    /// Sizes come from the scan: a downloaded Drive package can report an absurd size.
    static func spaceNeeded(_ files: [FileEntry]) -> Int64 {
        files.reduce(0) { total, file in
            guard FileManager.default.fileExists(atPath: file.path) else { return total }
            return total + file.size * (file.onlineOnly == true ? 2 : 1)
        }
    }

    public func currentPlan() throws -> (plan: ArchivePlan, scanProblems: [String]) {
        if let plan = load(ArchivePlan.self, from: planURL) {
            let journal = load([String: BundleState].self, from: journalURL) ?? [:]
            if plan.bundles.contains(where: { journal[$0.id]?.phase != .done }) {
                // Going on without the disk would upload bundles of empty files, locked for months.
                if let problem = job.sources.lazy.compactMap(FileScanner.unusable).first {
                    throw StorageError("\(problem). The archive goes on when it is back")
                }
                return (plan, [])
            }
        }
        let scan = FileScanner.scan(sources: job.sources, excludes: job.excludes)
        let catalog = catalog()
        let pending = scan.files.filter { !catalog.isArchived($0) }
        let plan = ArchivePlanner.plan(files: pending, priority: job.priority ?? [],
                                       targetBytes: job.effectiveBundleBytes)
        try save(plan, to: planURL)
        try save([String: BundleState](), to: journalURL)
        var problems = scan.problems
        if !scan.links.isEmpty { problems.append("\(scan.links.count) symbolic links not archived") }
        return (plan, problems)
    }

    // MARK: Run

    public func run(throttle: Throttle = Throttle(kibPerSecond: nil),
                    progress: (ArchiveProgress) -> Void = { _ in }) async throws -> ArchiveRunReport {
        try FileManager.default.ensureDirectory(directory)
        try FileManager.default.ensureDirectory(staging)
        try FileManager.default.ensureDirectory(manifestsDir)
        let (plan, scanProblems) = try currentPlan()
        var journal = load([String: BundleState].self, from: journalURL) ?? [:]
        var catalog = catalog()
        var report = ArchiveRunReport()
        report.bundlesPlanned = plan.bundles.count
        report.problems = scanProblems
        // Left by an earlier run: still downloaded, so still to give back.
        var toFree = (load([String: Int64].self, from: toFreeURL) ?? [:])
            .filter { FileManager.default.fileExists(atPath: $0.key) && !FileScanner.isOnlineOnly($0.key) }
        let freer = LocalCopyFreer(evict: evict)
        await freer.add(Array(toFree.keys))
        let planTotal = plan.bundles.reduce(Int64(0)) { $0 + $1.totalBytes }
        var planDone = plan.bundles.filter { journal[$0.id]?.phase == .done }.reduce(Int64(0)) { $0 + $1.totalBytes }
        var bundlesLeft = plan.bundles.filter { journal[$0.id]?.phase != .done }.count
        let planned = Set(plan.bundles.map(\.id))
        let before = localManifests().filter { !planned.contains($0.bundleId) }
        let bytesBefore = before.reduce(Int64(0)) { sum, manifest in sum + manifest.entries.reduce(0) { $0 + $1.size } }

        for (index, bundle) in plan.bundles.enumerated() {
            try Task.checkCancellation()
            var state = journal[bundle.id] ?? BundleState()
            if state.phase == .done { continue }
            let file = staging.appendingPathComponent("\(bundle.id).tar.age")
            func checkpoint() throws {
                journal[bundle.id] = state
                try save(journal, to: journalURL)
            }
            func emit(_ phase: String, _ sent: Int64 = 0, _ total: Int64 = 0) {
                // Only the upload moves the whole plan forward: counting the encryption too would
                // take the total to this bundle's end twice.
                let share = phase != "encrypting" && total > 0
                    ? Int64(Double(bundle.totalBytes) * Double(sent) / Double(total)) : 0
                progress(ArchiveProgress(bundleIndex: index + 1, bundleCount: plan.bundles.count,
                                         bundleId: bundle.id, phase: phase, bytesSent: sent, bytesTotal: total,
                                         planDoneBytes: planDone + min(share, bundle.totalBytes),
                                         planTotalBytes: planTotal, bundlesBefore: before.count,
                                         bytesBefore: bytesBefore, bundlesLeft: bundlesLeft))
            }

            if state.phase == .pending || !FileManager.default.fileExists(atPath: file.path) && state.phase == .encrypted {
                emit("encrypting", 0, bundle.totalBytes)
                // A copy left halfway by an interrupted run is rebuilt from scratch: remove it
                // first, or its space counts against the room the new one needs.
                try? FileManager.default.removeItem(at: file)
                // The encrypted bundle is written here before the upload: a full disk would
                // stop age halfway, and the Mac with it.
                let needed = Self.spaceNeeded(bundle.files)
                do {
                    try Self.ensureRoom(for: needed, available: Self.freeBytes(at: staging), label: "bundle \(index + 1)")
                } catch {
                    // The room may be held by the bundles before, still being given back.
                    guard await freer.isBusy else { throw error }
                    emit("freeing space on the Mac")
                    await freer.drain()
                    try Self.ensureRoom(for: needed, available: Self.freeBytes(at: staging), label: "bundle \(index + 1)")
                }
                let built = try BundleBuilder.build(files: bundle.files, to: file, cipher: cipher) { read in
                    emit("encrypting", read, bundle.totalBytes)
                }
                state = BundleState(phase: .encrypted, sha256: built.sha256, size: built.size,
                                    entries: built.entries, upload: nil)
                try checkpoint()
                // The encrypted bundle now holds them: online-only files go back to the cloud,
                // in the background, while the upload starts.
                let downloaded = bundle.files.filter { $0.onlineOnly == true }
                if !downloaded.isEmpty {
                    for file in downloaded { toFree[file.path] = file.size }
                    try save(toFree, to: toFreeURL)
                    await freer.add(downloaded.map(\.path))
                }
            }

            guard let sha = state.sha256, let size = state.size, let entries = state.entries else {
                throw StorageError("journal for bundle \(bundle.id) is incomplete")
            }

            if state.phase == .encrypted {
                emit("uploading", 0, size)
                try await ResumableUploader.upload(
                    file: file, to: bundleKey(bundle.id), store: store, storageClass: storageClass,
                    metadata: ["sha256": sha, "job": job.name], checkpoint: state.upload, throttle: throttle, partSize: partSize,
                    save: { upload in state.upload = upload; try checkpoint() },
                    progress: { sent, total in emit("uploading", sent, total) })
                state.phase = .uploaded
                try checkpoint()
            }

            if state.phase == .uploaded {
                emit("verifying", size, size)
                guard let info = try await store.head(key: bundleKey(bundle.id)) else {
                    throw StorageError("bundle \(bundle.id) is missing on \(store.label) after upload")
                }
                guard info.size == size, info.metadata["sha256"] == sha else {
                    // Start this bundle over on the next run rather than trust it.
                    state = BundleState()
                    try checkpoint()
                    throw StorageError("bundle \(bundle.id) on \(store.label) does not match the local copy")
                }
                let manifest = Manifest(job: job.name, bundleId: bundle.id, createdAt: Date(),
                                        bundleSHA256: sha, bundleSize: size, entries: entries)
                try save(manifest, to: manifestsDir.appendingPathComponent("\(bundle.id).json"))
                let encryptedManifest = staging.appendingPathComponent("\(bundle.id).json.age")
                try cipher.encrypt(data: try JSONEncoder.backup.encode(manifest), to: encryptedManifest)
                try await store.put(key: manifestKey(bundle.id), data: try Data(contentsOf: encryptedManifest),
                                    storageClass: .standard, metadata: ["job": job.name])
                try? FileManager.default.removeItem(at: encryptedManifest)
                catalog.record(manifest)
                try save(catalog, to: catalogURL)
                state.phase = .done
                state.entries = nil
                try checkpoint()
                try? FileManager.default.removeItem(at: file)
                report.bundlesUploaded += 1
                report.bytesUploaded += size
                planDone += bundle.totalBytes
                bundlesLeft -= 1
                report.filesArchived += entries.filter { $0.problem == nil }.count
                report.problems += entries.compactMap { e in e.problem.map { "\(e.path): \($0)" } }
                emit("done")
            }
        }
        if await freer.isBusy, let last = plan.bundles.last {
            progress(ArchiveProgress(bundleIndex: plan.bundles.count, bundleCount: plan.bundles.count,
                                     bundleId: last.id, phase: "freeing space on the Mac", bytesSent: 0, bytesTotal: 0,
                                     planDoneBytes: planDone, planTotalBytes: planTotal, bundlesBefore: before.count,
                                     bytesBefore: bytesBefore, bundlesLeft: bundlesLeft))
        }
        let stuck = await freer.finish()
        try save(toFree.filter { stuck[$0.key] != nil }, to: toFreeURL)
        if let (path, problem) = stuck.min(by: { $0.key < $1.key }) {
            let bytes = toFree.filter { stuck[$0.key] != nil }.values.reduce(0, +)
            report.problems.append("\(stuck.count) online-only file\(stuck.count == 1 ? "" : "s") could not be given back "
                                   + "to the cloud and still take \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) "
                                   + "on the Mac; the next run tries again (\(path): \(problem))")
        }
        return report
    }

    /// Files of the job that are archived, unchanged, and still downloaded on the Mac although
    /// their cloud folder could keep them online only: space that can go back to Drive.
    /// Left by evictions that failed before they were retried, or by something that read
    /// the files later (Spotlight, a preview). In real use, tens of GB of a photo archive
    /// stayed on the Mac this way, unnoticed.
    public static func localCopies(of job: Job, paths: AppPaths,
                                   inCloud: (String) -> Bool = FileScanner.isInCloudFolder) -> [FileEntry] {
        let url = paths.jobDirectory(job.name).appendingPathComponent("catalog.json")
        guard let data = try? Data(contentsOf: url),
              let catalog = try? JSONDecoder.backup.decode(ArchiveCatalog.self, from: data) else { return [] }
        return FileScanner.scan(sources: job.sources, excludes: job.excludes).files
            .filter { $0.onlineOnly != true && inCloud($0.path) && catalog.isArchived($0) }
    }

    // MARK: Browse and restore

    /// Archived files whose path contains `text` (case-insensitive), from local manifests.
    public func find(_ text: String) -> [(bundleId: String, entry: ManifestEntry)] {
        localManifests().flatMap { manifest in
            manifest.entries.filter { $0.path.localizedCaseInsensitiveContains(text) }
                .map { (manifest.bundleId, $0) }
        }
    }

    /// Restores a bundle (or some of its files) into `destination`. From Deep Archive this
    /// takes two calls: the first asks AWS for a temporary copy (Bulk, up to 48 hours), a
    /// later one downloads, verifies and extracts it. Only the second evaluates `identity`.
    public func restore(bundleId: String, to destination: URL, identity: @autoclosure () async throws -> String,
                        paths: [String] = []) async throws -> RestoreOutcome {
        guard let info = try await store.head(key: bundleKey(bundleId)) else {
            throw StorageError("bundle \(bundleId) not found on \(store.label)")
        }
        switch info.restore {
        case .archived:
            try await store.requestRestore(key: bundleKey(bundleId), days: 7)
            return .requested
        case .inProgress:
            return .pending
        case .online, .restored:
            break
        }
        let identity = try await identity()
        let manifest = try await manifest(bundleId: bundleId, identity: identity)
        let download = staging.appendingPathComponent("restore-\(bundleId).tar.age")
        try await store.download(key: bundleKey(bundleId), to: download)
        defer { try? FileManager.default.removeItem(at: download) }
        let (sha, size) = try BundleBuilder.fileDigest(download)
        guard sha == manifest.bundleSHA256, size == manifest.bundleSize else {
            throw StorageError("bundle \(bundleId) downloaded but its checksum does not match the manifest")
        }
        let members = paths.map { String($0.drop(while: { $0 == "/" })) }
        try cipher.extract(bundle: download, identity: identity, into: destination, members: members)
        return .restored(files: members.isEmpty ? manifest.entries.count : members.count)
    }

    /// The manifest from the local cache, or downloaded and decrypted from the destination.
    public func manifest(bundleId: String, identity: String) async throws -> Manifest {
        if let local = load(Manifest.self, from: manifestsDir.appendingPathComponent("\(bundleId).json")) {
            return local
        }
        let encrypted = staging.appendingPathComponent("\(bundleId).json.age")
        try await store.download(key: manifestKey(bundleId), to: encrypted)
        defer { try? FileManager.default.removeItem(at: encrypted) }
        let manifest = try JSONDecoder.backup.decode(Manifest.self, from: cipher.decrypt(file: encrypted, identity: identity))
        try FileManager.default.ensureDirectory(manifestsDir)
        try save(manifest, to: manifestsDir.appendingPathComponent("\(bundleId).json"))
        return manifest
    }

    /// Rebuilds the local catalog from the manifests on the destination: what a new Mac
    /// needs to know what is already archived.
    public func rebuildCatalog(identity: String) async throws -> Int {
        let objects = try await store.list(prefix: joinKey(keyPrefix, "archive/\(job.name)/manifests/"))
        var catalog = ArchiveCatalog()
        for object in objects where object.key.hasSuffix(".json.age") {
            let id = String((object.key as NSString).lastPathComponent.dropLast(".json.age".count))
            catalog.record(try await manifest(bundleId: id, identity: identity))
        }
        try save(catalog, to: catalogURL)
        return objects.count
    }
}
