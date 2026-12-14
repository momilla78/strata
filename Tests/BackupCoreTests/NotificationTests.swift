import Foundation
import Testing
@testable import BackupCore

final class RecordingSender: MessageSender, @unchecked Sendable {
    var messages: [String] = []
    var fail = false
    func send(_ text: String) async throws {
        if fail { throw NotifyError(message: "Slack answered HTTP 500") }
        messages.append(text)
    }
}

final class RecordingSystem: SystemNotifier, @unchecked Sendable {
    var posts: [(String, String)] = []
    func post(title: String, body: String) { posts.append((title, body)) }
}

@Suite struct NotificationTests {
    func config(slack: Bool = true) -> Configuration {
        Configuration(ageRecipient: ConfigurationTests.recipient,
                      destinations: [Destination(name: "d", kind: .disk, path: "/tmp")],
                      jobs: [Job(name: "posta", profile: .attivo, sources: ["/Users/m/Library/Mail"], destination: "d",
                                 schedule: .daily(hour: 3))],
                      notifications: NotificationSettings(macOS: true, slack: slack, digestWeekday: 2, staleAfterDays: 2))
    }

    @Test func failureIsSentOnceThenRemindedAfterAWeek() async {
        let tmp = TempDir()
        let store = StateStore(url: tmp.url.appendingPathComponent("state.json"))
        try? store.update {
            $0[job: "posta"].lastOutcome = .failure
            $0[job: "posta"].lastAttempt = day("2026-11-06")
            $0[job: "posta"].lastSuccess = day("2026-11-05")
            $0.notifications.lastDigest = day("2026-11-06")
        }
        let slack = RecordingSender()
        let dispatcher = NotificationDispatcher(config: config(), stateStore: store, slack: slack, system: RecordingSystem())
        await dispatcher.dispatch(now: day("2026-11-06"))
        await dispatcher.dispatch(now: day("2026-11-06").addingTimeInterval(3600))
        #expect(slack.messages.count == 1)
        #expect(slack.messages[0].contains("posta"))
        await dispatcher.dispatch(now: day("2026-11-14"))
        #expect(slack.messages.filter { $0.contains("failed") }.count == 2)
    }

    @Test func testRestoreIsDueNinetyDaysAfterFirstBackupNotBefore() {
        var state = AppState()
        state[job: "posta"].firstSuccess = day("2026-11-01")
        state[job: "posta"].lastSuccess = day("2026-11-06")
        func due(_ now: String) -> Bool {
            NotificationPlanner.plan(config: config(), state: state, now: day(now), calendar: utc)
                .alerts.contains { $0.kind == .restoreTest }
        }
        #expect(!due("2026-11-06"))
        #expect(due("2027-02-01"))
        state[job: "posta"].lastRestoreTest = day("2027-01-15")
        #expect(!due("2027-02-01"))
    }

    @Test func messagesNeverContainPaths() {
        var state = AppState()
        state[job: "posta"].lastOutcome = .failure
        state[job: "posta"].lastAttempt = day("2026-11-01")
        state[job: "posta"].guardTrip = GuardTrip(counter: "mailMessages:/Users/m/Library/Mail", previous: 10, current: 1,
                                                  at: day("2026-11-01"))
        let plan = NotificationPlanner.plan(config: config(), state: state, now: day("2026-11-06"), calendar: utc)
        let all = (plan.alerts + [plan.digest].compactMap { $0 }).map(\.text).joined()
        #expect(!all.contains("/Users"))
        #expect(!all.contains("10"))
        #expect(plan.alerts.contains { $0.kind == .guardTripped })
    }

    @Test func massChangeAlertNamesRansomwareWithoutCounts() {
        var state = AppState()
        state[job: "posta"].lastSuccess = day("2026-11-06")
        state[job: "posta"].lastRestoreTest = day("2026-11-06")
        state[job: "posta"].guardTrip = GuardTrip(counter: "changedFiles", previous: 400, current: 390,
                                                  at: day("2026-11-06"), kind: .changes)
        let plan = NotificationPlanner.plan(config: config(), state: state, now: day("2026-11-06"), calendar: utc)
        let alert = plan.alerts.first { $0.kind == .guardTripped }
        #expect(alert?.text.contains("ransomware") == true)
        #expect(alert?.text.contains("390") == false)
    }

