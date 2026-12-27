import Foundation
import Testing
@testable import BackupCore

let utc: Calendar = {
    var calendar = Calendar(identifier: .iso8601)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}()

func day(_ text: String) -> Date { ISO8601DateFormatter().date(from: text + "T12:00:00Z")! }

@Suite struct RetentionTests {
    @Test func keepsNewestPerDayWeekAndMonth() {
        // 60 daily runs, newest first after sorting.
        let dates = (0..<60).map { Calendar(identifier: .iso8601).date(byAdding: .day, value: -$0, to: day("2026-11-06"))! }
        let (keep, drop) = RetentionPolicy.keep(dates, date: { $0 }, retention: Retention(daily: 7, weekly: 4, monthly: 3),
                                                calendar: utc)
        #expect(keep.count + drop.count == 60)
        // The 7 most recent days are all kept.
        for offset in 0..<7 { #expect(keep.contains(dates[offset])) }
        // Never more than 7 + 4 + 3.
        #expect(keep.count <= 14)
        #expect(keep.contains(dates[0]))
    }

    @Test func alwaysKeepsTheNewest() {
        let (keep, _) = RetentionPolicy.keep([day("2026-01-01")], date: { $0 },
                                             retention: Retention(daily: 0, weekly: 0, monthly: 0), calendar: utc)
        #expect(keep.count == 1)
    }

    @Test func resticFlagsSkipZeros() {
        #expect(RetentionPolicy.resticFlags(Retention(daily: 7, weekly: 0, monthly: 3))
                == ["--keep-daily", "7", "--keep-monthly", "3"])
    }
}

@Suite struct GuardTests {
    @Test func anyDropTrips() {
        var state = JobState()
        state.counters = ["mailMessages:/m": 100]
        let verdict = ShrinkGuard.evaluate(current: ["mailMessages:/m": 99], state: state, now: day("2026-11-06"))
        guard case .tripped(let trip, let isNew) = verdict else { Issue.record("expected trip"); return }
        #expect(isNew)
        #expect(trip.previous == 100 && trip.current == 99)
    }

    @Test func growthUpdatesBaseline() {
        var state = JobState()
        state.counters = ["contacts": 10]
        #expect(ShrinkGuard.evaluate(current: ["contacts": 12], state: state) == .ok(counters: ["contacts": 12]))
    }

    @Test func tripPersistsUntilAcknowledged() {
        var state = JobState()
        state.counters = ["contacts": 10]
        state.guardTrip = GuardTrip(counter: "contacts", previous: 10, current: 2, at: day("2026-11-01"))
        let verdict = ShrinkGuard.evaluate(current: ["contacts": 10], state: state)
        guard case .tripped(_, let isNew) = verdict else { Issue.record("expected trip"); return }
        #expect(!isNew)
    }

    @Test func countsMailMessages() {
        let tmp = TempDir()
        tmp.write("V10/INBOX.mbox/Messages/1.emlx", "a")
        tmp.write("V10/INBOX.mbox/Messages/2.partial.emlx", "b")
        tmp.write("V10/INBOX.mbox/Info.plist", "c")
        #expect(Counters.mailMessages(under: tmp.url.path) == 2)
    }
}

@Suite struct ChangeGuardTests {
    func print(_ count: Int) -> ChangeGuard.Fingerprint {
        Dictionary(uniqueKeysWithValues: (0..<count).map { ("/d/\($0).txt", [Int64(10), Int64(1_000)]) })
    }

    @Test func noBaselineOrSmallJobNeverTrips() {
        #expect(ChangeGuard.evaluate(baseline: nil, current: print(40), percent: 30) == nil)
        #expect(ChangeGuard.evaluate(baseline: print(19), current: [:], percent: 30) == nil)
    }

