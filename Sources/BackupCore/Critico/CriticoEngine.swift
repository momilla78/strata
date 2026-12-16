import Foundation

public struct CriticoSnapshot: Equatable, Sendable {
    public let stamp: String
    public let date: Date
    public let bundleKey: String
    public let manifestKey: String
    public let size: Int64
}

public struct CriticoRunReport: Sendable {
    public var snapshot: CriticoSnapshot?
    public var filesArchived = 0
    public var bytesUploaded: Int64 = 0
    public var problems: [String] = []
    public var deleted: [String] = []
    public var counts: [String: Int] = [:]
}

/// The Critico profile: on every run, a complete archive of the sources, encrypted and
/// independent of every other run. No block is shared between runs, so damage to one
/// archive never spreads to another.
public final class CriticoEngine {
    public let job: Job
    private let store: ObjectStore
    private let cipher: AgeCipher
    private let staging: URL
    private let keyPrefix: String?
    private let partSize: Int
    private let area: String
    private let storageClass: StorageClass
    private let compress: Bool

    /// - Parameters:
    ///   - area: top folder of the archives; the monthly history uses its own.
    ///   - compress: gzip inside the encryption (`.tgz.age`), for the monthly history.
    public init(job: Job, store: ObjectStore, cipher: AgeCipher, paths: AppPaths, keyPrefix: String? = nil,
                partSize: Int = ResumableUploader.defaultPartSize, area: String = "critico",
                storageClass: StorageClass = .standard, compress: Bool = false) {
        self.job = job
        self.store = store
        self.cipher = cipher
        self.staging = paths.staging.appendingPathComponent(job.name, isDirectory: true)
        self.keyPrefix = keyPrefix
        self.partSize = partSize
        self.area = area
        self.storageClass = storageClass
        self.compress = compress
    }

    var folder: String { joinKey(keyPrefix, "\(area)/\(job.name)/") }
    private var suffix: String { compress ? ".tgz.age" : ".tar.age" }

    /// - Parameter skipping: paths left out of the archive (the files over the size limit).
    public func run(sources: [String], throttle: Throttle = Throttle(kibPerSecond: nil),
                    now: Date = Date(), skipping: Set<String> = []) async throws -> CriticoRunReport {
        var report = CriticoRunReport()
        var scan = FileScanner.scan(sources: sources, excludes: job.excludes)
        scan.files.removeAll { skipping.contains($0.path) }
        report.problems = scan.problems
        if scan.files.isEmpty && scan.links.isEmpty {
            throw StorageError("nothing to back up: every source is missing or empty")
        }
        let stamp = ArchivePlanner.bundleStamp(now)
        let file = staging.appendingPathComponent("\(stamp)\(suffix)")
        defer { try? FileManager.default.removeItem(at: file) }
        try FileManager.default.ensureDirectory(staging)
        try ArchiveEngine.ensureRoom(for: ArchiveEngine.spaceNeeded(scan.files),
                                     available: ArchiveEngine.freeBytes(at: staging), label: "the full archive")
        let built = try BundleBuilder.build(files: scan.files, links: scan.links, to: file, cipher: cipher,
                                            compress: compress)
        report.problems += built.problems

        let bundleKey = folder + "\(stamp)\(suffix)"
        let manifestKey = folder + "\(stamp).json.age"
        try await ResumableUploader.upload(file: file, to: bundleKey, store: store, storageClass: storageClass,
                                           metadata: ["sha256": built.sha256, "job": job.name],
                                           checkpoint: nil, throttle: throttle, partSize: partSize,
                                           save: { _ in }, progress: { _, _ in })
        guard let info = try await store.head(key: bundleKey), info.size == built.size,
              info.metadata["sha256"] == built.sha256 else {
            throw StorageError("the archive on \(store.label) does not match the local copy")
        }
        let manifest = Manifest(job: job.name, bundleId: stamp, createdAt: now, bundleSHA256: built.sha256,
                                bundleSize: built.size, entries: built.entries)
        let encrypted = staging.appendingPathComponent("\(stamp).json.age")
        defer { try? FileManager.default.removeItem(at: encrypted) }
        try cipher.encrypt(data: try JSONEncoder.backup.encode(manifest), to: encrypted)
        try await store.put(key: manifestKey, data: try Data(contentsOf: encrypted), storageClass: .standard,
                            metadata: ["job": job.name])

        report.snapshot = CriticoSnapshot(stamp: stamp, date: now, bundleKey: bundleKey,
                                          manifestKey: manifestKey, size: built.size)
        report.filesArchived = built.entries.filter { $0.problem == nil }.count
        report.bytesUploaded = built.size
        return report
    }

