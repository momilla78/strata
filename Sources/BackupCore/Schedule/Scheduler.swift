import Foundation
import IOKit.ps
import IOKit.pwr_mgt

public enum Scheduler {
    /// After a failure, wait this long before the agent tries again by itself.
    public static let retryAfterFailure: TimeInterval = 60 * 60

    /// The most recent moment the job should have run, at or before `now`.
    public static func lastOccurrence(of schedule: Schedule, before now: Date,
                                      calendar: Calendar = .current) -> Date? {
        switch schedule.kind {
        case .manual, .interval:
            return nil
        case .daily:
            var components = calendar.dateComponents([.year, .month, .day], from: now)
            components.hour = schedule.hour
            components.minute = schedule.minute ?? 0
            guard let today = calendar.date(from: components) else { return nil }
            return today <= now ? today : calendar.date(byAdding: .day, value: -1, to: today)
        case .weekly:
            guard let weekday = schedule.weekday else { return nil }
            var match = DateComponents()
            match.weekday = weekday
            match.hour = schedule.hour
            match.minute = schedule.minute ?? 0
            return calendar.nextDate(after: now, matching: match, matchingPolicy: .nextTime,
                                     direction: .backward)
        }
    }

    /// Whether the job should run now. A run missed while the Mac slept is caught up at
    /// the next check; a failed run is retried after an hour, not in a tight loop.
    public static func isDue(_ job: Job, state: JobState, now: Date = Date(),
                             calendar: Calendar = .current) -> Bool {
        if let attempt = state.lastAttempt, state.lastOutcome == .failure,
           now.timeIntervalSince(attempt) < retryAfterFailure {
            return false
        }
        switch job.schedule.kind {
        case .manual:
            return false
        case .interval:
            guard let hours = job.schedule.everyHours else { return false }
            guard let last = state.lastSuccess else { return true }
            return now.timeIntervalSince(last) >= Double(hours) * 3600
        case .daily, .weekly:
            guard let occurrence = lastOccurrence(of: job.schedule, before: now, calendar: calendar) else { return false }
            guard let last = state.lastSuccess else { return true }
            return last < occurrence
        }
    }
}

public enum PowerSource {
    /// True when the Mac runs on battery. Desktops and unknown states count as mains power.
    public static var isOnBattery: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else {
            return false
        }
        return type == kIOPMBatteryPowerKey
    }
}

/// The launchd agent that runs `backuptool run-due` every 15 minutes and at login.
public enum LaunchAgent {
    public static let label = "com.momillalab.backuptool"

    public static var plistURL: URL {
        URL(fileURLWithPath: UserAccount.home, isDirectory: true)
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    /// The only commands accepted when launchd started the command line: the agent's
    /// `run-due`, and `run <job>` of scripts/run-as-agent.sh. macOS gives Full Disk Access to
    /// the program launchd starts, and any process of this user can ask launchd to start it:
    /// listing (`scan`, `large`), searching or restoring that way would hand it protected
    /// files. A backup only copies what the approved configuration says, where it says.
    public static func acceptsFromLaunchd(_ arguments: [String]) -> Bool {
        arguments == ["run-due"] || (arguments.count == 2 && arguments[0] == "run")
    }

    public static func plist(executable: String, logs: URL) throws -> Data {
        let dict: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executable, "run-due"],
            "StartInterval": 900,
            "RunAtLoad": true,
            "ProcessType": "Background",
            "LowPriorityIO": true,
            "Nice": 10,
            "StandardOutPath": logs.appendingPathComponent("agent.log").path,
            "StandardErrorPath": logs.appendingPathComponent("agent.log").path,
        ]
        return try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
    }

    public static func install(executable: String, logs: URL) throws {
        try writeAtomically(try plist(executable: executable, logs: logs), to: plistURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: plistURL.path)
        let domain = "gui/\(getuid())"
        _ = try? ProcessRunner.run(URL(fileURLWithPath: "/bin/launchctl"), ["bootout", "\(domain)/\(label)"])
        try ProcessRunner.check(URL(fileURLWithPath: "/bin/launchctl"), ["bootstrap", domain, plistURL.path])
    }

    public static func uninstall() throws {
        _ = try? ProcessRunner.run(URL(fileURLWithPath: "/bin/launchctl"), ["bootout", "gui/\(getuid())/\(label)"])
        if FileManager.default.fileExists(atPath: plistURL.path) {
            try FileManager.default.removeItem(at: plistURL)
        }
    }
}

/// Keeps the Mac from idle-sleeping while a backup runs, then lets it sleep again. It does
/// not keep the display on, and it cannot stop a sleep you ask for (closing the lid,
/// the Apple menu): those still pause the backup, which resumes on the next run.
public final class SleepGuard {
    private var assertion: IOPMAssertionID = 0
    private let active: Bool

    public init(reason: String) {
        active = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                             IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                             reason as CFString, &assertion) == kIOReturnSuccess
    }

    deinit {
        if active { IOPMAssertionRelease(assertion) }
    }
}