    @Test func modifiedAndRenamedFilesCountAsChanged() {
        let baseline = print(40)
        var current = baseline
        for i in 0..<6 { current["/d/\(i).txt"] = [Int64(99), Int64(2_000)] }      // encrypted in place
        for i in 6..<12 { current["/d/\(i).txt.locked"] = current.removeValue(forKey: "/d/\(i).txt") }  // renamed
        // 12 of 40 = 30%: not above the threshold.
        #expect(ChangeGuard.evaluate(baseline: baseline, current: current, percent: 30) == nil)
        current["/d/12.txt"] = nil
        let trip = ChangeGuard.evaluate(baseline: baseline, current: current, percent: 30, now: day("2026-11-07"))
        #expect(trip == GuardTrip(counter: "changedFiles", previous: 40, current: 13, at: day("2026-11-07"), kind: .changes))
        #expect(trip?.description.hasPrefix("13 of 40 files") == true)
    }

    @Test func zeroPercentTurnsItOff() {
        #expect(ChangeGuard.evaluate(baseline: print(40), current: [:], percent: 0) == nil)
    }

    @Test func tripsWrittenBeforeTheChangeGuardAreShrinks() throws {
        let json = #"{"counter":"contacts","previous":10,"current":2,"at":"2026-11-01T00:00:00Z"}"#
        let trip = try JSONDecoder.backup.decode(GuardTrip.self, from: Data(json.utf8))
        #expect(!trip.isChanges)
        #expect(trip.description == "contacts dropped from 10 to 2")
    }

    @Test func percentIsValidated() {
        var config = ConfigurationTests().valid()
        config.jobs[0].changeGuardPercent = 101
        config.jobs.append(Job(name: "video", profile: .archivio, sources: ["/Volumes/Video"], destination: "s3",
                               schedule: .daily(hour: 3), changeGuardPercent: 30))
        #expect {
            try config.validate()
        } throws: { error in
            let problems = (error as? ConfigurationError)?.problems ?? []
            return problems.contains { $0.contains("between 0") } && problems.contains { $0.contains("never deletes") }
        }
    }
}

@Suite struct LargeFileTests {
    func entry(_ path: String, mib: Int64) -> FileEntry {
        FileEntry(path: path, size: mib * 1_048_576, modified: day("2026-11-07"))
    }

    @Test func overTheLimitUnlessAllowed() {
        let home = NSHomeDirectory()
        let job = Job(name: "progetti", profile: .attivo, sources: ["~/p"], destination: "d", schedule: .daily(hour: 4),
                      maxFileMiB: 50, largeFileExceptions: ["~/p/keep.db"])
        let files = [entry("\(home)/p/model.gguf", mib: 51), entry("\(home)/p/keep.db", mib: 80),
                     entry("\(home)/p/small.txt", mib: 50)]
        #expect(LargeFiles.oversized(files, job: job).map(\.path) == ["\(home)/p/model.gguf"])
        var unlimited = job
        unlimited.maxFileMiB = nil
        #expect(LargeFiles.oversized(files, job: unlimited).isEmpty)
    }

    @Test func listLeavesOutVideosAndMail() {
        let files = [entry("/Users/m/Documents/scan.pdf", mib: 60), entry("/Users/m/Desktop/trip.MOV", mib: 900),
                     entry("/Users/m/Library/Mail/V10/x.emlx", mib: 70), entry("/Users/m/notes.txt", mib: 1)]
        #expect(LargeFiles.report(files, threshold: 50 * 1_048_576).map(\.path) == ["/Users/m/Documents/scan.pdf"])
        #expect(LargeFiles.report(files, threshold: 0).isEmpty)
    }

    @Test func excludeLinesMatchOnlyThatPath() {
        #expect(LargeFiles.resticExcludeLine("/p/model[1]*.gguf") == "/p/model\\[1\\]\\*.gguf")
        #expect(LargeFiles.resticExcludeLine("/p/$HOME.bin") == "/p/$$HOME.bin")
        #expect(LargeFiles.fingerprint(["/a", "/b"]) == LargeFiles.fingerprint(["/b", "/a"]))
    }

