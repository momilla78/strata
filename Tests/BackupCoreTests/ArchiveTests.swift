import Foundation
import Testing
@testable import BackupCore

@Suite struct TarWriterTests {
    @Test func archiveIsReadableBySystemTar() throws {
        let tmp = TempDir()
        let source = tmp.sub("src")
        let short = tmp.write("a.txt", "hello", in: source)
        let longName = String(repeating: "cartella-lunga/", count: 10) + "vidéo à été.mov"
        let long = tmp.write(longName, "unicode and long path", in: source)
        let empty = tmp.write(".hidden/empty", "", in: source)

        let tarFile = tmp.url.appendingPathComponent("out.tar")
        FileManager.default.createFile(atPath: tarFile.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tarFile)
        let writer = TarWriter(output: handle)
        var results: [TarEntryResult] = []
        for file in [short, long, empty] {
            let entry = FileScanner.entry(for: file)!
            results.append(try writer.append(file: file, name: entry.archiveName, expectedSize: entry.size,
                                             modified: entry.modified))
        }
        try writer.finish()
        try handle.close()

        #expect(results.allSatisfy { $0.problem == nil })
        #expect(results[0].sha256 == Data("hello".utf8).sha256Hex)

        let out = tmp.sub("extract")
        try ProcessRunner.check(URL(fileURLWithPath: "/usr/bin/tar"), ["-x", "-f", tarFile.path, "-C", out.path])
        for file in [short, long, empty] {
            let restored = out.appendingPathComponent(FileScanner.entry(for: file)!.archiveName)
            #expect(try Data(contentsOf: restored) == Data(contentsOf: file))
        }
    }

    @Test func symbolicLinksAreReadableBySystemTar() throws {
        let tmp = TempDir()
        let tarFile = tmp.url.appendingPathComponent("out.tar")
        FileManager.default.createFile(atPath: tarFile.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tarFile)
        let writer = TarWriter(output: handle)
        let targets = ["short": "../a.txt", "long": String(repeating: "folder/", count: 30) + "à.txt"]
        for (name, target) in targets { try writer.appendSymlink(name: "links/" + name, target: target, modified: Date()) }
        try writer.finish()
        try handle.close()
        let out = tmp.sub("extract")
        try ProcessRunner.check(URL(fileURLWithPath: "/usr/bin/tar"), ["-x", "-f", tarFile.path, "-C", out.path])
        for (name, target) in targets {
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: out.path + "/links/" + name) == target)
        }
    }

    @Test func paxRecordLengthCountsItself() {
        let record = String(decoding: TarWriter.paxRecord("path", "x"), as: UTF8.self)
        #expect(record == "9 path=x\n")
        let long = String(decoding: TarWriter.paxRecord("path", String(repeating: "a", count: 95)), as: UTF8.self)
        #expect(long.utf8.count == Int(long.prefix(while: { $0 != " " }))!)
    }

    @Test func shrunkFileIsPaddedAndReported() throws {
        let tmp = TempDir()
        let file = tmp.write("f", "abc")
        let tarFile = tmp.url.appendingPathComponent("out.tar")
        FileManager.default.createFile(atPath: tarFile.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tarFile)
        let writer = TarWriter(output: handle)
        // The scan saw 10 bytes, the file now has 3.
        let result = try writer.append(file: file, name: "f", expectedSize: 10, modified: Date())
        try writer.finish()
        try handle.close()
        #expect(result.problem != nil)
        #expect(result.size == 3)
        // Still a valid archive.
        try ProcessRunner.check(URL(fileURLWithPath: "/usr/bin/tar"), ["-t", "-f", tarFile.path])
    }

    /// The write-ahead log of a database in use (Mail's index) grows while it is read: it
    /// made every monthly copy a warning.
    @Test func aGrowingWriteAheadLogIsNotAProblemButOtherFilesAre() throws {
        let tmp = TempDir()
        let tarFile = tmp.url.appendingPathComponent("out.tar")
        FileManager.default.createFile(atPath: tarFile.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tarFile)
        let writer = TarWriter(output: handle)
        let log = tmp.write("Envelope Index-wal", "0123456789")
        let other = tmp.write("notes.txt", "0123456789")
        // The scan saw 4 bytes, the files now have 10.
        let walResult = try writer.append(file: log, name: "Envelope Index-wal", expectedSize: 4, modified: Date())
        let otherResult = try writer.append(file: other, name: "notes.txt", expectedSize: 4, modified: Date())
        try writer.finish()
        try handle.close()
        #expect(walResult.problem == nil)
        #expect(walResult.size == 4)
        #expect(otherResult.problem?.contains("grew") == true)
    }

    /// A large zip deleted after the plan was once written as tens of GB of zeros.
    @Test func removedFileIsStoredEmptyNotPadded() throws {
        let tmp = TempDir()
        let tarFile = tmp.url.appendingPathComponent("out.tar")
        FileManager.default.createFile(atPath: tarFile.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tarFile)
        let writer = TarWriter(output: handle)
        let result = try writer.append(file: tmp.url.appendingPathComponent("gone.zip"), name: "gone.zip",
                                       expectedSize: 50 << 20, modified: Date())
        try writer.finish()
        try handle.close()
        #expect(result.size == 0)
        #expect(result.problem?.contains("removed") == true)
        let size = try FileManager.default.attributesOfItem(atPath: tarFile.path)[.size] as? Int ?? .max
        #expect(size < 64 << 10)
        try ProcessRunner.check(URL(fileURLWithPath: "/usr/bin/tar"), ["-t", "-f", tarFile.path])
    }
}

