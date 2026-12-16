import Foundation

/// The three profiles of the README. The raw values are the names used in config.json.
public enum ProfileKind: String, Codable, Sendable, CaseIterable {
    /// restic, incremental with deduplication.
    case attivo
    /// A complete, independent encrypted archive on every run.
    case critico
    /// Uploaded once to Deep Archive, never resynchronised.
    case archivio
}

public struct Destination: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case s3, disk }

    public var name: String
    public var kind: Kind
    /// S3 only.
    public var bucket: String?
    public var region: String?
    /// Key prefix inside the bucket, or a sub-folder on the disk.
    public var prefix: String?
    /// Disk only: the mount point or folder, e.g. /Volumes/Backup.
    public var path: String?
    /// S3 only: an AWS `credential_process` command (argument vector). This is where
    /// IAM Roles Anywhere's `aws_signing_helper credential-process …` will plug in once
    /// that decision is taken; no static keys are ever read from the config.
    public var credentialProcess: [String]?

    public init(name: String, kind: Kind, bucket: String? = nil, region: String? = nil,
                prefix: String? = nil, path: String? = nil, credentialProcess: [String]? = nil) {
        self.name = name
        self.kind = kind
        self.bucket = bucket
        self.region = region
        self.prefix = prefix
        self.path = path
        self.credentialProcess = credentialProcess
    }
}

extension Destination {
    /// The type of backup this destination is made for, read from the buckets infra/
    /// creates (backup-tool-archive-…, -critico-…, -restic-…); nil when it has no single
    /// purpose, such as a disk.
    public var intendedProfile: ProfileKind? {
        guard kind == .s3, let bucket else { return nil }
        if bucket.contains("-archive-") { return .archivio }
        if bucket.contains("-critico-") { return .critico }
        if bucket.contains("-restic-") { return .attivo }
        return nil
    }
}

/// Grandfather-father-son retention: how many daily, weekly and monthly runs to keep.
public struct Retention: Codable, Sendable, Equatable {
    public var daily: Int
    public var weekly: Int
    public var monthly: Int

    public init(daily: Int, weekly: Int, monthly: Int) {
        self.daily = daily
        self.weekly = weekly
        self.monthly = monthly
    }

    public static let attivoDefault = Retention(daily: 7, weekly: 4, monthly: 3)
    public static let criticoDefault = Retention(daily: 7, weekly: 4, monthly: 0)
}

public struct Schedule: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case daily, weekly, interval, manual }

    public var kind: Kind
    public var hour: Int?
    public var minute: Int?
    /// 1 = Sunday … 7 = Saturday, as in Calendar.
    public var weekday: Int?
    public var everyHours: Int?

    public init(kind: Kind, hour: Int? = nil, minute: Int? = nil, weekday: Int? = nil,
                everyHours: Int? = nil) {
        self.kind = kind
        self.hour = hour
        self.minute = minute
        self.weekday = weekday
        self.everyHours = everyHours
    }

    public static func daily(hour: Int, minute: Int = 0) -> Schedule {
        Schedule(kind: .daily, hour: hour, minute: minute)
    }
}

/// A count that must never go down between two backups of the same job (see the
/// anti-emptying guard in the README).
public struct GuardCounter: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        /// Messages in an Apple Mail store (`*.emlx` files under `path`).
        case mailMessages
        /// Contacts exported by the job (requires `exportContacts`).
        case contacts
        /// Regular files under `path`.
        case files
    }

    public var kind: Kind
    public var path: String?

    public init(kind: Kind, path: String? = nil) {
        self.kind = kind
        self.path = path
    }

    /// Stable identifier used in the state file.
    public var id: String { path.map { "\(kind.rawValue):\($0)" } ?? kind.rawValue }
}

public struct Job: Codable, Sendable, Equatable {
    /// Fixed id: S3 prefix, state, locks and files are kept under it, so it never changes.
    public var name: String
    /// What the app and the messages show; can change at any time. nil shows `name`.
    public var title: String?
    public var profile: ProfileKind
    public var sources: [String]
    public var excludes: [String]
    public var destination: String
    public var schedule: Schedule
    public var retention: Retention?
    /// Upload limit in KiB/s; nil means unlimited.
    public var bandwidthKiBps: Int?
    public var pauseOnBattery: Bool
    public var guardCounters: [GuardCounter]
    /// Archive only: folders uploaded first, in this order. The source disk is old, so
    /// what matters most must already be safe if it dies halfway.
    public var priority: [String]?
    /// Archive only: target size of a bundle, in MiB.
    public var bundleSizeMiB: Int?
    public var exportContacts: Bool
    public var exportBirthdays: Bool
    /// Attivo and Critico: share of files (percent) that may change in one run before
    /// retention freezes (see `ChangeGuard`). nil means the default, 0 turns it off.
    public var changeGuardPercent: Int?
    /// Attivo and Critico: files larger than this (MiB) are not backed up and you are
    /// told, so a downloaded model or a disk image does not silently inflate the backup.
    /// nil means no limit.
    public var maxFileMiB: Int?
    /// Files backed up despite `maxFileMiB`: one exact path each, `~` allowed.
    public var largeFileExceptions: [String]
    /// Attivo: the morning Slack summary adds a line with this job's new files and total,
    /// for a folder whose growth you want to see. nil or false: no line.
    public var reportFileCounts: Bool? = nil

