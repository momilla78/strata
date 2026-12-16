import AppKit
import BackupCore
import SwiftUI

struct JobDetailView: View {
    @Environment(AppModel.self) private var model
    let job: Job
    @ViewState private var tab = 0
    @ViewState private var editing = false
    @ViewState private var historySelection: RunRecord.ID?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                StatusIcon(status: model.status(job)).font(.title)
                VStack(alignment: .leading) {
                    Text(job.displayName).font(.title2.bold())
                    Text("\(job.profile.title) · \(job.profile.explanation)").foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    editing = true
                } label: {
                    Label("Edit…", systemImage: "slider.horizontal.3")
                }
                Button {
                    model.runNow(job)
                } label: {
                    Label("Run now", systemImage: "play.fill")
                }
                .disabled(model.isRunning(job))
                .keyboardShortcut(.defaultAction)
            }
            .padding(20)
            Picker("Section", selection: $tab) {
                Text("Status").tag(0)
                Text("History").tag(1)
                Text("Restore").tag(2)
                Text("Contents").tag(3)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 20)
            Divider().padding(.top, 12)
            switch tab {
            case 1: HistoryView(job: job, selected: $historySelection)
            case 2: RestoreView(job: job)
            case 3: ContentsView(job: job)
            default:
                JobStatusView(job: job) { id in
                    historySelection = id
                    tab = 1
                }
            }
        }
        .navigationTitle(job.displayName)
        .sheet(isPresented: $editing) {
            JobEditorView(job: job, destinations: model.config?.destinations ?? [])
        }
    }
}

struct JobStatusView: View {
    @Environment(AppModel.self) private var model
    let job: Job
    let showInHistory: (RunRecord.ID) -> Void
    @ViewState private var verifyMessage: String?
    @ViewState private var verifying = false

