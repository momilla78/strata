import Foundation

/// Which backups already save a file or folder, read from the configuration with the same
/// rules the scanner follows: under a source, and not left out on the way down. Used by the
/// coverage explorer and by the dots in the editor.
public struct Coverage: Sendable {
    public enum Extent: Sendable, Equatable {
        /// Everything at the path is saved.
        case whole
        /// Only some of it: a subfolder is left out, or only a subfolder is a source.
        case part
        /// None of it, on purpose: it is inside a source, but an exclusion leaves it out.
        case leftOut
    }

    public struct Mark: Sendable, Equatable {
        public let job: String
        public let title: String
        public let profile: ProfileKind
        public let extent: Extent
    }

    struct Rules: Sendable {
        let job: Job
        let roots: [String]
        let patterns: [String]
        let leftOut: [String]

        init(job: Job) {
            self.job = job
            roots = job.sources.map { Coverage.standard(expandTilde($0)) }
            patterns = FileScanner.patterns(job.excludes)
            leftOut = job.excludes.filter(ConfigEditing.isPathExclusion).map { Coverage.standard(ConfigEditing.excludedPath($0)) }
        }

        /// The source that holds `path`, when the scanner would back it up: under it, and
        /// neither `path` nor a folder between them matches an exclusion. The source itself
        /// is never matched, as in the scanner.
        func root(including path: String) -> String? {
            roots.first { root in
                guard path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/") else { return false }
                var current = path
                while current.count > root.count {
                    if FileScanner.isExcluded(current, patterns: patterns) { return false }
                    current = (current as NSString).deletingLastPathComponent
                }
                return true
            }
        }

        func extent(of path: String) -> Extent? {
            let inside = path == "/" ? "/" : path + "/"
            if root(including: path) != nil {
                return leftOut.contains { $0.hasPrefix(inside) } ? .part : .whole
            }
            return roots.contains { $0.hasPrefix(inside) } ? .part : nil
        }

        /// Inside one of the sources, yet not backed up: an exclusion leaves it out.
        func leavesOut(_ path: String) -> Bool {
            roots.contains { path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") } && root(including: path) == nil
        }
    }

    let rules: [Rules]

    public init(jobs: [Job]) {
        rules = jobs.filter { !$0.sources.isEmpty }.map(Rules.init)
    }

    /// The backups that save `path`, whole or in part, leaving out the job named `except`.
    public func marks(for path: String, except: String? = nil) -> [Mark] {
        let path = Self.standard(path)
        return rules.compactMap { rule in
            guard rule.job.name != except, let extent = rule.extent(of: path) else { return nil }
            return Mark(job: rule.job.name, title: rule.job.displayName, profile: rule.job.profile, extent: extent)
        }
    }

    /// The backups whose sources hold `path` but whose exclusions leave it out: it is out
    /// of them on purpose. Each mark has the `.leftOut` extent.
    public func leftOut(for path: String) -> [Mark] {
        let path = Self.standard(path)
        return rules.filter { $0.leavesOut(path) }.map { rule in
            Mark(job: rule.job.name, title: rule.job.displayName, profile: rule.job.profile, extent: .leftOut)
        }
    }

    static func standard(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    /// A folder this new is still being set up: reported from the next day on.
    public static let uncoveredGrace: TimeInterval = 86_400

    /// The folders at the first level of `watched` that no backup saves, whole or in part,
    /// and that no exclusion leaves out on purpose: a folder made in My Drive is in no
    /// backup until one is told about it, and nothing said so (a large video folder sat in no
    /// backup this way, unnoticed). Hidden folders, `ignored` ones and those younger than a day
    /// are skipped. A watched folder that is missing (Drive not running) gives nothing.
    public func uncovered(in watched: [String], ignoring ignored: [String], now: Date = Date()) -> [String] {
        let skip = Set(ignored.map { Self.standard(expandTilde($0)) })
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .creationDateKey]
        return watched.flatMap { folder -> [String] in
            let url = URL(fileURLWithPath: expandTilde(folder))
            let children = (try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])) ?? []
            return children.compactMap { child in
                guard let values = try? child.resourceValues(forKeys: keys), values.isDirectory == true,
                      now.timeIntervalSince(values.creationDate ?? .distantPast) >= Self.uncoveredGrace else { return nil }
                let path = Self.standard(child.path)
                guard !skip.contains(path), marks(for: path).isEmpty, leftOut(for: path).isEmpty else { return nil }
                return path
            }
        }
        .sorted()
    }
}

