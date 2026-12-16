import AppKit
import BackupCore

/// Asks for the age private key in a window with a hidden field. The key is checked against
/// the public key in config.json before it is accepted, and never written anywhere.
@MainActor
enum AgeKeyPrompt {
    /// The key, or nil when you press Cancel.
    static func ask(recipient: String) async -> String? {
        // From the run loop, not from inside a main-actor task: a modal window opened there
        // would stop every other main-actor task until it closes.
        await withCheckedContinuation { continuation in
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated { continuation.resume(returning: run(recipient: recipient)) }
            }
        }
    }

    private static func run(recipient: String) -> String? {
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 24))
        field.placeholderString = "AGE-SECRET-KEY-1…"
        field.setAccessibilityLabel("age key")
        let alert = NSAlert()
        alert.messageText = "Enter the age key"
        alert.informativeText = "Critical and Archive backups open only with the age key, which is not stored on this "
            + "Mac: copy it from your password manager. It stays in memory until you leave this screen."
        alert.accessoryView = field
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        while alert.runModal() == .alertFirstButtonReturn {
            let key = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            field.stringValue = ""
            do {
                try AgeCipher.check(identity: key, opens: recipient)
                return key
            } catch {
                alert.alertStyle = .warning
                alert.informativeText = "Not accepted: \(error)."
            }
        }
        return nil
    }
}
