import BackupCore
import SwiftUI

/// What a FileTreeView does where it is used. The restore browser turns everything on; the
/// coverage explorer and the editor turn on only what they need.
struct FileTreeOptions {
    /// Down to single files, or folders only.
    var showsFiles = true
    /// A tick on every row.
    var selectable = true
    /// Size (and number of files for a folder) at the end of each row.
    var showsSizes = true
    /// A dot per backup that already saves the row, whole or in part.
    var coverage: Coverage?
    /// With `coverage`: a dot for what no backup saves (red) and for what a backup leaves out
    /// on purpose (yellow). The editor shows only the backups, not the gaps.
    var showsGaps = false
    /// The dots worked out file by file, when ready: a folder with saved and unsaved files
    /// gets a half dot for each. Until then, `coverage` alone.
    var map: CoverageMap?
    /// With `map`, only the rows that hold this kind: the highest folder that is all of it,
    /// and the folders on the way to it, greyed. A tick then takes only the files of it.
    var filter: CoverageMap.Kinds?
    /// Bytes saved per node by one backup, in its colour: rows biggest first, each with a
    /// thin bar as long as its share of the folder, coloured for what is saved and yellow for
    /// what is left out.
    var sizeBar: (saved: [Int64], tint: Color)?
    /// What a tick does, for VoiceOver: "Restore Foto", "Select Foto".
    var tickVerb = "Restore"
}

/// Folders and files of a FileTree, with ticks that follow their content: a folder is ticked
/// when all its files are, partly when some are. Only the open folders are drawn, so a tree
/// of hundreds of thousands of files costs what is on screen.
struct FileTreeView: View {
    let tree: FileTree
    @Binding var selection: TreeSelection
    var options = FileTreeOptions()
    /// Not empty: a flat list of the matching names instead of the tree.
    var searchText = ""
    @ViewState private var expanded: Set<Int> = []

    private struct Row: Identifiable {
        let index: Int
        let depth: Int
        let showsLocation: Bool
        var id: Int { index }
    }

    var body: some View {
        let rows = searchText.isEmpty ? treeRows() : searchRows()
        Group {
            if rows.isEmpty {
                ContentUnavailableView(!searchText.isEmpty ? "No matches" : filtering != nil ? "None of this kind here"
                                           : "Nothing here",
                                       systemImage: searchText.isEmpty ? "folder" : "magnifyingglass")
            } else {
                List(rows) { row in
                    FileTreeRow(tree: tree, index: row.index, depth: row.depth, options: options,
                                location: row.showsLocation ? location(of: row.index) : nil,
                                isExpanded: isOpen(row.index), isWayThrough: isWayThrough(row.index),
                                state: selection.state(of: row.index, in: tree),
                                toggleExpanded: { toggleExpanded(row.index) },
                                toggleSelected: { selection.toggle(row.index, in: tree, only: onlyOfKind) })
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
            }
        }
        // What is open depends on the filter: start each one from its own default.
        .onChange(of: options.filter) { expanded = [] }
    }

    private func treeRows() -> [Row] {
        var rows: [Row] = []
        func add(_ children: [Int], depth: Int) {
            for child in ordered(children) where (options.showsFiles || tree.nodes[child].isDirectory) && holdsKind(child) {
                rows.append(Row(index: child, depth: depth, showsLocation: false))
                if isOpen(child) { add(tree.nodes[child].children, depth: depth + 1) }
            }
        }
        add(tree.nodes[tree.top].children, depth: 0)
        return rows
    }

    /// With size bars, biggest first; otherwise folders, then files, by name.
    private func ordered(_ children: [Int]) -> [Int] {
        guard options.sizeBar != nil else { return children }
        return children.sorted { tree.bytes(of: $0) > tree.bytes(of: $1) }
    }

    private func searchRows() -> [Row] {
        tree.search(searchText)
            .filter { (options.showsFiles || tree.nodes[$0].isDirectory) && holdsKind($0) }
            .map { Row(index: $0, depth: 0, showsLocation: true) }
    }

    private var filtering: (map: CoverageMap, kind: CoverageMap.Kinds)? {
        guard let map = options.map, let kind = options.filter else { return nil }
        return (map, kind)
    }

    private func holdsKind(_ index: Int) -> Bool {
        filtering.map { $0.map.some[index].contains($0.kind) } ?? true
    }

    /// Filtered, a folder with only some of the kind: shown to reach what is inside.
    private func isWayThrough(_ index: Int) -> Bool {
        filtering.map { !$0.map.every[index].contains($0.kind) } ?? false
    }

    /// Filtered, the folders on the way are open and the ones all of the kind closed, so
    /// the highest of them show at once; a click flips either.
    private func isOpen(_ index: Int) -> Bool {
        isWayThrough(index) != expanded.contains(index)
    }

    private var onlyOfKind: ((Int) -> Bool)? {
        filtering.map { filter in { filter.map.every[$0].contains(filter.kind) } }
    }

    /// The folder that holds a search result, from where browsing starts.
    private func location(of index: Int) -> String {
        let parent = (tree.nodes[index].path as NSString).deletingLastPathComponent
        let top = tree.nodes[tree.top].path
        let inside = parent.hasPrefix(top) ? String(parent.dropFirst(top.count)) : parent
        return inside.split(separator: "/").joined(separator: " › ")
    }

    private func toggleExpanded(_ index: Int) {
        if expanded.contains(index) { expanded.remove(index) } else { expanded.insert(index) }
    }
}

private struct FileTreeRow: View {
    let tree: FileTree
    let index: Int
    let depth: Int
    let options: FileTreeOptions
    let location: String?
    let isExpanded: Bool
    /// Shown only to reach what the filter looks for: greyed.
    let isWayThrough: Bool
    let state: TreeSelection.State
    let toggleExpanded: () -> Void
    let toggleSelected: () -> Void