    var body: some View {
        let state = model.jobState(job)
        let destination = model.config?.destination(named: job.destination)
        Form {
            if state.guardTrip != nil { Section { GuardBanner(job: job) } }
            if let live = model.live(job) {
                Section("In progress") {
                    RunProgressPanel(progress: live, tint: job.profile.tint, background: model.isBackground(job))
                }
            }
            Section("Status") {
                LabeledContent("Outcome") { Text(model.status(job).label) }
                if let record = model.lastProblemRecord(job) {
                    LastProblems(record: record) { showInHistory(record.id) }
                }
                LabeledContent("Last successful backup") { Text(state.lastSuccess?.medium ?? "never") }
                LabeledContent("Last attempt") { Text(state.lastAttempt?.medium ?? "never") }
                LabeledContent("Schedule") { Text(model.nextRun(job)) }
                LabeledContent("Last test restore") { Text(state.lastRestoreTest?.medium ?? "never") }
                LabeledContent("Last check of the stored data") { Text(state.lastVerify?.medium ?? "never") }
                if let problem = state.verifyProblem {
                    Label("Check failed: \(problem)", systemImage: "xmark.octagon.fill")
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
            Section("What is backed up") {
                ForEach(job.sources, id: \.self) { source in
                    SourceSummary(source: source, excludes: job.excludes)
                }
                if job.exportContacts { Label("Contacts (vCard)", systemImage: "person.crop.circle") }
                if job.exportBirthdays { Label("Birthdays (iCalendar)", systemImage: "gift") }
                let patterns = job.excludes.filter { !ConfigEditing.isPathExclusion($0) }
                if !patterns.isEmpty {
                    LabeledContent("Always skipped") {
                        Text(patterns.joined(separator: ", ")).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                    }
                }
            }
            Section("Where") {
                LabeledContent("Destination") { Text(destination?.title ?? job.destination) }
                if let destination { Text(destination.detail).font(.callout).foregroundStyle(.secondary) }
                if let destination {
                    switch destination.kind {
                    case .s3:
                        LabeledContent("Bucket") { Text("s3://\(destination.bucket ?? "")").textSelection(.enabled) }
                        LabeledContent("Region") { Text(destination.region ?? "") }
                        LabeledContent("Storage class") { Text(job.profile == .archivio ? "Glacier Deep Archive" : "S3 Standard") }
                    case .disk:
                        LabeledContent("Folder") { Text(destination.path ?? "").textSelection(.enabled) }
                    }
                }
                LabeledContent("Encryption") { Text(job.profile == .attivo ? "restic (AES-256)" : "age (X25519)") }
                if let bandwidth = job.bandwidthKiBps {
                    LabeledContent("Bandwidth limit") { Text("\(bandwidth) KiB/s") }
                }
                LabeledContent("On battery") { Text(job.pauseOnBattery ? "paused" : "runs anyway") }
            }
            if job.profile != .archivio {
                Section("Retention") {
                    let retention = job.effectiveRetention
                    Text("\(retention.daily) daily, \(retention.weekly) weekly, \(retention.monthly) monthly")
                }
            }
            if !state.counters.isEmpty {
                Section("Anti-emptying guard") {
                    ForEach(state.counters.sorted(by: { $0.key < $1.key }), id: \.key) { counter in
                        LabeledContent(counter.key) { Text("\(counter.value)") }
                    }
                }
            }
            if job.profile != .archivio {
                LargeFilesSection(job: job, state: state)
            }
            Section("Verification") {
                HStack {
                    Button(verifying ? "Verifying…" : "Verify the data on the destination") {
                        verifying = true
                        Task {
                            do { verifyMessage = try await model.verify(job) } catch { verifyMessage = "Error: \(error)" }
                            verifying = false
                        }
                    }
                    .disabled(verifying)
                    if verifying { ProgressView().controlSize(.small) }
                }
                if let verifyMessage { Text(verifyMessage).font(.callout).textSelection(.enabled) }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }
}

struct HistoryView: View {
    @Environment(AppModel.self) private var model
    let job: Job
    @Binding var selected: RunRecord.ID?

    var body: some View {
        let records = model.records(for: job)
        if records.isEmpty {
            ContentUnavailableView("No runs yet", systemImage: "clock",
                                   description: Text("The history appears after the first backup."))
        } else {
            HSplitView {
                Table(records, selection: $selected) {
                    TableColumn("Outcome") { record in
                        Label(record.outcome.label, systemImage: record.outcome.symbol)
                            .foregroundStyle(record.outcome.color)
                    }
                    .width(min: 110, ideal: 130)
                    TableColumn("Started") { Text($0.startedAt.medium) }.width(min: 140, ideal: 160)
                    TableColumn("Duration") { Text(Duration.seconds($0.finishedAt.timeIntervalSince($0.startedAt)).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))) }
                        .width(min: 70, ideal: 90)
                    TableColumn("Uploaded") { Text(ByteCountFormatter.string(fromByteCount: $0.bytesUploaded, countStyle: .file)) }
                        .width(min: 70, ideal: 90)
                    TableColumn("Summary") { Text($0.summary) }
                }
                .frame(minWidth: 460)
                if let record = records.first(where: { $0.id == selected }) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(record.summary).font(.headline)
                            if let reference = record.reference {
                                LabeledContent("Reference") { Text(reference).textSelection(.enabled) }
                            }
                            if record.problems.isEmpty {
                                Text("No problems.").foregroundStyle(.secondary)
                            } else {
                                Text("Problems (\(record.problems.count))").font(.subheadline.bold())
                                ForEach(Array(record.problems.enumerated()), id: \.offset) { _, problem in
                                    Text(problem).font(.callout.monospaced()).textSelection(.enabled)
                                }
                            }
                        }
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minWidth: 240)
                }
            }
        }
    }
}

/// What went wrong in the last run, where the outcome is shown, so that "with warnings"
/// in Slack has something to point at.
struct LastProblems: View {
    let record: RunRecord
    let showInHistory: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("\(record.outcome == .failure ? "Failed" : "Warnings") on \(record.startedAt.medium)",
                  systemImage: record.outcome.symbol)
                .foregroundStyle(record.outcome.color)
            ForEach(Array((record.problems.isEmpty ? [record.summary] : record.problems).enumerated()),
                    id: \.offset) { _, problem in
                Text(problem).font(.callout).textSelection(.enabled)
            }
            Button("Show in History", action: showInHistory).buttonStyle(.link)
        }
    }
}