@Suite struct ScannerAndPlannerTests {
    @Test func bundleWaitsWhenTheMacHasNoRoomForIt() throws {
        let gb: Int64 = 1_000_000_000
        // 77 GB file, 80 GB free: it would fit, but not with the margin.
        #expect(throws: StorageError.self) { try ArchiveEngine.ensureRoom(for: 77 * gb, available: 80 * gb, label: "bundle 12") }
        #expect(throws: Never.self) { try ArchiveEngine.ensureRoom(for: 2 * gb, available: 80 * gb, label: "bundle 1") }
        // Unknown free space: no guess, the bundle goes ahead.
        #expect(throws: Never.self) { try ArchiveEngine.ensureRoom(for: 77 * gb, available: nil, label: "bundle 12") }
    }

    @Test func spaceCountsWhatIsThereAndTwiceTheOnlineOnlyFiles() throws {
        let tmp = TempDir()
        let local = tmp.url.appendingPathComponent("local.bin"), cloud = tmp.url.appendingPathComponent("cloud.bin")
        try Data(count: 1000).write(to: local)
        try Data(count: 500).write(to: cloud)
        let files = [FileEntry(path: local.path, size: 1000, modified: Date()),
                     FileEntry(path: cloud.path, size: 500, modified: Date(), onlineOnly: true),
                     FileEntry(path: tmp.url.appendingPathComponent("deleted.zip").path, size: 77_000_000_000,
                               modified: Date())]
        #expect(ArchiveEngine.spaceNeeded(files) == 2000)
    }

    @Test func scanIncludesHiddenFilesAndHonoursExcludes() {
        let tmp = TempDir()
        let root = tmp.sub("home")
        tmp.write(".claude/settings.json", "{}", in: root)
        tmp.write("doc.txt", "x", in: root)
        tmp.write("cache/tmp.bin", "x", in: root)
        tmp.write(".DS_Store", "x", in: root)
        tmp.write("skip.tmp", "x", in: root)
        let scan = FileScanner.scan(sources: [root.path], excludes: ["cache", "*.tmp"])
        let names = Set(scan.files.map { ($0.path as NSString).lastPathComponent })
        #expect(names == ["settings.json", "doc.txt"])
        #expect(scan.problems.isEmpty)
    }

    @Test func anExcludedFileDoesNotHideTheFoldersNextToIt() {
        // Found on Google Drive: a .DS_Store in every folder made whole sibling folders vanish.
        let tmp = TempDir()
        let root = tmp.sub("drive")
        for folder in ["A", "B", "C"] {
            tmp.write("\(folder)/.DS_Store", "x", in: root)
            tmp.write("\(folder)/sub/file.pdf", "x", in: root)
            tmp.write("\(folder)/note.txt", "x", in: root)
        }
        tmp.write(".DS_Store", "x", in: root)
        let scan = FileScanner.scan(sources: [root.path], excludes: [])
        #expect(scan.files.count == 6)
    }

