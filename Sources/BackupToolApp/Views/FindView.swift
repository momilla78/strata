import AppKit
import BackupCore
import SwiftUI

/// Finds a file by name in every backup and every version they keep, without knowing first
/// where to look, and restores the chosen version into a new folder in ~/Restore.
struct FindView: View {
    @Environment(AppModel.self) private var model
    @ViewState private var text = ""
    @ViewState private var searched = ""
    @ViewState private var versions: [FileVersion] = []
    @ViewState private var problems: [String] = []
    @ViewState private var searching: Task<Void, Never>?
    @ViewState private var restoring: String?
    @ViewState private var message: String?

    /// The versions of one file in one backup.
    private struct Group: Identifiable {
        let job: String
        let path: String
        let versions: [FileVersion]
        var id: String { job + "|" + path }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Find a file").font(.title2.bold())
                Text("Searches the names of the files in every backup and every version they keep. "
                     + "A version is restored into a new folder in ~/Restore, never over the original.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                TextField("Part of the file name, at least \(Restorer.shortestSearch) letters", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(search)
                Button("Search", action: search)
                    .disabled(text.trimmingCharacters(in: .whitespaces).count < Restorer.shortestSearch || searching != nil)
            }
            ForEach(problems, id: \.self) { problem in
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
            }
            if let message { Text(message).textSelection(.enabled) }
            results
        }
        .padding(20)
        .onDisappear {
            searching?.cancel()
            model.forgetAgeKey()
        }
    }

    @ViewBuilder private var results: some View {
        if searching != nil {
            VStack(spacing: 10) {
                ProgressView("Searching \(model.jobs.count) backups for “\(searched)”…")
                Text("Active backups are read through restic: a search takes a minute or two (the mail backup is the slowest).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if searched.isEmpty {
            ContentUnavailableView("Search all your backups", systemImage: "magnifyingglass")
        } else if versions.isEmpty {
            ContentUnavailableView.search(text: searched)
        } else {
            let groups = groups()
            Text("\(groups.count) \(groups.count == 1 ? "file" : "files"), \(versions.count) "
                 + "\(versions.count == 1 ? "version" : "versions")")
                .font(.caption).foregroundStyle(.secondary)
            List {
                ForEach(groups) { group in
                    Section {
                        ForEach(group.versions) { version in versionRow(version) }
                    } header: {
                        header(group)
                    }
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
        }
    }

    private func groups() -> [Group] {
        var result: [Group] = []
        for version in versions {
            if let last = result.last, last.job == version.job, last.path == version.path {
                result[result.count - 1] = Group(job: last.job, path: last.path, versions: last.versions + [version])
            } else {
                result.append(Group(job: version.job, path: version.path, versions: [version]))
            }
        }
        return result
    }

    private func header(_ group: Group) -> some View {
        let job = model.jobs.first { $0.name == group.job }
        let symbol = SourceDisplay.symbol(forName: (group.path as NSString).lastPathComponent, isDirectory: false)
        return HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(SourceDisplay.tint(forSymbol: symbol)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text((group.path as NSString).lastPathComponent).font(.headline).foregroundStyle(.primary)
                Text((group.path as NSString).deletingLastPathComponent).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.head)
            }
            Spacer()
            if let job {
                Label(job.displayName, systemImage: job.profile.symbol)
                    .foregroundStyle(job.profile.tint).font(.callout)
            }
        }
        .help(group.path)
        .padding(.vertical, 4)
    }

    private func versionRow(_ version: FileVersion) -> some View {
        let isArchive = model.jobs.first { $0.name == version.job }?.profile == .archivio
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(version.modified.map { "Modified \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "Date unknown")
                Text(saved(version)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(ByteCountFormatter.string(fromByteCount: version.size, countStyle: .file))
                .monospacedDigit().foregroundStyle(.secondary)
            if restoring == version.id {
                ProgressView().controlSize(.small)
            } else {
                Button("Restore") { restore(version) }
                    .disabled(restoring != nil)
                    .help(isArchive ? "From Deep Archive: ready within 48 hours, then press Restore again"
                          : "Into a new folder in ~/Restore")
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func saved(_ version: FileVersion) -> String {
        let day = { (date: Date?) in date?.formatted(date: .abbreviated, time: .omitted) ?? "?" }
        let copies = version.points == 1 ? "" : " (in \(version.points) backups)"
        if version.firstSaved == nil || day(version.firstSaved) == day(version.lastSaved) {
            return "Saved \(day(version.lastSaved))" + copies
        }
        return "Saved from \(day(version.firstSaved)) to \(day(version.lastSaved))" + copies
    }

    private func search() {
        let query = text.trimmingCharacters(in: .whitespaces)
        guard query.count >= Restorer.shortestSearch, searching == nil else { return }
        searched = query
        message = nil
        searching = Task {
            let found = await model.findFiles(query)
            versions = found.versions
            problems = found.problems
            searching = nil
        }
    }

    private func restore(_ version: FileVersion) {
        restoring = version.id
        Task {
            defer { restoring = nil }
            do {
                let (result, folder) = try await model.restoreVersion(version)
                switch result {
                case .restored:
                    message = "\((version.path as NSString).lastPathComponent) restored into \(folder.path)"
                    NSWorkspace.shared.activateFileViewerSelecting([folder])
                case .waiting(let text):
                    message = text
                }
            } catch {
                message = "Error: \(error)"
            }
        }
    }
}
