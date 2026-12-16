import Foundation
import Testing
@testable import BackupCore

@Suite struct ExampleConfigurationTests {
    @Test func exampleIsValid() throws {
        try Configuration.example(ageRecipient: ConfigurationTests.recipient).validate()
    }

    @Test(.enabled(if: Tools.hasAge)) func recipientIsDerivedFromIdentity() throws {
        let (identity, recipient) = try #require(testIdentity)
        #expect(try AgeCipher.recipient(forIdentity: identity) == recipient)
    }
}

@Suite(.enabled(if: Tools.hasAge && Tools.hasRestic), .serialized) struct RestorerTests {
    func setup(_ profile: ProfileKind) async throws -> (JobRunner, Restorer, JobRunnerTests.Fixture) {
        let f = JobRunnerTests.Fixture()
        let runner = try f.runner([f.job(profile)])
        let record = try #require(await runner.run(job: "lavoro", trigger: .manual))
        #expect(record.outcome == .success, "\(record.problems)")
        return (runner, try testRestorer(runner), f)
    }

    @Test func restoresEveryProfileIntoANewFolder() async throws {
        for profile in ProfileKind.allCases {
            let (runner, restorer, f) = try await setup(profile)
            let point = try #require(try await restorer.points(job: "lavoro").first)
            let target = f.tmp.url.appendingPathComponent("restore-\(profile.rawValue)")
            let result = try await restorer.restore(job: "lavoro", point: point.id, to: target)
            guard case .restored = result else { Issue.record("\(profile): \(result)"); continue }
            let note = target.appendingPathComponent(String(f.source.path.dropFirst()) + "/Documenti/nota.txt")
            #expect(try String(contentsOf: note, encoding: .utf8) == "ciao", "\(profile)")
            #expect(runner.stateStore.load()[job: "lavoro"].lastRestoreTest != nil)
            #expect(try await restorer.verify(job: "lavoro").isEmpty == false)
        }
    }

    /// Find a file in every backup: two saves of a changed file are two versions, and the
    /// old one comes back as it was.
    @Test func findsEveryVersionOfAFileAndRestoresTheOldOne() async throws {
        for profile in ProfileKind.allCases {
            let f = JobRunnerTests.Fixture()
            var job = f.job(profile)
            if profile != .archivio { job.retention = Retention(daily: 7, weekly: 0, monthly: 0) }
            let runner = try f.runner([job])
            let restorer = try testRestorer(runner)
            _ = await runner.run(job: "lavoro", trigger: .manual)
            // Points are named to the second.
            try await Task.sleep(for: .seconds(1.1))
            f.tmp.write("Documenti/nota.txt", "ciao, di nuovo", in: f.source)
            _ = await runner.run(job: "lavoro", trigger: .manual)

            let found = await restorer.find("NOTA", in: ["lavoro"])
            #expect(found.problems.isEmpty, "\(profile): \(found.problems)")
            let versions = found.versions.filter { $0.path.hasSuffix("/Documenti/nota.txt") }
            if profile == .critico {
                // Critico keeps one point a day: the second run of the day replaces the first.
                #expect(versions.map(\.size) == [14], "\(found.versions)")
                continue
            }
            #expect(versions.count == 2, "\(profile): \(found.versions)")
            #expect(!found.versions.contains { $0.path.hasSuffix("settings.json") })
            let old = try #require(versions.first { $0.size == 4 })
            let target = f.tmp.url.appendingPathComponent("old-\(profile.rawValue)")
            let result = try await restorer.restore(
                job: "lavoro", point: old.point, items: [BackupItem(path: old.path, size: old.size, bundleId: old.bundleId)],
                paths: [old.path], to: target, isTest: false)
            if profile == .archivio { continue }  // Deep Archive: covered by the restore browser tests
            guard case .restored = result else { Issue.record("\(profile): \(result)"); continue }
            let note = target.appendingPathComponent(String(old.path.dropFirst()))
            #expect(try String(contentsOf: note, encoding: .utf8) == "ciao", "\(profile)")
        }
    }

    /// `restore --path`: the path is that file only, not a pattern that also matches others.
    @Test func restoresExactPathsFromTheCommandLine() async throws {
        for profile in [ProfileKind.attivo, .critico] {
            let f = JobRunnerTests.Fixture()
            f.tmp.write("Documenti/a[x].txt", "wanted", in: f.source)
            f.tmp.write("Documenti/ax.txt", "not wanted", in: f.source)
            let runner = try f.runner([f.job(profile)])
            _ = await runner.run(job: "lavoro", trigger: .manual)
            let restorer = try testRestorer(runner)
            let point = try #require(try await restorer.points(job: "lavoro").first)
            let target = f.tmp.url.appendingPathComponent("restore")
            _ = try await restorer.restore(job: "lavoro", point: point.id, to: target,
                                           paths: [f.source.path + "/Documenti/a[x].txt"])
            let folder = target.path + f.source.path + "/Documenti"
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder) == ["a[x].txt"], "\(profile)")
        }
    }

    /// The key is asked for only where data is decrypted, once, and checked before use.
    @Test func asksForTheAgeKeyOnlyWhenNeeded() async throws {
        let identity = try #require(testIdentity).identity
        for profile in ProfileKind.allCases {
            let (runner, _, f) = try await setup(profile)
            let asked = Counter()
            let restorer = Restorer(runner: runner, askAgeKey: { asked.add(); return identity })
            let point = try #require(try await restorer.points(job: "lavoro").first)
            #expect(try await restorer.verify(job: "lavoro").isEmpty == false)
            #expect(asked.value == 0, "\(profile)")
            _ = try await restorer.contents(job: "lavoro", point: point.id)
            #expect(asked.value == (profile == .critico ? 1 : 0), "\(profile)")
            _ = await restorer.find("nota", in: ["lavoro"])
            #expect(asked.value == (profile == .critico ? 2 : 0), "\(profile)")
            _ = try await restorer.restore(job: "lavoro", point: point.id, to: f.tmp.url.appendingPathComponent("r"))
            #expect(asked.value == [.attivo: 0, .critico: 3, .archivio: 1][profile], "\(profile)")
        }
    }

    @Test func aWrongOrMissingAgeKeyRestoresNothing() async throws {
        let wrong = try AgeCipher.generateIdentity().identity
        // In two parts: secret scanners take the whole string for a real key.
        let truncated = "AGE-SECRET-KEY-" + "1TRUNCATED"
        for profile in [ProfileKind.critico, .archivio] {
            let (runner, _, f) = try await setup(profile)
            let point = try #require(try await Restorer(runner: runner).points(job: "lavoro").first)
            let target = f.tmp.url.appendingPathComponent("restore")
            for key in [wrong, "not a key", truncated] {
                let error = await #expect(throws: CipherError.self) {
                    _ = try await Restorer(runner: runner, askAgeKey: { key })
                        .restore(job: "lavoro", point: point.id, to: target)
                }
                #expect(error?.message.contains(key) == false)
            }
            await #expect(throws: CipherError.self) {
                _ = try await Restorer(runner: runner).restore(job: "lavoro", point: point.id, to: target)
            }
            #expect(!FileManager.default.fileExists(atPath: target.path), "\(profile)")
        }
    }

    /// No age key: Critico is a problem in the results, the other backups are still searched.
    @Test func searchWithoutTheAgeKeyStillReadsTheOtherBackups() async throws {
        let f = JobRunnerTests.Fixture()
        var critico = f.job(.critico)
        critico.name = "rubrica"
        let runner = try f.runner([f.job(.attivo), critico])
        for job in ["lavoro", "rubrica"] { _ = await runner.run(job: job, trigger: .manual) }
        let found = await Restorer(runner: runner).find("nota", in: ["lavoro", "rubrica"])
        #expect(Set(found.versions.map(\.job)) == ["lavoro"])
        #expect(found.problems.count == 1)
    }

    @Test func refusesToRestoreOverExistingFiles() async throws {
        let (_, restorer, f) = try await setup(.critico)
        let point = try #require(try await restorer.points(job: "lavoro").first)
        await #expect(throws: StorageError.self) {
            _ = try await restorer.restore(job: "lavoro", point: point.id, to: f.source)
        }
    }
}