extension RunOutcome {
    var label: String {
        switch self {
        case .success: return "Succeeded"
        case .warning: return "Warnings"
        case .failure: return "Failed"
        case .skipped: return "Skipped"
        }
    }

    var symbol: String {
        switch self {
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .failure: return "xmark.octagon.fill"
        case .skipped: return "forward.fill"
        }
    }

    var color: Color {
        switch self {
        case .success: return .green
        case .warning: return .orange
        case .failure: return .red
        case .skipped: return .secondary
        }
    }
}

/// Pick a version, browse or search what it holds, tick what to bring back. Archivio has
/// no versions: it shows the whole archive, with what a selection costs to retrieve.
struct RestoreView: View {
    @Environment(AppModel.self) private var model
    let job: Job
    @ViewState private var points: [RestorePoint] = []
    @ViewState private var pointId: RestorePoint.ID?
    @ViewState private var tree: FileTree?
    @ViewState private var selection = TreeSelection()
    @ViewState private var bundleSizes: [String: Int64] = [:]
    @ViewState private var search = ""
    @ViewState private var loading = false
    @ViewState private var working = false
    @ViewState private var isTest = false
    @ViewState private var message: String?
    /// A synced folder chosen for a restore, waiting for your decision.
    @ViewState private var syncedChoice: (folder: URL, service: String)?

