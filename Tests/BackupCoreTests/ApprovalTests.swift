import Foundation
import Testing
@testable import BackupCore
@testable import BackupToolApp

/// The protected folder, with your own user in the place of root.
@Suite struct ApprovalTests {
    struct Fixture {
        let tmp = TempDir()
        let base: URL
        let disk: URL
        let protected: ProtectedFolder
        let paths: AppPaths

        init() throws {
            // Without links: the checks refuse them, and the temporary folder is behind one.
            base = URL(fileURLWithPath: try #require(realpath(tmp.url.path, nil).map { String(cString: $0) }), isDirectory: true)
            disk = tmp.sub("disk")
            protected = ProtectedFolder(url: base.appendingPathComponent("protected"), owner: getuid(), tools: [])
            paths = AppPaths(root: tmp.sub("app"), protected: protected)
            tmp.write("home/nota.txt", "ciao")
        }

        func config(schedule: Schedule = .daily(hour: 0)) throws -> Configuration {
            Configuration(ageRecipient: try #require(testIdentity).recipient,
                          destinations: [Destination(name: "disco", kind: .disk, path: disk.path)],
                          jobs: [Job(name: "lavoro", profile: .critico, sources: [tmp.url.appendingPathComponent("home").path],
                                     destination: "disco", schedule: schedule, retention: Retention(daily: 1, weekly: 0, monthly: 0))],
                          notifications: NotificationSettings(macOS: false, slack: false))
        }

        func approve() throws { try paths.install(paths.approvalRequest(), as: .none) }

        /// What an intruder does: the same backups, sent somewhere else.
        func tamper() throws {
            var changed = try config()
            changed.destinations[0].path = tmp.sub("elsewhere").path
            try changed.save(to: paths.config)
        }

        var nothingRan: Bool {
            RunHistory(url: paths.history).records(limit: 10).isEmpty
                && (try? FileManager.default.contentsOfDirectory(atPath: disk.path)) == []
                && ((try? FileManager.default.contentsOfDirectory(atPath: tmp.sub("elsewhere").path)) ?? []) == []
        }

        /// The command line of this build, on the folders of this test.
        func cli(_ arguments: String...) throws -> (status: Int32, error: String) {
            let process = Process(), err = Pipe()
            process.executableURL = Bundle(for: TempDir.self).bundleURL.deletingLastPathComponent().appendingPathComponent("backuptool")
            process.arguments = arguments
            process.environment = ["BACKUPTOOL_HOME": paths.root.path, "BACKUPTOOL_PROTECTED": protected.url.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = err
            let text = PipeCollector(err)
            try process.run()
            process.waitUntilExit()
            return (process.terminationStatus, text.text())
        }
    }

    @Test(arguments: [["run", "lavoro"], ["run-due"]])
    func noJobStartsWhenTheConfigIsNotTheApprovedOne(command: [String]) throws {
        let f = try Fixture()
        func start() throws -> (status: Int32, error: String) {
            command.count == 2 ? try f.cli(command[0], command[1]) : try f.cli(command[0])
        }
        // Never approved.
        try f.config().save(to: f.paths.config)
        var result = try start()
        #expect(result.status == 1 && result.error.contains("not the approved one"), "\(result.error)")
        #expect(f.nothingRan)
        // Slack and macOS count as on here, and this is the real command line: it must alert nobody.
        let notice = StateStore(url: f.paths.state).load().blocked
        #expect((notice != nil) == (command == ["run-due"]))
        #expect(notice?.slack != true && notice?.macOS != true)
        // Approved, then changed by someone else.
        try f.approve()
        try f.tamper()
        result = try start()
        #expect(result.status == 1 && result.error.contains("not the approved one"), "\(result.error)")
        #expect(f.nothingRan)
        // The approved one again: now it runs.
        try f.config().save(to: f.paths.config)
        result = try start()
        #expect(result.status == 0, "\(result.error)")
        #expect(RunHistory(url: f.paths.history).records(limit: 10).first?.job == "lavoro")
        #expect(try !FileManager.default.contentsOfDirectory(atPath: f.disk.path).isEmpty)
    }

    @MainActor @Test func theAppStartsNothingWhenTheConfigIsNotTheApprovedOne() async throws {
        let f = try Fixture()
        try f.config().save(to: f.paths.config)
        try f.approve()
        let job = try f.config().jobs[0]
        try f.tamper()
        let model = AppModel(paths: f.paths)
        #expect(model.config == nil)
        #expect(model.pendingApproval?.changes.contains("elsewhere") == true)
        model.runNow(job)
        #expect(model.progress.isEmpty)
        #expect(await model.saveJob(job, replacing: "lavoro") == ["configuration not loaded"])
        #expect(f.nothingRan)
        try f.config().save(to: f.paths.config)
        model.reload()
        #expect(model.jobs.map(\.name) == ["lavoro"] && model.pendingApproval == nil)
    }

    @Test func aChangeIsInUseOnlyWhenApproved() throws {
        let f = try Fixture()
        try f.config().save(to: f.paths.config)
        try f.approve()
        let before = try Data(contentsOf: f.paths.config)
        var changed = try f.config(schedule: .daily(hour: 5))
        #expect(throws: ApprovalCancelled.self) { try f.paths.put(changed) { _ in throw ApprovalCancelled() } }
        #expect(try Data(contentsOf: f.paths.config) == before)
        try f.paths.put(changed) { try f.paths.install($0, as: .none) }
        #expect(try Configuration.approved(f.paths) == changed)
        #expect(!FileManager.default.fileExists(atPath: f.paths.root.appendingPathComponent("config.pending.json").path))
        changed.jobs[0].sources = ["/System/Library"]
        #expect(throws: ConfigurationError.self) { try f.paths.put(changed) { _ in Issue.record("asked to approve an invalid configuration") } }
    }

    @Test func rootInstallsOnlyTheBytesThatWereShown() throws {
        let f = try Fixture()
        try f.config().save(to: f.paths.config)
        try f.approve()
        let approved = try Data(contentsOf: f.protected.config)
        let swapped = f.tmp.write("swapped.json", "{}")
        // The file changes between the question and the installation.
        #expect(throws: ProcessError.self) {
            try Administrator.none.run(AppPaths.installScript, [f.protected.url.path, "\(getuid())", "\(getgid())",
                                                                swapped.path, String(repeating: "0", count: 64)])
        }
        #expect(try Data(contentsOf: f.protected.config) == approved)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.protected.url.path).sorted() == ["Helpers", "approved-config.json"])
    }

