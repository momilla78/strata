import Foundation

/// Something worth telling you. The text is built here from job names, profiles,
/// outcomes, dates and run totals (files saved, sizes) only: never file names, paths,
/// mail subjects or contacts, because Slack must not receive what the backup encrypts.
public struct NotificationEvent: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case failure, stale, guardTripped, restoreTest, verifyFailed, recoveryKit, largeSkipped, largeNew, digest, runs,
             uncovered
    }

    public let id: String
    public let kind: Kind
    public let title: String
    public let text: String
}

public struct NotificationPlan: Equatable, Sendable {
    /// Alerts that are new, or due for a reminder.
    public var alerts: [NotificationEvent] = []
    public var digest: NotificationEvent?
    /// Completed runs to report: archive and manual ones as soon as they end, the
    /// scheduled ones in one summary in the morning.
    public var runs: NotificationEvent?
    /// The new `runsReportedUntil` once `runs` is sent.
    public var runsReportedUntil: Date?
    /// The new `immediateReportedUntil` once `runs` is sent.
    public var immediateReportedUntil: Date?
    /// Whether `runs` includes the morning summary.
    public var includesMorningSummary = false
    /// Ids of alerts that no longer apply: forgetting them makes a recurrence news again.
    public var resolved: Set<String> = []
}

public enum NotificationPlanner {
    public static let remindAfter: TimeInterval = 7 * 86_400
    public static let restoreTestEvery: TimeInterval = 90 * 86_400
    /// The night's backups are summed up from this hour on, or when the Mac wakes after it.
    public static let morningHour = 7
    /// The first time runs are reported, how far back completed runs still count.
    static let firstReportWindow: TimeInterval = 12 * 3600