    @Test func markedFoldersAreSkipped() {
        let tmp = TempDir()
        tmp.write("keep/a.txt", "a")
        tmp.write("skip/.nobackup", "")
        tmp.write("skip/b.txt", "b")
        tmp.write("cache/CACHEDIR.TAG", "Signature: 8a477f597d28d172789f06886806bc55\n# a cache")
        tmp.write("cache/c.bin", "c")
        tmp.write("fake/CACHEDIR.TAG", "not a real tag")
        tmp.write("fake/d.txt", "d")
        let names = FileScanner.scan(sources: [tmp.url.path], excludes: []).files.map { ($0.path as NSString).lastPathComponent }
        #expect(Set(names) == ["a.txt", "CACHEDIR.TAG", "d.txt"])
    }
}

@Suite struct SchedulerTests {
    let daily = Job(name: "doc", profile: .attivo, sources: ["/tmp"], destination: "d",
                    schedule: .daily(hour: 3))

    @Test func dueWhenMissedWhileAsleep() {
        var state = JobState()
        state.lastSuccess = ISO8601DateFormatter().date(from: "2026-11-05T03:05:00Z")!
        let now = ISO8601DateFormatter().date(from: "2026-11-06T09:00:00Z")!
        #expect(Scheduler.isDue(daily, state: state, now: now, calendar: utc))
    }

    @Test func notDueTwiceTheSameDay() {
        var state = JobState()
        state.lastSuccess = ISO8601DateFormatter().date(from: "2026-11-06T03:10:00Z")!
        let now = ISO8601DateFormatter().date(from: "2026-11-06T09:00:00Z")!
        #expect(!Scheduler.isDue(daily, state: state, now: now, calendar: utc))
    }

    @Test func failedRunWaitsBeforeRetrying() {
        var state = JobState()
        state.lastAttempt = ISO8601DateFormatter().date(from: "2026-11-06T08:30:00Z")!
        state.lastOutcome = .failure
        let now = ISO8601DateFormatter().date(from: "2026-11-06T09:00:00Z")!
        #expect(!Scheduler.isDue(daily, state: state, now: now, calendar: utc))
        #expect(Scheduler.isDue(daily, state: state, now: now.addingTimeInterval(3600), calendar: utc))
    }

    @Test func manualNeverDue() {
        var job = daily
        job.schedule = Schedule(kind: .manual)
        #expect(!Scheduler.isDue(job, state: JobState()))
    }

    @Test func launchdStartsOnlyTheBackups() {
        #expect(LaunchAgent.acceptsFromLaunchd(["run-due"]))
        #expect(LaunchAgent.acceptsFromLaunchd(["run", "posta"]))
        for refused in [[], ["run"], ["run-due", "x"], ["run", "posta", "--path", "/"], ["scan", "posta"],
                        ["large", "posta"], ["large"], ["restore", "posta", "latest", "/tmp/x"], ["search", "a"],
                        ["find", "video", "a"], ["kit", "sync"], ["keys", "recovery"], ["agent", "install"]] {
            #expect(!LaunchAgent.acceptsFromLaunchd(refused), "\(refused)")
        }
    }

    @Test func launchAgentPlistIsValid() throws {
        let data = try LaunchAgent.plist(executable: "/usr/local/bin/backuptool", logs: URL(fileURLWithPath: "/tmp"))
        let dict = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        #expect(dict?["ProgramArguments"] as? [String] == ["/usr/local/bin/backuptool", "run-due"])
        #expect(dict?["StartInterval"] as? Int == 900)
    }
}

@Suite struct ConfigurationTests {
    static let recipient = "age1ql3z7hjy54pw3hyww5ayyfg7zqgvc7w3j2elw8zmrj2kg5sfn9aqmcac8p"