    @Test func aReplacedProgramIsNeverInstalled() throws {
        let f = try Fixture()
        let app = f.tmp.sub("Copy of BackupTool.app/Contents/Helpers"), source = app.appendingPathComponent("restic")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: source)
        func install() throws {
            try Administrator.none.run(AppPaths.installScript, [f.protected.url.path, "\(getuid())", "\(getgid())", "", "",
                                                                "restic", source.path, "anchor apple"])
        }
        try install()
        let installed = f.protected.program(.restic)
        try f.protected.checkOwnership(of: installed)
        let good = try Data(contentsOf: installed)
        // A copy of the app whose program was replaced.
        try Data("#!/bin/sh\ntouch '\(f.base.path)/ran'\n".utf8).write(to: source)
        #expect(throws: ProcessError.self) { try install() }
        #expect(try Data(contentsOf: installed) == good)
        #expect(!FileManager.default.fileExists(atPath: f.base.appendingPathComponent("ran").path))
    }

    @Test func aLinkedFolderIsRefused() throws {
        let f = try Fixture()
        try f.config().save(to: f.paths.config)
        let elsewhere = f.tmp.sub("linked")
        try FileManager.default.createSymbolicLink(at: f.protected.url, withDestinationURL: elsewhere)
        #expect(throws: ProcessError.self) { try f.approve() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
        // The same for the folder of the programs.
        try FileManager.default.removeItem(at: f.protected.url)
        try FileManager.default.createDirectory(at: f.protected.url, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: f.protected.url.appendingPathComponent("Helpers"), withDestinationURL: elsewhere)
        #expect(throws: ProcessError.self) { try f.approve() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.protected.url.path) == ["Helpers"])
        #expect(!FileManager.default.fileExists(atPath: f.paths.root.appendingPathComponent("config.pending.json").path))
    }