    public static func plan(config: Configuration, state: AppState, records: [RunRecord] = [],
                            now: Date = Date(), calendar: Calendar = .current) -> NotificationPlan {
        var plan = NotificationPlan()
        var active: [NotificationEvent] = []
        let day = dayFormatter()

        for job in config.jobs {
            let jobState = state[job: job.name]
            let label = "\(job.displayName) (\(job.profile.rawValue))"
            // While the job runs again the old failure waits: the new outcome replaces it.
            if jobState.lastOutcome == .failure && jobState.runningSince == nil {
                active.append(NotificationEvent(id: "failure:\(job.name)", kind: .failure,
                                                title: "Backup failed",
                                                text: ":x: Backup *\(label)* failed. Details in the app."))
            }
            if job.schedule.kind != .manual {
                let reference = jobState.lastSuccess ?? jobState.lastAttempt
                if let reference, now.timeIntervalSince(reference) > Double(config.notifications.staleAfterDays) * 86_400 {
                    let since = jobState.lastSuccess.map { "since \(day.string(from: $0))" } ?? "ever"
                    active.append(NotificationEvent(id: "stale:\(job.name)", kind: .stale,
                                                    title: "Backup overdue",
                                                    text: ":warning: No successful backup of *\(label)* \(since)."))
                }
            }
            if let trip = jobState.guardTrip {
                let what = trip.isChanges ? "many files changed at once (possible ransomware)" : "the backup shrank"
                active.append(NotificationEvent(id: "guard:\(job.name)", kind: .guardTripped,
                                                title: trip.isChanges ? "Mass-change guard" : "Anti-emptying guard",
                                                text: ":rotating_light: *\(label)*: \(what). "
                                                    + "Deleting old backups is blocked until you confirm in the app."))
            }
            // Never tested: count from the first backup (or, in older states, the last one),
            // so a new job is not flagged the moment its first backup lands.
            if let since = jobState.lastRestoreTest ?? jobState.firstSuccess ?? jobState.lastSuccess,
               now.timeIntervalSince(since) > restoreTestEvery {
                active.append(NotificationEvent(id: "restoretest:\(job.name)", kind: .restoreTest,
                                                title: "Test restore",
                                                text: ":test_tube: Time for a test restore of *\(label)*."))
            }
            // No names and no counts: the list stays on the Mac, in the app.
            if let skipped = jobState.skippedLarge, !skipped.isEmpty {
                active.append(NotificationEvent(id: "large-skipped:\(job.name):\(LargeFiles.fingerprint(Array(skipped.keys)))",
                                                kind: .largeSkipped, title: "Large files not backed up",
                                                text: ":warning: *\(label)*: some files over \(job.maxFileMiB ?? 0) MB "
                                                    + "were not backed up. Check them in the app, where one can be allowed."))
            }
            if let new = jobState.newLargeFiles, !new.isEmpty {
                active.append(NotificationEvent(id: "large-new:\(job.name):\(LargeFiles.fingerprint(new))",
                                                kind: .largeNew, title: "New large files in the backup",
                                                text: ":information_source: *\(label)*: new large files are now "
                                                    + "backed up. The list is in the app."))
            }
            if jobState.historyProblem != nil {
                active.append(NotificationEvent(id: "history:\(job.name)", kind: .verifyFailed,
                                                title: "Monthly copy failed",
                                                text: ":x: The monthly copy of *\(label)* to Deep Archive failed. "
                                                    + "It is retried tomorrow; details in the app."))
            }
            if jobState.verifyProblem != nil {
                active.append(NotificationEvent(id: "verify:\(job.name)", kind: .verifyFailed,
                                                title: "Backup check failed",
                                                text: ":x: The monthly check of *\(label)* found a problem in the stored backup. "
                                                    + "Details in the app."))
            }
        }
        // No names: a folder name can say what is inside. A new set of folders is news again.
        if let uncovered = state.uncovered, !uncovered.isEmpty {
            let what = uncovered.count == 1 ? "A folder is" : "\(uncovered.count) folders are"
            active.append(NotificationEvent(id: "uncovered:\(LargeFiles.fingerprint(uncovered))", kind: .uncovered,
                                            title: "Folders not in any backup",
                                            text: ":file_folder: \(what) not in any backup. Add or ignore them in the "
                                                + "app, under What is covered."))
        }
        if state.recoveryKitProblem != nil {
            active.append(NotificationEvent(id: "recoverykit", kind: .recoveryKit, title: "Recovery kit not updated",
                                            text: ":warning: The recovery kit next to the backups could not be updated. "
                                                + "Details in the app."))
        }

        let activeIds = Set(active.map(\.id))
        plan.resolved = Set(state.notifications.sent.keys).subtracting(activeIds)
        plan.alerts = active.filter { event in
            guard let sent = state.notifications.sent[event.id] else { return true }
            return now.timeIntervalSince(sent) >= remindAfter
        }

        if digestDue(last: state.notifications.lastDigest, now: now,
                     weekday: config.notifications.digestWeekday, calendar: calendar) {
            let lines = config.jobs.map { job -> String in
                let success = state[job: job.name].lastSuccess.map { day.string(from: $0) } ?? "never"
                return "• \(job.displayName) (\(job.profile.rawValue)): last successful backup \(success)"
            }
            plan.digest = NotificationEvent(id: "digest", kind: .digest, title: "Weekly summary",
                                            text: (["BackupTool is running. Backup status:"] + lines).joined(separator: "\n"))
        }
        let titles = Dictionary(config.jobs.map { ($0.name, $0.displayName) }, uniquingKeysWith: { a, _ in a })
        let counted = Set(config.jobs.filter { $0.reportFileCounts == true }.map(\.name))
        planRuns(&plan, state: state, records: records, titles: titles, counted: counted, now: now, calendar: calendar)
        return plan
    }