    @Test func failedSendIsRecordedAndRetried() async {
        let tmp = TempDir()
        let store = StateStore(url: tmp.url.appendingPathComponent("state.json"))
        try? store.update {
            $0[job: "posta"].lastOutcome = .failure
            $0[job: "posta"].lastAttempt = day("2026-11-06")
            $0.notifications.lastDigest = day("2026-11-06")
        }
        let slack = RecordingSender()
        slack.fail = true
        let dispatcher = NotificationDispatcher(config: config(), stateStore: store, slack: slack, system: nil)
        await dispatcher.dispatch(now: day("2026-11-06"))
        #expect(store.load().notifications.lastError == "Slack answered HTTP 500")
        slack.fail = false
        await dispatcher.dispatch(now: day("2026-11-06").addingTimeInterval(60))
        #expect(slack.messages.count == 1)
        #expect(store.load().notifications.lastError == nil)
    }

    @Test func digestOnChosenWeekdayOrAfterAWeek() {
        // 2026-11-09 is a Monday (weekday 2).
        #expect(NotificationPlanner.digestDue(last: day("2026-11-02"), now: day("2026-11-09"), weekday: 2, calendar: utc))
        #expect(!NotificationPlanner.digestDue(last: day("2026-11-09"), now: day("2026-11-09"), weekday: 2, calendar: utc))
        #expect(!NotificationPlanner.digestDue(last: day("2026-11-09"), now: day("2026-11-12"), weekday: 2, calendar: utc))
        #expect(NotificationPlanner.digestDue(last: day("2026-11-09"), now: day("2026-11-17"), weekday: 2, calendar: utc))
    }

    func record(_ job: Job, finished: Date, trigger: RunTrigger, outcome: RunOutcome = .success) -> RunRecord {
        var record = RunRecord(job: job, startedAt: finished.addingTimeInterval(-600))
        record.finishedAt = finished
        record.trigger = trigger
        record.outcome = outcome
        record.summary = "3 new of /Users/m/Library/Mail/secret.emlx"
        record.filesSaved = 3
        record.bytesUploaded = 1_500_000
        record.storedBytes = 2_000_000_000
        return record
    }

    @Test func nightRunsWaitForOneMorningSummary() {
        let posta = config().jobs[0]
        let night = day("2026-11-09").addingTimeInterval(-9 * 3600)  // 03:00 UTC
        var state = AppState()
        state.notifications.runsReportedUntil = night.addingTimeInterval(-3600)
        let records = [record(posta, finished: night, trigger: .scheduled)]
        func plan(_ now: Date) -> NotificationPlan {
            NotificationPlanner.plan(config: config(), state: state, records: records, now: now, calendar: utc)
        }
        #expect(plan(night.addingTimeInterval(2 * 3600)).runs == nil)  // 05:00: not yet
        let morning = plan(night.addingTimeInterval(4 * 3600 + 60))      // 07:01
        let text = morning.runs?.text ?? ""
        #expect(morning.includesMorningSummary)
        // All fine: one line.
        #expect(text.hasPrefix(":sunrise: Last night: the backup is OK · "))
        #expect(text.hasSuffix(" uploaded"))
        #expect(!text.contains("\n"))
        #expect(!text.contains("/Users") && !text.contains("secret"))
        state.notifications.runsReportedUntil = morning.runsReportedUntil
        state.notifications.lastMorningSummary = night.addingTimeInterval(4 * 3600 + 60)
        #expect(plan(night.addingTimeInterval(5 * 3600)).runs == nil)  // sent once
    }

