import Foundation

public struct FileEntry: Codable, Equatable, Sendable {
    public let path: String
    public let size: Int64
    public let modified: Date
    public let mode: Int
    /// Online only when scanned (a Google Drive file not downloaded to the Mac): reading it
    /// downloads it, and the archive frees the local copy again once it is uploaded.
    /// nil in plans written before it existed.
    public var onlineOnly: Bool?

    public init(path: String, size: Int64, modified: Date, mode: Int = 0o644, onlineOnly: Bool? = nil) {
        self.path = path
        self.size = size
        self.modified = modified
        self.mode = mode
        self.onlineOnly = onlineOnly
    }

    /// The name inside a tar archive: the absolute path without its leading slash, so a
    /// restore recreates the original layout under the chosen folder.
    public var archiveName: String { String(path.drop(while: { $0 == "/" })) }
}

/// A symbolic link: where it is and what it points to, as written in the link.
public struct LinkEntry: Equatable, Sendable {
    public let path: String
    public let target: String
    public let modified: Date

    public var archiveName: String { String(path.drop(while: { $0 == "/" })) }
}

public struct ScanResult: Sendable {
    public var files: [FileEntry] = []
    /// Folders or files that could not be read. Never dropped silently: they end up in the
    /// run report and in the notification.
    public var problems: [String] = []
    /// Symbolic links, never followed. Critico and the monthly history store them as links;
    /// Archivio only counts them in its report.
    public var links: [LinkEntry] = []

    public var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }
}

/// Folder-level clutter macOS creates on every volume. Not user data, and excluded from
/// every profile.
/// No real file is this big (1 PiB): a size above it is a file system artefact.
let implausibleSize: Int64 = 1 << 50

public let builtinExcludes = [".DS_Store", ".Spotlight-V100", ".Trashes", ".fseventsd",
                              ".TemporaryItems", ".DocumentRevisions-V100", ".localized"]

/// Walks the sources, hidden files included (`~/.claude` is the reason this tool exists).
public enum FileScanner {
    /// The job's patterns plus the built-in ones, with "~/…" spelt out: neither fnmatch nor
    /// restic expands it, and a pattern written like the sources would never match.
    public static func patterns(_ excludes: [String]) -> [String] {
        excludes.map(expandTilde) + builtinExcludes
    }

    /// Why a source gives nothing to back up: it is not there, or it is a symbolic link, which
    /// neither this scanner nor restic follows. Nil when it can be read as it is.
    static func unusable(source: String) -> String? {
        let path = URL(fileURLWithPath: expandTilde(source)).standardizedFileURL.path
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil {
            return "\(path): is a symbolic link, use the folder it points to"
        }
        return FileManager.default.fileExists(atPath: path) ? nil : "\(path): not found (disk not connected?)"
    }