    func valid() -> Configuration {
        Configuration(ageRecipient: Self.recipient,
                      destinations: [Destination(name: "s3", kind: .s3, bucket: "backup-tool-restic",
                                                 region: "eu-central-1", credentialProcess: ["aws_signing_helper", "credential-process"])],
                      jobs: [Job(name: "documenti", profile: .attivo, sources: ["~/.claude"], destination: "s3",
                                 schedule: .daily(hour: 3))])
    }

    @Test func acceptsValidConfiguration() throws {
        try valid().validate()
    }

    @Test func reportsEveryProblemAtOnce() {
        var config = valid()
        config.ageRecipient = "nope"
        config.jobs.append(Job(name: "Bad Name", profile: .archivio, sources: ["/System/Library"], destination: "missing",
                               schedule: .daily(hour: 25), retention: Retention(daily: 1, weekly: 0, monthly: 0)))
        #expect {
            try config.validate()
        } throws: { error in
            let problems = (error as? ConfigurationError)?.problems ?? []
            return problems.count >= 4
                && problems.contains { $0.contains("ageRecipient") }
                && problems.contains { $0.contains("system folder") }
                && problems.contains { $0.contains("unknown destination") }
        }
    }

    @Test func roundTripsThroughJSON() throws {
        let tmp = TempDir()
        let url = tmp.url.appendingPathComponent("config.json")
        try valid().save(to: url)
        #expect(try Configuration.load(from: url) == valid())
    }

    @Test func optionalJobFieldsMayBeOmitted() throws {
        let json = """
        {"version":1,"ageRecipient":"\(Self.recipient)","notifications":{"macOS":true,"slack":false,"digestWeekday":2,"staleAfterDays":2},
         "destinations":[{"name":"disk","kind":"disk","path":"/Volumes/Backup"}],
         "jobs":[{"name":"x","profile":"critico","sources":["~/Documents"],"destination":"disk","schedule":{"kind":"daily","hour":2}}]}
        """
        let config = try JSONDecoder.backup.decode(Configuration.self, from: Data(json.utf8))
        try config.validate()
        #expect(config.jobs[0].pauseOnBattery)
        #expect(config.jobs[0].effectiveRetention == .criticoDefault)
    }

    @Test func verifyLimitAndRecoveryKitAreValidated() {
        var config = valid()
        config.verifyMonthlyGiB = 95
        config.recoveryKit = "nowhere"
        #expect {
            try config.validate()
        } throws: { error in
            let problems = (error as? ConfigurationError)?.problems ?? []
            return problems.contains { $0.contains("verifyMonthlyGiB") } && problems.contains { $0.contains("recoveryKit") }
        }
        #expect(valid().effectiveVerifyMonthlyGiB == 20)
    }

    @Test func monthlyDownloadLimitIsSplitAndNeverExceeded() {
        let gib: Int64 = 1_073_741_824
        #expect(JobRunner.downloadCap(budget: 20 * gib, used: 0, meteredJobsLeft: 2) == 10 * gib)
        #expect(JobRunner.downloadCap(budget: 20 * gib, used: 18 * gib, meteredJobsLeft: 1) == 2 * gib)
        #expect(JobRunner.downloadCap(budget: 20 * gib, used: 20 * gib, meteredJobsLeft: 1) == nil)
        #expect(JobRunner.downloadCap(budget: 20 * gib, used: 21 * gib, meteredJobsLeft: 3) == nil)
        #expect(JobRunner.monthKey(day("2026-11-30")) == "2026-11")
    }

    @Test func appEditsKeepTheFileValidAndProtectStoredBackups() throws {
        var config = valid()
        let progetti = Job(name: "progetti", profile: .attivo, sources: ["~/Projects"],
                           excludes: Job.regenerableFolders, destination: "s3", schedule: .daily(hour: 4))
        config = try ConfigEditing.saving(progetti, replacing: nil, in: config)
        #expect(throws: ConfigurationError.self) { try ConfigEditing.saving(progetti, replacing: nil, in: config) }

        var edited = progetti
        edited.schedule = .daily(hour: 5)
        edited.maxFileMiB = 50
        config = try ConfigEditing.saving(edited, replacing: "progetti", in: config)
        #expect(config.job(named: "progetti") == edited)

        // The title changes freely; the name, where the backups are stored, stays.
        var titled = edited
        titled.title = "I miei progetti"
        config = try ConfigEditing.saving(titled, replacing: "progetti", in: config)
        let saved = try #require(config.job(named: "progetti"))
        #expect(saved.displayName == "I miei progetti" && saved.name == "progetti")
        for bad in ["", " padded", "two\nlines", String(repeating: "x", count: 61)] {
            var invalid = titled
            invalid.title = bad
            #expect(throws: ConfigurationError.self) { try ConfigEditing.saving(invalid, replacing: "progetti", in: config) }
        }
        config = try ConfigEditing.saving(edited, replacing: "progetti", in: config)
        #expect(config.job(named: "progetti")?.displayName == "progetti")

        var renamed = edited
        renamed.name = "codice"
        renamed.profile = .critico
        #expect(throws: ConfigurationError.self) { try ConfigEditing.saving(renamed, replacing: "progetti", in: config) }
        var broken = edited
        broken.sources = ["/System/Library"]
        #expect(throws: ConfigurationError.self) { try ConfigEditing.saving(broken, replacing: "progetti", in: config) }
        #expect(config.job(named: "progetti") == edited)   // left as it was

        config = ConfigEditing.removing(job: "progetti", from: config)
        #expect(config.job(named: "progetti") == nil)
        #expect(ConfigEditing.displayPath(URL(fileURLWithPath: NSHomeDirectory() + "/Documents")) == "~/Documents")
        #expect(ConfigEditing.displayPath(URL(fileURLWithPath: "/Volumes/VIDEO")) == "/Volumes/VIDEO")
    }

    @Test func eachTypeFindsItsOwnBucket() {
        let config = Configuration.example(ageRecipient: Self.recipient)
        #expect(config.preferredDestination(for: .archivio)?.name == "s3-archivio")
        #expect(config.preferredDestination(for: .critico)?.name == "s3-critico")
        #expect(config.preferredDestination(for: .attivo)?.name == "s3-attivo")
        #expect(Destination(name: "disco", kind: .disk, path: "/Volumes/X").intendedProfile == nil)
    }

    /// No account in the code: `config init` takes it from infra/.env.local, or writes
    /// placeholders to replace.
    @Test func exampleTakesTheAccountFromTheEnvironment() {
        #expect(RolesAnywhere.fromEnvironment([:]) == nil)
        #expect(RolesAnywhere.fromEnvironment(["TF_VAR_account_id": "111122223333"]) == nil)
        let account = RolesAnywhere.fromEnvironment([
            "TF_VAR_account_id": "111122223333", "BACKUP_TOOL_TRUST_ANCHOR_ARN": "anchor",
            "BACKUP_TOOL_PROFILE_ARN": "profile", "BACKUP_TOOL_ROLE_ARN": "role",
        ])
        let config = Configuration.example(ageRecipient: Self.recipient, rolesAnywhere: account!)
        let archive = config.preferredDestination(for: .archivio)
        #expect(archive?.bucket == "backup-tool-archive-111122223333")
        #expect(archive?.credentialProcess?.contains("anchor") == true)
        #expect(Configuration.example(ageRecipient: Self.recipient).destinations.allSatisfy {
            $0.bucket?.hasSuffix("-000000000000") == true
        })
    }

    @Test func rejectsKeyEscapes() {
        #expect(throws: StorageError.self) { try validateKey("archive/../../etc/passwd") }
        #expect(throws: StorageError.self) { try validateKey("/abs") }
        #expect(throws: Never.self) { try validateKey("archive/job/bundles/1.tar.age") }
    }
}

