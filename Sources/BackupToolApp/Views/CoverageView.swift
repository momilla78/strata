import AppKit
import BackupCore
import SwiftUI

/// The coverage explorer: scan any folder, see which backups already save each part of it,
/// tick what is missing, and make a new backup of it or add it to an existing one. A part
/// already backed up is not backed up twice unless you say so.
struct CoverageView: View {
    @Environment(AppModel.self) private var model
    @ViewState private var folder: URL?
    @ViewState private var tree: FileTree?
    @ViewState private var listed = 0
    @ViewState private var scanTask: Task<Void, Never>?
    @ViewState private var selection = TreeSelection()
    @ViewState private var search = ""
    @ViewState private var target = ""
    @ViewState private var allowTwice = false
    @ViewState private var message: String?
    @ViewState private var seed: NewBackupSeed?
    @ViewState private var show = Show.all
    /// The kinds of backup under every row, for the filter: worked out after each scan and
    /// each change to the backups.
    @ViewState private var map: CoverageMap?
    @ViewState private var scans = 0
    /// The whole scanned folder at a glance: how much is saved, left out, in no backup.
    @ViewState private var totals: CoverageMap.Totals?
    /// Folders under the watched ones that no backup saves, worked out again when the
    /// backups or the ignored folders change.
    @ViewState private var uncovered: [String] = []

    /// The explorer's filter.
    enum Show: Hashable, CaseIterable, Identifiable {
        case all, attivo, critico, archivio, leftOut, nowhere
        var id: Self { self }

        var title: String {
            switch self {
            case .all: return "All"
            case .attivo: return ProfileKind.attivo.title
            case .critico: return ProfileKind.critico.title
            case .archivio: return ProfileKind.archivio.title
            case .leftOut: return "Left out on purpose"
            case .nowhere: return "Not backed up"
            }
        }

        var kind: CoverageMap.Kinds? {
            switch self {
            case .all: return nil
            case .attivo: return .attivo
            case .critico: return .critico
            case .archivio: return .archivio
            case .leftOut: return .leftOut
            case .nowhere: return .nowhere
            }
        }
    }

    private struct MapKey: Equatable {
        let scans: Int
        let jobs: [Job]
    }

    struct NewBackupSeed: Identifiable {
        let id = UUID()
        let sources: [String]
        let excludes: [String]
    }

    private struct Overlap {
        let path: String
        let marks: [Coverage.Mark]
    }

    var body: some View {
        let coverage = Coverage(jobs: model.jobs)
        VStack(alignment: .leading, spacing: 12) {
            header
            if !uncovered.isEmpty, scanTask == nil { uncoveredCard }
            legend
            if tree != nil, scanTask == nil {
                if let totals { summary(totals) }
                filterBar
            }
            content(coverage)
            if let tree, let folder, let top = tree.index(of: folder.path), !selection.isEmpty {
                Divider()
                actions(tree: tree, top: top, coverage: coverage)
            }
            if let message { Text(message).textSelection(.enabled) }
        }
        .padding(20)
        .onAppear { if target.isEmpty { target = model.jobs.first?.name ?? "" } }
        .onDisappear { scanTask?.cancel() }
        .onChange(of: selection) { allowTwice = false }
        .task(id: MapKey(scans: scans, jobs: model.jobs)) { await workOutMap() }
        .task(id: model.config) {
            let config = model.config
            uncovered = await Task.detached {
                Coverage(jobs: config?.jobs ?? []).uncovered(in: config?.watchedFolders ?? [],
                                                             ignoring: config?.ignoredFolders ?? [])
            }.value
        }
        .sheet(item: $seed) { seed in
            JobEditorView(job: nil, destinations: model.config?.destinations ?? [], sources: seed.sources,
                          excludedPaths: seed.excludes)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("What is covered").font(.title2.bold())
            Text("Scan a folder to see which backups already save each part of it. Tick what is missing, "
                 + "then make a new backup with it or add it to one you have.")
                .foregroundStyle(.secondary)
            // Before the first scan the button is in the middle of the page, not here.
            if let folder {
                HStack {
                    Label {
                        Text(SourceDisplay.name(folder.path)) + Text("  " + SourceDisplay.location(folder.path))
                            .foregroundStyle(.secondary)
                    } icon: {
                        Image(systemName: "folder.fill").foregroundStyle(.blue)
                    }
                    .help(folder.path)
                    Spacer()
                    Button("Choose another folder…") { chooseFolder() }
                    if scanTask == nil {
                        Button { scan() } label: { Label("Scan again", systemImage: "arrow.clockwise") }
                    }
                }
            }
        }
    }