    public init(name: String, profile: ProfileKind, sources: [String], excludes: [String] = [],
                destination: String, schedule: Schedule, retention: Retention? = nil,
                bandwidthKiBps: Int? = nil, pauseOnBattery: Bool = true,
                guardCounters: [GuardCounter] = [], priority: [String]? = nil,
                bundleSizeMiB: Int? = nil, exportContacts: Bool = false,
                exportBirthdays: Bool = false, changeGuardPercent: Int? = nil,
                maxFileMiB: Int? = nil, largeFileExceptions: [String] = []) {
        self.name = name
        self.profile = profile
        self.sources = sources
        self.excludes = excludes
        self.destination = destination
        self.schedule = schedule
        self.retention = retention
        self.bandwidthKiBps = bandwidthKiBps
        self.pauseOnBattery = pauseOnBattery
        self.guardCounters = guardCounters
        self.priority = priority
        self.bundleSizeMiB = bundleSizeMiB
        self.exportContacts = exportContacts
        self.exportBirthdays = exportBirthdays
        self.changeGuardPercent = changeGuardPercent
        self.maxFileMiB = maxFileMiB
        self.largeFileExceptions = largeFileExceptions
    }

    public var displayName: String { title ?? name }

    enum CodingKeys: String, CodingKey {
        case name, title, profile, sources, excludes, destination, schedule, retention, bandwidthKiBps,
             pauseOnBattery, guardCounters, priority, bundleSizeMiB, exportContacts, exportBirthdays,
             changeGuardPercent, maxFileMiB, largeFileExceptions, reportFileCounts
    }

    // Optional fields may be omitted from config.json.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        profile = try c.decode(ProfileKind.self, forKey: .profile)
        sources = try c.decode([String].self, forKey: .sources)
        excludes = try c.decodeIfPresent([String].self, forKey: .excludes) ?? []
        destination = try c.decode(String.self, forKey: .destination)
        schedule = try c.decode(Schedule.self, forKey: .schedule)
        retention = try c.decodeIfPresent(Retention.self, forKey: .retention)
        bandwidthKiBps = try c.decodeIfPresent(Int.self, forKey: .bandwidthKiBps)
        pauseOnBattery = try c.decodeIfPresent(Bool.self, forKey: .pauseOnBattery) ?? true
        guardCounters = try c.decodeIfPresent([GuardCounter].self, forKey: .guardCounters) ?? []
        priority = try c.decodeIfPresent([String].self, forKey: .priority)
        bundleSizeMiB = try c.decodeIfPresent(Int.self, forKey: .bundleSizeMiB)
        exportContacts = try c.decodeIfPresent(Bool.self, forKey: .exportContacts) ?? false
        exportBirthdays = try c.decodeIfPresent(Bool.self, forKey: .exportBirthdays) ?? false
        changeGuardPercent = try c.decodeIfPresent(Int.self, forKey: .changeGuardPercent)
        maxFileMiB = try c.decodeIfPresent(Int.self, forKey: .maxFileMiB)
        largeFileExceptions = try c.decodeIfPresent([String].self, forKey: .largeFileExceptions) ?? []
        reportFileCounts = try c.decodeIfPresent(Bool.self, forKey: .reportFileCounts)
    }

    public var effectiveRetention: Retention {
        retention ?? (profile == .critico ? .criticoDefault : .attivoDefault)
    }

    /// 0 for the archive, which never deletes anything and so has nothing to protect.
    public var effectiveChangeGuardPercent: Int {
        profile == .archivio ? 0 : (changeGuardPercent ?? ChangeGuard.defaultPercent)
    }

    /// Folders a tool rebuilds on its own (dependencies, builds, caches, virtual
    /// environments): never worth a backup.
    public static let regenerableFolders = [
        "node_modules", ".next", ".nuxt", ".svelte-kit", ".turbo", ".parcel-cache", "dist", "build",
        ".venv", "venv", "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache",
        ".terraform", ".build", ".swiftpm", "DerivedData", "target", ".gradle", "coverage", ".cache",
        ".dart_tool",
    ]

    public var effectiveBundleBytes: Int64 { Int64(bundleSizeMiB ?? 2048) * 1024 * 1024 }
}

public struct NotificationSettings: Codable, Sendable, Equatable {
    /// Banner in the macOS notification centre.
    public var macOS: Bool
    /// Messages to the Slack channel; the webhook URL lives in the Keychain.
    public var slack: Bool
    /// Day of the weekly "still running" line, 1 = Sunday … 7 = Saturday. Default Monday.
    public var digestWeekday: Int
    /// A job that has not succeeded for this many days raises an alert.
    public var staleAfterDays: Int