@Suite struct ICSTests {
    @Test func writesYearlyAllDayEvents() {
        let text = ICSWriter.write([ICSWriter.Event(uid: "1", title: "Compleanno di Alice, amica", date: day("2026-03-14"),
                                                    yearly: true)])
        #expect(text.contains("DTSTART;VALUE=DATE:20260314"))
        #expect(text.contains("RRULE:FREQ=YEARLY"))
        #expect(text.contains("SUMMARY:Compleanno di Alice\\, amica"))
        #expect(text.hasSuffix("END:VCALENDAR\r\n"))
    }
}

@Suite struct FolderExclusionTests {
    let drive = "~/Drive/Dev_Projects"
    let excludes = ["node_modules", "~/Drive/Dev_Projects/ISO Images", "~/Drive/Dev_Projects/Training",
                    "~/Drive/Old Docs/Archive"]

    @Test func showsWhatIsLeftOutOfEachSource() {
        #expect(ConfigEditing.exclusions(in: drive, excludes: excludes) == ["ISO Images", "Training"])
        // A folder whose name starts the same is a different folder.
        #expect(ConfigEditing.exclusions(in: "~/Drive/Dev_Proj", excludes: excludes).isEmpty)
        #expect(ConfigEditing.strayExclusions(excludes, sources: [drive]) == ["~/Drive/Old Docs/Archive"])
    }

