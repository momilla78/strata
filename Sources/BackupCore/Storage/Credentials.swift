import Foundation

public struct AWSCredentials: Sendable, Equatable {
    public let accessKeyId: String
    public let secretAccessKey: String
    public let sessionToken: String?
    public let expiration: Date?

    public init(accessKeyId: String, secretAccessKey: String, sessionToken: String? = nil,
                expiration: Date? = nil) {
        self.accessKeyId = accessKeyId
        self.secretAccessKey = secretAccessKey
        self.sessionToken = sessionToken
        self.expiration = expiration
    }

    /// Environment for tools that talk to S3 themselves (restic).
    public var environment: [String: String] {
        var env = ["AWS_ACCESS_KEY_ID": accessKeyId, "AWS_SECRET_ACCESS_KEY": secretAccessKey]
        if let sessionToken { env["AWS_SESSION_TOKEN"] = sessionToken }
        return env
    }
}

/// Where temporary AWS credentials come from. The tool never stores keys: it asks a
/// provider each time and caches the answer until shortly before it expires.
public protocol CredentialProvider: Sendable {
    func credentials() throws -> AWSCredentials
}

public struct CredentialError: Error, CustomStringConvertible {
    public let message: String
    public var description: String { message }
}

/// Runs a command that follows the AWS `credential_process` contract: JSON on stdout with
/// Version 1, AccessKeyId, SecretAccessKey and optionally SessionToken and Expiration.
///
/// This is the plug for IAM Roles Anywhere (`aws_signing_helper credential-process
/// --certificate … --trust-anchor-arn … --profile-arn … --role-arn …`), which is still to be
/// discussed and is deliberately not wired here. Any other provider that speaks the same
/// contract works too.
public final class CredentialProcessProvider: CredentialProvider, @unchecked Sendable {
    private let command: [String]
    private var cached: AWSCredentials?
    private let lock = NSLock()

    public init(command: [String]) {
        self.command = command
    }

    public func credentials() throws -> AWSCredentials {
        lock.lock(); defer { lock.unlock() }
        if let cached, let expiration = cached.expiration, expiration.timeIntervalSinceNow > 300 {
            return cached
        }
        guard let first = command.first else { throw CredentialError(message: "credentialProcess is empty") }
        let executable = first.hasPrefix("/") ? URL(fileURLWithPath: first) : ProcessRunner.locate(first)
        guard let executable else {
            throw CredentialError(message: "credentialProcess: \(first) not found")
        }
        let result = try ProcessRunner.run(executable, Array(command.dropFirst()))
        guard result.status == 0 else {
            // stderr only: stdout of a credential process is the credential itself.
            let detail = result.stderrText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300)
            throw CredentialError(message: "credentialProcess failed (status \(result.status))"
                                  + (detail.isEmpty ? "" : ": \(detail)"))
        }
        let parsed = try Self.parse(result.stdout)
        cached = parsed
        return parsed
    }

    static func parse(_ data: Data) throws -> AWSCredentials {
        struct Output: Decodable {
            let Version: Int
            let AccessKeyId: String
            let SecretAccessKey: String
            let SessionToken: String?
            let Expiration: String?
        }
        guard let output = try? JSONDecoder().decode(Output.self, from: data), output.Version == 1 else {
            throw CredentialError(message: "credentialProcess did not return Version 1 credentials")
        }
        let expiration = output.Expiration.flatMap { ISO8601DateFormatter().date(from: $0) }
        return AWSCredentials(accessKeyId: output.AccessKeyId, secretAccessKey: output.SecretAccessKey,
                              sessionToken: output.SessionToken, expiration: expiration)
    }
}

/// Fixed credentials, for tests only.
public struct StaticCredentialProvider: CredentialProvider {
    public let value: AWSCredentials
    public init(_ value: AWSCredentials) { self.value = value }
    public func credentials() throws -> AWSCredentials { value }
}