    public func snapshots() async throws -> [CriticoSnapshot] {
        let objects = try await store.list(prefix: folder)
        return objects.compactMap { object -> CriticoSnapshot? in
            let name = (object.key as NSString).lastPathComponent
            guard name.hasSuffix(".tar.age") else { return nil }
            let stamp = String(name.dropLast(".tar.age".count))
            guard let date = Self.parseStamp(stamp) else { return nil }
            return CriticoSnapshot(stamp: stamp, date: date, bundleKey: object.key,
                                   manifestKey: folder + "\(stamp).json.age", size: object.size)
        }.sorted { $0.date > $1.date }
    }

    /// Deletes the archives the retention no longer keeps. Returns the deleted stamps.
    public func applyRetention(_ retention: Retention) async throws -> [String] {
        let (_, drop) = RetentionPolicy.keep(try await snapshots(), date: \.date, retention: retention)
        for snapshot in drop {
            try await store.delete(key: snapshot.bundleKey)
            try await store.delete(key: snapshot.manifestKey)
        }
        return drop.map(\.stamp)
    }

    /// Downloads an archive and recomputes its checksum against the one stored with it.
    /// Needs no key: it proves the bytes are intact, not that they decrypt.
    public func checkDownload(_ snapshot: CriticoSnapshot) async throws {
        let download = staging.appendingPathComponent("check-\(snapshot.stamp).tar.age")
        defer { try? FileManager.default.removeItem(at: download) }
        try FileManager.default.ensureDirectory(staging)
        guard let expected = try await store.head(key: snapshot.bundleKey)?.metadata["sha256"] else {
            throw StorageError("archive \(snapshot.stamp) has no checksum on the destination")
        }
        try await store.download(key: snapshot.bundleKey, to: download)
        guard try BundleBuilder.fileDigest(download).sha256 == expected else {
            throw StorageError("archive \(snapshot.stamp) is damaged: its checksum does not match")
        }
    }

    public func restore(stamp: String, to destination: URL, identity: String, paths: [String] = []) async throws -> Int {
        guard let snapshot = try await snapshots().first(where: { $0.stamp == stamp }) else {
            throw StorageError("no Critico archive \(stamp) for job \(job.name)")
        }
        let encryptedManifest = staging.appendingPathComponent("restore-\(stamp).json.age")
        let download = staging.appendingPathComponent("restore-\(stamp).tar.age")
        defer {
            try? FileManager.default.removeItem(at: encryptedManifest)
            try? FileManager.default.removeItem(at: download)
        }
        try await store.download(key: snapshot.manifestKey, to: encryptedManifest)
        let manifest = try JSONDecoder.backup.decode(Manifest.self,
                                                     from: cipher.decrypt(file: encryptedManifest, identity: identity))
        try await store.download(key: snapshot.bundleKey, to: download)
        let (sha, size) = try BundleBuilder.fileDigest(download)
        guard sha == manifest.bundleSHA256, size == manifest.bundleSize else {
            throw StorageError("archive \(stamp) downloaded but its checksum does not match the manifest")
        }
        let members = paths.map { String($0.drop(while: { $0 == "/" })) }
        try cipher.extract(bundle: download, identity: identity, into: destination, members: members)
        return members.isEmpty ? manifest.entries.count : members.count
    }

    public func manifest(stamp: String, identity: String) async throws -> Manifest {
        let encrypted = staging.appendingPathComponent("view-\(stamp).json.age")
        defer { try? FileManager.default.removeItem(at: encrypted) }
        try await store.download(key: folder + "\(stamp).json.age", to: encrypted)
        return try JSONDecoder.backup.decode(Manifest.self, from: cipher.decrypt(file: encrypted, identity: identity))
    }

    static func parseStamp(_ stamp: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss"
        return formatter.date(from: stamp)
    }
}