    /// Archive and manual runs are reported as soon as they end. Scheduled ones wait for
    /// the morning summary, so the night's backups make one message, not one each; one that
    /// ends after today's summary is reported at once instead of waiting a day.
    static func planRuns(_ plan: inout NotificationPlan, state: AppState, records: [RunRecord],
                         titles: [String: String] = [:], counted: Set<String> = [], now: Date, calendar: Calendar) {
        let since = state.notifications.runsReportedUntil ?? now.addingTimeInterval(-firstReportWindow)
        let pending = records.filter { $0.finishedAt > since && $0.finishedAt <= now && $0.outcome != .skipped }
            .sorted { $0.finishedAt < $1.finishedAt }
        let summaryToday = state.notifications.lastMorningSummary.flatMap { calendar.isDate($0, inSameDayAs: now) ? $0 : nil }
        let isImmediate = { (record: RunRecord) in
            record.profile == .archivio || record.trigger == .manual || summaryToday.map { record.finishedAt > $0 } ?? false
        }
        let immediateSince = max(since, state.notifications.immediateReportedUntil ?? .distantPast)
        let immediate = pending.filter { isImmediate($0) && $0.finishedAt > immediateSince }
        let night = pending.filter { !isImmediate($0) }
        let morningDue = calendar.component(.hour, from: now) >= morningHour
            && !(state.notifications.lastMorningSummary.map { calendar.isDate($0, inSameDayAs: now) } ?? false)
        let morning = morningDue && !night.isEmpty

        // An interrupted run that has already started again needs nothing from you: it is
        // counted as reported, without a line. One that has not started again is reported.
        func resumed(_ record: RunRecord) -> Bool {
            record.failureCategory == "interrupted"
                && (state[job: record.job].runningSince.map { $0 > record.startedAt } ?? false)
        }
        func line(_ record: RunRecord) -> String {
            let mark = record.failureCategory == "interrupted" ? ":double_vertical_bar:" : icon(record.outcome)
            return mark + " " + runLine(record, title: titles[record.job])
        }
        // An archive run that found nothing new is the check after a real upload: no line.
        let nothingNew = { (record: RunRecord) in
            record.profile == .archivio && record.outcome == .success && record.bytesUploaded == 0
        }
        var lines = immediate.filter { !resumed($0) && !nothingNew($0) }.map(line)
        var reported = immediate
        if morning {
            let shown = night.filter { !resumed($0) }
            if !shown.isEmpty {
                if !lines.isEmpty { lines.append("") }
                // The monthly full copies upload everything again: counted with the night's
                // backups, a normal first of the month looked like an anomaly.
                let daily = shown.filter { $0.monthlyHistory != true }
                let monthly = shown.filter { $0.monthlyHistory == true }
                if !daily.isEmpty { lines += morningSummary(daily, titles: titles, counted: counted, line: line) }
                if !monthly.isEmpty { lines += monthlySummary(monthly, line: line) }
            }
            reported += night
        }
        guard let latest = reported.map(\.finishedAt).max() else { return }
        // A night run still waiting for the morning must stay after the new mark.
        var until = latest
        if !morning, let firstWaiting = night.first?.finishedAt {
            until = min(until, firstWaiting.addingTimeInterval(-0.001))
        }
        if !lines.isEmpty {
            plan.runs = NotificationEvent(id: "runs", kind: .runs, title: "Backups completed",
                                          text: lines.joined(separator: "\n"))
        }
        plan.runsReportedUntil = until
        plan.immediateReportedUntil = immediate.map(\.finishedAt).max()
        plan.includesMorningSummary = morning
    }

    /// A night with every backup fine is one line; otherwise each one that needs a look gets
    /// its own line, and the fine ones share the last.
    static func morningSummary(_ records: [RunRecord], titles: [String: String], counted: Set<String> = [],
                               line: (RunRecord) -> String) -> [String] {
        let isFine = { (record: RunRecord) in record.outcome == .success }
        let fine = records.filter(isFine)
        let others = records.filter { !isFine($0) }
        let uploaded = fine.reduce(Int64(0)) { $0 + $1.bytesUploaded }
        let total = uploaded > 0 ? "\(bytes(uploaded)) uploaded" : "nothing uploaded"
        // The jobs asked for (`reportFileCounts`), when they ran fine: new files and total.
        let fileCounts = fine.filter { counted.contains($0.job) }.compactMap { record -> String? in
            guard let new = record.filesNew, let all = record.filesTotal else { return nil }
            return "• \(titles[record.job] ?? record.job): \(new) new · \(count(all, "file"))"
        }
        guard !others.isEmpty else {
            let all = fine.count == 1 ? "the backup is OK" : "all \(fine.count) backups OK"
            return [":sunrise: Last night: \(all) · \(total)"] + fileCounts
        }
        let warnings = others.filter { $0.outcome == .warning }.count
        let counts = [(fine.count, "OK"), (warnings, "with warnings"), (others.count - warnings, "not completed")]
            .filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
        var lines = [":sunrise: Last night: " + counts.joined(separator: ", ")]
        lines += others.map { "• " + line($0) }
        if !fine.isEmpty {
            let names = fine.map { titles[$0.job] ?? $0.job }
            lines.append("• \(icon(.success)) " + names.joined(separator: ", ") + " · \(total)")
        }
        return lines + fileCounts
    }