    public static func scan(sources: [String], excludes: [String]) -> ScanResult {
        var result = ScanResult()
        let patterns = patterns(excludes)
        for source in sources {
            let root = URL(fileURLWithPath: expandTilde(source)).standardizedFileURL
            var isDir: ObjCBool = false
            if let problem = unusable(source: source) {
                result.problems.append(problem)
                continue
            }
            _ = FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir)
            if !isDir.boolValue {
                if let entry = entry(for: root) { result.files.append(entry) }
                continue
            }
            walk(root, patterns: patterns, into: &result)
        }
        // Two sources may overlap: archive each file once.
        var seen = Set<String>()
        result.files = result.files.filter { seen.insert($0.path).inserted }
        result.links = result.links.filter { seen.insert($0.path).inserted }
        return result
    }

    private static func walk(_ root: URL, patterns: [String], into result: inout ScanResult) {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey,
                                      .fileSizeKey, .contentModificationDateKey]
        var errors: [String] = []
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys, options: [],
            errorHandler: { url, error in
                errors.append("\(url.path): \(error.localizedDescription)")
                return true
            }) else {
            result.problems.append("\(root.path): cannot be listed")
            return
        }
        while let url = enumerator.nextObject() as? URL {
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else {
                result.problems.append("\(url.path): attributes unreadable")
                continue
            }
            if isExcluded(url.path, patterns: patterns) {
                // Only for a folder: on a file, skipDescendants skips the folder listed
                // before it, and a .DS_Store would hide a whole sibling folder.
                if values.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            if values.isDirectory == true, isMarkedNotToBackUp(url) {
                enumerator.skipDescendants()
                continue
            }
            if values.isSymbolicLink == true {
                do {
                    let target = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
                    result.links.append(LinkEntry(path: url.standardizedFileURL.path, target: target,
                                                  modified: values.contentModificationDate ?? Date(timeIntervalSince1970: 0)))
                } catch {
                    result.problems.append("\(url.path): symbolic link unreadable")
                }
                continue
            }
            guard values.isRegularFile == true, let entry = entry(for: url) else { continue }
            // Google Drive shows some old packages (.framework) as a file of 2^56 bytes.
            guard entry.size < implausibleSize else {
                result.problems.append("\(url.path): the file system reports an impossible size, skipped")
                continue
            }
            result.files.append(entry)
        }
        result.problems += errors
    }

    static func entry(for url: URL) -> FileEntry? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attributes[.type] as? FileAttributeType) == .typeRegular else { return nil }
        return FileEntry(path: url.standardizedFileURL.path,
                         size: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
                         modified: attributes[.modificationDate] as? Date ?? Date(timeIntervalSince1970: 0),
                         mode: (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o644,
                         onlineOnly: isOnlineOnly(url.path) ? true : nil)
    }

    /// SF_DATALESS: the file exists on the Mac only as a placeholder of its cloud copy.
    static func isOnlineOnly(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_flags & 0x4000_0000 != 0
    }

    /// Inside a cloud folder (Google Drive, iCloud Drive): a file there can go back to being
    /// online only.
    public static func isInCloudFolder(_ path: String) -> Bool {
        path.hasPrefix(UserAccount.home + "/Library/CloudStorage/")
    }

    /// Lets this process download online-only files and folders when it reads them, as the
    /// launchd agent runs in the background. Once per process, before scanning.
    public static func allowCloudDownloads() {
        _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS,
                           IOPOL_MATERIALIZE_DATALESS_FILES_ON)
    }

    /// The same markers restic honours with `--exclude-if-present .nobackup` and
    /// `--exclude-caches`: a `.nobackup` file placed by you, or a cache directory tagged
    /// with the CACHEDIR.TAG standard (https://bford.info/cachedir/).
    public static let noBackupMarker = ".nobackup"
    static let cacheTagSignature = "Signature: 8a477f597d28d172789f06886806bc55"

    static func isMarkedNotToBackUp(_ directory: URL) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: directory.appendingPathComponent(noBackupMarker).path) { return true }
        guard let handle = FileHandle(forReadingAtPath: directory.appendingPathComponent("CACHEDIR.TAG").path) else {
            return false
        }
        defer { try? handle.close() }
        let head = handle.readData(ofLength: cacheTagSignature.utf8.count)
        return head == Data(cacheTagSignature.utf8)
    }

    /// A pattern matches the file name or the whole path (`*.tmp`, `.DS_Store`,
    /// `/Users/me/Library/Caches/*`).
    public static func isExcluded(_ path: String, patterns: [String]) -> Bool {
        let name = (path as NSString).lastPathComponent
        return patterns.contains { pattern in
            fnmatch(pattern, name, 0) == 0 || fnmatch(pattern, path, 0) == 0
        }
    }
}

/// Gives the space of downloaded online-only files back to the Mac once they are in an
/// encrypted bundle; they stay in the cloud. Works in the background, several files at a
/// time, while the archive goes on: one by one, through fileproviderd, it ran at about 1.5
/// files a second, and a bundle of 12,000 small files looked stuck for two hours.
public actor LocalCopyFreer {
    public typealias Evict = @Sendable (String) throws -> Void

    /// Files given back at the same time.
    static let width = 8
    public static let evictFromCloudFolder: Evict = { path in
        try FileManager.default.evictUbiquitousItem(at: URL(fileURLWithPath: path))
    }

    private let evict: Evict
    private var queued: [String] = []
    private var running: Task<Void, Never>?
    /// Path → why it could not be given back, from the last try.
    public private(set) var failed: [String: String] = [:]

    public init(evict: @escaping Evict = LocalCopyFreer.evictFromCloudFolder) {
        self.evict = evict
    }

    public func add(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        queued += paths
        if running == nil { running = Task { await work() } }
    }

    public var isBusy: Bool { running != nil }

    /// Waits until everything added so far has been tried.
    public func drain() async {
        while let task = running { await task.value }
    }

    /// Waits, then tries once more what failed: a file still being read by Drive often
    /// gives way a moment later. Returns what still failed.
    public func finish() async -> [String: String] {
        await drain()
        add(Array(failed.keys))
        await drain()
        return failed
    }

    private func work() async {
        while !queued.isEmpty {
            let batch = queued
            queued = []
            for (path, problem) in await Self.evictAll(batch, evict) { failed[path] = problem }
        }
        running = nil
    }

    /// On GCD threads, not the Swift concurrency pool: each call blocks until fileproviderd
    /// answers, and the upload must keep its threads.
    private static func evictAll(_ paths: [String], _ evict: @escaping Evict) async -> [(String, String?)] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let results = UnsafeMutableBufferPointer<String?>.allocate(capacity: paths.count)
                results.initialize(repeating: nil)
                let chunk = (paths.count + width - 1) / width
                DispatchQueue.concurrentPerform(iterations: width) { worker in
                    let start = worker * chunk
                    guard start < paths.count else { return }
                    for index in start..<min(start + chunk, paths.count) {
                        do { try evict(paths[index]) } catch { results[index] = error.localizedDescription }
                    }
                }
                let pairs = paths.indices.map { (paths[$0], results[$0]) }
                results.deallocate()
                continuation.resume(returning: pairs)
            }
        }
    }
}
