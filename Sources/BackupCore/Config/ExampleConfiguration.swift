import Foundation

extension Configuration {
    /// The starting point written by `backuptool config init`: a few typical jobs, pointing
    /// at the buckets of the account in `rolesAnywhere` (infra/) and reaching it with the
    /// Mac's Roles Anywhere certificate. Without it, placeholders to fill in by hand.
    public static func example(ageRecipient: String, rolesAnywhere: RolesAnywhere = .placeholder) -> Configuration {
        let s3 = { (name: String, bucket: String) in
            Destination(name: name, kind: .s3, bucket: "backup-tool-\(bucket)-\(rolesAnywhere.account)",
                        region: RolesAnywhere.region, credentialProcess: rolesAnywhere.credentialProcess)
        }
        return Configuration(
            ageRecipient: ageRecipient,
            destinations: [s3("s3-attivo", "restic"), s3("s3-critico", "critico"), s3("s3-archivio", "archive")],
            jobs: [
                Job(name: "claude", profile: .critico, sources: ["~/.claude"], destination: "s3-critico",
                    schedule: .daily(hour: 2, minute: 30), retention: .criticoDefault),
                Job(name: "contatti", profile: .critico, sources: [], destination: "s3-critico",
                    schedule: .daily(hour: 2, minute: 45), retention: .criticoDefault,
                    guardCounters: [GuardCounter(kind: .contacts)], exportContacts: true, exportBirthdays: true),
                Job(name: "documenti", profile: .attivo, sources: ["~/Documents", "~/Desktop", "~/Library/CloudStorage"],
                    excludes: ["*.tmp", "Caches"], destination: "s3-attivo", schedule: .daily(hour: 3),
                    retention: .attivoDefault),
                // Code is on GitHub already: what matters here is what is not, such as
                // .env files and local data. Folders that a tool regenerates are left out,
                // and a file over 50 MB waits for your decision.
                Job(name: "progetti", profile: .attivo, sources: ["~/Projects"],
                    excludes: Job.regenerableFolders, destination: "s3-attivo",
                    schedule: .daily(hour: 4), retention: .attivoDefault, maxFileMiB: 50),
                Job(name: "posta", profile: .attivo, sources: ["~/Library/Mail"], destination: "s3-attivo",
                    schedule: .daily(hour: 3, minute: 30), retention: .attivoDefault,
                    guardCounters: [GuardCounter(kind: .mailMessages, path: "~/Library/Mail")]),
                Job(name: "video", profile: .archivio, sources: ["/Volumes/VIDEO"], destination: "s3-archivio",
                    schedule: Schedule(kind: .manual), bandwidthKiBps: 4096, pauseOnBattery: true,
                    priority: [], bundleSizeMiB: 2048),
            ],
            notifications: NotificationSettings(macOS: true, slack: false, digestWeekday: 2, staleAfterDays: 2),
            recoveryKit: "s3-archivio")
    }
}

extension AgeCipher {
    /// The public recipient of an identity, via `age-keygen -y`.
    public static func recipient(forIdentity identity: String) throws -> String {
        guard let keygen = ProcessRunner.locate("age-keygen") else {
            throw CipherError(message: "age-keygen is not installed: brew install age")
        }
        return try ProcessRunner.check(keygen, ["-y"], stdin: Data((identity + "\n").utf8))
            .stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The Mac's way into AWS: the values of `terraform output roles_anywhere` in infra/, kept in
/// infra/.env.local (never in the repository), and the helper installed by
/// scripts/create-mac-certificate.sh.
public struct RolesAnywhere: Sendable, Equatable {
    public static let helper = AppPaths.standard.root.appendingPathComponent("bin/aws_signing_helper").path
    public static let region = "eu-central-1"

    public let account: String
    public let trustAnchorArn: String
    public let profileArn: String
    public let roleArn: String

    public init(account: String, trustAnchorArn: String, profileArn: String, roleArn: String) {
        self.account = account
        self.trustAnchorArn = trustAnchorArn
        self.profileArn = profileArn
        self.roleArn = roleArn
    }

    /// To replace in config.json: `terraform output roles_anywhere` has the real values.
    public static let placeholder = RolesAnywhere(
        account: "000000000000", trustAnchorArn: "<trust_anchor_arn>", profileArn: "<profile_arn>",
        roleArn: "arn:aws:iam::000000000000:role/backup-tool-mac")

    /// From the variables of infra/.env.local, when all are set (`source infra/.env.local`).
    public static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> RolesAnywhere? {
        guard let account = environment["TF_VAR_account_id"], !account.isEmpty,
              let anchor = environment["BACKUP_TOOL_TRUST_ANCHOR_ARN"], !anchor.isEmpty,
              let profile = environment["BACKUP_TOOL_PROFILE_ARN"], !profile.isEmpty,
              let role = environment["BACKUP_TOOL_ROLE_ARN"], !role.isEmpty else { return nil }
        return RolesAnywhere(account: account, trustAnchorArn: anchor, profileArn: profile, roleArn: role)
    }

    public var credentialProcess: [String] {
        [Self.helper, "credential-process",
         "--cert-selector", "Key=x509Subject,Value=CN=backup-tool-mac",
         "--trust-anchor-arn", trustAnchorArn, "--profile-arn", profileArn, "--role-arn", roleArn,
         "--session-duration", "43200", "--region", Self.region]
    }
}