    public init(macOS: Bool = true, slack: Bool = false, digestWeekday: Int = 2,
                staleAfterDays: Int = 2) {
        self.macOS = macOS
        self.slack = slack
        self.digestWeekday = digestWeekday
        self.staleAfterDays = staleAfterDays
    }
}

public struct Configuration: Codable, Sendable, Equatable {
    public var version: Int
    /// age public key ("age1…") used for the Critico and Archivio profiles. Encrypting
    /// needs only this; the matching identity is needed only to restore.
    public var ageRecipient: String
    public var destinations: [Destination]
    public var jobs: [Job]
    public var notifications: NotificationSettings
    /// Most data the monthly check may download from S3 in a calendar month, in GiB. AWS
    /// gives 100 GB of transfer to the internet per month for free, shared with restores
    /// and with the other accounts of the organisation, so the default stays far below.
    /// nil means the default, 0 turns the automatic check off.
    public var verifyMonthlyGiB: Int?
    /// Destination that holds the recovery kit (instructions plus the restic and age
    /// programs), so a backup can be read on a new Mac even without this tool.
    public var recoveryKit: String?
    /// Files at least this big (MiB) that are backed up are listed in the app, so you
    /// sees what takes the space. Videos and mail are left out. nil means the default,
    /// 0 turns the list off.
    public var largeFileReportMiB: Int?
    /// Destination of the monthly history: once a month a full, compressed copy of every
    /// Attivo and Critico job goes to Deep Archive there. The copies made in December are
    /// kept for ever, the others for a year (lifecycle rule in infra/buckets.tf). nil: off.
    public var historyDestination: String?
    /// Folders whose first level is checked by the agent: a folder there that no backup
    /// saves is reported on Slack and in the app (a Google Drive folder, ~/Projects). nil: off.
    public var watchedFolders: [String]?
    /// Folders under `watchedFolders` not to report: left out of every backup on purpose.
    public var ignoredFolders: [String]?

    public init(version: Int = 1, ageRecipient: String, destinations: [Destination],
                jobs: [Job], notifications: NotificationSettings = NotificationSettings(),
                verifyMonthlyGiB: Int? = nil, recoveryKit: String? = nil, largeFileReportMiB: Int? = nil,
                historyDestination: String? = nil) {
        self.version = version
        self.ageRecipient = ageRecipient
        self.destinations = destinations
        self.jobs = jobs
        self.notifications = notifications
        self.verifyMonthlyGiB = verifyMonthlyGiB
        self.recoveryKit = recoveryKit
        self.largeFileReportMiB = largeFileReportMiB
        self.historyDestination = historyDestination
    }

    public static let defaultVerifyMonthlyGiB = 20
    public var effectiveVerifyMonthlyGiB: Int { verifyMonthlyGiB ?? Self.defaultVerifyMonthlyGiB }
    public var effectiveLargeFileReportBytes: Int64 { Int64(largeFileReportMiB ?? 50) * 1_048_576 }

    public func job(named name: String) -> Job? { jobs.first { $0.name == name } }

    /// The destination made for this type of backup, if there is one.
    public func preferredDestination(for profile: ProfileKind) -> Destination? {
        destinations.first { $0.intendedProfile == profile }
    }
    public func destination(named name: String) -> Destination? {
        destinations.first { $0.name == name }
    }

    /// The configuration in use: config.json, only if it is what an administrator approved.
    /// Everything that runs a job or reads a destination starts here. The file is read once,
    /// so what is compared is what is used.
    public static func approved(_ paths: AppPaths) throws -> Configuration {
        let data = try read(paths.config)
        let request = try paths.approvalRequest(for: data)
        guard request.isEmpty else { throw NotApproved(request: request) }
        return try decode(data)
    }

    public static func load(from url: URL) throws -> Configuration {
        try decode(read(url))
    }

    static func read(_ url: URL) throws -> Data {
        do {
            return try Data(contentsOf: url)
        } catch {
            throw ConfigurationError(["cannot read \(url.path): create it with `backuptool config init`"])
        }
    }

    static func decode(_ data: Data) throws -> Configuration {
        let config: Configuration
        do {
            config = try JSONDecoder.backup.decode(Configuration.self, from: data)
        } catch let error as DecodingError {
            throw ConfigurationError(["config.json is not valid: \(describe(error))"])
        }
        try config.validate()
        return config
    }

    public func save(to url: URL) throws {
        try writeAtomically(encoded(), to: url)
    }

    /// As config.json is written, when it is valid.
    public func encoded() throws -> Data {
        try validate()
        return try JSONEncoder.backup.encode(self)
    }
}

private func describe(_ error: DecodingError) -> String {
    func path(_ context: DecodingError.Context) -> String {
        context.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".")
    }
    switch error {
    case .keyNotFound(let key, let context):
        return "missing \"\(key.stringValue)\" at \(path(context))"
    case .typeMismatch(_, let context), .valueNotFound(_, let context):
        return "wrong type at \(path(context)): \(context.debugDescription)"
    case .dataCorrupted(let context):
        return "malformed at \(path(context)): \(context.debugDescription)"
    @unknown default:
        return String(describing: error)
    }
}