    /// No password is asked here: the answers of osascript and sudo are given by hand.
    @Test func aCancelledApprovalSaysSo() throws {
        func dialog(_ error: String) -> ProcessResult { ProcessResult(status: 1, stdout: Data(), stderr: Data(error.utf8)) }
        #expect(throws: ApprovalCancelled.self) { try Administrator.checkDialog(dialog("0:90: execution error: User canceled. (-128)")) }
        #expect(throws: ProcessError.self) { try Administrator.checkDialog(dialog("restic is not the program of this app (1)")) }
        #expect(throws: ApprovalCancelled.self) { try Administrator.checkSudo(1) }
        #expect(throws: ApprovalCancelled.self) { try Administrator.checkSudo(-1) }
        #expect(throws: ProcessError.self) { try Administrator.checkSudo(3) }
        #expect("\(ApprovalCancelled())" == "authorization refused: nothing was changed")
        // Ctrl-C reaches both programs: this one goes on.
        #expect(try Administrator.runInTerminal(["/bin/sh", "-c", "kill -INT $PPID; kill -INT $$; sleep 5"]) == -1)
        #expect(try Administrator.runInTerminal(["/bin/sh", "-c", AppPaths.installScript, "x", "/private/var/empty/none", "x", "x", "", ""]) == 3)
    }

    @Test func anAgentCannotAskForThePassword() throws {
        #expect(throws: OpenedByAnAgent.self) { try Administrator.terminal.checkAPersonIsAsking(["CLAUDECODE": "1"]) }
        #expect(throws: OpenedByAnAgent.self) { try Administrator.dialog.checkAPersonIsAsking(["CLAUDECODE": "1"]) }
        #expect(throws: OpenedByAnAgent.self) { try Administrator.dialog.checkAPersonIsAsking(["CLAUDECODE": ""]) }
        try Administrator.terminal.checkAPersonIsAsking([:])
        // The command line shows the same words as before.
        #expect("\(OpenedByAnAgent())" == "approving is for a person, in the app or in Terminal, not for an agent")
    }

