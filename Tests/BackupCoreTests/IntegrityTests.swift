import Foundation
import Testing
@testable import BackupCore

/// A backup that silently skips data is the failure this tool exists to prevent: what was
/// not saved, or is no longer there, must show in the outcome of the run.
@Suite(.enabled(if: Tools.hasAge && Tools.hasRestic), .serialized) struct IntegrityTests {
    private func repository(_ f: JobRunnerTests.Fixture) throws -> ResticRepository {
        try ResticRepository(repository: f.disk.appendingPathComponent("restic/lavoro").path,
                             cacheDirectory: f.paths.root, password: "test-only-password")
    }

    @Test(arguments: [ProfileKind.attivo, .critico]) func whatCannotBeReadIsAWarning(_ profile: ProfileKind) async throws {
        let f = JobRunnerTests.Fixture()
        let file = f.tmp.write("Documenti/chiuso.txt", "x", in: f.source)
        chmod(file.path, 0)
        let record = try #require(await (try f.runner([f.job(profile)])).run(job: "lavoro", trigger: .manual))
        #expect(record.outcome == .warning)
        #expect(record.problems.contains { $0.contains("chiuso.txt") }, "\(record.problems)")
    }

    @Test func aMissingSourceIsAWarningAndKeepsTheOldBackups() async throws {
        let f = JobRunnerTests.Fixture()
        var job = f.job(.attivo)
        let second = f.tmp.sub("second")
        f.tmp.write("b.txt", "x", in: second)
        job.sources.append(second.path)
        let runner = try f.runner([job])
        #expect(try #require(await runner.run(job: "lavoro", trigger: .manual)).outcome == .success)
        try FileManager.default.removeItem(at: second)
        #expect(try #require(await runner.run(job: "lavoro", trigger: .manual)).outcome == .warning)
        // daily: 1 would have deleted the first one, the only one with the second source.
        #expect(try repository(f).snapshots().count == 2)
    }

    @Test(arguments: [ProfileKind.attivo, .critico]) func aSymbolicLinkAsSourceIsAWarning(_ profile: ProfileKind) async throws {
        let f = JobRunnerTests.Fixture()
        let link = f.tmp.url.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: f.source)
        var job = f.job(profile)
        job.sources = [f.source.path + "/.claude", link.path]
        let record = try #require(await (try f.runner([job])).run(job: "lavoro", trigger: .manual))
        #expect(record.outcome == .warning)
        #expect(record.problems.contains { $0.contains("symbolic link") }, "\(record.problems)")
    }

    @Test func aRepositoryThatDisappearedIsNotCreatedAgain() async throws {
        let f = JobRunnerTests.Fixture()
        let runner = try f.runner([f.job(.attivo)])
        _ = await runner.run(job: "lavoro", trigger: .manual)
        let folder = f.disk.appendingPathComponent("restic/lavoro")
        try FileManager.default.removeItem(at: folder)
        let record = try #require(await runner.run(job: "lavoro", trigger: .manual))
        #expect(record.outcome == .failure)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("config").path))
    }

    @Test func tickedNamesWithDollarsAndBlanksAreRestored() async throws {
        let f = JobRunnerTests.Fixture()
        let names = ["a$HOME.txt", "Foo$Bar.class", "~$doc.docx", "trail ", "sp ace[1]*.txt", "dir$x/in.txt", "c\\d.txt", "$$z"]
        for name in names { f.tmp.write("odd/" + name, "x", in: f.source) }
        _ = await (try f.runner([f.job(.attivo)])).run(job: "lavoro", trigger: .manual)
        let id = try #require(try repository(f).snapshots().first?.id)
        let target = f.tmp.sub("restore")
        try repository(f).restore(snapshot: id, to: target, exactPaths: names.map { f.source.path + "/odd/" + $0 })
        let missing = names.filter { !FileManager.default.fileExists(atPath: target.path + f.source.path + "/odd/" + $0) }
        #expect(missing.isEmpty, "\(missing)")
        #expect(throws: StorageError.self) {
            try repository(f).restore(snapshot: id, to: target, exactPaths: ["/a\nb"])
        }
    }

    /// The Mac stops when the upload is over but the journal does not know yet (`completed`), or
    /// stays off until the bucket's rule removes the unfinished upload.
    @Test(arguments: [true, false]) func anUploadThatNoLongerExistsDoesNotStopTheArchive(completed: Bool) async throws {
        let f = JobRunnerTests.Fixture()
        f.tmp.writeRandom("big.bin", bytes: 300_000, in: f.source)
        let store = InterruptedStore(LocalDirectoryStore(root: f.disk), completed: completed)
        let cipher = try AgeCipher(recipient: try #require(testIdentity).recipient)
        func run() async throws -> ArchiveRunReport {
            try await ArchiveEngine(job: f.job(.archivio), store: store, cipher: cipher, paths: f.paths, partSize: 100_000).run()
        }
        await #expect(throws: StorageError.self) { _ = try await run() }
        #expect(try await run().bundlesUploaded == 1)
        #expect(try await run().bundlesPlanned == 0)
    }

    @Test func anUnfinishedArchiveWaitsForItsDisk() async throws {
        let f = JobRunnerTests.Fixture()
        let engine = ArchiveEngine(job: f.job(.archivio), store: LocalDirectoryStore(root: f.disk),
                                   cipher: try AgeCipher(recipient: try #require(testIdentity).recipient), paths: f.paths)
        _ = try engine.currentPlan()
        let away = f.tmp.url.appendingPathComponent("away")
        try FileManager.default.moveItem(at: f.source, to: away)
        await #expect(throws: StorageError.self) { _ = try await engine.run() }
        try FileManager.default.moveItem(at: away, to: f.source)
        #expect(try await engine.run().filesArchived == 2)
    }
}

/// Fails the first completion, after the server did it (`completed`) or with the upload gone.
private final class InterruptedStore: ObjectStore, @unchecked Sendable {
    let inner: LocalDirectoryStore
    let completed: Bool
    var interrupted = false

    init(_ inner: LocalDirectoryStore, completed: Bool) {
        self.inner = inner
        self.completed = completed
    }

    var label: String { inner.label }
    func completeMultipartUpload(key: String, uploadId: String, parts: [UploadedPart]) async throws {
        if interrupted { return try await inner.completeMultipartUpload(key: key, uploadId: uploadId, parts: parts) }
        interrupted = true
        if completed {
            try await inner.completeMultipartUpload(key: key, uploadId: uploadId, parts: parts)
        } else {
            try await inner.abortMultipartUpload(key: key, uploadId: uploadId)
        }
        throw StorageError("the Mac stopped here")
    }
    func put(key: String, data: Data, storageClass: StorageClass, metadata: [String: String]) async throws {
        try await inner.put(key: key, data: data, storageClass: storageClass, metadata: metadata)
    }
    func createMultipartUpload(key: String, storageClass: StorageClass, metadata: [String: String]) async throws -> String {
        try await inner.createMultipartUpload(key: key, storageClass: storageClass, metadata: metadata)
    }
    func uploadPart(key: String, uploadId: String, number: Int, data: Data) async throws -> UploadedPart {
        try await inner.uploadPart(key: key, uploadId: uploadId, number: number, data: data)
    }
    func listParts(key: String, uploadId: String) async throws -> [UploadedPart] {
        try await inner.listParts(key: key, uploadId: uploadId)
    }
    func abortMultipartUpload(key: String, uploadId: String) async throws {
        try await inner.abortMultipartUpload(key: key, uploadId: uploadId)
    }
    func head(key: String) async throws -> ObjectInfo? { try await inner.head(key: key) }
    func list(prefix: String) async throws -> [ObjectInfo] { try await inner.list(prefix: prefix) }
    func get(key: String) async throws -> Data { try await inner.get(key: key) }
    func download(key: String, to file: URL) async throws { try await inner.download(key: key, to: file) }
    func delete(key: String) async throws { try await inner.delete(key: key) }
    func requestRestore(key: String, days: Int) async throws { try await inner.requestRestore(key: key, days: days) }
}
