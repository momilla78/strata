import BackupCore
import SwiftUI

/// Which cards the board shows. Kept between launches, with the Archive column's state.
enum OverviewFilter: String, CaseIterable {
    case all, attention, running

    var title: String {
        switch self {
        case .all: return "All"
        case .attention: return "Needs attention"
        case .running: return "Running"
        }
    }
}

/// A board with one column per type of backup. The Archive column can fold into a narrow
/// summary: once an archive is complete there is little to look at day to day.
struct OverviewView: View {
    @Environment(AppModel.self) private var model
    @Binding var selection: SidebarItem?
    @AppStorage("overview.filter") private var filter = OverviewFilter.all.rawValue
    @AppStorage("overview.archiveFolded") private var archiveFolded = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                if let error = model.state.notifications.lastError {
                    notice("Slack notifications not sent: \(error)", symbol: "bell.slash")
                }
                if let problem = model.state.recoveryKitProblem {
                    notice("Recovery kit not updated: \(problem)", symbol: "lifepreserver")
                }
                Picker("Show", selection: $filter) {
                    ForEach(OverviewFilter.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 380)
                HStack(alignment: .top, spacing: 14) {
                    ForEach(ProfileKind.allCases, id: \.self) { kind in
                        if kind == .archivio && archiveFolded {
                            FoldedColumn(jobs: jobs(kind)) { archiveFolded = false }
                        } else {
                            BoardColumn(kind: kind, jobs: jobs(kind).filter(matches),
                                        hiddenCount: jobs(kind).count - jobs(kind).filter(matches).count,
                                        fold: kind == .archivio ? { archiveFolded = true } : nil) { job in
                                selection = .job(job.name)
                            }
                        }
                    }
                }
            }
            .padding(24)
        }
        .background(Theme.canvas)
        .navigationTitle("Overview")
    }

    private func jobs(_ kind: ProfileKind) -> [Job] { model.jobs.filter { $0.profile == kind } }

    private func matches(_ job: Job) -> Bool {
        switch OverviewFilter(rawValue: filter) ?? .all {
        case .all: return true
        case .attention: return model.status(job).isAlarm || model.jobState(job).guardTrip != nil
        case .running: return model.isRunning(job)
        }
    }

    private func notice(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .foregroundStyle(.orange)
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }

    private var header: some View {
        HStack(spacing: 14) {
            StatusIcon(status: model.overall).font(.system(size: 34))
            VStack(alignment: .leading) {
                Text(model.overall.isAlarm ? "Something needs attention" : "Backups are in good shape")
                    .font(.title2.bold())
                Text("\(model.jobs.count) backups configured · destinations: "
                     + (model.config?.destinations.map(\.name).joined(separator: ", ") ?? "-"))
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// One type of backup: a coloured header and its cards.
struct BoardColumn: View {
    let kind: ProfileKind
    let jobs: [Job]
    let hiddenCount: Int
    let fold: (() -> Void)?
    let open: (Job) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ColumnHeader(kind: kind, count: jobs.count + hiddenCount) {
                if let fold {
                    Button(action: fold) { Image(systemName: "sidebar.right") }
                        .buttonStyle(.borderless)
                        .help("Fold the Archive column into a summary")
                        .accessibilityLabel("Fold the Archive column")
                }
            }
            ForEach(jobs, id: \.name) { job in
                JobCard(job: job) { open(job) }
            }
            if jobs.isEmpty {
                Text(hiddenCount > 0 ? "\(hiddenCount) hidden by the filter" : "No backups of this type")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            }
        }
        .padding(12)
        .frame(minWidth: 230, maxWidth: .infinity, alignment: .top)
        .background(Theme.column, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(kind.title) backups")
    }
}

/// The Archive column folded: how many archives and whether they are all fine.
struct FoldedColumn: View {
    @Environment(AppModel.self) private var model
    let jobs: [Job]
    let unfold: () -> Void

    var body: some View {
        let alarms = jobs.filter { model.status($0).isAlarm }.count
        let running = jobs.filter { model.isRunning($0) }.count
        VStack(alignment: .leading, spacing: 10) {
            ColumnHeader(kind: .archivio, count: jobs.count) {
                Button(action: unfold) { Image(systemName: "sidebar.left") }
                    .buttonStyle(.borderless)
                    .help("Show the archive cards")
                    .accessibilityLabel("Show the Archive column")
            }
            Label(alarms > 0 ? "\(alarms) need attention" : "All fine",
                  systemImage: alarms > 0 ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(alarms > 0 ? .orange : .green)
                .font(.callout)
            if running > 0 {
                Label("\(running) running", systemImage: "arrow.triangle.2.circlepath")
                    .font(.callout).foregroundStyle(ProfileKind.archivio.tint)
            }
        }
        .padding(12)
        .frame(width: 170, alignment: .topLeading)
        .background(Theme.column, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .contain)
    }
}

struct ColumnHeader<Accessory: View>: View {
    let kind: ProfileKind
    let count: Int
    @ViewBuilder let accessory: Accessory

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Capsule().fill(kind.tint.gradient).frame(height: 4)
            HStack(spacing: 6) {
                Image(systemName: kind.symbol).foregroundStyle(kind.tint)
                Text(kind.title).font(.headline)
                Text("\(count)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Theme.hairline, in: Capsule())
                Spacer()
                accessory
            }
        }
    }
}

struct JobCard: View {
    @Environment(AppModel.self) private var model
    let job: Job
    let open: () -> Void

    var body: some View {
        let status = model.status(job)
        let state = model.jobState(job)
        VStack(alignment: .leading, spacing: 10) {
            Text(job.displayName).font(.headline).lineLimit(2)
            if let live = model.live(job) {
                CompactRunProgress(progress: live, tint: job.profile.tint, background: model.isBackground(job))
            } else {
                HStack(spacing: 6) {
                    StatusIcon(status: status)
                    Text(status.label).font(.subheadline)
                }
            }
            Grid(alignment: .leading, verticalSpacing: 4) {
                GridRow {
                    Text("Last success").foregroundStyle(.secondary)
                    Text(state.lastSuccess?.relative ?? "never")
                }
                GridRow {
                    Text("Schedule").foregroundStyle(.secondary)
                    Text(model.nextRun(job))
                }
            }
            .font(.callout)
            if state.guardTrip != nil { GuardBanner(job: job) }
            HStack {
                Button("Details", action: open)
                Spacer()
                Button {
                    model.runNow(job)
                } label: {
                    Label("Run now", systemImage: "play.fill")
                }
                .disabled(model.isRunning(job))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12)
            .strokeBorder(status.isAlarm ? Color.red.opacity(0.6) : Theme.hairline))
        .shadow(color: .black.opacity(0.06), radius: 3, y: 1)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(job.displayName)
    }
}

/// The anti-emptying guard: explains what happened and asks for an explicit confirmation.
struct GuardBanner: View {
    @Environment(AppModel.self) private var model
    let job: Job
    @ViewState private var confirming = false

    var body: some View {
        if let trip = model.jobState(job).guardTrip {
            VStack(alignment: .leading, spacing: 8) {
                Label(trip.isChanges ? "Many files changed at once" : "The backup shrank",
                      systemImage: "exclamationmark.octagon.fill")
                    .font(.headline).foregroundStyle(.red)
                Text("\(trip.description.prefix(1).uppercased() + trip.description.dropFirst()), detected \(trip.at.relative). "
                     + "Deleting old backups is on hold: the versions from before are safe.")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Button("This was intended, release…") { confirming = true }
            }
            .padding(10)
            .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            .confirmationDialog("Was the change in \(job.displayName) intended?", isPresented: $confirming) {
                Button("Yes, resume retention", role: .destructive) { model.acknowledgeGuard(job) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("From the next backup, retention resumes and older backups may be deleted. "
                     + "If you do not know why this happened, cancel and check first.")
            }
        }
    }
}