    /// What the approval screen says, by the type of the error and never by its text.
    @Test func theApprovalScreenSaysWhyNothingWasApproved() {
        #expect(ApprovalRefusal.explanation(for: OpenedByAnAgent()) == "This app was opened by an AI agent, so it "
            + "cannot ask for the administrator password. Quit it and open it again from the Finder.")
        #expect(ApprovalRefusal.explanation(for: ApprovalCancelled()) == "Approval cancelled. Nothing was changed.")
        // Words that look like the agent case, in another error, are not taken for it.
        #expect(ApprovalRefusal.explanation(for: ProgramError("approving is for a person, not for an agent"))
            == "approving is for a person, not for an agent. Nothing was changed.")
        #expect(ApprovalRefusal.explanation(for: ProgramError("restic is not the program of this app."))
            == "restic is not the program of this app. Nothing was changed.")
        do {
            try Administrator.dialog.checkAPersonIsAsking(["CLAUDECODE": "1"])
            Issue.record("an agent was let through")
        } catch {
            #expect(ApprovalRefusal.explanation(for: error).hasPrefix("This app was opened by an AI agent"))
        }
    }

    @Test func aFileThatOthersCanChangeIsNotTrusted() throws {
        let f = try Fixture()
        try f.config().save(to: f.paths.config)
        try f.approve()
        _ = try Configuration.approved(f.paths)
        let files = FileManager.default
        func refused(_ path: URL, _ mode: Int, normally: Int) throws {
            try files.setAttributes([.posixPermissions: mode], ofItemAtPath: path.path)
            #expect(throws: NotApproved.self) { try Configuration.approved(f.paths) }
            try files.setAttributes([.posixPermissions: normally], ofItemAtPath: path.path)
            _ = try Configuration.approved(f.paths)
        }
        try refused(f.protected.config, 0o664, normally: 0o644)
        try refused(f.protected.url, 0o777, normally: 0o755)
        try refused(f.base, 0o775, normally: 0o755)
        // A link in its place, and a folder that belongs to someone else.
        let moved = f.base.appendingPathComponent("moved.json")
        try files.moveItem(at: f.protected.config, to: moved)
        try files.createSymbolicLink(at: f.protected.config, withDestinationURL: moved)
        #expect(throws: NotApproved.self) { try Configuration.approved(f.paths) }
        let forRoot = ProtectedFolder(url: f.protected.url, owner: 0, tools: [])
        #expect(throws: ProgramError.self) { try forRoot.checkOwnership(of: moved) }
    }

    @Test func missingProgramsStopEverything() throws {
        let f = try Fixture()
        try f.config().save(to: f.paths.config)
        try f.approve()
        let strict = AppPaths(root: f.paths.root, protected: ProtectedFolder(url: f.protected.url, owner: getuid(), tools: HelperTool.allCases))
        #expect(throws: NotApproved.self) { try Configuration.approved(strict) }
        #expect(strict.programsRequest().programs == HelperTool.allCases)
    }

    @Test func theNoticeIsSentOnceForEachSituation() async throws {
        let f = try Fixture()
        var config = try f.config()
        config.notifications = NotificationSettings(macOS: true, slack: true)
        try config.save(to: f.paths.config)
        try f.approve()
        try f.tamper()
        let system = RecordingSystem(), slack = RecordingSender()
        func notify() async { await BlockedNotice.send(paths: f.paths, credentials: MemoryCredentialStore(), system: system, slack: slack) }
        slack.fail = true
        await notify()
        #expect(system.posts.count == 1 && slack.messages.isEmpty)
        #expect(StateStore(url: f.paths.state).load().notifications.lastError != nil)
        slack.fail = false
        await notify()
        await notify()
        #expect(system.posts.count == 1 && slack.messages.count == 1)
        #expect(slack.messages.first?.contains("elsewhere") == false)
        try config.save(to: f.paths.config)
        config.largeFileReportMiB = 7
        try config.save(to: f.paths.config)
        await notify()
        #expect(system.posts.count == 2 && slack.messages.count == 2)
    }

    /// Nothing is sent or read here: only which channels each data folder gets.
    @Test func onlyTheInstalledAppUsesTheRealSlackAndMacOSNotifications() throws {
        let f = try Fixture()
        #expect(f.paths.allowed(Keychain()) is MemoryCredentialStore)
        #expect(f.paths.allowed(AppleScriptNotifier()) == nil)
        #expect(f.paths.allowed(RecordingSystem()) is RecordingSystem)
        let installed = AppPaths.standard
        #expect(installed.isInstalled == (ProcessInfo.processInfo.environment["BACKUPTOOL_HOME"] == nil))
        if installed.isInstalled {
            #expect(installed.allowed(Keychain()) is Keychain)
            #expect(installed.allowed(AppleScriptNotifier()) is AppleScriptNotifier)
        }
    }

    /// The same configuration as another program writes it: other spaces, no defaults.
    private func rewritten(_ config: Configuration, _ change: (inout [String: Any]) -> Void = { _ in }) throws -> Data {
        var object = try #require(try JSONSerialization.jsonObject(with: config.encoded()) as? [String: Any])
        var jobs = try #require(object["jobs"] as? [[String: Any]])
        for index in jobs.indices {
            for key in ["excludes", "pauseOnBattery", "guardCounters", "exportContacts", "exportBirthdays", "largeFileExceptions"] {
                jobs[index][key] = nil
            }
        }
        object["jobs"] = jobs
        change(&object)
        return try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
    }

    @Test func onlyValuesThatDifferAreShown() throws {
        let f = try Fixture()
        let config = try f.config()
        let byHand = try rewritten(config)
        #expect(try byHand != config.encoded())
        #expect(try ConfigChanges.describe(from: byHand, to: config.encoded())
                == "Only the way the file is written changes: every value is the same.")

        var changed = config
        changed.jobs[0].schedule = .daily(hour: 5)
        changed.jobs[0].excludes = ["node_modules"]
        changed.destinations[0].path = "/elsewhere"
        #expect(try ConfigChanges.describe(from: byHand, to: changed.encoded()) == """
        - destinations[disco].path: "\(f.disk.path)"
        + destinations[disco].path: "/elsewhere"
        + jobs[lavoro].excludes: "node_modules"
        - jobs[lavoro].schedule.hour: 0
        + jobs[lavoro].schedule.hour: 5
        """)
        // The first approval shows everything.
        let all = try ConfigChanges.describe(from: nil, to: byHand).split(separator: "\n")
        #expect(all.count > 10 && all.allSatisfy { $0.hasPrefix("+ ") })
    }

    @Test func addedRemovedAndReorderedBackupsAreShown() throws {
        let f = try Fixture()
        var old = try f.config()
        var second = old.jobs[0]
        second.name = "secondo"
        old.jobs.append(second)
        var new = old
        new.jobs.reverse()
        #expect(try ConfigChanges.describe(from: old.encoded(), to: new.encoded())
                == "- jobs, order: lavoro, secondo\n+ jobs, order: secondo, lavoro")
        new = old
        new.jobs.removeLast()
        let removed = try ConfigChanges.describe(from: old.encoded(), to: new.encoded()).split(separator: "\n")
        #expect(!removed.isEmpty && removed.allSatisfy { $0.hasPrefix("- jobs[secondo].") })
        let added = try ConfigChanges.describe(from: new.encoded(), to: old.encoded()).split(separator: "\n")
        #expect(added.count == removed.count && added.allSatisfy { $0.hasPrefix("+ jobs[secondo].") })
    }

    @Test func keysThatTheAppIgnoresAreShown() throws {
        let f = try Fixture()
        let config = try f.config()
        let plain = try rewritten(config)
        let extra = try rewritten(config) { object in
            object["note"] = "x\u{202E}y\u{1B}[8m"
            var jobs = object["jobs"] as! [[String: Any]]
            jobs[0]["exlcudes"] = ["~/Private"]
            object["jobs"] = jobs
        }
        let lines = """
        jobs[lavoro].exlcudes: ["~/Private"]   (a key this version ignores)
        note: "x\\u{202e}y
        """.split(separator: "\n")
        let shown = try ConfigChanges.describe(from: plain, to: extra).split(separator: "\n")
        #expect(shown.count == 2 && shown[0] == "+ \(lines[0])" && shown[1].hasPrefix("+ \(lines[1])"))
        #expect(!shown[1].contains("\u{1B}"))
        // Already approved, it is still there to be read; taken away, it says so.
        #expect(try ConfigChanges.describe(from: extra, to: extra + Data(" ".utf8)).split(separator: "\n").allSatisfy { $0.hasPrefix("  ") })
        #expect(try ConfigChanges.describe(from: extra, to: plain).split(separator: "\n").allSatisfy { $0.hasPrefix("- ") })
        let twice = Data(String(decoding: plain, as: UTF8.self).replacingOccurrences(of: "\"hour\":0", with: "\"hour\":0,\"hour\" : 9").utf8)
        #expect(try ConfigChanges.describe(from: plain, to: twice).contains("written twice"))
        #expect(try !ConfigChanges.describe(from: nil, to: plain).contains("written twice"))
    }

    @Test func aFileWrittenAnotherWayStillNeedsApproval() throws {
        let f = try Fixture()
        try f.config().save(to: f.paths.config)
        try f.approve()
        let data = try rewritten(f.config())
        try data.write(to: f.paths.config)
        #expect(throws: NotApproved.self) { try Configuration.approved(f.paths) }
        let request = try f.paths.approvalRequest()
        #expect(request.config == data && request.changes.hasPrefix("Only the way"))
        try f.paths.install(request, as: .none)
        #expect(try Data(contentsOf: f.protected.config) == data)   // the exact bytes
    }

    @Test func theListOfProgramsIsRead() {
        let hash = String(repeating: "0a", count: 20)
        #expect(HelperTool.parse("restic \(hash)\nage zz\n\n") == ["restic": hash])
        #expect(HelperTool.restic.requirement(leaf: nil, hash: hash).hasSuffix("cdhash H\"\(hash)\""))
    }
}