    /// A job with `reportFileCounts` gets a line with its new files and total in the morning
    /// summary; the others stay in the one line.
    @Test func theMorningSummaryCountsTheFilesOfTheJobsAskedFor() throws {
        var settings = config()
        settings.jobs.append(Job(name: "projects", profile: .attivo, sources: ["/p"], destination: "d",
                                 schedule: .daily(hour: 3)))
        settings.jobs[1].title = "Projects folder"
        settings.jobs[1].reportFileCounts = true
        let decoded = try JSONDecoder().decode(Job.self, from: JSONEncoder().encode(settings.jobs[1]))
        #expect(decoded.reportFileCounts == true)
        let night = day("2026-11-09").addingTimeInterval(-9 * 3600)
        var counted = record(settings.jobs[1], finished: night, trigger: .scheduled)
        counted.filesNew = 121
        counted.filesTotal = 3923
        var other = record(settings.jobs[0], finished: night, trigger: .scheduled)
        other.filesNew = 5
        other.filesTotal = 700
        var state = AppState()
        state.notifications.runsReportedUntil = night.addingTimeInterval(-3600)
        let plan = NotificationPlanner.plan(config: settings, state: state, records: [other, counted],
                                            now: night.addingTimeInterval(4 * 3600 + 60), calendar: utc)
        let lines = (plan.runs?.text ?? "").components(separatedBy: "\n")
        #expect(lines.count == 2, "\(lines)")
        #expect(lines.first?.hasPrefix(":sunrise: Last night: all 2 backups OK · ") == true)
        #expect(lines.last == "• Projects folder: 121 new · 3923 files")
    }

    @Test func archiveAndManualRunsAreReportedAtOnceWithoutSkippingTheNight() {
        let posta = config().jobs[0]
        let film = Job(name: "film", profile: .archivio, sources: ["/Volumes/V"], destination: "d",
                       schedule: Schedule(kind: .manual))
        let start = day("2026-11-09").addingTimeInterval(-10 * 3600)  // 02:00 UTC
        var state = AppState()
        state.notifications.runsReportedUntil = start
        let records = [record(posta, finished: start.addingTimeInterval(3600), trigger: .scheduled),
                       record(film, finished: start.addingTimeInterval(2 * 3600), trigger: .manual),
                       record(posta, finished: start.addingTimeInterval(2.5 * 3600), trigger: .manual, outcome: .failure)]
        let now = start.addingTimeInterval(3 * 3600)  // 05:00, before the morning summary
        let plan = NotificationPlanner.plan(config: config(), state: state, records: records, now: now, calendar: utc)
        let text = plan.runs?.text ?? ""
        #expect(text.contains("film (archivio)* completed: 3 files saved"))
        #expect(text.contains(":white_check_mark: *film (archivio)*"))
        #expect(text.contains(":x: *posta (attivo)*: failed"))
        #expect(!text.contains(":white_check_mark: *posta"))
        #expect(!plan.includesMorningSummary)
        // The scheduled run at 03:00 is still ahead of the mark, for the morning.
        #expect(plan.runsReportedUntil! < start.addingTimeInterval(3600))
    }

    @Test func anInterruptedRunIsReportedOnlyIfItHasNotStartedAgain() {
        let posta = config().jobs[0]
        let start = day("2026-11-09").addingTimeInterval(-10 * 3600)
        var interrupted = record(posta, finished: start.addingTimeInterval(60), trigger: .manual, outcome: .failure)
        interrupted.failureCategory = "interrupted"
        var state = AppState()
        state.notifications.runsReportedUntil = start
        state[job: posta.name].lastOutcome = .failure
        func plan() -> NotificationPlan {
            NotificationPlanner.plan(config: config(), state: state, records: [interrupted],
                                     now: start.addingTimeInterval(180), calendar: utc)
        }
        // Not running: worth a line, with an icon Slack knows.
        let waiting = plan().runs?.text ?? ""
        #expect(waiting.contains(":double_vertical_bar: *posta (attivo)*: interrupted"))
        #expect(waiting.contains("not running yet"))

        // Running again: nothing to say, but it counts as reported, and no failure alert.
        state[job: posta.name].runningSince = start.addingTimeInterval(120)
        let resumed = plan()
        #expect(resumed.runs == nil)
        #expect(resumed.runsReportedUntil == interrupted.finishedAt)
        #expect(!resumed.alerts.contains { $0.kind == .failure })
    }

