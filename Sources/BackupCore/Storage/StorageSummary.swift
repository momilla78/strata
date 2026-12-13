import Foundation

/// One version of an object as S3 lists it.
public struct StoredVersion: Sendable, Equatable {
    public let key: String
    public let size: Int64
    public let storageClass: String
    /// false: an old version kept by versioning, or the parts of an unfinished upload.
    public let isLatest: Bool

    public init(key: String, size: Int64, storageClass: String, isLatest: Bool) {
        self.key = key
        self.size = size
        self.storageClass = storageClass
        self.isLatest = isLatest
    }
}

/// S3 storage prices in eu-central-1, read from the official price list on 2026-10-29 (see
/// the README). Storage only: requests, restores and transfers are not in the estimate.
public enum StoragePricing {
    public static let standardPerGiBMonth = 0.0245
    public static let deepArchivePerGiBMonth = 0.0018
    /// What S3 adds to every Deep Archive object: 32 KiB billed at the Deep Archive price
    /// (its index) and 8 KiB at the Standard price (its name and metadata).
    static let deepArchiveIndexBytes = 32 * 1024.0
    static let deepArchiveNameBytes = 8 * 1024.0
    static let gibibyte = 1024.0 * 1024 * 1024

    static func monthly(standardBytes: Int64, deepArchiveBytes: Int64, deepArchiveObjects: Int) -> Double {
        let standard = Double(standardBytes) + Double(deepArchiveObjects) * deepArchiveNameBytes
        let deep = Double(deepArchiveBytes) + Double(deepArchiveObjects) * deepArchiveIndexBytes
        return standard / gibibyte * standardPerGiBMonth + deep / gibibyte * deepArchivePerGiBMonth
    }
}

/// What is on AWS right now, by bucket and by backup, with an estimate of its monthly
/// cost. Taken when asked (the app's Refresh, `backuptool storage`) and kept on disk with
/// its date: it is a picture of one moment, not a live view.
public struct StorageSummary: Codable, Sendable, Equatable {
    public struct Line: Codable, Sendable, Equatable {
        public var bucket: String
        /// `restic`, `critico`, `archive`, `history/monthly`, `history/yearly`,
        /// `recovery-kit`, `unfinished uploads`, or the first folder of an unknown key.
        public var area: String
        /// The backup's name, when the area has one per backup.
        public var job: String?
        public var objects = 0
        public var bytes: Int64 = 0
        /// Old versions, kept for a while by versioning: billed, not restorable from the app.
        public var oldObjects = 0
        public var oldBytes: Int64 = 0
        public var standardBytes: Int64 = 0
        public var deepArchiveBytes: Int64 = 0
        public var deepArchiveObjects = 0

        public var monthlyCost: Double {
            StoragePricing.monthly(standardBytes: standardBytes, deepArchiveBytes: deepArchiveBytes,
                                   deepArchiveObjects: deepArchiveObjects)
        }

        public var storageClass: String {
            switch (standardBytes > 0, deepArchiveBytes > 0) {
            case (true, true): return "Standard + Deep Archive"
            case (false, true): return "Deep Archive"
            default: return "Standard"
            }
        }
    }

    public var checkedAt: Date
    public var lines: [Line]
    /// Buckets that could not be read, with the reason: the rest of the summary still counts.
    public var problems: [String]

    public var monthlyCost: Double { lines.reduce(0) { $0 + $1.monthlyCost } }
    public var bytes: Int64 { lines.reduce(0) { $0 + $1.bytes + $1.oldBytes } }

    public init(checkedAt: Date, lines: [Line], problems: [String] = []) {
        self.checkedAt = checkedAt
        self.lines = lines
        self.problems = problems
    }

    /// The lines of one bucket: every version grouped by area and backup.
    public static func lines(bucket: String, keyPrefix: String?, versions: [StoredVersion],
                             unfinished: [StoredVersion]) -> [Line] {
        var lines: [String: Line] = [:]
        func add(_ version: StoredVersion, area: String, job: String?) {
            let id = area + "\u{0}" + (job ?? "")
            var line = lines[id] ?? Line(bucket: bucket, area: area, job: job)
            if version.isLatest {
                line.objects += 1
                line.bytes += version.size
            } else {
                line.oldObjects += 1
                line.oldBytes += version.size
            }
            if version.storageClass == "DEEP_ARCHIVE" {
                line.deepArchiveBytes += version.size
                line.deepArchiveObjects += 1
            } else {
                line.standardBytes += version.size
            }
            lines[id] = line
        }
        for version in versions {
            let (area, job) = place(version.key, keyPrefix: keyPrefix)
            add(version, area: area, job: job)
        }
        for upload in unfinished { add(upload, area: "unfinished uploads", job: nil) }
        return lines.values.sorted { ($0.area, $0.job ?? "") < ($1.area, $1.job ?? "") }
    }

    /// Area and backup of a key: `<area>/<job>/…`, where history has two levels.
    static func place(_ key: String, keyPrefix: String?) -> (area: String, job: String?) {
        var rest = key
        if let keyPrefix, !keyPrefix.isEmpty {
            let prefix = keyPrefix.hasSuffix("/") ? keyPrefix : keyPrefix + "/"
            if rest.hasPrefix(prefix) { rest.removeFirst(prefix.count) }
        }
        var parts = rest.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count > 1 else { return ("other", nil) }
        var area = parts.removeFirst()
        if area == "history", parts.count > 1 { area += "/" + parts.removeFirst() }
        switch area {
        case "restic", "critico", "archive", "history/monthly", "history/yearly":
            return parts.count > 1 ? (area, parts[0]) : (area, nil)
        default:
            return (area, nil)
        }
    }

    /// Reads every S3 destination of the configuration (each bucket once).
    public static func check(_ config: Configuration, now: Date = Date()) async -> StorageSummary {
        var lines: [Line] = [], problems: [String] = [], seen: Set<String> = []
        for destination in config.destinations where destination.kind == .s3 {
            guard let bucket = destination.bucket, seen.insert(bucket).inserted else { continue }
            do {
                let resolved = try DestinationResolver.resolve(destination)
                guard let store = resolved.store as? S3Store else { continue }
                let versions = try await store.listVersions(prefix: resolved.keyPrefix.map { joinKey($0, "") } ?? "")
                let unfinished = try await store.unfinishedUploads()
                lines += Self.lines(bucket: bucket, keyPrefix: resolved.keyPrefix, versions: versions, unfinished: unfinished)
            } catch {
                problems.append("\(destination.name): \(error)")
            }
        }
        return StorageSummary(checkedAt: now, lines: lines, problems: problems)
    }

    public static func load(from url: URL) -> StorageSummary? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(StorageSummary.self, from: data)
    }

    public func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}
