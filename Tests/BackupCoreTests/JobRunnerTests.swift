import CryptoKit
import Foundation
import Testing
@testable import BackupCore

@Suite(.enabled(if: Tools.hasAge && Tools.hasRestic), .serialized) struct JobRunnerTests {
    struct Fixture {
        let tmp = TempDir()
        let source: URL
        let disk: URL
        let paths: AppPaths

        init() {
            source = tmp.sub("home")
            disk = tmp.sub("disk")
            paths = AppPaths(root: tmp.sub("app"))
            tmp.write(".claude/settings.json", "{\"a\":1}", in: source)
            tmp.write("Documenti/nota.txt", "ciao", in: source)
        }

        func runner(_ jobs: [Job], battery: Bool = false, history: Bool = false) throws -> JobRunner {
            let config = Configuration(ageRecipient: try #require(testIdentity).recipient,
                                       destinations: [Destination(name: "disco", kind: .disk, path: disk.path)],
                                       jobs: jobs,
                                       notifications: NotificationSettings(macOS: false, slack: false),
                                       historyDestination: history ? "disco" : nil)
            try config.validate()
            let runner = JobRunner(config: config, paths: paths, credentials: MemoryCredentialStore(), system: nil,
                                   isOnBattery: { battery })
            runner.resticPasswordForTests = "test-only-password"
            return runner
        }

        func job(_ profile: ProfileKind, guardOn: Bool = false) -> Job {
            Job(name: "lavoro", profile: profile, sources: [source.path], destination: "disco",
                schedule: .daily(hour: 3), retention: profile == .archivio ? nil : Retention(daily: 1, weekly: 0, monthly: 0),
                guardCounters: guardOn ? [GuardCounter(kind: .files, path: source.path)] : [])
        }
    }

    @Test func attivoBacksUpWithResticAndRestores() async throws {
        let f = Fixture()
        let runner = try f.runner([f.job(.attivo)])
        let record = try #require(await runner.run(job: "lavoro", trigger: .manual))
        #expect(record.outcome == .success, "\(record.problems)")
        #expect(record.reference != nil)
        // What the Slack summary reports: files saved, and what the job occupies on the destination.
        #expect((record.filesSaved ?? 0) > 0)
        #expect((record.storedBytes ?? 0) > 0)
        #expect(record.trigger == .manual)

        let repo = try ResticRepository(repository: f.disk.appendingPathComponent("restic/lavoro").path,
                                        cacheDirectory: f.paths.root, password: "test-only-password")
        let snapshots = try repo.snapshots(tag: "lavoro")
        #expect(snapshots.count == 1)
        let target = f.tmp.sub("restore")
        try repo.restore(snapshot: snapshots[0].id, to: target)
        let restored = target.appendingPathComponent(String(f.source.path.dropFirst()) + "/.claude/settings.json")
        #expect(try String(contentsOf: restored, encoding: .utf8) == "{\"a\":1}")
        #expect(runner.history.records().count == 1)
        #expect(runner.stateStore.load()[job: "lavoro"].lastSuccess != nil)
    }

    @Test func criticoKeepsIndependentArchivesAndAppliesRetention() async throws {
        let f = Fixture()
        let runner = try f.runner([f.job(.critico)])
        let first = try #require(await runner.run(job: "lavoro", trigger: .manual))
        #expect(first.outcome == .success, "\(first.problems)")
        #expect((first.storedBytes ?? 0) > 0)
        try await Task.sleep(nanoseconds: 1_100_000_000)  // stamps have one-second resolution
        let second = try #require(await runner.run(job: "lavoro", trigger: .manual))
        #expect(second.outcome == .success)
        let engine = CriticoEngine(job: f.job(.critico), store: LocalDirectoryStore(root: f.disk),
                                   cipher: try AgeCipher(recipient: try #require(testIdentity).recipient), paths: f.paths)
        // daily: 1 keeps one archive for the day.
        #expect(try await engine.snapshots().count == 1)

        let target = f.tmp.sub("restore")
        let stamp = try #require(try await engine.snapshots().first?.stamp)
        #expect(try await engine.restore(stamp: stamp, to: target, identity: try #require(testIdentity).identity) == 2)
    }

    @Test func guardBlocksRetentionUntilAcknowledged() async throws {
        let f = Fixture()
        let runner = try f.runner([f.job(.critico, guardOn: true)])
        _ = await runner.run(job: "lavoro", trigger: .manual)
        try FileManager.default.removeItem(at: f.source.appendingPathComponent("Documenti/nota.txt"))
        try await Task.sleep(nanoseconds: 1_100_000_000)
        let shrunk = try #require(await runner.run(job: "lavoro", trigger: .manual))
        #expect(shrunk.outcome == .warning)
        #expect(runner.stateStore.load()[job: "lavoro"].guardTrip != nil)

        let engine = CriticoEngine(job: f.job(.critico), store: LocalDirectoryStore(root: f.disk),
                                   cipher: try AgeCipher(recipient: try #require(testIdentity).recipient), paths: f.paths)
        // Retention did not run: both archives are still there.
        #expect(try await engine.snapshots().count == 2)

        try runner.acknowledgeGuard(job: "lavoro")
        #expect(runner.stateStore.load()[job: "lavoro"].guardTrip == nil)
        try await Task.sleep(nanoseconds: 1_100_000_000)
        let after = try #require(await runner.run(job: "lavoro", trigger: .manual))
        #expect(after.outcome == .success)
        #expect(try await engine.snapshots().count == 1)
    }

    @Test func massChangeBlocksRetentionUntilAcknowledged() async throws {
        let f = Fixture()
        for i in 0..<25 { f.tmp.write("Foto/\(i).txt", "original \(i)", in: f.source) }
        let runner = try f.runner([f.job(.critico)])
        _ = await runner.run(job: "lavoro", trigger: .manual)
        // Ransomware: every file rewritten in place, the file count does not change.
        for i in 0..<25 { f.tmp.write("Foto/\(i).txt", "encrypted!! \(i)", in: f.source) }
        try await Task.sleep(nanoseconds: 1_100_000_000)
        let attacked = try #require(await runner.run(job: "lavoro", trigger: .manual))
        #expect(attacked.outcome == .warning)
        #expect(attacked.problems.contains { $0.contains("25 of 27 files") })
        #expect(runner.stateStore.load()[job: "lavoro"].guardTrip?.isChanges == true)

        let engine = CriticoEngine(job: f.job(.critico), store: LocalDirectoryStore(root: f.disk),
                                   cipher: try AgeCipher(recipient: try #require(testIdentity).recipient), paths: f.paths)
        #expect(try await engine.snapshots().count == 2)

        try runner.acknowledgeGuard(job: "lavoro")
        #expect(runner.stateStore.load()[job: "lavoro"].guardTrip == nil)
        #expect(runner.stateStore.load()[job: "lavoro"].counters["changedFiles"] == nil)
        try await Task.sleep(nanoseconds: 1_100_000_000)
        let after = try #require(await runner.run(job: "lavoro", trigger: .manual))
        #expect(after.outcome == .success, "\(after.problems)")
        #expect(try await engine.snapshots().count == 1)
    }

    @Test func monthlyCheckRunsOnceAMonthAndCatchesDamage() async throws {
        let f = Fixture()
        let runner = try f.runner([f.job(.critico), f.job(.attivo).renamed("posta")])
        _ = await runner.run(job: "lavoro", trigger: .manual)
        _ = await runner.run(job: "posta", trigger: .manual)

        let first = await runner.monthlyMaintenance()
        #expect(first.count == 2)
        #expect(first.allSatisfy { $0.outcome == .success && $0.summary.hasPrefix("Monthly check") }, "\(first.map(\.problems))")
        #expect(first.contains { $0.summary.contains("latest downloaded") })
        #expect(await runner.monthlyMaintenance().isEmpty)   // not due again for 30 days

        // Damage the stored archive: the next monthly check must notice.
        let archive = try #require(FileManager.default.enumerator(atPath: f.disk.path)?
            .compactMap { $0 as? String }.first { $0.hasSuffix(".tar.age") })
        let handle = try FileHandle(forWritingTo: f.disk.appendingPathComponent(archive))
        try handle.seek(toOffset: 100)
        handle.write(Data("damage".utf8))
        try handle.close()
        let later = Date().addingTimeInterval(31 * 86_400)
        let second = await runner.monthlyMaintenance(now: later)
        let damaged = try #require(second.first { $0.job == "lavoro" })
        #expect(damaged.outcome == .failure)
        #expect(runner.stateStore.load()[job: "lavoro"].verifyProblem?.contains("damaged") == true)
        let plan = NotificationPlanner.plan(config: runner.config, state: runner.stateStore.load(), now: later)
        #expect(plan.alerts.contains { $0.kind == .verifyFailed })
    }

    @Test func checkStaysWithinTheDownloadCap() async throws {
        let f = Fixture()
        let runner = try f.runner([f.job(.critico), f.job(.attivo).renamed("posta")])
        _ = await runner.run(job: "lavoro", trigger: .manual)
        _ = await runner.run(job: "posta", trigger: .manual)
        let restorer = Restorer(runner: runner)
        let critico = try await restorer.verify(job: "lavoro", maxDownloadBytes: 10)
        #expect(critico.bytesRead == 0)
        #expect(critico.message.contains("not downloaded"))
        let attivo = try await restorer.verify(job: "posta", maxDownloadBytes: 3 * 1_048_576)
        #expect(attivo.bytesRead == 3 * 1_048_576)
        #expect(attivo.message.contains("up to 3 MiB"))
    }

    @Test func recoveryKitUploadsOnlyWhatChanged() async throws {
        let f = Fixture()
        var config = try f.runner([f.job(.critico)]).config
        config.recoveryKit = "disco"
        let runner = JobRunner(config: config, paths: f.paths, credentials: MemoryCredentialStore(), system: nil,
                               isOnBattery: { false })
        // The Resources folder of the app: instructions, helpers.lock and the official downloads.
        let resticDownload = "restic-archive", ageDownload = "age-archive"
        func sha(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
        f.tmp.write("Resources/RECOVERY.md", "# Restore")
        f.tmp.write("Resources/kit/restic_0.1_darwin_arm64.bz2", resticDownload)
        f.tmp.write("Resources/kit/age-v1-darwin-arm64.tar.gz", ageDownload)
        f.tmp.write("Resources/helpers.lock", """
            # comment
            restic 0.1 https://example.com/v0.1/restic_0.1_darwin_arm64.bz2 \(sha(resticDownload))
            age 1 https://example.com/v1/age-v1-darwin-arm64.tar.gz \(sha(ageDownload))
            aws_signing_helper 1 https://example.com/aws_signing_helper \(sha("not in the kit"))

            """)
        let resources = f.tmp.url.appendingPathComponent("Resources")
        let store = LocalDirectoryStore(root: f.disk)
        let local = RecoveryKit.localFiles(resources: resources)
        #expect(local.problems.isEmpty)
        let files = local.files
        #expect(files.map(\.name) == ["RECOVERY.md", "helpers.lock", "restic_0.1_darwin_arm64.bz2",
                                      "age-v1-darwin-arm64.tar.gz"])
        #expect(try await RecoveryKit.sync(files: files, store: store, keyPrefix: nil).count == 4)
        #expect(try await RecoveryKit.sync(files: files, store: store, keyPrefix: nil).isEmpty)
        f.tmp.write("Resources/RECOVERY.md", "# Restore, updated")
        #expect(try await RecoveryKit.sync(files: files, store: store, keyPrefix: nil) == ["RECOVERY.md"])

        #expect(await runner.syncRecoveryKit(resources: resources).isEmpty)   // already uploaded above
        #expect(runner.stateStore.load().recoveryKitProblem == nil)
        #expect(runner.stateStore.load().recoveryKitSynced != nil)

        // A download that is not the one of the lock is never uploaded.
        f.tmp.write("Resources/kit/restic_0.1_darwin_arm64.bz2", "replaced")
        let replaced = RecoveryKit.localFiles(resources: resources)
        #expect(!replaced.files.map(\.name).contains("restic_0.1_darwin_arm64.bz2"))
        #expect(replaced.problems == ["restic_0.1_darwin_arm64.bz2 does not match the SHA-256 of helpers.lock"])
        await runner.syncRecoveryKit(resources: resources)
        #expect(runner.stateStore.load().recoveryKitProblem?.contains("SHA-256") == true)
        await runner.syncRecoveryKit(resources: f.tmp.url.appendingPathComponent("missing"))
        #expect(runner.stateStore.load().recoveryKitProblem?.contains("RECOVERY.md") == true)
    }

    /// The commands of docs/RECOVERY.md, "Way B", on an archive made by the tool.
    @Test func monthlyCopyIsCompressedOpensWithPlainToolsAndRunsOncePerMonth() async throws {
        let f = Fixture()
        f.tmp.write("Documenti/log.txt", String(repeating: "same line of text\n", count: 20_000), in: f.source)
        let runner = try f.runner([f.job(.attivo)], history: true)
        _ = await runner.run(job: "lavoro", trigger: .manual)
        let november = ISO8601DateFormatter().date(from: "2026-11-09T03:00:00Z")!
        let first = await runner.monthlyHistory(now: november)
        #expect(first.count == 1)
        #expect(first.first?.outcome == .success, "\(first.first?.problems ?? [])")
        #expect(first.first?.monthlyHistory == true)
        // Compressed: the 360 KB text file shrinks to far less.
        #expect((first.first?.bytesUploaded ?? .max) < 100_000)
        // Same month: nothing more. December: the yearly folder.
        #expect(await runner.monthlyHistory(now: november.addingTimeInterval(3 * 86_400)).isEmpty)
        let december = ISO8601DateFormatter().date(from: "2026-12-01T03:00:00Z")!
        #expect(await runner.monthlyHistory(now: december).count == 1)

        let files = FileManager.default.enumerator(atPath: f.disk.path)?.compactMap { $0 as? String } ?? []
        let monthly = try #require(files.first { $0.hasPrefix("history/monthly/lavoro/") && $0.hasSuffix(".tgz.age") })
        #expect(files.contains { $0.hasPrefix("history/yearly/lavoro/") && $0.hasSuffix(".tgz.age") })

        let key = f.tmp.write("chiave.txt", try #require(testIdentity).identity + "\n")
        let target = f.tmp.sub("Restore")
        let age = try HelperTool.age.url().path
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "\"$0\" -d -i \"$1\" \"$2\" | tar -xzf - -C \"$3\"",
                           age, key.path, f.disk.appendingPathComponent(monthly).path, target.path]
        try shell.run()
        shell.waitUntilExit()
        #expect(shell.terminationStatus == 0)
        let restored = target.appendingPathComponent(String(f.source.path.dropFirst()) + "/Documenti/nota.txt")
        #expect(try String(contentsOf: restored, encoding: .utf8) == "ciao")
    }

    /// Around midnight the month in Italy is not the UTC month: one copy per month, in the
    /// folder of the month it counts for.
    @Test func monthlyCopyAroundMidnightCountsForOneMonthOnly() async throws {
        let f = Fixture()
        let runner = try f.runner([f.job(.attivo)], history: true)
        _ = await runner.run(job: "lavoro", trigger: .manual)
        func copies(_ area: String) -> Int {
            let folder = f.disk.appendingPathComponent("history/\(area)/lavoro").path
            return (try? FileManager.default.contentsOfDirectory(atPath: folder))?.filter { $0.hasSuffix(".tgz.age") }.count ?? 0
        }
        func at(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
        // 1 December, 00:30 in Italy: still November's copy. Later that day: December's.
        #expect(await runner.monthlyHistory(now: at("2026-12-01T00:30:00+01:00")).count == 1)
        #expect(copies("monthly") == 1 && copies("yearly") == 0)
        #expect(await runner.monthlyHistory(now: at("2026-12-02T03:00:00+01:00")).count == 1)
        #expect(copies("monthly") == 1 && copies("yearly") == 1)
        // 1 January, 00:30 in Italy: December already has its copy. The day after: January's.
        #expect(await runner.monthlyHistory(now: at("2027-01-01T00:30:00+01:00")).isEmpty)
        #expect(await runner.monthlyHistory(now: at("2027-01-01T03:00:00+01:00")).count == 1)
        #expect(copies("monthly") == 2 && copies("yearly") == 1)
    }

    @Test func criticoKeepsSymbolicLinks() async throws {
        let f = Fixture()
        try FileManager.default.createSymbolicLink(atPath: f.source.path + "/link", withDestinationPath: "Documenti/nota.txt")
        let runner = try f.runner([f.job(.critico)])
        let record = try #require(await runner.run(job: "lavoro", trigger: .manual))
        #expect(record.outcome == .success, "\(record.problems)")
        let restorer = try testRestorer(runner)
        let point = try #require(try await restorer.points(job: "lavoro").first)
        let target = f.tmp.url.appendingPathComponent("restore")
        _ = try await restorer.restore(job: "lavoro", point: point.id, to: target)
        let link = target.path + f.source.path + "/link"
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == "Documenti/nota.txt")
        #expect(try String(contentsOfFile: link, encoding: .utf8) == "ciao")
    }

    @Test func monthlyCopyWaitsForABackupAndRetriesAfterADay() {
        let job = Job(name: "posta", profile: .attivo, sources: ["/x"], destination: "d", schedule: .daily(hour: 3))
        let archive = Job(name: "film", profile: .archivio, sources: ["/x"], destination: "d", schedule: Schedule(kind: .manual))
        let now = ISO8601DateFormatter().date(from: "2026-11-09T03:00:00Z")!
        var state = JobState()
        #expect(!JobRunner.historyDue(job, state: state, now: now))      // never backed up
        state.lastSuccess = now
        #expect(JobRunner.historyDue(job, state: state, now: now))
        #expect(!JobRunner.historyDue(archive, state: state, now: now))  // the archive is history already
        state.historyAttempt = now.addingTimeInterval(-3600)              // failed an hour ago
        #expect(!JobRunner.historyDue(job, state: state, now: now))
        state.historyAttempt = now.addingTimeInterval(-90_000)
        #expect(JobRunner.historyDue(job, state: state, now: now))
    }

    @Test func archiveOpensWithPlainAgeAndTar() async throws {
        let f = Fixture()
        let runner = try f.runner([f.job(.critico)])
        _ = await runner.run(job: "lavoro", trigger: .manual)
        let archive = try #require(FileManager.default.enumerator(atPath: f.disk.path)?
            .compactMap { $0 as? String }.first { $0.hasSuffix(".tar.age") })
        let key = f.tmp.write("chiave.txt", try #require(testIdentity).identity + "\n")
        let target = f.tmp.sub("Restore")
        let age = try HelperTool.age.url().path
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "\"$0\" -d -i \"$1\" \"$2\" | tar -xf - -C \"$3\"",
                           age, key.path, f.disk.appendingPathComponent(archive).path, target.path]
        try shell.run()
        shell.waitUntilExit()
        #expect(shell.terminationStatus == 0)
        let restored = target.appendingPathComponent(String(f.source.path.dropFirst()) + "/Documenti/nota.txt")
        #expect(try String(contentsOf: restored, encoding: .utf8) == "ciao")
    }

    @Test func largeFilesWaitForADecisionAndCanBeAllowed() async throws {
        let f = Fixture()
        f.tmp.writeRandom("Progetti/app/model[1].gguf", bytes: 2 * 1_048_576, in: f.source)
        f.tmp.writeRandom("Progetti/app/data.db", bytes: 1_048_576 + 10, in: f.source)
        f.tmp.write("Progetti/app/node_modules/x/index.js", "x", in: f.source)
        var job = f.job(.attivo)
        job.maxFileMiB = 1
        job.excludes = Job.regenerableFolders
        var config = try f.runner([job]).config
        config.largeFileReportMiB = 1
        try config.save(to: f.paths.config)
        func runner() throws -> JobRunner {
            let r = JobRunner(config: try Configuration.load(from: f.paths.config), paths: f.paths,
                              credentials: MemoryCredentialStore(), system: nil, isOnBattery: { false })
            r.resticPasswordForTests = "test-only-password"
            return r
        }

        let first = try #require(await runner().run(job: "lavoro", trigger: .manual))
        #expect(first.outcome == .success, "\(first.problems)")
        #expect(first.summary.contains("2 large files not backed up"))
        let state = try runner().stateStore.load()[job: "lavoro"]
        let model = f.source.appendingPathComponent("Progetti/app/model[1].gguf").path
        let data = f.source.appendingPathComponent("Progetti/app/data.db").path
        #expect(Set(state.skippedLarge?.keys.map { $0 } ?? []) == [model, data])
        var fresh = try runner().stateStore.load()
        fresh.notifications = NotificationState()   // the manual run already handled its alerts
        let plan = NotificationPlanner.plan(config: config, state: fresh, now: Date())
        let alert = try #require(plan.alerts.first { $0.kind == .largeSkipped })
        #expect(!alert.text.contains("gguf") && !alert.text.contains("/"))

        // One file is allowed: the next run backs it up and lists it as a large file.
        try JobRunner.allowingLargeFile(data, job: "lavoro", in: config).save(to: f.paths.config)
        let second = try #require(await runner().run(job: "lavoro", trigger: .manual))
        #expect(second.summary.contains("1 large file not backed up"))
        let after = try runner().stateStore.load()[job: "lavoro"]
        #expect(after.skippedLarge?.keys.map { $0 } == [model])
        #expect(after.largeFiles?.keys.map { $0 } == [data])
        #expect(after.newLargeFiles == [data])

        let repo = try ResticRepository(repository: f.disk.appendingPathComponent("restic/lavoro").path,
                                        cacheDirectory: f.paths.root, password: "test-only-password")
        let target = f.tmp.sub("restore")
        try repo.restore(snapshot: "latest", to: target)
        let restored = target.appendingPathComponent(String(f.source.path.dropFirst()) + "/Progetti/app")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: restored.path)) ?? []
        #expect(names == ["data.db"])   // no model, no node_modules
    }

    @Test func aKilledRunIsRecordedAsInterrupted() async throws {
        let f = Fixture()
        let runner = try f.runner([f.job(.critico)])
        // What a run leaves behind when the app is quit halfway.
        try runner.stateStore.update { $0[job: "lavoro"].runningSince = Date(timeIntervalSince1970: 1_800_000_000) }
        let held = try #require(RunLock.acquire(f.paths.lock))
        #expect(runner.recoverInterruptedRuns().isEmpty)   // a run holds the lock: leave it alone
        _ = held
    }

    @Test func interruptedRunShowsInHistoryAndNextRunCompletes() async throws {
        let f = Fixture()
        let runner = try f.runner([f.job(.critico)])
        try runner.stateStore.update { $0[job: "lavoro"].runningSince = Date(timeIntervalSince1970: 1_800_000_000) }
        let recovered = runner.recoverInterruptedRuns()
        #expect(recovered.count == 1 && recovered[0].failureCategory == "interrupted")
        #expect(runner.stateStore.load()[job: "lavoro"].lastOutcome == .failure)
        #expect(runner.stateStore.load()[job: "lavoro"].runningSince == nil)
        let next = try #require(await runner.run(job: "lavoro", trigger: .manual))
        #expect(next.outcome == .success)
        #expect(runner.stateStore.load()[job: "lavoro"].runningSince == nil)
        #expect(runner.history.records().map(\.outcome) == [.success, .failure])   // newest first
    }

    @Test func archivioRunsThroughTheRunner() async throws {
        let f = Fixture()
        let runner = try f.runner([f.job(.archivio)])
        let record = try #require(await runner.run(job: "lavoro", trigger: .manual))
        #expect(record.outcome == .success, "\(record.problems)")
        #expect(record.summary.contains("1 bundle uploaded"))
        let second = try #require(await runner.run(job: "lavoro", trigger: .manual))
        #expect(second.summary == "Nothing new to archive")
    }

    @Test func scheduledRunSkipsOnBatteryQuietly() async throws {
        let f = Fixture()
        let runner = try f.runner([f.job(.critico)], battery: true)
        #expect(await runner.run(job: "lavoro", trigger: .scheduled) == nil)
        #expect(runner.history.records().isEmpty)
    }

    @Test func missingDiskIsSkippedNotFailed() async throws {
        let f = Fixture()
        let runner = try f.runner([f.job(.critico)])
        try FileManager.default.removeItem(at: f.disk)
        let record = try #require(await runner.run(job: "lavoro", trigger: .manual))
        #expect(record.outcome == .skipped)
    }

    @Test func manualRunWaitsForTheRunningOneAndScheduledSkips() async throws {
        let f = Fixture()
        let runner = try f.runner([f.job(.critico)])
        JobRunner.queuePollNanoseconds = 50_000_000
        var held = RunLock.acquire(f.paths.lock)
        #expect(held != nil)
        #expect(await runner.run(job: "lavoro", trigger: .scheduled) == nil)   // the agent retries later

        let messages = MessageLog()
        let queued = Task { await runner.run(job: "lavoro", trigger: .manual) { messages.add($0.message) } }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(messages.all.first?.hasPrefix("Queued") == true)
        held = nil                                                             // the other backup ends
        let record = try #require(await queued.value)
        #expect(record.outcome == .success)
        _ = held
    }

    @Test func aLongArchiveDoesNotHoldUpTheDailyBackups() async throws {
        // An archive upload once ran all night and every nightly backup was skipped.
        let f = Fixture()
        let archive = f.job(.archivio).renamed("archivio")
        let runner = try f.runner([f.job(.critico), archive])
        let archiveRunning = try #require(RunLock.acquire(f.paths.archiveLock))
        try runner.stateStore.update { $0[job: "archivio"].runningSince = Date() }

        #expect(runner.recoverInterruptedRuns().isEmpty)        // the archive is alive, not interrupted
        let daily = try #require(await runner.run(job: "lavoro", trigger: .manual))
        #expect(daily.outcome == .success)
        #expect(runner.stateStore.load()[job: "archivio"].runningSince != nil)
        #expect(await runner.run(job: "archivio", trigger: .scheduled) == nil)   // one archive at a time
        _ = archiveRunning
    }

    @Test func aRunWritesItsProgressForTheAppAndRemovesItAtTheEnd() async throws {
        let f = Fixture()
        let runner = try f.runner([f.job(.archivio)])
        let seen = MessageLog()
        let record = try #require(await runner.run(job: "lavoro", trigger: .scheduled) { update in
            // What the app would read at this moment, from another process.
            if let file = ProgressFile.running(paths: f.paths)["lavoro"], let overall = file.overall {
                seen.add("\(file.message) \(overall)")
            }
        })
        #expect(record.outcome == .success)
        #expect(seen.all.contains { $0.hasPrefix("Starting") || $0.hasPrefix("Bundle 1/1") })
        #expect(ProgressFile.running(paths: f.paths).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: f.paths.progressFile("lavoro").path))
    }

    @Test func s3WithoutCredentialProcessFailsWithAClearReason() async throws {
        let f = Fixture()
        let config = Configuration(ageRecipient: try #require(testIdentity).recipient,
                                   destinations: [Destination(name: "cloud", kind: .s3, bucket: "backup-tool-test",
                                                              region: "eu-central-1")],
                                   jobs: [Job(name: "lavoro", profile: .critico, sources: [f.source.path],
                                              destination: "cloud", schedule: .daily(hour: 3))],
                                   notifications: NotificationSettings(macOS: false, slack: false))
        let runner = JobRunner(config: config, paths: f.paths, credentials: MemoryCredentialStore(), system: nil,
                               isOnBattery: { false })
        let record = try #require(await runner.run(job: "lavoro", trigger: .manual))
        #expect(record.outcome == .failure)
        #expect(record.failureCategory == "AWS credentials unavailable")
    }
}