/// What every folder and file of a scanned tree holds, for the explorer's dots and filter:
/// the backups (and their kinds) of at least one file under it, and of every file under it.
/// Worked out once, from the top down, with the rules of `Coverage` (and so of the scanner).
/// Unlike `Coverage.marks`, it counts file by file: a folder saved whole but for its `*.tmp`
/// files is saved in part.
public struct CoverageMap: Sendable {
    public struct Kinds: OptionSet, Sendable, Hashable {
        public let rawValue: UInt64
        public init(rawValue: UInt64) { self.rawValue = rawValue }

        public static let attivo = Kinds(rawValue: 1)
        public static let critico = Kinds(rawValue: 2)
        public static let archivio = Kinds(rawValue: 4)
        /// Inside a backup's source, but left out by one of its exclusions.
        public static let leftOut = Kinds(rawValue: 8)
        /// In no backup at all.
        public static let nowhere = Kinds(rawValue: 16)
        static let every = Kinds(rawValue: .max)
        /// The backup at position `index` of `jobs`.
        static func job(_ index: Int) -> Kinds { Kinds(rawValue: 1 << UInt64(8 + index)) }

        public static func profile(_ profile: ProfileKind) -> Kinds {
            switch profile {
            case .attivo: return .attivo
            case .critico: return .critico
            case .archivio: return .archivio
            }
        }
    }

    /// By node index: the kinds of at least one file under it (the file itself for a file).
    public let some: [Kinds]
    /// By node index: the kinds every file under it has.
    public let every: [Kinds]
    /// The backups, in the order of their bits.
    public let jobs: [Job]

    /// What a row's dots show: each backup that saves some of it, then what is left out on
    /// purpose and what is in no backup, each for all of it or only a part.
    public struct Dots: Sendable, Equatable {
        public var marks: [Coverage.Mark] = []
        /// One per kind of backup, in the order of `ProfileKind`: whole when every file is
        /// saved by a backup of that kind, even if by different ones.
        public var profiles: [(profile: ProfileKind, extent: Coverage.Extent)] = []
        public var leftOut: Coverage.Extent?
        public var nowhere: Coverage.Extent?
        public init(marks: [Coverage.Mark] = [], leftOut: Coverage.Extent? = nil, nowhere: Coverage.Extent? = nil) {
            self.marks = marks
            self.leftOut = leftOut
            self.nowhere = nowhere
            // Without the map, from the marks: whole when one backup of the kind saves it all.
            profiles = ProfileKind.allCases.compactMap { profile in
                let of = marks.filter { $0.profile == profile }
                return of.isEmpty ? nil : (profile, of.contains { $0.extent == .whole } ? .whole : .part)
            }
        }

        public static func == (lhs: Dots, rhs: Dots) -> Bool {
            lhs.marks == rhs.marks && lhs.leftOut == rhs.leftOut && lhs.nowhere == rhs.nowhere
                && lhs.profiles.map(\.profile) == rhs.profiles.map(\.profile)
                && lhs.profiles.map(\.extent) == rhs.profiles.map(\.extent)
        }
    }

    /// Worked out for `tree`, or for one with the same number of nodes: an older map must not
    /// be read with the indexes of a new scan.
    public func fits(_ tree: FileTree) -> Bool { some.count == tree.nodes.count }

    public func dots(at index: Int) -> Dots {
        let (some, every) = (self.some[index], self.every[index])
        func extent(_ kind: Kinds) -> Coverage.Extent? {
            some.contains(kind) ? (every.contains(kind) ? .whole : .part) : nil
        }
        let marks = jobs.enumerated().compactMap { r, job in
            extent(.job(r)).map { Coverage.Mark(job: job.name, title: job.displayName, profile: job.profile, extent: $0) }
        }
        var dots = Dots(marks: marks, leftOut: extent(.leftOut), nowhere: extent(.nowhere))
        dots.profiles = ProfileKind.allCases.compactMap { profile in extent(.profile(profile)).map { (profile, $0) } }
        return dots
    }

    private enum Place { case outside, inside, excluded }

    /// How much of what is under a folder each kind holds, file by file.
    public struct Totals: Sendable, Equatable {
        public struct Amount: Sendable, Equatable {
            public var files = 0
            public var bytes: Int64 = 0
        }
        /// Saved by at least one backup.
        public var backedUp = Amount()
        public var leftOut = Amount()
        public var nowhere = Amount()
        /// By profile; a file saved by two kinds counts in both.
        public var byProfile: [ProfileKind: Amount] = [:]
    }