@Suite struct FindTests {
    @Test func aFileSavedUnchangedManyTimesIsOneVersion() {
        let day = { (n: Double) in Date(timeIntervalSince1970: n * 86_400) }
        let found = [
            FoundFile(job: "j", point: "p1", saved: day(1), path: "/a/nota.txt", size: 4, modified: day(0)),
            FoundFile(job: "j", point: "p2", saved: day(2), path: "/a/nota.txt", size: 4, modified: day(0)),
            FoundFile(job: "j", point: "p3", saved: day(3), path: "/a/nota.txt", size: 9, modified: day(2.5)),
            FoundFile(job: "j", point: "p3", saved: day(3), path: "/a/Altra nota.txt", size: 1, modified: day(1)),
        ]
        let versions = Restorer.versions(of: found)
        #expect(versions.map(\.path) == ["/a/Altra nota.txt", "/a/nota.txt", "/a/nota.txt"])
        let old = versions[2]
        #expect(old.size == 4 && old.points == 2 && old.point == "p2")
        #expect(old.firstSaved == day(1) && old.lastSaved == day(2))
        #expect(versions[1].size == 9)
    }

    @Test func globCharactersInTheNameAreLiteral() {
        #expect(ResticRepository.containsPattern("[Anime] *1") == "*\\[Anime\\] \\*1*")
    }
}

