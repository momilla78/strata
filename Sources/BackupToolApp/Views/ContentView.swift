import BackupCore
import SwiftUI

enum SidebarItem: Hashable {
    case overview
    case explorer
    case find
    case storage
    case job(String)
}

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @ViewState private var selection: SidebarItem? = .overview
    @ViewState private var addingBackup = false

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Label("Overview", systemImage: "square.grid.2x2").tag(SidebarItem.overview)
                // The tag goes last: on the outside, the list reads it to select the row.
                Label("What is covered", systemImage: "scope")
                    .badge(model.state.uncovered?.count ?? 0)
                    .tag(SidebarItem.explorer)
                Label("Find a file", systemImage: "magnifyingglass").tag(SidebarItem.find)
                Label("AWS storage", systemImage: "externaldrive.connected.to.line.below").tag(SidebarItem.storage)
                Section("Backups") {
                    ForEach(model.jobs, id: \.name) { job in
                        HStack {
                            Label {
                                Text(job.displayName)
                            } icon: {
                                Image(systemName: job.profile.symbol).foregroundStyle(job.profile.tint)
                            }
                            Spacer()
                            StatusIcon(status: model.status(job))
                        }
                        .tag(SidebarItem.job(job.name))
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 220)
        } detail: {
            Group {
                if let request = model.pendingApproval {
                    ApprovalView(request: request)
                } else if let error = model.configError {
                    SetupView(error: error)
                } else {
                    switch selection {
                    case .explorer:
                        CoverageView().background(Theme.canvas)
                    case .storage:
                        StorageView().background(Theme.canvas)
                    case .find:
                        FindView().background(Theme.canvas)
                    case .job(let name):
                        if let job = model.jobs.first(where: { $0.name == name }) {
                            JobDetailView(job: job).id(name).background(Theme.canvas)
                        }
                    default:
                        OverviewView(selection: $selection)
                    }
                }
            }
            .toolbar {
                ToolbarItem {
                    Button { addingBackup = true } label: { Label("New backup", systemImage: "plus") }
                        .help("Choose new folders to back up, and how")
                        .disabled(model.config == nil)
                }
                ToolbarItem {
                    Button { model.reload() } label: { Label("Reload", systemImage: "arrow.clockwise") }
                        .help("Reloads configuration, state and history")
                }
            }
            .sheet(isPresented: $addingBackup) {
                JobEditorView(job: nil, destinations: model.config?.destinations ?? [])
            }
        }
        .overlay(alignment: .bottom) {
            if let banner = model.banner {
                Text(banner)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .padding()
                    .onTapGesture { model.banner = nil }
                    .task(id: banner) {
                        try? await Task.sleep(nanoseconds: 6_000_000_000)
                        if model.banner == banner { model.banner = nil }
                    }
                    .accessibilityAddTraits(.isStaticText)
            }
        }
    }
}

extension ProfileKind {
    var title: String {
        switch self {
        case .attivo: return "Active"
        case .critico: return "Critical"
        case .archivio: return "Archive"
        }
    }

    var symbol: String {
        switch self {
        case .attivo: return "arrow.triangle.2.circlepath.circle"
        case .critico: return "lock.doc"
        case .archivio: return "archivebox"
        }
    }

    var explanation: String {
        switch self {
        case .attivo: return "Incremental with restic: uploads only what changed."
        case .critico: return "A complete, independent copy on every run."
        case .archivio: return "Uploaded once to Deep Archive, never resynced."
        }
    }
}

extension Destination {
    /// What you read in the app instead of the config name.
    var title: String {
        switch (kind, intendedProfile) {
        case (.s3, .archivio?): return "AWS · Archive vault"
        case (.s3, .critico?): return "AWS · Full copies"
        case (.s3, .attivo?): return "AWS · Versioned backups"
        case (.s3, nil): return "AWS · \(bucket ?? name)"
        case (.disk, _): return "Disk · \(URL(fileURLWithPath: path ?? "/").lastPathComponent)"
        }
    }

    var detail: String {
        switch (kind, intendedProfile) {
        case (.s3, .archivio?): return "Glacier Deep Archive: the cheapest. Files are locked for 180 days; a restore takes 12–48 hours."
        case (.s3, .critico?): return "S3 Standard: one complete encrypted copy on every run, readable at once."
        case (.s3, .attivo?): return "S3 Standard: restic keeps every version and uploads only what changed."
        case (.s3, nil): return "S3 bucket \(bucket ?? "")."
        case (.disk, _): return "External disk at \(path ?? "")."
        }
    }
}

struct StatusIcon: View {
    let status: JobStatus

    var body: some View {
        Image(systemName: status.symbol)
            .foregroundStyle(color)
            .accessibilityLabel(status.label)
            .help(status.label)
    }

    var color: Color {
        switch status {
        case .running: return .blue
        case .guardTripped, .failure: return .red
        case .stale, .warning: return .orange
        case .ok: return .green
        case .never: return .secondary
        }
    }
}

/// Shown when config.json is missing or invalid: what to run, in order.
struct SetupView: View {
    @Environment(AppModel.self) private var model
    let error: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label("Setup needed", systemImage: "wrench.and.screwdriver")
                    .font(.title2.bold())
                Text(error).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                Text("In Terminal, in this order:").font(.headline)
                ForEach(["backuptool programs install", "backuptool keys setup", "backuptool keys recovery",
                         "backuptool config init", "backuptool config approve"], id: \.self) { command in
                    Text(command).font(.body.monospaced()).textSelection(.enabled)
                        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                }
                HStack {
                    Button("Open the BackupTool folder") { model.revealSupportFolder() }
                    Button("Try again") { model.reload() }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(24)
            .frame(maxWidth: 640, alignment: .leading)
        }
    }
}
