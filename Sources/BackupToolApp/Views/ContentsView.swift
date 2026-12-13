import BackupCore
import Charts
import SwiftUI

/// What a backup saves, where, and how much space it takes: figures at the top, then its
/// sources as a list ordered by size, each row with a bar of its share of the folder.
struct ContentsView: View {
    @Environment(AppModel.self) private var model
    let job: Job
    @ViewState private var scanTask: Task<Void, Never>?
    @ViewState private var listed = 0
    @ViewState private var selection = TreeSelection()
    @ViewState private var message: String?
    /// Archivio: archived files still downloaded from Drive, found after each listing.
    @ViewState private var localCopies: [FileEntry] = []
    @ViewState private var freeing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let listing = model.contents, listing.job == job.name, scanTask == nil {
                figures(listing)
                if job.profile == .archivio, !localCopies.isEmpty || freeing { localCopiesBar }
                FileTreeView(tree: listing.tree, selection: $selection,
                             options: FileTreeOptions(selectable: false, coverage: Coverage(jobs: model.jobs),
                                                      showsGaps: true, map: listing.map,
                                                      sizeBar: (listing.saved, job.profile.tint)))
                    .frame(minHeight: 200)
            } else if scanTask != nil {
                VStack(spacing: 10) {
                    ProgressView("Listing the sources of \(job.displayName)… \(listed.formatted()) items so far")
                    Button("Stop") { scanTask?.cancel() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label("List what this backup saves", systemImage: "square.grid.3x3.square")
                } description: {
                    Text("Reads the names and sizes in its sources: online-only Drive files are not downloaded.")
                } actions: {
                    Button("List the sources") { scan() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let message { Text(message).foregroundStyle(.orange).textSelection(.enabled) }
        }
        .padding(20)
        // A big source (Mail, a Drive folder) takes a while: listed on demand.
        .onAppear { model.loadStorageSummary() }
        .onDisappear { scanTask?.cancel() }
        .task(id: model.contents?.listedAt) {
            guard job.profile == .archivio, model.contents?.job == job.name else { return }
            let (job, paths) = (job, model.paths)
            localCopies = await Task.detached { ArchiveEngine.localCopies(of: job, paths: paths) }.value
        }
    }

    private func scan() {
        scanTask?.cancel()
        message = nil
        listed = 0
        scanTask = Task {
            do {
                let missing = try await model.listContents(job) { count in
                    Task { @MainActor in listed = count }
                }
                if !missing.isEmpty { message = "Not connected, not listed: " + missing.joined(separator: ", ") }
            } catch is CancellationError {
                message = "Listing stopped."
            } catch {
                message = "Could not list the sources: \(error.localizedDescription)"
            }
            scanTask = nil
        }
    }

    // MARK: Figures

    private func figures(_ listing: AppModel.ContentsListing) -> some View {
        let top = listing.tree.top
        let size = listing.tree.nodes[top].size
        let saved = listing.saved.isEmpty ? 0 : listing.saved[top]
        let lines = model.storageSummary?.lines.filter { $0.job == job.name && $0.area != "unfinished uploads" } ?? []
        let stored = lines.reduce(Int64(0)) { $0 + $1.bytes + $1.oldBytes }
        let cost = lines.reduce(0) { $0 + $1.monthlyCost }
        let last = model.records(for: job).max { $0.finishedAt < $1.finishedAt }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                card("In the sources", bytes(size), "\(listing.tree.nodes[top].fileCount.formatted()) files, "
                     + "listed \(listing.listedAt.formatted(.relative(presentation: .named)))",
                     symbol: "internaldrive", tint: .blue)
                card("Saved by this backup", bytes(saved), size > 0 ? String(format: "%.0f%% of it", Double(saved) / Double(size) * 100)
                     : "—", symbol: job.profile.symbol, tint: job.profile.tint)
                card("On AWS", lines.isEmpty ? "—" : bytes(stored),
                     lines.isEmpty ? "Refresh in AWS storage"
                     : String(format: "$%.2f a month · ", cost)
                        + "checked \((model.storageSummary?.checkedAt ?? Date()).formatted(.relative(presentation: .named)))",
                     symbol: "externaldrive.connected.to.line.below", tint: .teal)
                card("Last backup", last.map { $0.finishedAt.formatted(.relative(presentation: .named)) } ?? "Never",
                     last.map { $0.outcome.rawValue.capitalized + ($0.filesSaved.map { " · \($0.formatted()) files" } ?? "") } ?? "",
                     symbol: "clock", tint: .gray)
                storedOverTime
            }
            savedBar(size: size, saved: saved)
            HStack {
                Spacer()
                Button { scan() } label: { Label("List again", systemImage: "arrow.clockwise") }
                    .buttonStyle(.borderless).font(.caption)
            }
        }
    }

