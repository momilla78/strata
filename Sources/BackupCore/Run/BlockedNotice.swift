import CryptoKit
import Foundation

/// Says that backups have stopped because config.json, or the programs, are not approved. The
/// agent calls it at every run, every 15 minutes: each situation is reported once per channel.
public enum BlockedNotice {
    public static func send(paths: AppPaths, credentials: CredentialStore = Keychain(),
                            system: SystemNotifier? = AppleScriptNotifier(), slack: MessageSender? = nil) async {
        let credentials = paths.allowed(credentials), system = paths.allowed(system)
        let file = (try? Data(contentsOf: paths.config)) ?? Data()
        let programs = paths.programsRequest().programs.map(\.rawValue).joined(separator: ",")
        let situation = SHA256.hash(data: file + Data(programs.utf8)).map { String(format: "%02x", $0) }.joined()
        let store = StateStore(url: paths.state)
        var notice = store.load().blocked ?? BlockedState(situation: situation)
        if notice.situation != situation { notice = BlockedState(situation: situation) }
        // Nothing from the files goes into the message: someone else may have written them.
        let text = "No backup runs: config.json, or the programs BackupTool uses, are not the ones you approved. "
            + "Open BackupTool to see what changed. If you did not change anything, do not approve it."
        // The settings of the approved copy, never those of the file that was refused.
        let settings = paths.protected?.approvedConfig().flatMap { try? Configuration.decode($0) }?.notifications
        if notice.macOS != true, settings?.macOS != false, let system {
            system.post(title: "Backups stopped", body: text)
            notice.macOS = true
        }
        var failure: String?
        if notice.slack != true, settings?.slack != false {
            do {
                let sender = try slack ?? SlackWebhookSender(webhook: credentials.read(.slackWebhook))
                try await sender.send(":rotating_light: *Backups stopped*. " + text)
                notice.slack = true
            } catch {
                // Seen in the app; tried again at the next run.
                failure = (error as? NotifyError)?.message ?? "Slack webhook missing or invalid in the Keychain"
            }
        }
        let reported = notice
        let problem = failure
        try? store.update {
            $0.blocked = reported
            if let problem { $0.notifications.lastError = problem }
        }
    }
}