@Suite struct SyncedFolderTests {
    @Test func recognisesCloudFolders() {
        let tmp = TempDir()
        let home = tmp.url.path
        let drive = tmp.sub("Library/CloudStorage/GoogleDrive-m@example.com/My Drive")
        #expect(SyncedFolders.service(for: drive.appendingPathComponent("prova"), home: home) == "Google Drive")
        let icloud = tmp.sub("Library/Mobile Documents/com~apple~CloudDocs")
        #expect(SyncedFolders.service(for: icloud, home: home) == "iCloud Drive")
        let desktop = tmp.sub("Desktop")
        #expect(SyncedFolders.service(for: desktop.appendingPathComponent("Prova ripristino"), home: home) == nil)
        _ = tmp.sub("Desktop/.tmp.driveupload")
        #expect(SyncedFolders.service(for: desktop.appendingPathComponent("Prova ripristino/a"), home: home) == "Google Drive")
        #expect(SyncedFolders.service(for: SyncedFolders.safeRestoreRoot(home: home), home: home) == nil)
    }
}


@Suite struct FileTreeTests {
    func tree() -> FileTree {
        FileTree(items: [
            BackupItem(path: "/Users/m/Drive/Foto/a.jpg", size: 10),
            BackupItem(path: "/Users/m/Drive/Foto/b.jpg", size: 20),
            BackupItem(path: "/Users/m/Drive/Video/c.mov", size: 100),
            BackupItem(path: "/Users/m/Drive/Vuota", size: 0, isDirectory: true),
        ])
    }

    @Test func buildsFoldersWithSizesAndOpensBelowSingleFolders() throws {
        let t = tree()
        let drive = try #require(t.index(of: "/Users/m/Drive"))
        #expect(t.top == drive)
        #expect(t.nodes[drive].size == 130)
        #expect(t.nodes[drive].fileCount == 3)
        // Folders first, then by name.
        #expect(t.nodes[drive].children.map { t.nodes[$0].name } == ["Foto", "Video", "Vuota"])
        #expect(t.search("JPG").count == 2)
    }