    @Test func anExclusionWhoseFolderWasMovedIsStray() {
        let tmp = TempDir()
        let source = tmp.sub("Old Docs")
        tmp.write("Car/a.pdf", "x", in: source)
        let excludes = [source.path + "/Car", source.path + "/Archive", "/Volumes/not-connected-\(UUID())/Film/Old"]
        let sources = [source.path, (excludes[2] as NSString).deletingLastPathComponent]
        // Moved away: gone from a source that is there. The disk that is not connected keeps its own.
        #expect(ConfigEditing.strayExclusions(excludes, sources: sources) == [source.path + "/Archive"])
    }

    @Test func untickingAndTickingAFolder() {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let iso = home.appendingPathComponent("Drive/Dev_Projects/ISO Images")
        let inside = iso.appendingPathComponent("Ubuntu")
        #expect(ConfigEditing.isExcluded(iso, excludes: excludes))
        #expect(ConfigEditing.isExcluded(inside, excludes: excludes))

        let ticked = ConfigEditing.setExcluded(iso, false, in: excludes)
        #expect(!ConfigEditing.isExcluded(iso, excludes: ticked))
        #expect(ticked.contains("node_modules") && ticked.count == 3)

        let projects = home.appendingPathComponent("Drive/Dev_Projects/Projects")
        let unticked = ConfigEditing.setExcluded(projects, true, in: ticked)
        #expect(unticked.last == "~/Drive/Dev_Projects/Projects")
        // Written like the sources, so the scanner reads it the same way.
        #expect(FileScanner.isExcluded(projects.path, patterns: FileScanner.patterns(unticked)))
    }

    @Test func folderNamesWithGlobCharactersAreLeftOutLiterally() {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let anime = home.appendingPathComponent("SerieTV/[Anime - ITA] Gundam*")
        let excludes = ConfigEditing.setExcluded(anime, true, in: [])
        #expect(excludes == ["~/SerieTV/\\[Anime - ITA\\] Gundam\\*"])
        #expect(ConfigEditing.isExcluded(anime, excludes: excludes))
        #expect(ConfigEditing.exclusions(in: "~/SerieTV", excludes: excludes) == ["[Anime - ITA] Gundam*"])
        let patterns = FileScanner.patterns(excludes)
        #expect(FileScanner.isExcluded(anime.path, patterns: patterns))
        // Not a pattern any more: a sibling it would have matched as a glob stays in.
        #expect(!FileScanner.isExcluded(home.appendingPathComponent("SerieTV/A Gundam X").path, patterns: patterns))
        #expect(ConfigEditing.setExcluded(anime, false, in: excludes).isEmpty)
    }
}