    /// A night run waiting for tomorrow's summary once held the one mark back, and every
    /// archive run after it was sent again at each dispatch. A night run that ends after the
    /// summary no longer waits: both go at once, and once.
    @Test func runsAfterTheMorningSummaryAreSentOnceAndAtOnce() {
        var settings = config()
        settings.jobs.append(Job(name: "foto", profile: .archivio, sources: ["/Volumes/F"], destination: "d",
                                 schedule: Schedule(kind: .manual)))
        let posta = settings.jobs[0], foto = settings.jobs[1]
        let morning = day("2026-11-09").addingTimeInterval(8 * 3600)
        var state = AppState()
        state.notifications.runsReportedUntil = morning
        state.notifications.lastMorningSummary = morning
        let night = record(posta, finished: morning.addingTimeInterval(1200), trigger: .scheduled)
        let archive = record(foto, finished: morning.addingTimeInterval(3600), trigger: .manual)

        let first = NotificationPlanner.plan(config: settings, state: state, records: [night, archive],
                                             now: morning.addingTimeInterval(4000), calendar: utc)
        #expect(first.runs?.text.contains("foto") == true)
        #expect(first.runs?.text.contains("*posta (attivo)* completed") == true)
        #expect(!first.includesMorningSummary)
        state.notifications.runsReportedUntil = first.runsReportedUntil
        state.notifications.immediateReportedUntil = first.immediateReportedUntil

        let second = NotificationPlanner.plan(config: settings, state: state, records: [night, archive],
                                              now: morning.addingTimeInterval(8000), calendar: utc)
        #expect(second.runs == nil)
        let tomorrow = NotificationPlanner.plan(config: settings, state: state, records: [night, archive],
                                                now: morning.addingTimeInterval(86_400), calendar: utc)
        #expect(tomorrow.runs == nil)
    }

    @Test func aNightWithProblemsDetailsThemAndGroupsTheRest() {
        var settings = config()
        settings.jobs.append(Job(name: "claude", profile: .attivo, sources: ["/Users/m/.claude"], destination: "d",
                                 schedule: .daily(hour: 3)))
        settings.jobs[1].title = "Claude"
        settings.jobs.append(Job(name: "codice", profile: .attivo, sources: ["/Users/m/code"], destination: "d",
                                 schedule: .daily(hour: 3)))
        let posta = settings.jobs[0], claude = settings.jobs[1], codice = settings.jobs[2]
        let night = day("2026-11-09").addingTimeInterval(-9 * 3600)
        var state = AppState()
        state.notifications.runsReportedUntil = night.addingTimeInterval(-3600)
        var monthly = record(claude, finished: night.addingTimeInterval(30), trigger: .scheduled)
        monthly.monthlyHistory = true
        let records = [record(posta, finished: night, trigger: .scheduled),
                       record(claude, finished: night.addingTimeInterval(10), trigger: .scheduled),
                       monthly,
                       record(codice, finished: night.addingTimeInterval(20), trigger: .scheduled, outcome: .warning)]
        let text = NotificationPlanner.plan(config: settings, state: state, records: records,
                                            now: night.addingTimeInterval(4 * 3600 + 60), calendar: utc).runs?.text ?? ""
        let lines = text.components(separatedBy: "\n")
        #expect(lines.count == 4)
        #expect(lines[0] == ":sunrise: Last night: 2 OK, 1 with warnings")
        #expect(lines[1].hasPrefix("• :warning: *codice (attivo)* completed with warnings (see the app)"))
        #expect(lines[2].hasPrefix("• :white_check_mark: posta, Claude · "))
        #expect(lines[3].hasPrefix(":package: Monthly full copy (expected once a month"))
        #expect(lines[3].contains("all 1 done"))
    }