    @Test func excludesWrittenWithTildeMatchTheHomeFolder() {
        let home = NSHomeDirectory()
        let patterns = FileScanner.patterns(["~/Drive/Training", "*.tmp"])
        #expect(patterns.contains(home + "/Drive/Training"))
        #expect(patterns.contains("*.tmp"))
        #expect(FileScanner.isExcluded(home + "/Drive/Training", patterns: patterns))
    }

    @Test func missingSourceIsAProblemNotSilence() {
        let scan = FileScanner.scan(sources: ["/Volumes/does-not-exist-\(UUID().uuidString)"], excludes: [])
        #expect(scan.files.isEmpty)
        #expect(scan.problems.count == 1)
    }

    @Test func plannerPutsPriorityFirstAndRespectsSize() {
        let date = Date(timeIntervalSince1970: 0)
        let files = [
            FileEntry(path: "/v/b/1", size: 60, modified: date),
            FileEntry(path: "/v/a/2", size: 60, modified: date),
            FileEntry(path: "/v/important/3", size: 30, modified: date),
            FileEntry(path: "/v/important/huge", size: 500, modified: date),
        ]
        let plan = ArchivePlanner.plan(files: files, priority: ["/v/important"], targetBytes: 100, now: date)
        #expect(plan.bundles.map { $0.files.map(\.path) } == [
            ["/v/important/3"], ["/v/important/huge"], ["/v/a/2"], ["/v/b/1"],
        ])
        #expect(Set(plan.bundles.map(\.id)).count == plan.bundles.count)
    }
}