    public func totals(under index: Int, in tree: FileTree) -> Totals {
        var totals = Totals()
        for file in tree.files(under: index) {
            let kinds = every[file], size = tree.nodes[file].item?.size ?? 0
            func add(_ amount: inout Totals.Amount) { amount.files += 1; amount.bytes += size }
            if kinds.contains(.nowhere) { add(&totals.nowhere) } else if kinds.contains(.leftOut) { add(&totals.leftOut) } else {
                add(&totals.backedUp)
                for profile in ProfileKind.allCases where kinds.contains(.profile(profile)) {
                    add(&totals.byProfile[profile, default: Totals.Amount()])
                }
            }
        }
        return totals
    }

    /// The bit of one backup, to ask what it saves.
    public func kind(ofJob name: String) -> Kinds? {
        jobs.firstIndex { $0.name == name }.map(Kinds.job)
    }

    /// By node index: the bytes of the files under it that are all of `kind`.
    public func bytes(of kind: Kinds, in tree: FileTree) -> [Int64] {
        var result = [Int64](repeating: 0, count: tree.nodes.count)
        for index in tree.nodes.indices.reversed() {
            let node = tree.nodes[index]
            if !node.isDirectory, every[index].contains(kind) { result[index] = node.item?.size ?? 0 }
            if let parent = node.parent { result[parent] += result[index] }
        }
        return result
    }

    /// Throws `CancellationError` when the task is cancelled.
    public init(tree: FileTree, coverage: Coverage) throws {
        // 8 bits for the kinds, the rest one per backup.
        let rules = Array(coverage.rules.prefix(56)), nodes = tree.nodes, count = rules.count
        let roots = rules.map { Set($0.roots) }
        // Where each node stands for each backup, from its parent's place: a parent comes
        // before its children in the tree.
        var places = [Place](repeating: .outside, count: nodes.count * count)
        var own = [Kinds](repeating: [], count: nodes.count)
        for index in nodes.indices {
            if index % 10_000 == 0 { try Task.checkCancellation() }
            let node = nodes[index]
            var kinds: Kinds = [], excluded = false
            for (r, rule) in rules.enumerated() {
                let parent = node.parent.map { places[$0 * count + r] } ?? .outside
                let place: Place
                if roots[r].contains(node.path) {
                    place = .inside                                     // a source is never matched
                } else {
                    switch parent {
                    case .outside: place = .outside
                    case .excluded: place = .excluded
                    case .inside: place = FileScanner.isExcluded(node.path, patterns: rule.patterns) ? .excluded : .inside
                    }
                }
                places[index * count + r] = place
                if place == .inside { kinds.formUnion([.profile(rule.job.profile), .job(r)]) }
                if place == .excluded { excluded = true }
            }
            own[index] = kinds.isEmpty ? (excluded ? .leftOut : .nowhere) : kinds
        }
        // Folders from their files, from the bottom up: a child comes after its parent.
        var some = own, every = own
        for index in nodes.indices.reversed() where nodes[index].isDirectory && !nodes[index].children.isEmpty {
            var any: Kinds = [], all = Kinds.every
            for child in nodes[index].children {
                any.formUnion(some[child])
                all.formIntersection(every[child])
            }
            some[index] = any
            every[index] = all
        }
        self.some = some
        self.every = every
        jobs = rules.map(\.job)
    }
}

/// A folder or file to back up, with what to leave out inside it (absolute paths).
public struct Pick: Sendable, Equatable {
    public let path: String
    public let excludes: [String]

    public init(path: String, excludes: [String] = []) {
        self.path = path
        self.excludes = excludes
    }
}

extension TreeSelection {
    /// The ticks under `top` as sources: a fully ticked folder is one source; a partly ticked
    /// one is a source with exclusions, or its ticked parts as separate sources, whichever
    /// needs fewer entries. Nothing above `top` is picked: only what is under it was listed,
    /// and a folder above it would bring in everything else it holds.
    public func picks(in tree: FileTree, under top: Int) -> [Pick] {
        var exclusionCounts: [Int: Int] = [:], separateCounts: [Int: Int] = [:]
        func exclusionCount(_ index: Int) -> Int {
            if let known = exclusionCounts[index] { return known }
            let count = tree.nodes[index].children.reduce(0) { total, child in
                switch state(of: child, in: tree) {
                case .all: return total
                case .none: return total + 1
                case .some: return total + exclusionCount(child)
                }
            }
            exclusionCounts[index] = count
            return count
        }
        func separateCount(_ index: Int) -> Int {
            if let known = separateCounts[index] { return known }
            let count = tree.nodes[index].children.reduce(0) { total, child in
                switch state(of: child, in: tree) {
                case .all: return total + 1
                case .none: return total
                case .some: return total + min(1 + exclusionCount(child), separateCount(child))
                }
            }
            separateCounts[index] = count
            return count
        }
        func exclusions(_ index: Int) -> [String] {
            tree.nodes[index].children.flatMap { child -> [String] in
                switch state(of: child, in: tree) {
                case .all: return []
                case .none: return [tree.nodes[child].path]
                case .some: return exclusions(child)
                }
            }
        }
        var result: [Pick] = []
        func emit(_ index: Int, isTop: Bool) {
            switch state(of: index, in: tree) {
            case .none: return
            case .all: result.append(Pick(path: tree.nodes[index].path))
            case .some:
                if !isTop, tree.nodes[index].isDirectory, 1 + exclusionCount(index) < separateCount(index) {
                    result.append(Pick(path: tree.nodes[index].path, excludes: exclusions(index)))
                } else {
                    tree.nodes[index].children.forEach { emit($0, isTop: false) }
                }
            }
        }
        emit(top, isTop: true)
        return result
    }
}