    /// A monthly copy reported as hundreds of thousands of changed files read as an anomaly.
    @Test func aMonthlyCopyWithWarningsIsNotReportedAsChangedFiles() {
        var monthly = record(config().jobs[0], finished: day("2026-12-01"), trigger: .scheduled, outcome: .warning)
        monthly.monthlyHistory = true
        monthly.filesSaved = 722_094
        let line = NotificationPlanner.runLine(monthly)
        #expect(line.contains("monthly full copy"))
        #expect(line.contains("all 722094 files copied again, as every month"))
        #expect(!line.contains("new or changed"))
    }

    /// The check right after a big archive upload sent "completed: Zero KB uploaded".
    @Test func anArchiveRunWithNothingNewSendsNothing() {
        var settings = config()
        settings.jobs.append(Job(name: "foto", profile: .archivio, sources: ["/Volumes/F"], destination: "d",
                                 schedule: Schedule(kind: .manual)))
        let foto = settings.jobs[1]
        let start = day("2026-11-09").addingTimeInterval(-10 * 3600)
        var state = AppState()
        state.notifications.runsReportedUntil = start
        var empty = record(foto, finished: start.addingTimeInterval(60), trigger: .manual)
        empty.bytesUploaded = 0
        empty.filesSaved = nil
        let plan = NotificationPlanner.plan(config: settings, state: state, records: [empty],
                                            now: start.addingTimeInterval(120), calendar: utc)
        #expect(plan.runs == nil)
        #expect(plan.runsReportedUntil == empty.finishedAt)
        // Elsewhere it reads as such, not as "0 files, Zero KB".
        var manual = record(settings.jobs[0], finished: start, trigger: .manual)
        manual.bytesUploaded = 0
        manual.filesSaved = 0
        #expect(NotificationPlanner.runLine(manual) == "*posta (attivo)* completed: nothing new.")
    }

    @Test func messagesShowTheTitleNotTheStoredName() {
        var settings = config()
        settings.jobs[0].title = "Mail"
        let posta = settings.jobs[0]
        let start = day("2026-11-09").addingTimeInterval(-10 * 3600)
        var state = AppState()
        state.notifications.runsReportedUntil = start
        state[job: posta.name].lastOutcome = .failure
        let plan = NotificationPlanner.plan(config: settings, state: state,
                                            records: [record(posta, finished: start.addingTimeInterval(60), trigger: .manual)],
                                            now: start.addingTimeInterval(180), calendar: utc)
        #expect(plan.runs?.text.contains("*Mail (attivo)*") == true)
        #expect(plan.alerts.contains { $0.text.contains("Mail (attivo)") })
        #expect(!(plan.runs?.text.contains("posta") ?? true))
    }

    @Test func foldersInNoBackupAreReportedWithoutNamesAndAgainWhenTheyChange() {
        var state = AppState()
        state.uncovered = ["/Users/m/My Drive/CameraClips", "/Users/m/My Drive/Secret plans"]
        let first = NotificationPlanner.plan(config: config(), state: state).alerts.first { $0.kind == .uncovered }
        #expect(first?.text.contains("2 folders are not in any backup") == true)
        #expect(first?.text.contains("GoPro") == false && first?.text.contains("Secret") == false)
        state.uncovered = ["/Users/m/My Drive/CameraClips"]
        let second = NotificationPlanner.plan(config: config(), state: state).alerts.first { $0.kind == .uncovered }
        #expect(second?.id != first?.id)
        state.uncovered = nil
        #expect(!NotificationPlanner.plan(config: config(), state: state).alerts.contains { $0.kind == .uncovered })
    }

    @Test func webhookMustBeSlack() {
        #expect(throws: NotifyError.self) { try SlackWebhookSender(webhook: "https://evil.example.com/services/x") }
        #expect(throws: NotifyError.self) { try SlackWebhookSender(webhook: "http://hooks.slack.com/services/x") }
        #expect(throws: Never.self) { try SlackWebhookSender(webhook: "https://hooks.slack.com/services/T/B/X") }
    }

    @Test func slackControlCharactersAreEscaped() {
        #expect(SlackWebhookSender.escape("<!channel> & <http://x|y>") == "&lt;!channel&gt; &amp; &lt;http://x|y&gt;")
    }
}