extension Job {
    func renamed(_ name: String) -> Job {
        var job = self
        job.name = name
        return job
    }
}

final class MessageLog: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []
    func add(_ message: String) { lock.lock(); messages.append(message); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return messages }
}


@Suite struct ProgressFileTests {
    @Test func aFileLeftByADeadProcessIsIgnoredAndRemoved() throws {
        let tmp = TempDir()
        let paths = AppPaths(root: tmp.sub("app"))
        let file = ProgressFile(paths: paths, job: "video")
        file.write(RunProgress(job: "video", message: "Bundle 1/2: encrypting", fraction: 0.5,
                               overallDone: 50, overallTotal: 200))
        let live = try #require(ProgressFile.running(paths: paths)["video"])
        #expect(live.pid == getpid())
        #expect(live.overall == 0.25)

        // The same file, as if written by a process that has since died.
        var dead = live
        dead.pid = 999_999
        try JSONEncoder.backup.encode(dead).write(to: paths.progressFile("video"))
        #expect(ProgressFile.running(paths: paths).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: paths.progressFile("video").path))
    }

    @Test func writesAreSpacedButAStepChangeGoesOutAtOnce() throws {
        let tmp = TempDir()
        let paths = AppPaths(root: tmp.sub("app"))
        let file = ProgressFile(paths: paths, job: "video")
        let start = Date()
        file.write(RunProgress(job: "video", message: "Bundle 1/2: encrypting", fraction: 0.1), now: start)
        file.write(RunProgress(job: "video", message: "Bundle 1/2: encrypting", fraction: 0.2), now: start + 1)
        #expect(ProgressFile.running(paths: paths)["video"]?.fraction == 0.1)
        file.write(RunProgress(job: "video", message: "Bundle 1/2: uploading", fraction: 0), now: start + 2)
        #expect(ProgressFile.running(paths: paths)["video"]?.message == "Bundle 1/2: uploading")
        file.write(RunProgress(job: "video", message: "Bundle 1/2: uploading", fraction: 0.5), now: start + 6)
        #expect(ProgressFile.running(paths: paths)["video"]?.fraction == 0.5)
    }

    @Test func timeLeftUsesThisRunsSpeedAfterFiveMinutes() {
        var progress = RunProgress(job: "video", message: "x", fraction: nil, overallDone: 60, overallTotal: 100)
        let start = Date(timeIntervalSince1970: 0)
        progress.startedAt = start
        progress.overallDoneAtStart = 40          // resumed: 40 were done before this run
        #expect(progress.secondsLeft(now: start + 120) == nil)          // too early to say
        #expect(progress.secondsLeft(now: start + 600) == 1200)        // 20 in 600 s, 40 to go
    }
}
