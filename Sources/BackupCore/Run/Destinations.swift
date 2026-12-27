import Foundation

/// Turns a destination from the config into something the engines can use.
public struct ResolvedDestination {
    public let destination: Destination
    public let store: ObjectStore
    /// Key prefix inside the store (S3 only; a disk destination folds it into its root).
    public let keyPrefix: String?
    public let credentials: AWSCredentials?

    public func resticRepository(job: String) -> String {
        switch destination.kind {
        case .s3:
            let path = [destination.bucket ?? "", keyPrefix, "restic", job].compactMap { $0 }
                .filter { !$0.isEmpty }.joined(separator: "/")
            return "s3:https://s3.\(destination.region ?? "").amazonaws.com/\(path)"
        case .disk:
            return URL(fileURLWithPath: destination.path ?? "/")
                .appendingPathComponent(destination.prefix ?? "")
                .appendingPathComponent("restic").appendingPathComponent(job).path
        }
    }
}

public enum DestinationResolver {
    public static func isAvailable(_ destination: Destination) -> Bool {
        switch destination.kind {
        case .s3:
            return true
        case .disk:
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: destination.path ?? "", isDirectory: &isDir) && isDir.boolValue
        }
    }

    public static func resolve(_ destination: Destination) throws -> ResolvedDestination {
        switch destination.kind {
        case .disk:
            var root = URL(fileURLWithPath: destination.path ?? "/")
            if let prefix = destination.prefix, !prefix.isEmpty { root.appendPathComponent(prefix) }
            return ResolvedDestination(destination: destination, store: LocalDirectoryStore(root: root),
                                       keyPrefix: nil, credentials: nil)
        case .s3:
            guard let command = destination.credentialProcess else {
                throw CredentialError(message: "destination \"\(destination.name)\" has no credentialProcess: "
                                      + "AWS access (IAM Roles Anywhere) is not configured yet")
            }
            let provider = CredentialProcessProvider(command: command)
            let credentials = try provider.credentials()
            let store = S3Store(bucket: destination.bucket ?? "", region: destination.region ?? "",
                                credentials: provider)
            return ResolvedDestination(destination: destination, store: store,
                                       keyPrefix: destination.prefix, credentials: credentials)
        }
    }
}

/// One run at a time per lock (`AppPaths.lock` or `archiveLock`), whether it comes from the
/// agent, the CLI or the app.
public final class RunLock {
    private let descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    public static func acquire(_ url: URL) -> RunLock? {
        try? FileManager.default.ensureDirectory(url.deletingLastPathComponent())
        let fd = open(url.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return nil
        }
        return RunLock(descriptor: fd)
    }

    deinit {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}

/// A short, path-free reason, safe for Slack.
public func failureCategory(_ error: Error) -> String {
    switch error {
    case is ConfigurationError: return "invalid configuration"
    case is KeychainError: return "missing Keychain item"
    case is CredentialError: return "AWS credentials unavailable"
    case is S3Error, is StorageError: return "destination unreachable or refused"
    case is BackupsGone: return "the earlier backups are gone from the destination"
    case is CipherError: return "encryption"
    case let process as ProcessError where process.tool.hasPrefix("restic"): return "restic"
    case is ExportError: return "contacts/birthdays export"
    case is CancellationError: return "interrupted"
    default: return "internal error"
    }
}