    @Test func folderTicksFollowTheirFiles() throws {
        let t = tree()
        var selection = TreeSelection()
        let foto = try #require(t.index(of: "/Users/m/Drive/Foto"))
        let drive = try #require(t.index(of: "/Users/m/Drive"))
        selection.toggle(try #require(t.index(of: "/Users/m/Drive/Foto/a.jpg")), in: t)
        #expect(selection.state(of: foto, in: t) == .some)
        #expect(selection.state(of: drive, in: t) == .some)
        #expect(selection.coveringPaths(in: t) == ["/Users/m/Drive/Foto/a.jpg"])
        selection.toggle(foto, in: t)  // partly ticked goes to nothing
        #expect(selection.isEmpty)
        selection.toggle(foto, in: t)
        #expect(selection.state(of: foto, in: t) == .all)
        #expect(selection.coveringPaths(in: t) == ["/Users/m/Drive/Foto"])
        #expect(selection.bytes(in: t) == 30)
        selection.set(FileTree.root, true, in: t)
        #expect(selection.coveringPaths(in: t) == ["/"])
    }
}

@Suite(.enabled(if: Tools.hasAge && Tools.hasRestic), .serialized) struct RestoreSelectionTests {
    @Test func restoresOnlyTheTickedFilesForEveryProfile() async throws {
        for profile in ProfileKind.allCases {
            let f = JobRunnerTests.Fixture()
            f.tmp.write("Documenti/[Anime] uno.txt", "uno", in: f.source)
            f.tmp.write("Documenti/altro.txt", "no", in: f.source)
            let runner = try f.runner([f.job(profile)])
            let record = try #require(await runner.run(job: "lavoro", trigger: .manual))
            #expect(record.outcome == .success, "\(record.problems)")
            let restorer = try testRestorer(runner)
            let point = try #require(try await restorer.points(job: "lavoro").first)

            let tree = FileTree(items: try await restorer.contents(job: "lavoro", point: point.id))
            let documenti = f.source.path + "/Documenti"
            #expect(tree.nodes[try #require(tree.index(of: documenti))].fileCount == 3, "\(profile)")
            var selection = TreeSelection()
            selection.set(try #require(tree.index(of: documenti + "/[Anime] uno.txt")), true, in: tree)
            selection.set(try #require(tree.index(of: documenti + "/nota.txt")), true, in: tree)

            let target = f.tmp.url.appendingPathComponent("restore-\(profile.rawValue)")
            let result = try await restorer.restore(job: "lavoro", point: point.id, items: selection.items(in: tree),
                                                    paths: selection.coveringPaths(in: tree), to: target, isTest: false)
            guard case .restored = result else { Issue.record("\(profile): \(result)"); continue }
            let restored = target.appendingPathComponent(String(documenti.dropFirst()))
            #expect(try String(contentsOf: restored.appendingPathComponent("[Anime] uno.txt"), encoding: .utf8) == "uno", "\(profile)")
            #expect(try String(contentsOf: restored.appendingPathComponent("nota.txt"), encoding: .utf8) == "ciao", "\(profile)")
            #expect(!FileManager.default.fileExists(atPath: restored.appendingPathComponent("altro.txt").path), "\(profile)")
            // Not marked as a test restore unless asked.
            #expect(runner.stateStore.load()[job: "lavoro"].lastRestoreTest == nil, "\(profile)")
        }
    }

    @Test func archiveSelectionNeedsItsBundles() async throws {
        let f = JobRunnerTests.Fixture()
        let runner = try f.runner([f.job(.archivio)])
        _ = try #require(await runner.run(job: "lavoro", trigger: .manual))
        let restorer = Restorer(runner: runner)
        let items = try await restorer.contents(job: "lavoro", point: "archive")
        #expect(items.allSatisfy { $0.bundleId != nil })
        let sizes = try restorer.bundleSizes(job: "lavoro")
        #expect(Set(items.compactMap(\.bundleId)) == Set(sizes.keys))
        #expect(sizes.values.allSatisfy { $0 > 0 })
    }

    /// The archive is browsed and searched in its local manifests, with the destination gone;
    /// the other backups on that destination are one problem, not one per backup.
    @Test func archivesNeedNoDestinationAndAnUnreachableOneIsOneProblem() async throws {
        let f = JobRunnerTests.Fixture()
        var archive = f.job(.archivio)
        archive.name = "archive"
        var active = f.job(.attivo)
        active.name = "active"
        var critical = f.job(.critico)
        critical.name = "critical"
        let runner = try f.runner([archive, active, critical])
        _ = try #require(await runner.run(job: "archive", trigger: .manual))
        try FileManager.default.removeItem(at: f.disk)
        let restorer = Restorer(runner: runner)

        let point = try #require(try await restorer.points(job: "archive").first)
        #expect(try await restorer.contents(job: "archive", point: point.id).contains { $0.path.hasSuffix("/nota.txt") })
        #expect(try restorer.bundleSizes(job: "archive").isEmpty == false)
        await #expect(throws: (any Error).self) { try await restorer.points(job: "active") }

        let found = await restorer.find("nota", in: ["active", "archive", "critical"])
        #expect(found.versions.map(\.job) == ["archive"])
        #expect(found.problems.count == 1, "\(found.problems)")
        #expect(found.problems.first?.hasPrefix("disco not reachable, not searched: active, critical") == true)
    }

    @Test func refusesWhenTheMacHasNoRoom() async throws {
        let f = JobRunnerTests.Fixture()
        let runner = try f.runner([f.job(.attivo)])
        _ = try #require(await runner.run(job: "lavoro", trigger: .manual))
        let restorer = Restorer(runner: runner)
        let point = try #require(try await restorer.points(job: "lavoro").first)
        let huge = [BackupItem(path: f.source.path + "/Documenti/nota.txt", size: 1 << 60)]
        await #expect(throws: StorageError.self) {
            _ = try await restorer.restore(job: "lavoro", point: point.id, items: huge, paths: ["/"],
                                           to: f.tmp.url.appendingPathComponent("r"), isTest: false)
        }
    }
}
