import AppKit
import BackupCore
import SwiftUI

/// Shown instead of everything else when config.json, or the programs, are not the approved
/// ones: what changed, and the button that asks for the administrator password.
struct ApprovalView: View {
    @Environment(AppModel.self) private var model
    let request: ApprovalRequest

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Backups stopped: approval needed", systemImage: "lock.trianglebadge.exclamationmark")
                .font(.title2.bold())
            Text("Nothing runs until you approve this with the administrator password. If you did not change "
                 + "anything yourself, do not approve it: something else on this Mac did.")
            if !request.programs.isEmpty {
                Text("Programs to install from this app: \(request.programs.map(\.rawValue).joined(separator: ", "))")
            }
            if request.config != nil {
                Text("What changes in the configuration (- before, + after):").font(.headline)
                ChangesText(text: request.changes)
            }
            HStack {
                Button("Approve…") { model.approvePending() }.disabled(model.approving)
                Button("Open the BackupTool folder") { model.revealSupportFolder() }
            }
            // Stays until the next try: a refusal that flashes by looks like nothing happened.
            if let error = model.approvalError {
                Label {
                    Text(error).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                } icon: {
                    Image(systemName: "exclamationmark.octagon.fill")
                }
                .foregroundStyle(.red)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Not approved: \(error)")
            }
        }
        .onChange(of: model.approvalError) { _, error in
            if let error { AccessibilityNotification.Announcement("Not approved: \(error)").post() }
        }
        .padding(24)
        .frame(maxWidth: 760, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct ChangesText: View {
    let text: String

    var body: some View {
        // Long values wrap: nothing to look for beyond the right edge.
        ScrollView(.vertical) {
            Text(text).font(.callout.monospaced()).textSelection(.enabled)
                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityLabel("Changes")
    }
}

/// Shows a change made in the app before macOS asks for the password.
@MainActor
enum ApprovalPrompt {
    static func ask(_ request: ApprovalRequest) async -> Bool {
        // From the run loop, for the same reason as AgeKeyPrompt.
        await withCheckedContinuation { continuation in
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated { continuation.resume(returning: run(request)) }
            }
        }
    }

    private static func run(_ request: ApprovalRequest) -> Bool {
        let changes = NSHostingView(rootView: ChangesText(text: request.changes))
        changes.frame = NSRect(x: 0, y: 0, width: 560, height: 260)
        let alert = NSAlert()
        alert.messageText = "Approve this change?"
        alert.informativeText = "macOS then asks for the administrator password. Cancel leaves everything as it was."
        alert.accessoryView = changes
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
}