    /// The monthly full copies in a block of their own, said to be expected; only the ones
    /// with a problem get a line each.
    static func monthlySummary(_ records: [RunRecord], line: (RunRecord) -> String) -> [String] {
        let fine = records.filter { $0.outcome == .success }.count
        let uploaded = records.reduce(Int64(0)) { $0 + $1.bytesUploaded }
        let counts = fine == records.count ? "all \(records.count) done" : "\(fine) of \(records.count) without problems"
        return [":package: Monthly full copy (expected once a month, everything is uploaded again): "
                + "\(counts) · \(bytes(uploaded)) uploaded"]
            + records.filter { $0.outcome != .success }.map { "• " + line($0) }
    }

    /// Every outcome has its own icon: a failed run was once shown with a green check.
    static func icon(_ outcome: RunOutcome) -> String {
        switch outcome {
        case .success: return ":white_check_mark:"
        case .warning: return ":warning:"
        case .failure: return ":x:"
        case .skipped: return ":fast_forward:"
        }
    }

    /// One run in one line, without names or paths: job, outcome and totals.
    static func runLine(_ record: RunRecord, title: String? = nil) -> String {
        let copy = record.monthlyHistory == true ? ", monthly full copy" : ""
        let label = "*\(title ?? record.job) (\(record.profile.rawValue)\(copy))*"
        if record.failureCategory == "interrupted" {
            return "\(label): interrupted (app closed or Mac shut down) and not running yet. "
                + "Start it again: it continues from where it stopped."
        }
        guard record.outcome != .failure else { return "\(label): failed. Details in the app." }
        let note = record.outcome == .warning ? " with warnings (see the app)" : ""
        if record.bytesUploaded == 0, (record.filesSaved ?? 0) == 0 {
            return "\(label) completed\(note): nothing new."
        }
        // Every file, as every month: "new or changed" would be false and alarming.
        if record.monthlyHistory == true {
            let all = record.filesSaved.map { "all \($0) \($0 == 1 ? "file" : "files")" } ?? "everything"
            return "\(label) completed\(note): \(all) copied again, as every month, "
                + "\(bytes(record.bytesUploaded)) uploaded."
        }
        var parts: [String] = []
        if let files = record.filesSaved {
            let noun = record.profile == .attivo ? "new or changed" : "saved"
            parts.append("\(files) \(files == 1 ? "file" : "files") \(noun)")
        }
        parts.append("\(bytes(record.bytesUploaded)) uploaded")
        if let stored = record.storedBytes { parts.append("\(bytes(stored)) stored in total") }
        return "\(label) completed\(note): " + parts.joined(separator: ", ") + "."
    }

    static func bytes(_ count: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: count)
    }

    /// On the chosen weekday, or as soon as the Mac is back after missing it.
    static func digestDue(last: Date?, now: Date, weekday: Int, calendar: Calendar) -> Bool {
        guard let last else { return true }
        if calendar.isDate(last, inSameDayAs: now) { return false }
        return calendar.component(.weekday, from: now) == weekday || now.timeIntervalSince(last) >= 7 * 86_400
    }

    static func dayFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.dateFormat = "d MMM yyyy"
        return formatter
    }
}

public protocol MessageSender: Sendable {
    func send(_ text: String) async throws
}

public protocol SystemNotifier: Sendable {
    func post(title: String, body: String)
}

public struct NotifyError: Error, CustomStringConvertible {
    /// Never contains the webhook URL.
    public let message: String
    public var description: String { message }
}

/// Slack Incoming Webhook: outbound only, writes to one channel and reads nothing.
public struct SlackWebhookSender: MessageSender {
    public static let prefix = "https://hooks.slack.com/services/"
    private let webhook: URL
    private let session: URLSession

    public init(webhook: String, session: URLSession = .shared) throws {
        // Anything else is refused, so a typo or a tampered Keychain item cannot send
        // backup status to some other host.
        guard webhook.hasPrefix(Self.prefix), let url = URL(string: webhook),
              !webhook.contains(where: { $0.isWhitespace }) else {
            throw NotifyError(message: "the Keychain item slack-webhook is not a Slack webhook URL")
        }
        self.webhook = url
        self.session = session
    }