@Suite struct SecretTerminalTests {
    @Test func secretsAreShownOnlyToAPersonAtATerminal() {
        #expect(SecretTerminal.refusal(outputIsTerminal: true, environment: [:]) == nil)
        #expect(SecretTerminal.refusal(outputIsTerminal: false, environment: [:]) != nil)
        #expect(SecretTerminal.refusal(outputIsTerminal: true, environment: ["CLAUDECODE": "1"]) != nil)
    }
}

@Suite struct TrustedProgramTests {
    @Test func aProgramMustCarryTheExpectedSignature() throws {
        let tar = URL(fileURLWithPath: "/usr/bin/tar")
        try TrustedProgram.checkSignature(of: tar, requirement: "anchor apple")
        let hash = try #require(TrustedProgram.codeHash(of: tar))
        #expect(throws: ProgramError.self) {
            try TrustedProgram.checkSignature(of: tar, requirement: HelperTool.restic.requirement(leaf: String(repeating: "ab", count: 20), hash: hash))
        }
        #expect(throws: ProgramError.self) {
            try TrustedProgram.checkSignature(of: tar, requirement: HelperTool.signingHelper.requirement(leaf: nil, hash: hash))
        }
        let tmp = TempDir()
        let script = tmp.write("restic", "#!/bin/sh\necho fake\n")
        #expect(throws: ProgramError.self) { try TrustedProgram.checkSignature(of: script, requirement: nil) }
    }

    @Test func aChangedProgramIsRefused() throws {
        let tmp = TempDir(), copy = tmp.url.appendingPathComponent("tar")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: copy)
        try TrustedProgram.checkSignature(of: copy, requirement: "anchor apple")
        let file = try FileHandle(forUpdating: copy)
        let size = try file.seekToEnd()
        // In several places: the file holds one program per architecture, with gaps between.
        for part in 1..<16 {
            try file.seek(toOffset: size / 16 * UInt64(part))
            try file.write(contentsOf: Data(repeating: 0x41, count: 64))
        }
        try file.close()
        #expect(throws: ProgramError.self) { try TrustedProgram.checkSignature(of: copy, requirement: "anchor apple") }
    }

    @Test func programsDoNotInheritTheEnvironment() throws {
        setenv("RESTIC_PASSWORD_COMMAND_PROBE", "x", 1)
        defer { unsetenv("RESTIC_PASSWORD_COMMAND_PROBE") }
        let env = ProcessRunner.environment(["EXTRA": "1"])
        #expect(env["RESTIC_PASSWORD_COMMAND_PROBE"] == nil)
        #expect(env["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin")
        #expect(env["EXTRA"] == "1")
        #expect(env["HOME"] == UserAccount.home)
    }

    /// config.json chooses the arguments of the AWS helper, never another program.
    @Test func credentialProcessNamesOnlyTheHelper() {
        let allowed = CredentialProcessProvider.isAllowed
        #expect(allowed(["aws_signing_helper", "credential-process", "--region", "eu-central-1"]))
        #expect(allowed(["/Users/x/bin/aws_signing_helper", "credential-process"]))
        #expect(allowed(["environment"]))
        for other in [[], [""], ["/bin/sh", "credential-process"], ["aws_signing_helper"], ["aws_signing_helper", "serve"],
                      ["environment", "x"]] {
            #expect(!allowed(other), "\(other)")
        }
    }

    @Test func tildeIsTheHomeOfTheAccount() {
        #expect(expandTilde("~/Documents") == UserAccount.home + "/Documents")
        #expect(expandTilde("~") == UserAccount.home)
        #expect(expandTilde("/a/~/b") == "/a/~/b")
    }
}
