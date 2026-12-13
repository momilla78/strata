import Foundation

/// One file inside a bundle, as recorded in the bundle's manifest.
public struct ManifestEntry: Codable, Equatable, Sendable {
    public let path: String
    public let size: Int64
    public let modified: Date
    public let sha256: String
    public let problem: String?
}

/// Describes one encrypted bundle. Uploaded encrypted next to it, in S3 Standard, so the
/// content of the archive can be browsed without restoring anything from Deep Archive.
public struct Manifest: Codable, Equatable, Sendable {
    public let job: String
    public let bundleId: String
    public let createdAt: Date
    /// SHA-256 and size of the encrypted bundle as uploaded.
    public let bundleSHA256: String
    public let bundleSize: Int64
    public let entries: [ManifestEntry]
}

public struct PlannedBundle: Codable, Equatable, Sendable {
    public let id: String
    public let files: [FileEntry]
    public var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }
}

public struct ArchivePlan: Codable, Equatable, Sendable {
    public let createdAt: Date
    public let bundles: [PlannedBundle]
}

/// What is already safe in the archive: path → size and date of the version uploaded.
/// A file appears again in a plan only if it is new or has changed since.
public struct ArchiveCatalog: Codable, Sendable {
    public struct Item: Codable, Equatable, Sendable {
        public let size: Int64
        public let modified: Date
        public let bundleId: String
    }

    public var items: [String: Item] = [:]

    public init() {}

    public func isArchived(_ file: FileEntry) -> Bool {
        guard let item = items[file.path] else { return false }
        return item.size == file.size && abs(item.modified.timeIntervalSince(file.modified)) < 1
    }

    public mutating func record(_ manifest: Manifest) {
        for entry in manifest.entries where entry.problem == nil {
            items[entry.path] = Item(size: entry.size, modified: entry.modified, bundleId: manifest.bundleId)
        }
    }
}

public enum ArchivePlanner {
    /// Orders files by the job's priority folders, then groups them into bundles of about
    /// `targetBytes`. A file larger than the target gets a bundle of its own.
    public static func plan(files: [FileEntry], priority: [String], targetBytes: Int64,
                            now: Date = Date()) -> ArchivePlan {
        let prefixes = priority.map { URL(fileURLWithPath: expandTilde($0)).standardizedFileURL.path }
        func rank(_ file: FileEntry) -> Int {
            prefixes.firstIndex { file.path == $0 || file.path.hasPrefix($0 + "/") } ?? prefixes.count
        }
        let ordered = files.sorted { lhs, rhs in
            let (l, r) = (rank(lhs), rank(rhs))
            return l == r ? lhs.path < rhs.path : l < r
        }
        let stamp = bundleStamp(now)
        var bundles: [PlannedBundle] = []
        var current: [FileEntry] = []
        var currentBytes: Int64 = 0
        func close() {
            guard !current.isEmpty else { return }
            bundles.append(PlannedBundle(id: String(format: "%@-%04d", stamp, bundles.count + 1), files: current))
            current = []
            currentBytes = 0
        }
        for file in ordered {
            if !current.isEmpty && currentBytes + file.size > targetBytes { close() }
            current.append(file)
            currentBytes += file.size
        }
        close()
        return ArchivePlan(createdAt: now, bundles: bundles)
    }

    static func bundleStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss"
        return formatter.string(from: date)
    }
}