@Suite(.enabled(if: Tools.hasAge)) struct ArchiveEngineTests {
    func makeJob(_ source: URL) -> Job {
        Job(name: "video", profile: .archivio, sources: [source.path], destination: "disk",
            schedule: Schedule(kind: .manual), bundleSizeMiB: 16)
    }

    @Test func uploadsVerifiesAndRestoresFromSimulatedDeepArchive() async throws {
        let tmp = TempDir()
        let source = tmp.sub("video")
        tmp.write("2019/a.txt", "first", in: source)
        tmp.writeRandom("2019/clip.bin", bytes: 300_000, in: source)
        let store = LocalDirectoryStore(root: tmp.sub("dest"), simulateArchiveTier: true)
        let paths = AppPaths(root: tmp.sub("app"))
        let (identity, recipient) = try #require(testIdentity)
        let engine = ArchiveEngine(job: makeJob(source), store: store,
                                   cipher: try AgeCipher(recipient: recipient), paths: paths, partSize: 100_000)

        var updates: [ArchiveProgress] = []
        let report = try await engine.run { updates.append($0) }
        #expect(report.bundlesUploaded == 1)
        #expect(report.filesArchived == 2)
        // The whole plan in source bytes: moved only by the upload, so it never goes back,
        // and complete at the end.
        let total = Int64("first".utf8.count + 300_000)
        #expect(updates.allSatisfy { $0.planTotalBytes == total })
        #expect(updates.filter { $0.phase == "encrypting" }.allSatisfy { $0.planDoneBytes == 0 })
        #expect(updates.contains { $0.phase == "uploading" && $0.planDoneBytes > 0 && $0.planDoneBytes < total })
        let done = updates.map(\.planDoneBytes)
        #expect(zip(done, done.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(updates.last?.phase == "done" && updates.last?.planDoneBytes == total)
        #expect(report.problems.isEmpty)

        // Nothing new: the next run uploads nothing.
        let again = try await engine.run()
        #expect(again.bundlesUploaded == 0)

        let bundleId = try #require(engine.localManifests().first?.bundleId)
        let destination = tmp.sub("restored")
        #expect(try await engine.restore(bundleId: bundleId, to: destination, identity: identity) == .requested)
        #expect(try await engine.restore(bundleId: bundleId, to: destination, identity: identity) == .pending)
        try store.completeSimulatedRestore(key: engine.bundleKey(bundleId))
        #expect(try await engine.restore(bundleId: bundleId, to: destination, identity: identity) == .restored(files: 2))

        let restored = destination.appendingPathComponent(String(source.path.dropFirst()) + "/2019/clip.bin")
        #expect(try Data(contentsOf: restored) == Data(contentsOf: source.appendingPathComponent("2019/clip.bin")))
        #expect(engine.find("clip").count == 1)

        // A new file: the next plan has one bundle, and says what earlier plans archived.
        tmp.write("2020/b.txt", "second", in: source)
        // Bundle ids carry the plan's time to the second: two plans in one second share them.
        try await Task.sleep(for: .seconds(1.1))
        var more: [ArchiveProgress] = []
        _ = try await engine.run { more.append($0) }
        #expect(more.allSatisfy { $0.bundlesBefore == 1 && $0.bytesBefore == total })
        #expect(more.first?.bundlesLeft == 1 && more.last?.bundlesLeft == 0)
    }

    @Test func resumesAnInterruptedUpload() async throws {
        let tmp = TempDir()
        let source = tmp.sub("video")
        tmp.writeRandom("big.bin", bytes: 450_000, in: source)
        let disk = LocalDirectoryStore(root: tmp.sub("dest"))
        let flaky = FlakyStore(disk, failOnPartCall: 3)
        let paths = AppPaths(root: tmp.sub("app"))
        let (_, recipient) = try #require(testIdentity)
        let engine = ArchiveEngine(job: makeJob(source), store: flaky,
                                   cipher: try AgeCipher(recipient: recipient), paths: paths, partSize: 100_000)

        await #expect(throws: StorageError.self) { _ = try await engine.run() }
        let callsBefore = flaky.partCalls
        flaky.failOnPartCall = nil
        let report = try await engine.run()
        #expect(report.bundlesUploaded == 1)
        // Parts 1 and 2 were kept; only the rest was sent again.
        #expect(flaky.partCalls - callsBefore == 3)
        let objects = try await disk.list(prefix: "archive/video/bundles/")
        #expect(objects.count == 1)
    }

    @Test func rebuildsCatalogFromDestination() async throws {
        let tmp = TempDir()
        let source = tmp.sub("video")
        tmp.write("x.txt", "x", in: source)
        let store = LocalDirectoryStore(root: tmp.sub("dest"))
        let (identity, recipient) = try #require(testIdentity)
        let cipher = try AgeCipher(recipient: recipient)
        _ = try await ArchiveEngine(job: makeJob(source), store: store, cipher: cipher,
                                    paths: AppPaths(root: tmp.sub("mac1"))).run()

        // A new Mac: empty local state, same destination.
        let fresh = ArchiveEngine(job: makeJob(source), store: store, cipher: cipher, paths: AppPaths(root: tmp.sub("mac2")))
        #expect(try await fresh.rebuildCatalog(identity: identity) == 1)
        let report = try await fresh.run()
        #expect(report.bundlesUploaded == 0)
    }

    /// A large .mov that would not go back to Drive once kept its space on
    /// the Mac, and nobody knew. Now it is reported, and the next run tries again.
    @Test func anOnlineOnlyFileThatWillNotGoBackIsReportedAndTriedAgain() async throws {
        let tmp = TempDir()
        let source = tmp.sub("video")
        let files = (1...5).map { tmp.write("f\($0).txt", "file \($0)", in: source) }
        let paths = AppPaths(root: tmp.sub("app"))
        let job = makeJob(source)
        // A plan as the scan writes it for a Drive folder: every file online only.
        let entries = files.map { url -> FileEntry in
            var entry = FileScanner.entry(for: url)!
            entry.onlineOnly = true
            return entry
        }
        let directory = paths.jobDirectory(job.name)
        try FileManager.default.ensureDirectory(directory)
        try JSONEncoder.backup.encode(ArchivePlanner.plan(files: entries, priority: [], targetBytes: 1 << 20))
            .write(to: directory.appendingPathComponent("plan.json"))

        let stubborn = entries[2].path
        let tried = Tried()
        let (_, recipient) = try #require(testIdentity)
        let cipher = try AgeCipher(recipient: recipient)
        let store = LocalDirectoryStore(root: tmp.sub("dest"))
        let report = try await ArchiveEngine(job: job, store: store, cipher: cipher, paths: paths, evict: { path in
            tried.add(path)
            if path == stubborn { throw StorageError("in use") }
        }).run()
        #expect(report.bundlesUploaded == 1)
        #expect(Set(tried.paths) == Set(entries.map(\.path)))
        // Tried twice in the run: once with the others, once more at the end.
        #expect(tried.paths.filter { $0 == stubborn }.count == 2)
        #expect(report.problems.count == 1)
        #expect(report.problems.first?.contains("1 online-only file could not be given back") == true)
        #expect(report.problems.first?.contains(stubborn) == true)

        let again = Tried()
        let next = try await ArchiveEngine(job: job, store: store, cipher: cipher, paths: paths,
                                           evict: { again.add($0) }).run()
        #expect(again.paths == [stubborn])
        #expect(next.problems.isEmpty)
        let left = try JSONDecoder.backup.decode([String: Int64].self,
                                                 from: Data(contentsOf: directory.appendingPathComponent("to-free.json")))
        #expect(left.isEmpty)
    }
}

