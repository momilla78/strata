import AppKit
import BackupCore
import SwiftUI

/// Asks before quitting while a backup runs: the backup lives in this process, and quitting
/// would cut it off halfway.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let running = model?.progress.keys.sorted(), !running.isEmpty else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "A backup is running"
        alert.informativeText = "Quitting now stops \(running.joined(separator: ", ")) halfway. Nothing is lost: "
            + "the next run continues from what was already uploaded, but until then the backup is not complete."
        alert.addButton(withTitle: "Keep running")
        alert.addButton(withTitle: "Quit anyway")
        alert.alertStyle = .warning
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }
}

@main
struct BackupToolApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ViewState private var model = AppModel()

    init() {
        // Backups started here read online-only Drive files: let them download.
        FileScanner.allowCloudDownloads()
    }

    var body: some Scene {
        WindowGroup("BackupTool", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 980, minHeight: 560)
                .onAppear {
                    delegate.model = model
                    (Appearance(rawValue: UserDefaults.standard.string(forKey: Appearance.storageKey) ?? "") ?? .system).apply()
                }
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("Ricarica") { model.reload() }.keyboardShortcut("r")
            }
        }

        Settings {
            SettingsView()
        }

        MenuBarExtra {
            MenuBarView().environment(model)
        } label: {
            Image(systemName: model.overall.isAlarm ? "externaldrive.badge.exclamationmark" : "externaldrive.badge.checkmark")
                .accessibilityLabel("BackupTool: \(model.overall.label)")
        }
        .menuBarExtraStyle(.window)
    }
}