    /// Archivio has a single point: the archive as it is now.
    private static let wholeArchive = "archive"
    private var isArchive: Bool { job.profile == .archivio }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                if isArchive {
                    Label("Everything archived, latest version of each file", systemImage: "archivebox.fill")
                        .foregroundStyle(job.profile.tint)
                } else {
                    Picker("Version", selection: $pointId) {
                        ForEach(points) { point in
                            Text("\(point.date?.medium ?? point.id) · \(point.detail)").tag(Optional(point.id))
                        }
                    }
                    .frame(maxWidth: 460)
                    .disabled(points.isEmpty)
                }
                Spacer()
                TextField("Search names", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)
                    .disabled(tree == nil)
            }
            Group {
                if let tree, !loading {
                    FileTreeView(tree: tree, selection: $selection, searchText: search)
                } else if loading {
                    ProgressView(isArchive ? "Reading the archive catalog…" : "Reading the list of files…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView {
                        Label("Nothing to show", systemImage: "clock.arrow.circlepath")
                    } description: {
                        Text(message ?? "Choose a version.")
                    } actions: {
                        if pointId != nil { Button("Try again") { Task { await loadTree() } } }
                    }
                }
            }
            .frame(minHeight: 260)
            Divider()
            summary
            HStack {
                Toggle("This is a test restore (resets the reminder)", isOn: $isTest)
                    .toggleStyle(.checkbox)
                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button(isArchive ? "Restore…" : "Restore into a folder…") { chooseFolderAndRestore() }
                    .disabled(selection.isEmpty || working)
                    .keyboardShortcut(.defaultAction)
            }
            if let message, tree != nil { Text(message).textSelection(.enabled) }
        }
        .padding(20)
        .task { await loadPoints() }
        .task(id: pointId) { await loadTree() }
        .onDisappear { model.forgetAgeKey() }
        .confirmationDialog("This folder is synced with \(syncedChoice?.service ?? "")",
                            isPresented: Binding(get: { syncedChoice != nil }, set: { if !$0 { syncedChoice = nil } }),
                            presenting: syncedChoice) { choice in
            Button("Restore into ~/Restore instead") { restore(into: safeFolder()) }
                .keyboardShortcut(.defaultAction)
            Button("Restore here anyway") { restore(into: choice.folder) }
            Button("Cancel", role: .cancel) {}
        } message: { choice in
            Text("Restored files come out decrypted, so \(choice.service) would upload them in clear. "
                 + "~/Restore is synced by nothing. Restore here only if you want the files on \(choice.service).")
        }
    }

    /// What the ticks add up to, and for Archivio what Deep Archive must retrieve for them.
    @ViewBuilder private var summary: some View {
        if let tree, !selection.isEmpty {
            let files = selection.files.count
            Text("\(files == 1 ? "1 file" : "\(files.formatted()) files") · "
                 + ByteCountFormatter.string(fromByteCount: selection.bytes(in: tree), countStyle: .file) + " to restore")
                .font(.headline)
            if isArchive {
                let bundles = Set(selection.items(in: tree).compactMap(\.bundleId))
                let bytes = bundles.reduce(Int64(0)) { $0 + (bundleSizes[$1] ?? 0) }
                let gb = Double(bytes) / 1e9
                // Bulk retrieval, plus transfer beyond the 100 GB a month that are free.
                let cost = gb * 0.005 + max(0, gb - 100) * 0.09
                Label("Deep Archive retrieves whole bundles: \(bundles.count) "
                      + "(\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))), "
                      + "about \(cost.formatted(.currency(code: "USD").precision(.fractionLength(2)))). "
                      + "The first restore asks AWS for them; they are ready within 48 hours, "
                      + "then restore the same files again.",
                      systemImage: "hourglass")
                    .font(.callout)
            }
        } else {
            Text("Tick the files and folders to bring back. Restores go into a new folder, never over the originals.")
                .foregroundStyle(.secondary)
        }
    }

    private func loadPoints() async {
        if isArchive {
            pointId = Self.wholeArchive
            bundleSizes = (try? await model.bundleSizes(job)) ?? [:]
            return
        }
        do {
            points = try await model.points(job)
            pointId = points.first?.id
            if points.isEmpty { message = "No restore points yet." }
        } catch {
            message = "Error: \(error)"
        }
    }

    private func loadTree() async {
        guard let pointId else { return }
        loading = true
        defer { loading = false }
        selection = TreeSelection()
        search = ""
        do {
            tree = try await model.contents(job, point: pointId)
            message = nil
        } catch {
            tree = nil
            message = "Error: \(error)"
        }
    }

    private func chooseFolderAndRestore() {
        guard !selection.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Restore here"
        panel.message = "Choose an empty folder or create a new one. ~/Restore is synced by no cloud service."
        let root = SyncedFolders.safeRestoreRoot()
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        panel.directoryURL = root
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        if let service = SyncedFolders.service(for: folder) {
            syncedChoice = (folder, service)
        } else {
            restore(into: folder)
        }
    }

    /// A new folder in ~/Restore named after the job and the point.
    private func safeFolder() -> URL {
        SyncedFolders.safeRestoreRoot().appendingPathComponent("\(job.name)-\(pointId ?? "restore")", isDirectory: true)
    }

    private func restore(into folder: URL) {
        guard let tree, let pointId else { return }
        working = true
        Task {
            defer { working = false }
            do {
                switch try await model.restore(job, point: pointId, selection: selection, in: tree, to: folder, isTest: isTest) {
                case .restored(let text):
                    message = text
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

/// Files left out for their size (with "Back up anyway") and the big ones backed up.
struct LargeFilesSection: View {
    @Environment(AppModel.self) private var model
    let job: Job
    let state: JobState

    var body: some View {
        let skipped = (state.skippedLarge ?? [:]).sorted { $0.value > $1.value }
        let backedUp = (state.largeFiles ?? [:]).sorted { $0.value > $1.value }
        let new = Set(state.newLargeFiles ?? [])
        if !skipped.isEmpty {
            Section("Not backed up: over \(job.maxFileMiB ?? 0) MB") {
                ForEach(skipped, id: \.key) { file in
                    HStack {
                        FileRow(path: file.key, size: file.value)
                        Button("Back up anyway") { model.allowLargeFile(file.key, in: job) }
                    }
                }
                Text("To leave a whole folder out instead, put an empty file named .nobackup in it.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        if !backedUp.isEmpty {
            Section("Large files backed up (videos and mail not listed)") {
                ForEach(backedUp, id: \.key) { file in
                    HStack {
                        FileRow(path: file.key, size: file.value)
                        if new.contains(file.key) { Text("new").font(.caption).foregroundStyle(.orange) }
                    }
                }
            }
        }
    }
}

struct FileRow: View {
    let path: String
    let size: Int64

    var body: some View {
        LabeledContent {
            Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)).monospacedDigit()
        } label: {
            Text((path as NSString).lastPathComponent)
            Text(path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }
}