@Suite struct LocalCopiesTests {
    /// Tens of GB of a photo archive, archived, were once still downloaded on the Mac.
    @Test func findsOnlyArchivedUnchangedFilesInTheCloudFolder() throws {
        let tmp = TempDir()
        let source = tmp.sub("Foto")
        let archived = tmp.write("a.jpg", "archived", in: source)
        let changed = tmp.write("b.jpg", "archived, then edited", in: source)
        tmp.write("c.jpg", "never archived", in: source)
        let paths = AppPaths(root: tmp.sub("app"))
        let job = Job(name: "foto", profile: .archivio, sources: [source.path], destination: "d",
                      schedule: Schedule(kind: .manual))
        var catalog = ArchiveCatalog()
        let entries = [archived, changed].map { url -> ManifestEntry in
            let entry = FileScanner.entry(for: url)!
            return ManifestEntry(path: entry.path, size: url == changed ? 3 : entry.size, modified: entry.modified,
                                 sha256: "", problem: nil)
        }
        catalog.record(Manifest(job: "foto", bundleId: "b1", createdAt: Date(), bundleSHA256: "", bundleSize: 0,
                                entries: entries))
        let directory = paths.jobDirectory("foto")
        try FileManager.default.ensureDirectory(directory)
        try JSONEncoder.backup.encode(catalog).write(to: directory.appendingPathComponent("catalog.json"))

        let found = ArchiveEngine.localCopies(of: job, paths: paths, inCloud: { _ in true })
        #expect(found.map(\.path) == [FileScanner.entry(for: archived)!.path])
        // Outside a cloud folder nothing can go back online only.
        #expect(ArchiveEngine.localCopies(of: job, paths: paths).isEmpty)
    }
}

@Suite struct LocalCopyFreerTests {
    @Test func givesBackManyFilesAtOnceAndRetriesWhatFails() async {
        let tried = Tried()
        let failures = Tried()
        let freer = LocalCopyFreer { path in
            tried.add(path)
            // Fails the first time only.
            if path == "/f/7", !failures.paths.contains(path) {
                failures.add(path)
                throw StorageError("busy")
            }
        }
        await freer.add((0..<20).map { "/f/\($0)" })
        await freer.add((20..<25).map { "/f/\($0)" })
        #expect(await freer.finish().isEmpty)
        #expect(tried.paths.count == 26)
        #expect(Set(tried.paths).count == 25)
        #expect(await freer.isBusy == false)
    }

    @Test func aFewFilesFewerThanTheWorkers() async {
        let tried = Tried()
        let freer = LocalCopyFreer { tried.add($0) }
        await freer.add(["/only"])
        #expect(await freer.finish().isEmpty)
        #expect(tried.paths == ["/only"])
    }
}

/// The paths an evict closure was called with, from any thread.
final class Tried: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    func add(_ path: String) { lock.withLock { list.append(path) } }
    var paths: [String] { lock.withLock { list } }
}