    /// Space the archive already holds that still sits on the Mac: given back to Drive in
    /// one click, files stay in the cloud and in the archive.
    private var localCopiesBar: some View {
        let bytes = localCopies.reduce(Int64(0)) { $0 + $1.size }
        return HStack(spacing: 10) {
            Image(systemName: "internaldrive").foregroundStyle(.orange).accessibilityHidden(true)
            if freeing {
                ProgressView().controlSize(.small)
                Text("Giving \(localCopies.count.formatted()) files back to Drive…")
            } else {
                Text("\(self.bytes(bytes)) already archived is still downloaded on the Mac")
                    + Text(" · \(localCopies.count.formatted()) files").foregroundStyle(.secondary)
            }
            Spacer()
            Button("Free space on the Mac") { freeLocalCopies() }
                .disabled(freeing || model.isRunning(job))
                .help(model.isRunning(job) ? "Wait for the backup to finish"
                      : "Makes them online only again: they stay in Drive and in the archive")
        }
        .padding(10)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func freeLocalCopies() {
        freeing = true
        let files = localCopies
        Task {
            let freer = LocalCopyFreer()
            await freer.add(files.map(\.path))
            let failed = await freer.finish()
            let freed = files.filter { failed[$0.path] == nil }.reduce(Int64(0)) { $0 + $1.size }
            message = failed.isEmpty ? nil
                : "\(failed.count) files could not be given back to Drive (\(failed.values.first ?? "")). "
                    + "\(bytes(freed)) were freed."
            localCopies = files.filter { failed[$0.path] != nil }
            freeing = false
        }
    }

    private func card(_ title: String, _ value: String, _ note: String, symbol: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: symbol).font(.caption).foregroundStyle(tint)
            Text(value).font(.title3.bold()).monospacedDigit().lineLimit(1)
            Text(note).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
        }
        .frame(maxWidth: .infinity, minHeight: 64, alignment: .topLeading)
        .padding(10)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 8))
        .overlay(alignment: .leading) { tint.frame(width: 3).clipShape(Capsule()).padding(.vertical, 8) }
        .accessibilityElement(children: .combine)
    }

    /// What this backup occupies on AWS after each run, from the history.
    private var storedOverTime: some View {
        let points = model.records(for: job).compactMap { record in
            record.storedBytes.map { (date: record.finishedAt, gb: Double($0) / 1e9) }
        }
        .sorted { $0.date < $1.date }
        return VStack(alignment: .leading, spacing: 4) {
            Label("On AWS over time", systemImage: "chart.xyaxis.line").font(.caption).foregroundStyle(job.profile.tint)
            if points.count < 2 {
                Text("After two runs").font(.caption2).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Chart(points, id: \.date) { point in
                    AreaMark(x: .value("Date", point.date), y: .value("GB", point.gb))
                        .foregroundStyle(job.profile.tint.opacity(0.25))
                    LineMark(x: .value("Date", point.date), y: .value("GB", point.gb))
                        .foregroundStyle(job.profile.tint)
                }
                .chartXAxis(.hidden)
                .chartYAxis { AxisMarks(values: .automatic(desiredCount: 2)) }
                .accessibilityLabel(String(format: "From %.1f to %.1f GB", points.first?.gb ?? 0, points.last?.gb ?? 0))
            }
        }
        .frame(maxWidth: .infinity, minHeight: 64, alignment: .topLeading)
        .padding(10)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 8))
    }

    private func savedBar(size: Int64, saved: Int64) -> some View {
        let fraction = size > 0 ? Double(saved) / Double(size) : 0
        return VStack(alignment: .leading, spacing: 4) {
            GeometryReader { geometry in
                HStack(spacing: 2) {
                    job.profile.tint.frame(width: geometry.size.width * fraction)
                    if fraction < 1 { CoverageDots.leftOutTint }
                }
            }
            .frame(height: 28)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .accessibilityHidden(true)
            HStack(spacing: 14) {
                legend(job.profile.tint, "Saved \(bytes(saved))")
                legend(CoverageDots.leftOutTint, "Left out \(bytes(size - saved))")
            }
            .font(.caption)
        }
    }

    private func legend(_ tint: Color, _ text: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(tint).frame(width: 8, height: 8).accessibilityHidden(true)
            Text(text).monospacedDigit()
        }
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
}