extension FileTree {
    /// Lists `folder` on disk, hidden files included, without links and without the clutter
    /// macOS adds (`.DS_Store`…). Reads names and sizes only: an online-only Drive file is not
    /// downloaded. Throws `CancellationError` when the task is cancelled.
    public static func scan(_ folder: URL, progress: @Sendable (Int) -> Void = { _ in }) throws -> FileTree {
        try scan([folder], progress: progress)
    }

    /// Several folders (a job's sources) in one tree; a source that is a file is listed as
    /// one. Throws when one of them cannot be read.
    public static func scan(_ folders: [URL], progress: @Sendable (Int) -> Void = { _ in }) throws -> FileTree {
        var items: [BackupItem] = []
        for folder in folders {
            let root = folder.standardizedFileURL
            let values = try? root.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            if values?.isDirectory == false {
                items.append(BackupItem(path: root.path, size: Int64(values?.fileSize ?? 0)))
            } else {
                try list(root, into: &items, progress: progress)
            }
        }
        try Task.checkCancellation()
        return FileTree(items: items)
    }

    private static func list(_ root: URL, into items: inout [BackupItem], progress: @Sendable (Int) -> Void) throws {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [],
                                                              errorHandler: { _, _ in true }) else {
            throw CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: root.path])
        }
        items.append(BackupItem(path: root.path, size: 0, isDirectory: true))
        while let url = enumerator.nextObject() as? URL {
            if items.count % 1000 == 0 {
                try Task.checkCancellation()
                progress(items.count)
            }
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isSymbolicLink != true else { continue }
            if builtinExcludes.contains(url.lastPathComponent) {
                if values.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            if values.isDirectory == true {
                items.append(BackupItem(path: url.standardizedFileURL.path, size: 0, isDirectory: true))
            } else if values.isRegularFile == true {
                items.append(BackupItem(path: url.standardizedFileURL.path, size: Int64(values.fileSize ?? 0)))
            }
        }
    }
}

extension ConfigEditing {
    public struct Addition: Sendable {
        public var job: Job
        /// Picks that now go into the job.
        public var added: [String] = []
        /// Picks the job already saved.
        public var alreadyIn: [String] = []
        /// Picks left out by a folder exclusion or a pattern of the job: they are changed in
        /// its editor, not here, so an exclusion is never widened by accident.
        public var blocked: [String] = []
    }

    /// Picks as config.json writes them: sources with `~`, exclusions with `~` and glob
    /// characters escaped.
    public static func configForm(_ picks: [Pick]) -> (sources: [String], excludes: [String]) {
        (picks.map { displayPath(URL(fileURLWithPath: $0.path)) },
         picks.flatMap(\.excludes).map { escapingGlob(displayPath(URL(fileURLWithPath: $0))) })
    }

    /// `job` with `picks` added: a new source each, or the exact exclusion of that path removed
    /// when it sits inside a source. Nothing already in the job changes.
    public static func adding(_ picks: [Pick], to job: Job) -> Addition {
        var result = Addition(job: job)
        for pick in picks {
            let path = Coverage.standard(pick.path)
            let rules = Coverage.Rules(job: result.job)
            if rules.root(including: path) != nil {
                result.alreadyIn.append(path)
                continue
            }
            let form = configForm([pick])
            let insideSource = rules.roots.contains { path.hasPrefix($0 + "/") }
            var candidate = result.job
            if insideSource {
                candidate.excludes = setExcluded(URL(fileURLWithPath: path), false, in: candidate.excludes) + form.excludes
                guard Coverage.Rules(job: candidate).root(including: path) != nil else {
                    result.blocked.append(path)
                    continue
                }
            } else {
                candidate.sources += form.sources
                candidate.excludes += form.excludes
            }
            result.job = candidate
            result.added.append(path)
        }
        return result
    }
}