/// Reading a bundle of tens of GB once kept every chunk in memory and filled the
/// disk with swap. Reading a big file must not grow the process.
@Suite(.serialized) struct LargeFileMemoryTests {
    static func footprint() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int64(info.phys_footprint) : 0
    }

    /// A sparse file: `size` bytes to read, no disk used.
    static func sparse(_ url: URL, size: Int64) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(size))
        try handle.close()
    }

    @Test func readingABigFileDoesNotKeepItInMemory() async throws {
        let tmp = TempDir()
        let big = tmp.url.appendingPathComponent("big.bin")
        try Self.sparse(big, size: 2 << 30)
        let limit: Int64 = 300 << 20

        var before = Self.footprint()
        #expect(try BundleBuilder.fileDigest(big).size == 2 << 30)
        #expect(Self.footprint() - before < limit)

        before = Self.footprint()
        let tar = TarWriter(output: try #require(FileHandle(forWritingAtPath: "/dev/null")))
        let entry = try tar.append(file: big, name: "big.bin", expectedSize: 2 << 30, modified: Date())
        #expect(entry.problem == nil)
        #expect(Self.footprint() - before < limit)

        // The upload writes the parts to disk here: 1 GB is enough to see 64 MB parts pile up.
        let part = tmp.url.appendingPathComponent("upload.bin")
        try Self.sparse(part, size: 1 << 30)
        before = Self.footprint()
        try await ResumableUploader.upload(file: part, to: "k", store: LocalDirectoryStore(root: tmp.sub("store")),
                                           storageClass: .standard, metadata: [:], checkpoint: nil,
                                           throttle: Throttle(kibPerSecond: nil), partSize: 64 << 20,
                                           save: { _ in }, progress: { _, _ in })
        #expect(Self.footprint() - before < limit)
    }
}

@Suite(.enabled(if: Tools.hasAge)) struct AgeCipherPipeTests {
    private func script(_ tmp: TempDir, _ name: String, _ body: String) throws -> URL {
        let file = tmp.write(name, "#!/bin/sh\n" + body + "\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return file
    }

    /// More than a pipe holds (64 KB) on stderr: the extraction must end all the same.
    @Test(.timeLimit(.minutes(1))) func aTalkativeTarDoesNotBlockTheRestore() throws {
        let tmp = TempDir()
        let key = try #require(testIdentity)
        let tar = try script(tmp, "tar", "head -c 1000000 /dev/zero | tr '\\0' x >&2; cat > /dev/null; exit 0")
        let cipher = try AgeCipher(recipient: key.recipient, tarBinary: tar)
        let bundle = tmp.url.appendingPathComponent("b.age")
        try cipher.encrypt(data: Data("content".utf8), to: bundle)
        try cipher.extract(bundle: bundle, identity: key.identity, into: tmp.sub("out"))
    }

    /// tar gives up at once on a bundle bigger than the pipe: an error with its message, not a wait.
    @Test(.timeLimit(.minutes(1))) func aTarThatStopsEarlyIsAnErrorWithItsMessage() throws {
        let tmp = TempDir()
        let key = try #require(testIdentity)
        let tar = try script(tmp, "tar", "echo 'disk is full' >&2; exit 1")
        let cipher = try AgeCipher(recipient: key.recipient, tarBinary: tar)
        let bundle = tmp.url.appendingPathComponent("b.age")
        try cipher.encrypt(data: Data(count: 5_000_000), to: bundle)
        let error = #expect(throws: CipherError.self) {
            try cipher.extract(bundle: bundle, identity: key.identity, into: tmp.sub("out"))
        }
        #expect(error?.message.contains("disk is full") == true)
    }

    @Test(.timeLimit(.minutes(1))) func aTalkativeAgeDoesNotBlockTheBackup() throws {
        let tmp = TempDir()
        let age = try script(tmp, "age", "head -c 1000000 /dev/zero | tr '\\0' x >&2; cat > /dev/null; exit 1")
        let cipher = try AgeCipher(recipient: "age1test", ageBinary: age)
        #expect(throws: CipherError.self) {
            try cipher.encrypt(data: Data("content".utf8), to: tmp.url.appendingPathComponent("b.age"))
        }
    }
}