    /// New folders in My Drive or the projects folder that no backup saves: scan one to add
    /// it to a backup, or ignore it for good.
    private var uncoveredCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(uncovered.count == 1 ? "A folder is not in any backup" : "\(uncovered.count) folders are not in any backup",
                  systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(CoverageDots.nowhereTint)
            ForEach(uncovered, id: \.self) { path in
                HStack {
                    Image(systemName: "folder.fill").foregroundStyle(.blue).accessibilityHidden(true)
                    Text(SourceDisplay.name(path)) + Text("  " + SourceDisplay.location(path)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Scan") {
                        folder = URL(fileURLWithPath: path)
                        scan()
                    }
                    .help("See it in the tree, tick it and add it to a backup")
                    Button("Ignore") { model.ignoreFolder(path) }
                        .help("Leave it out of every backup and stop reporting it")
                }
                .help(path)
            }
        }
        .padding(12)
        .background(CoverageDots.nowhereTint.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private var legend: some View {
        HStack(spacing: 14) {
            ForEach(ProfileKind.allCases, id: \.self) { profile in
                Label { Text(profile.title) } icon: {
                    Image(systemName: "circle.fill").foregroundStyle(profile.tint).font(.system(size: 9))
                }
            }
            Label { Text("Left out on purpose") } icon: { CoverageDots.dot(.whole, CoverageDots.leftOutTint) }
            Label { Text("Not backed up") } icon: { CoverageDots.dot(.whole, CoverageDots.nowhereTint) }
            Label { Text("half: only part of it") } icon: {
                Image(systemName: "circle.lefthalf.filled").foregroundStyle(.secondary).font(.system(size: 9))
            }
        }
        .font(.caption)
    }

    /// One bar for the whole folder (saved, left out on purpose, in no backup), and each
    /// part as a button that shows it in the tree.
    private func summary(_ totals: CoverageMap.Totals) -> some View {
        typealias Amount = CoverageMap.Totals.Amount
        let parts: [(Amount, Color)] = [(totals.backedUp, .green), (totals.leftOut, CoverageDots.leftOutTint),
                                        (totals.nowhere, CoverageDots.nowhereTint)]
        let all = max(1, parts.reduce(0) { $0 + $1.0.bytes })
        func size(_ amount: Amount) -> String {
            ByteCountFormatter.string(fromByteCount: amount.bytes, countStyle: .file)
                + (amount.files == 1 ? " · 1 file" : " · \(amount.files.formatted()) files")
        }
        func link(_ title: String, _ amount: Amount, _ tint: Color, _ target: Show) -> some View {
            Button { show = target } label: {
                Label { Text("\(title) ").bold() + Text(size(amount)).foregroundStyle(.secondary) } icon: {
                    CoverageDots.dot(.whole, tint)
                }
            }
            .buttonStyle(.borderless)
            .disabled(amount.files == 0)
            .help("Show only this in the tree")
        }
        return VStack(alignment: .leading, spacing: 8) {
            Text(totals.nowhere.files == 0 && totals.leftOut.files == 0 ? "Everything here is backed up"
                 : totals.nowhere.files == 0 ? "Everything here is backed up, but what you left out on purpose"
                 : "\(ByteCountFormatter.string(fromByteCount: totals.nowhere.bytes, countStyle: .file)) here is in no backup")
                .font(.headline)
            GeometryReader { geometry in
                HStack(spacing: 2) {
                    ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                        if part.0.files > 0 {
                            part.1.frame(width: max(3, (geometry.size.width - 4) * CGFloat(part.0.bytes) / CGFloat(all)))
                        }
                    }
                }
            }
            .frame(height: 10)
            .clipShape(Capsule())
            .accessibilityHidden(true)
            HStack(spacing: 18) {
                link("Backed up", totals.backedUp, .green, .all)
                ForEach(ProfileKind.allCases, id: \.self) { profile in
                    if let amount = totals.byProfile[profile] {
                        link(profile.title, amount, profile.tint, Show.allCases.first { $0.kind == .profile(profile) } ?? .all)
                    }
                }
                link("Left out on purpose", totals.leftOut, CoverageDots.leftOutTint, .leftOut)
                link("Not backed up", totals.nowhere, CoverageDots.nowhereTint, .nowhere)
            }
            .font(.callout)
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    private var filterBar: some View {
        HStack(spacing: 10) {
            Picker("Show", selection: $show) {
                ForEach(Show.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            if show != .all, map == nil {
                ProgressView().controlSize(.small)
            }
            Spacer()
            TextField("Search names", text: $search).textFieldStyle(.roundedBorder).frame(width: 220)
        }
    }

    @ViewBuilder private func content(_ coverage: Coverage) -> some View {
        Group {
            if scanTask != nil {
                VStack(spacing: 10) {
                    ProgressView("Listing \(folder?.lastPathComponent ?? "")… \(listed.formatted()) items so far")
                    Button("Stop") { scanTask?.cancel() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let tree {
                if show.kind != nil, map == nil {
                    ProgressView("Sorting by backup…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    FileTreeView(tree: tree, selection: $selection,
                                 options: FileTreeOptions(coverage: coverage, showsGaps: true,
                                                          map: map?.fits(tree) == true ? map : nil,
                                                          filter: show.kind, tickVerb: "Select"),
                                 searchText: search)
                }
            } else {
                ContentUnavailableView {
                    Label("Choose a folder", systemImage: "scope")
                } description: {
                    Text("Your home folder, a Google Drive folder, a disk. Only names and sizes are read: "
                         + "online-only Drive files are not downloaded.")
                } actions: {
                    Button("Choose a folder…") { chooseFolder() }
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 260, maxHeight: .infinity)
    }

    private func workOutMap() async {
        map = nil
        totals = nil
        guard let tree, let folder, let top = tree.index(of: folder.path),
              let worked = try? await model.coverageMap(tree, Coverage(jobs: model.jobs)),
              // A scan started meanwhile has its own tree: this result is for the old one.
              !Task.isCancelled, let current = self.tree, worked.fits(current) else { return }
        map = worked
        totals = worked.totals(under: top, in: tree)
    }

    @ViewBuilder private func actions(tree: FileTree, top: Int, coverage: Coverage) -> some View {
        let paths = selection.coveringPaths(in: tree)
        let twiceAnywhere = overlaps(paths, coverage, except: nil)
        let twiceElsewhere = overlaps(paths, coverage, except: target)
        let files = selection.files.count
        Text("\(files == 1 ? "1 file" : "\(files.formatted()) files") · "
             + ByteCountFormatter.string(fromByteCount: selection.bytes(in: tree), countStyle: .file) + " selected")
            .font(.headline)
        if !twiceAnywhere.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Label("Part of this is already backed up", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                ForEach(twiceAnywhere.prefix(5), id: \.path) { overlap in
                    Text("\(relative(overlap.path, to: tree, top: top)) — "
                         + CoverageDots.describe(overlap.marks).replacingOccurrences(of: "\n", with: "; "))
                        .font(.callout).lineLimit(1).truncationMode(.middle)
                }
                if twiceAnywhere.count > 5 {
                    Text("and \(twiceAnywhere.count - 5) more").font(.callout).foregroundStyle(.secondary)
                }
                Toggle("Back them up twice anyway", isOn: $allowTwice).toggleStyle(.checkbox)
            }
        }
        HStack {
            Button("New backup with these…") { newBackup(tree: tree, top: top) }
                .disabled(!twiceAnywhere.isEmpty && !allowTwice)
            Spacer()
            Picker("Add to", selection: $target) {
                ForEach(model.jobs, id: \.name) { job in Text(job.displayName).tag(job.name) }
            }
            .frame(maxWidth: 280)
            Button("Add") { add(tree: tree, top: top) }
                .disabled(target.isEmpty || (!twiceElsewhere.isEmpty && !allowTwice))
        }
    }

    /// The ticked folders and files that some backup (other than `except`) already saves.
    private func overlaps(_ paths: [String], _ coverage: Coverage, except: String?) -> [Overlap] {
        paths.compactMap { path in
            let marks = coverage.marks(for: path, except: except)
            return marks.isEmpty ? nil : Overlap(path: path, marks: marks)
        }
    }

    private func relative(_ path: String, to tree: FileTree, top: Int) -> String {
        let base = tree.nodes[top].path
        return path.hasPrefix(base + "/") ? String(path.dropFirst(base.count + 1)) : (path as NSString).lastPathComponent
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.showsHiddenFiles = true
        panel.prompt = "Scan"
        panel.directoryURL = folder ?? URL(fileURLWithPath: UserAccount.home)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        folder = url.standardizedFileURL
        scan()
    }

    private func scan() {
        guard let folder else { return }
        scanTask?.cancel()
        tree = nil
        // Worked out for the old tree: its indexes do not fit the new one.
        map = nil
        totals = nil
        selection = TreeSelection()
        search = ""
        message = nil
        listed = 0
        scanTask = Task {
            do {
                let result = try await model.scanFolder(folder) { count in
                    Task { @MainActor in listed = count }
                }
                tree = result
                scans += 1
            } catch is CancellationError {
                message = "Scan stopped."
            } catch {
                message = "Could not list \(folder.path): \(error.localizedDescription)"
            }
            scanTask = nil
        }
    }

    private func newBackup(tree: FileTree, top: Int) {
        let form = ConfigEditing.configForm(selection.picks(in: tree, under: top))
        seed = NewBackupSeed(sources: form.sources, excludes: form.excludes)
    }

    private func add(tree: FileTree, top: Int) {
        guard let job = model.jobs.first(where: { $0.name == target }) else { return }
        let picks = selection.picks(in: tree, under: top)
        Task { await add(picks, to: job) }
    }

    private func add(_ picks: [Pick], to job: Job) async {
        let (addition, problems) = await model.add(picks, to: job)
        if !problems.isEmpty {
            message = "Not saved: " + problems.joined(separator: "; ")
            return
        }
        var parts: [String] = []
        if !addition.added.isEmpty { parts.append("\(addition.added.count) added to \(job.displayName)") }
        if !addition.alreadyIn.isEmpty { parts.append("\(addition.alreadyIn.count) already in it") }
        if !addition.blocked.isEmpty {
            parts.append("\(addition.blocked.count) left out by one of its exclusions: open the backup and use Edit… "
                         + "to bring \(addition.blocked.count == 1 ? "it" : "them") back ("
                         + addition.blocked.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ") + ")")
        }
        message = parts.joined(separator: " · ")
        if !addition.added.isEmpty {
            selection = TreeSelection()
            if job.profile == .archivio { message! += ". An archive runs only when you start it: use Run now." }
        }
    }
}