    public func send(_ text: String) async throws {
        var request = URLRequest(url: webhook)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // No unfurling: Slack would otherwise fetch every link in the message.
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "text": Self.escape(text), "unfurl_links": false, "unfurl_media": false,
        ])
        let response: URLResponse
        do {
            (_, response) = try await session.data(for: request)
        } catch let error as URLError {
            // Rebuilt by hand: URLError carries the failing URL, which is the credential.
            throw NotifyError(message: "Slack unreachable (code \(error.code.rawValue))")
        } catch {
            throw NotifyError(message: "Slack unreachable")
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw NotifyError(message: "Slack answered HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
    }

    /// Slack's three control characters. Job names come from the config, but escaping
    /// everything keeps a fake link or an @channel out of any message.
    public static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}

/// Banner through `osascript`. Title and body are passed as arguments to an AppleScript
/// `run` handler, never spliced into the script, so no text can become code.
public struct AppleScriptNotifier: SystemNotifier {
    public init() {}

    public func post(title: String, body: String) {
        _ = try? ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/osascript"),
                                   ["-e", "on run argv", "-e",
                                    "display notification (item 1 of argv) with title (item 2 of argv)",
                                    "-e", "end run", body, title])
    }
}

/// Sends what the planner decided and records it. A Slack failure is recorded, shown in
/// the app, and retried on the next run, because the event is not marked as sent.
public struct NotificationDispatcher {
    let config: Configuration
    let stateStore: StateStore
    let slack: MessageSender?
    let system: SystemNotifier?
    let history: RunHistory?

    public init(config: Configuration, stateStore: StateStore, slack: MessageSender?, system: SystemNotifier?,
                history: RunHistory? = nil) {
        self.config = config
        self.stateStore = stateStore
        self.slack = slack
        self.system = system
        self.history = history
    }

    @discardableResult
    public func dispatch(now: Date = Date()) async -> NotificationPlan {
        let plan = NotificationPlanner.plan(config: config, state: stateStore.load(),
                                            records: history?.records(limit: 200) ?? [], now: now)
        if config.notifications.macOS, let system {
            for alert in plan.alerts { system.post(title: alert.title, body: plainText(alert.text)) }
        }
        var sentIds: [String] = []
        var digestSent = false
        var runsSent = false
        var failure: String?
        if config.notifications.slack, let slack {
            do {
                if !plan.alerts.isEmpty {
                    try await slack.send(plan.alerts.map(\.text).joined(separator: "\n"))
                    sentIds = plan.alerts.map(\.id)
                }
                if let digest = plan.digest {
                    try await slack.send(digest.text)
                    digestSent = true
                }
                if let runs = plan.runs {
                    try await slack.send(runs.text)
                    runsSent = true
                }
            } catch {
                failure = (error as? NotifyError)?.message ?? "Slack send failed"
            }
        } else if !config.notifications.slack {
            // Without Slack the macOS banner is the only channel: it counts as sent.
            sentIds = plan.alerts.map(\.id)
            digestSent = plan.digest != nil
            // No banner per completed run, that would be noise: without Slack they stay in the app.
            runsSent = plan.runs != nil
        }
        try? stateStore.update { state in
            for id in plan.resolved { state.notifications.sent.removeValue(forKey: id) }
            for id in sentIds { state.notifications.sent[id] = now }
            if digestSent { state.notifications.lastDigest = now }
            // With nothing worth a message (only resumed interruptions) the mark still moves on.
            if runsSent || plan.runs == nil, let until = plan.runsReportedUntil {
                state.notifications.runsReportedUntil = until
                if let reported = plan.immediateReportedUntil {
                    state.notifications.immediateReportedUntil = max(reported, state.notifications.immediateReportedUntil ?? .distantPast)
                }
                if plan.includesMorningSummary { state.notifications.lastMorningSummary = now }
            }
            state.notifications.lastError = failure
        }
        return plan
    }

    private func plainText(_ slackText: String) -> String {
        slackText.replacingOccurrences(of: "*", with: "")
            .replacingOccurrences(of: #":[a-z_]+: "#, with: "", options: .regularExpression)
    }
}
