import Foundation

/// One file or folder stored in a backup, as listed for browsing.
public struct BackupItem: Sendable, Equatable {
    public let path: String
    public let size: Int64
    public let isDirectory: Bool
    /// Archivio only: the bundle that holds the file.
    public let bundleId: String?

    public init(path: String, size: Int64, isDirectory: Bool = false, bundleId: String? = nil) {
        self.path = path
        self.size = size
        self.isDirectory = isDirectory
        self.bundleId = bundleId
    }
}

/// The files of a backup (or of a folder on disk) as a tree, built once from a flat list.
/// Nodes are addressed by index, so a tree of hundreds of thousands of files stays cheap
/// to walk and to select from. Shared by every view that shows folders and files.
public struct FileTree: Sendable {
    public struct Node: Sendable {
        public let path: String
        public let name: String
        public let isDirectory: Bool
        public let parent: Int?
        /// Files only: the item it came from.
        public let item: BackupItem?
        public internal(set) var children: [Int] = []
        /// Folders: total of the files inside, at any depth.
        public internal(set) var size: Int64 = 0
        public internal(set) var fileCount = 0
    }

    public private(set) var nodes: [Node]
    private var indexByPath: [String: Int]

    public static let root = 0

    public init(items: [BackupItem]) {
        nodes = [Node(path: "/", name: "/", isDirectory: true, parent: nil, item: nil)]
        indexByPath = ["/": 0]
        for item in items {
            let path = Self.normalised(item.path)
            guard path != "/" else { continue }
            if item.isDirectory {
                _ = folder(path)
            } else if indexByPath[path] == nil {
                let parent = folder((path as NSString).deletingLastPathComponent)
                let index = nodes.count
                nodes.append(Node(path: path, name: (path as NSString).lastPathComponent, isDirectory: false,
                                  parent: parent, item: item))
                nodes[parent].children.append(index)
                indexByPath[path] = index
                var up: Int? = parent
                while let current = up {
                    nodes[current].size += item.size
                    nodes[current].fileCount += 1
                    up = nodes[current].parent
                }
            }
        }
        let all = nodes
        for index in nodes.indices where all[index].isDirectory {
            nodes[index].children.sort { lhs, rhs in
                let (l, r) = (all[lhs], all[rhs])
                if l.isDirectory != r.isDirectory { return l.isDirectory }
                return l.name.localizedStandardCompare(r.name) == .orderedAscending
            }
        }
    }

    /// The index of a folder, created with its parents when missing.
    private mutating func folder(_ path: String) -> Int {
        if let index = indexByPath[path] { return index }
        let parent = folder((path as NSString).deletingLastPathComponent)
        let index = nodes.count
        nodes.append(Node(path: path, name: (path as NSString).lastPathComponent, isDirectory: true,
                          parent: parent, item: nil))
        nodes[parent].children.append(index)
        indexByPath[path] = index
        return index
    }

    static func normalised(_ path: String) -> String {
        let absolute = path.hasPrefix("/") ? path : "/" + path
        return absolute.count > 1 && absolute.hasSuffix("/") ? String(absolute.dropLast()) : absolute
    }

    public func index(of path: String) -> Int? { indexByPath[Self.normalised(path)] }

    /// Where browsing starts: the deepest folder above everything, so that a backup of
    /// `/Users/me/Library/Mail` does not open on five levels of single folders.
    public var top: Int {
        var current = Self.root
        while nodes[current].children.count == 1, let only = nodes[current].children.first, nodes[only].isDirectory {
            current = only
        }
        return current
    }

    /// The bytes of a file, or of everything inside a folder.
    public func bytes(of index: Int) -> Int64 {
        nodes[index].isDirectory ? nodes[index].size : nodes[index].item?.size ?? 0
    }

    public func depth(of index: Int) -> Int {
        var depth = 0, up = nodes[index].parent
        while let current = up { depth += 1; up = nodes[current].parent }
        return depth
    }

    /// The files at any depth under `index` (the node itself when it is a file).
    public func files(under index: Int) -> [Int] {
        var result: [Int] = [], stack = [index]
        while let current = stack.popLast() {
            if nodes[current].isDirectory { stack.append(contentsOf: nodes[current].children) } else { result.append(current) }
        }
        return result
    }

    /// Files and folders whose name contains `text` (case-insensitive), at most `limit`.
    public func search(_ text: String, limit: Int = 500) -> [Int] {
        let needle = text.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return [] }
        var result: [Int] = []
        for index in nodes.indices.dropFirst() where nodes[index].name.localizedCaseInsensitiveContains(needle) {
            result.append(index)
            if result.count == limit { break }
        }
        return result
    }
}

/// Ticks on a FileTree, kept per file: a folder is ticked when all its files are, partly
/// when some are. Counts are kept per folder, so showing the state of a row costs nothing.
public struct TreeSelection: Sendable, Equatable {
    public enum State: Sendable { case none, some, all }

    public private(set) var files: Set<Int> = []
    private var counts: [Int: Int] = [:]

    public init() {}

    public func state(of index: Int, in tree: FileTree) -> State {
        let node = tree.nodes[index]
        if !node.isDirectory { return files.contains(index) ? .all : .none }
        let count = counts[index] ?? 0
        return count == 0 ? .none : (count == node.fileCount ? .all : .some)
    }

    /// Ticks or unticks the files under `index`; with `only`, just the files it accepts (the
    /// explorer's filter: "tick what is not backed up" in one click).
    public mutating func set(_ index: Int, _ selected: Bool, in tree: FileTree, only: ((Int) -> Bool)? = nil) {
        for file in tree.files(under: index) where only?(file) ?? true {
            guard selected ? files.insert(file).inserted : files.remove(file) != nil else { continue }
            var up = tree.nodes[file].parent
            while let current = up {
                counts[current, default: 0] += selected ? 1 : -1
                up = tree.nodes[current].parent
            }
        }
    }

    /// A ticked or partly ticked row goes to nothing; an unticked one to everything.
    /// With `only`, the files it accepts are all ticked when one of them is not, and all
    /// unticked otherwise.
    public mutating func toggle(_ index: Int, in tree: FileTree, only: ((Int) -> Bool)? = nil) {
        if let only {
            let selecting = tree.files(under: index).contains { only($0) && !files.contains($0) }
            set(index, selecting, in: tree, only: only)
        } else {
            set(index, state(of: index, in: tree) == .none, in: tree)
        }
    }

    public var isEmpty: Bool { files.isEmpty }

    public func bytes(in tree: FileTree) -> Int64 {
        files.reduce(0) { $0 + (tree.nodes[$1].item?.size ?? 0) }
    }

    /// The fewest paths that name exactly the ticked files: a fully ticked folder is one
    /// path instead of all its files.
    public func coveringPaths(in tree: FileTree) -> [String] {
        var result: [String] = []
        func walk(_ index: Int) {
            switch state(of: index, in: tree) {
            case .none: return
            case .all: result.append(tree.nodes[index].path)
            case .some: tree.nodes[index].children.forEach(walk)
            }
        }
        walk(FileTree.root)
        return result
    }

    /// The ticked files, as items.
    public func items(in tree: FileTree) -> [BackupItem] {
        files.compactMap { tree.nodes[$0].item }
    }
}