    var body: some View {
        let node = tree.nodes[index]
        let hasChildren = node.isDirectory && node.children.contains { options.showsFiles || tree.nodes[$0].isDirectory }
        let symbol = SourceDisplay.symbol(forName: node.name, isDirectory: node.isDirectory)
        HStack(spacing: 6) {
            Spacer().frame(width: CGFloat(depth) * 16)
            if hasChildren {
                Button(action: toggleExpanded) {
                    Image(systemName: "chevron.right")
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 12)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(isExpanded ? "Close \(node.name)" : "Open \(node.name)")
            } else {
                Spacer().frame(width: 12)
            }
            if options.selectable {
                Button(action: toggleSelected) {
                    Image(systemName: state == .all ? "checkmark.square.fill" : state == .some ? "minus.square.fill" : "square")
                        .foregroundStyle(state == .none ? Color.secondary : Color.accentColor)
                        .font(.body)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("\(options.tickVerb) \(node.name)")
                .accessibilityValue(state == .all ? "ticked" : state == .some ? "partly ticked" : "not ticked")
            }
            Image(systemName: node.isDirectory ? "folder.fill" : symbol)
                .foregroundStyle(SourceDisplay.tint(forSymbol: symbol))
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(node.name).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(isWayThrough ? .secondary : .primary)
                if let location, !location.isEmpty {
                    Text(location).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                }
            }
            Spacer()
            if let coverage = options.coverage {
                CoverageDots(dots: dots(coverage, node.path), leftOutBy: { coverage.leftOut(for: node.path) })
            }
            if let bar = options.sizeBar { sizeBar(bar, node) }
            if options.showsSizes {
                Text(sizeText(node)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if hasChildren { toggleExpanded() } }
        .help(node.path)
    }

    private func dots(_ coverage: Coverage, _ path: String) -> CoverageMap.Dots {
        if let map = options.map {
            var dots = map.dots(at: index)
            if !options.showsGaps { dots.leftOut = nil; dots.nowhere = nil }
            return dots
        }
        let marks = coverage.marks(for: path)
        guard options.showsGaps, marks.isEmpty else { return CoverageMap.Dots(marks: marks) }
        return coverage.leftOut(for: path).isEmpty ? CoverageMap.Dots(nowhere: .whole) : CoverageMap.Dots(leftOut: .whole)
    }

    private func sizeBar(_ bar: (saved: [Int64], tint: Color), _ node: FileTree.Node) -> some View {
        let size = tree.bytes(of: index)
        let total = node.parent.map { tree.nodes[$0].size } ?? 0
        let share = total > 0 ? Double(size) / Double(total) : 0
        let saved = bar.saved.indices.contains(index) ? bar.saved[index] : 0
        let fraction = size > 0 ? Double(saved) / Double(size) : 0
        return GeometryReader { geometry in
            let filled = geometry.size.width * share
            HStack(spacing: 0) {
                bar.tint.frame(width: filled * fraction)
                CoverageDots.leftOutTint.frame(width: filled * (1 - fraction))
                Spacer(minLength: 0)
            }
        }
        .frame(width: 110, height: 5)
        .background(Color.secondary.opacity(0.15))
        .clipShape(Capsule())
        .opacity(0.8)
        .help(String(format: "%.0f%% of the folder", share * 100))
        .accessibilityLabel(String(format: "%.0f%% of the folder", share * 100))
    }

    private func sizeText(_ node: FileTree.Node) -> String {
        if node.isDirectory {
            let files = node.fileCount == 1 ? "1 file" : "\(node.fileCount.formatted()) files"
            return "\(files) · " + ByteCountFormatter.string(fromByteCount: node.size, countStyle: .file)
        }
        return ByteCountFormatter.string(fromByteCount: tree.bytes(of: index), countStyle: .file)
    }
}

/// One dot per kind of backup that saves a folder or file, in its colour (the tooltip names
/// each backup), then one for
/// what a backup leaves out on purpose (yellow) and one for what is in no backup (red). Each
/// is full when it is all of the row, half when only a part: a folder with saved and unsaved
/// files shows both halves. The tooltip and VoiceOver say each, so colour is never the only cue.
struct CoverageDots: View {
    let dots: CoverageMap.Dots
    /// The backups that leave the row out, asked only for the tooltip of a full yellow dot.
    var leftOutBy: () -> [Coverage.Mark] = { [] }

    init(marks: [Coverage.Mark]) { dots = CoverageMap.Dots(marks: marks) }

    init(dots: CoverageMap.Dots, leftOutBy: @escaping () -> [Coverage.Mark]) {
        self.dots = dots
        self.leftOutBy = leftOutBy
    }

    static let leftOutTint = Color.yellow
    static let nowhereTint = Color.red

    var body: some View {
        if dots != CoverageMap.Dots() {
            let text = describe()
            HStack(spacing: 3) {
                ForEach(dots.profiles, id: \.profile) { item in
                    Self.dot(item.extent, item.profile.tint)
                }
                if let extent = dots.leftOut { Self.dot(extent, Self.leftOutTint) }
                if let extent = dots.nowhere { Self.dot(extent, Self.nowhereTint) }
            }
            .help(text)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(text)
        }
    }

    static func dot(_ extent: Coverage.Extent, _ tint: Color) -> some View {
        Image(systemName: extent == .whole ? "circle.fill" : "circle.lefthalf.filled")
            .foregroundStyle(tint)
            .font(.system(size: 9))
    }

    private func describe() -> String {
        var lines = dots.marks.map { mark in
            (mark.extent == .whole ? "Backed up by " : "Partly backed up by ") + "\(mark.title) (\(mark.profile.title))"
        }
        switch dots.leftOut {
        case .whole?:
            let by = leftOutBy().map(\.title)
            lines.append("Left out on purpose" + (by.isEmpty ? "" : " by " + by.joined(separator: ", ")))
        case .part?: lines.append("Partly left out on purpose")
        default: break
        }
        switch dots.nowhere {
        case .whole?: lines.append("Not in any backup")
        case .part?: lines.append("Partly not in any backup")
        default: break
        }
        return lines.joined(separator: "\n")
    }

    static func describe(_ marks: [Coverage.Mark]) -> String {
        CoverageDots(marks: marks).describe()
    }
}
