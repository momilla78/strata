import Foundation
import Security

/// The credentials a scheduled backup needs: the restic password and the Slack webhook.
/// Nothing here is ever written to a file, a log or a notification. The age private key is
/// deliberately not among them: backups need only the public key, and whatever is in this
/// Keychain can be read by any process running as the user.
public enum KeychainItem: String, CaseIterable, Sendable {
    case resticPassword = "restic-repository"
    case slackWebhook = "slack-webhook"

    public static let service = "BackupTool"
}

public struct KeychainError: Error, CustomStringConvertible {
    public let item: KeychainItem
    public let status: OSStatus

    public var description: String {
        if status == errSecItemNotFound {
            return "Keychain item \"\(item.rawValue)\" is missing: run `backuptool keys setup`"
        }
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)"
        return "Keychain item \"\(item.rawValue)\": \(message)"
    }
}

public protocol CredentialStore: Sendable {
    func read(_ item: KeychainItem) throws -> String
    func write(_ item: KeychainItem, value: String) throws
    func exists(_ item: KeychainItem) -> Bool
}

public struct Keychain: CredentialStore {
    public init() {}

    private func query(_ item: KeychainItem) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: KeychainItem.service,
         kSecAttrAccount as String: item.rawValue]
    }

    /// Read through Apple's `security` tool, like restic does, not by this app. The app is
    /// signed without an Apple Team ID, so macOS ties "Always Allow" to one exact build and
    /// asks again after every update, at night too, with no one there to answer. `security`
    /// is the same program from one update of the app to the next: allowed once, it stays
    /// allowed. The secret comes back on a pipe, never in an argument or a log.
    public func read(_ item: KeychainItem) throws -> String {
        let result = try ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/security"),
                                           ["find-generic-password", "-s", KeychainItem.service,
                                            "-a", item.rawValue, "-w"])
        guard result.status == 0 else {
            // 44 is "not found"; anything else (denied, cancelled) is not worth guessing at.
            throw KeychainError(item: item, status: result.status == 44 ? errSecItemNotFound : errSecAuthFailed)
        }
        var value = result.stdoutText
        if value.hasSuffix("\n") { value.removeLast() }
        return value
    }

    public func write(_ item: KeychainItem, value: String) throws {
        let data = Data(value.utf8)
        let update = SecItemUpdate(query(item) as CFDictionary,
                                   [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw KeychainError(item: item, status: update) }
        var add = query(item)
        add[kSecValueData as String] = data
        // Readable only while the Mac is unlocked after the first login, never synced to iCloud.
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(item: item, status: status) }
    }

    public func exists(_ item: KeychainItem) -> Bool {
        SecItemCopyMatching(query(item) as CFDictionary, nil) == errSecSuccess
    }

    /// restic asks for its password by running this command (RESTIC_PASSWORD_COMMAND), so
    /// the password never appears in an environment variable or an argument list.
    public static var resticPasswordCommand: String {
        "/usr/bin/security find-generic-password -s \(KeychainItem.service) -a \(KeychainItem.resticPassword.rawValue) -w"
    }
}

/// In-memory store for tests and previews.
public final class MemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private var values: [KeychainItem: String]
    private let lock = NSLock()

    public init(_ values: [KeychainItem: String] = [:]) {
        self.values = values
    }

    public func read(_ item: KeychainItem) throws -> String {
        lock.lock(); defer { lock.unlock() }
        guard let value = values[item] else { throw KeychainError(item: item, status: errSecItemNotFound) }
        return value
    }

    public func write(_ item: KeychainItem, value: String) throws {
        lock.lock(); defer { lock.unlock() }
        values[item] = value
    }

    public func exists(_ item: KeychainItem) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return values[item] != nil
    }
}

/// Where a secret is shown: the terminal itself, never standard output, which a script or an
/// AI agent could capture. A second line of defence only: a process that makes its own
/// terminal gets past it, and can read the restic password from the Keychain anyway.
public struct SecretTerminal {
    private let terminal: FileHandle

    public init() throws {
        if let reason = Self.refusal(outputIsTerminal: isatty(STDOUT_FILENO) == 1,
                                     environment: ProcessInfo.processInfo.environment) {
            throw CipherError(message: reason)
        }
        guard let terminal = FileHandle(forWritingAtPath: "/dev/tty") else {
            throw CipherError(message: "no terminal to show it on")
        }
        self.terminal = terminal
    }

    static func refusal(outputIsTerminal: Bool, environment: [String: String]) -> String? {
        if environment["CLAUDECODE"] != nil { return "not shown to an AI agent: run this yourself in Terminal" }
        return outputIsTerminal ? nil : "not shown when the output is redirected: run this yourself in Terminal"
    }

    public func show(_ text: String) {
        terminal.write(Data((text + "\n").utf8))
    }
}
