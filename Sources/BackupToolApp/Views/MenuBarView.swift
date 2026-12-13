import BackupCore
import SwiftUI

struct MenuBarView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                StatusIcon(status: model.overall)
                Text(model.overall.isAlarm ? "Needs attention" : "Backups OK").font(.headline)
            }
            Divider()
            if let error = model.configError {
                Text("Setup needed").foregroundStyle(.orange)
                Text(error).font(.caption).lineLimit(3)
            }
            ForEach(model.jobs, id: \.name) { job in
                HStack(alignment: .center) {
                    if let live = model.live(job) {
                        ProgressRing(value: live.overall, tint: job.profile.tint, size: 16, lineWidth: 3, showsLabel: false)
                    } else {
                        StatusIcon(status: model.status(job))
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(job.displayName).font(.body.weight(.medium))
                        Text(menuLine(job)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                    Spacer()
                    Button {
                        model.runNow(job)
                    } label: {
                        Image(systemName: "play.fill")
                    }
                    .buttonStyle(.borderless)
                    .disabled(model.isRunning(job))
                    .accessibilityLabel("Run \(job.displayName) now")
                    .help("Run now")
                }
            }
            if let error = model.state.notifications.lastError {
                Label(error, systemImage: "bell.slash").font(.caption).foregroundStyle(.orange)
            }
            Divider()
            HStack {
                Button("Open BackupTool") {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 340)
        .onAppear { model.reload() }
    }

    private func menuLine(_ job: Job) -> String {
        if let live = model.live(job) {
            return [live.message, RunProgressText.overall(live)].compactMap { $0 }.joined(separator: " · ")
        }
        return model.jobState(job).lastSuccess.map { "succeeded \($0.relative)" } ?? model.status(job).label
    }
}
