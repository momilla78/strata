import BackupCore
import SwiftUI

/// How a source is shown: a short name, where it lives, an icon for its kind.
enum SourceDisplay {
    static func name(_ source: String) -> String {
        source == "~" ? "Home" : (source as NSString).lastPathComponent
    }

    /// "Google Drive › My Drive", "ExternalDisk › Film", "~": the folder that holds it.
    static func location(_ source: String) -> String {
        var parent = (source as NSString).deletingLastPathComponent
        if let range = parent.range(of: "Library/CloudStorage/GoogleDrive-") {
            // Drop the account folder: "GoogleDrive-name@example.com/My Drive/…" → "My Drive/…".
            let inside = parent[range.upperBound...].split(separator: "/", maxSplits: 1).dropFirst().first
            parent = "Google Drive" + (inside.map { "/" + $0 } ?? "")
        } else if parent.hasPrefix("/Volumes/") {
            parent = String(parent.dropFirst("/Volumes/".count))
        }
        return parent.split(separator: "/").joined(separator: " › ")
    }

    /// SF Symbol by kind: folder, or the type of file from its extension. A source on a disk
    /// that is not connected falls back to its extension, and to a folder without one.
    static func symbol(_ source: String) -> String {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: expandTilde(source), isDirectory: &isDirectory), isDirectory.boolValue {
            return "folder"
        }
        return symbol(forName: source, isDirectory: (source as NSString).pathExtension.isEmpty)
    }

    /// SF Symbol for a name whose kind is already known (a backup listing, not the disk).
    static func symbol(forName name: String, isDirectory: Bool) -> String {
        if isDirectory { return "folder" }
        switch (name as NSString).pathExtension.lowercased() {
        case "": return "doc"
        case "mkv", "avi", "mp4", "mov", "m4v", "mpg", "mpeg", "wmv", "ts": return "film"
        case "jpg", "jpeg", "png", "heic", "gif", "tiff", "raw", "dng": return "photo"
        case "mp3", "m4a", "aac", "wav", "flac": return "music.note"
        case "pdf": return "doc.richtext"
        case "zip", "tar", "gz", "7z", "rar", "dmg", "iso": return "doc.zipper"
        case "json", "plist", "yaml", "yml", "xml", "toml": return "curlybraces"
        case "txt", "md", "rtf", "doc", "docx", "pages": return "doc.text"
        case "xls", "xlsx", "numbers", "csv": return "tablecells"
        default: return "doc"
        }
    }

    /// A colour per kind, so the tree reads at a glance. Shape and label still tell the kind,
    /// never colour alone.
    static func tint(forSymbol symbol: String) -> Color {
        switch symbol {
        case "folder", "folder.fill": return .blue
        case "film": return .purple
        case "photo": return .orange
        case "music.note": return .pink
        case "doc.richtext": return .red
        case "doc.zipper": return .brown
        case "tablecells": return .green
        case "curlybraces": return .teal
        default: return .secondary
        }
    }

    /// Folders, then files, directly inside `url`, by name, without hidden ones and links. A
    /// package (an app, a Photos library) is listed as a file: it is kept or left out whole.
    /// Reads only names: an online-only Drive folder is not downloaded.
    static func children(of url: URL) -> [(url: URL, isFolder: Bool)] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isPackageKey]
        let items = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys,
                                                                   options: [.skipsHiddenFiles])) ?? []
        return items.compactMap { item -> (url: URL, isFolder: Bool)? in
            guard let values = try? item.resourceValues(forKeys: Set(keys)), values.isSymbolicLink != true else { return nil }
            if values.isDirectory == true { return (item, values.isPackage != true) }
            return values.isRegularFile == true ? (item, false) : nil
        }
        .sorted { lhs, rhs in
            if lhs.isFolder != rhs.isFolder { return lhs.isFolder }
            return lhs.url.lastPathComponent.localizedStandardCompare(rhs.url.lastPathComponent) == .orderedAscending
        }
    }
}

/// One source in a job's detail: icon, name, where it is, and what is left out of it.
struct SourceSummary: View {
    let source: String
    let excludes: [String]

    var body: some View {
        let leftOut = ConfigEditing.exclusions(in: source, excludes: excludes)
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(SourceDisplay.name(source))
                Text(SourceDisplay.location(source)).font(.caption).foregroundStyle(.secondary)
                if !leftOut.isEmpty {
                    Text("Without: \(leftOut.joined(separator: ", "))")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        } icon: {
            Image(systemName: SourceDisplay.symbol(source)).foregroundStyle(.tint)
        }
        .help(source)
        .accessibilityElement(children: .combine)
    }
}

/// The folders and files inside one folder of a source, each with a tick: untick to leave
/// it out. Loaded when shown, so a large tree costs nothing until it is opened. With
/// `coverage`, a dot per other backup that already saves the row.
struct SubfolderList: View {
    let folder: URL
    @Binding var excludes: [String]
    var coverage: Coverage?
    @ViewState private var children: [(url: URL, isFolder: Bool)]?

    var body: some View {
        Group {
            if let children {
                if children.isEmpty {
                    Text("Empty folder").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(children, id: \.url) { child in
                    SubfolderRow(item: child.url, isFolder: child.isFolder, excludes: $excludes, coverage: coverage)
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: folder) { children = SourceDisplay.children(of: folder) }
    }
}

struct SubfolderRow: View {
    let item: URL
    let isFolder: Bool
    @Binding var excludes: [String]
    let coverage: Coverage?
    @ViewState private var expanded = false

    var body: some View {
        let included = !ConfigEditing.isExcluded(item, excludes: excludes)
        let symbol = SourceDisplay.symbol(forName: item.lastPathComponent, isDirectory: isFolder)
        let tick = HStack {
            Toggle(isOn: Binding(
                get: { included },
                set: { excludes = ConfigEditing.setExcluded(item, !$0, in: excludes) }
            )) {
                Label {
                    Text(item.lastPathComponent).foregroundStyle(included ? .primary : .secondary)
                } icon: {
                    Image(systemName: isFolder ? "folder.fill" : symbol)
                        .foregroundStyle(SourceDisplay.tint(forSymbol: symbol))
                }
            }
            .toggleStyle(.checkbox)
            .help(included ? "Backed up: untick to leave it out" : "Left out: tick to back it up")
            Spacer()
            if let coverage { CoverageDots(marks: coverage.marks(for: item.standardizedFileURL.path)) }
        }

        // A folder left out is left out whole, and a file has nothing inside: no arrow.
        if included && isFolder {
            DisclosureGroup(isExpanded: $expanded) {
                SubfolderList(folder: item, excludes: $excludes, coverage: coverage)
            } label: {
                tick
            }
        } else {
            // Lined up with the ticks that have a disclosure arrow, at the left like them.
            tick.padding(.leading, 18)
        }
    }
}
