import BackupCore
import Security
import Foundation

// backuptool — command line for BackupTool. Used by the launchd agent (`run-due`), and by
// you for setup, the first upload of the Archivio profile, and restores.

let usage = """
usage: backuptool <command>

  keys setup                 create the age key (shown once, never stored) and the restic password
  keys import                put back the restic password on a new Mac (from the recovery copy)
  keys recovery              show the restic password to copy to paper and a password manager
  keys slack                 save the Slack webhook (read from stdin, not the command line)
  config init                create an example config.json (asks for the age key)
  config validate            check config.json
  config approve             show what changed in config.json and approve it (administrator password)
  programs [install]         the restic, age and AWS programs in use; install those of this app
  status                     status of every job
  run <job>                  run a job now
  run-due                    run the jobs that are due (used by the launchd agent)
  history [job] [--limit N]  run history
  guard ack <job>            confirm an intended drop or mass change, resume retention
  points <job>               available restore points
  restore <job> <point> <folder> [--path P]...
                             restore into a new folder (never over the originals)
  find <job> <text>          search files in the archive (archivio profile)
  search <text>              find a file by name in every backup and version it keeps
  catalog rebuild <job>      rebuild the archive catalog from the stored manifests (new Mac)
  verify <job>               verify the data on the destination
  scan <job>                 what the job would back up now: files, size, online-only files, read errors
  large [job]                big files: those left out for their size, and those backed up
  large allow <job> <path>   back up one file despite the job's maxFileMiB
  kit sync                   upload the recovery kit (instructions, restic and age downloads) if it changed
  storage                    what is on AWS now, by backup, with the monthly cost estimate (saved for the app)
  agent install|uninstall|print

Restoring Critico and Archivio backups, searching Critico ones and rebuilding a catalog ask
for the age key: it is not stored on this Mac.
"""

let paths = AppPaths.standard
let keychain = Keychain()

/// Reads a line from the terminal without echoing it.
@Sendable func readSecret(_ prompt: String) throws -> String {
    var buffer = [CChar](repeating: 0, count: 256)
    guard let line = readpassphrase(prompt, &buffer, buffer.count, RPP_REQUIRE_TTY) else {
        throw CipherError(message: "no terminal to type it in")
    }
    let value = String(cString: line).trimmingCharacters(in: .whitespacesAndNewlines)
    buffer.withUnsafeMutableBufferPointer { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) }
    return value
}

/// Asks for the age key when a command is about to decrypt something; `Restorer` checks it.
func restorer(_ runner: JobRunner) -> Restorer {
    Restorer(runner: runner, askAgeKey: { try readSecret("age key (AGE-SECRET-KEY-1…, not shown, not saved): ") })
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

func loadConfig() -> Configuration {
    do {
        return try Configuration.approved(paths)
    } catch {
        fail("\(error)")
    }
}

/// Shows what would change, then sudo asks for the password in this terminal.
func approve(_ request: ApprovalRequest) throws {
    if request.isEmpty { return }
    if request.config != nil { print("Changes to the approved configuration (- before, + after):\n\(request.changes)\n") }
    if !request.programs.isEmpty {
        print("Programs to install: \(request.programs.map(\.rawValue).joined(separator: ", "))\n")
    }
    fflush(stdout)
    try paths.install(request, as: .terminal)
    print("Approved.")
}

func date(_ date: Date?) -> String {
    guard let date else { return "never" }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_GB")
    formatter.dateStyle = .medium
    formatter.timeStyle = .short
    return formatter.string(from: date)
}

func printRecord(_ record: RunRecord) {
    print("[\(record.outcome.rawValue)] \(record.job) · \(date(record.startedAt)) · \(record.summary)")
    for problem in record.problems.prefix(20) { print("    - \(problem)") }
    if record.problems.count > 20 { print("    … and \(record.problems.count - 20) more (see `backuptool history`)") }
}

func option(_ name: String, in args: inout [String]) -> [String] {
    var values: [String] = []
    while let index = args.firstIndex(of: name), index + 1 < args.count {
        values.append(args[index + 1])
        args.removeSubrange(index...(index + 1))
    }
    return values
}

var args = Array(CommandLine.arguments.dropFirst())
// Parent 1 is launchd: this process may have Full Disk Access without anyone at the Mac.
if getppid() == 1, !LaunchAgent.acceptsFromLaunchd(args) {
    fail("started by launchd: only run-due and run <job> are accepted")
}
// The agent runs in the background: let it download online-only Drive files it backs up.
FileScanner.allowCloudDownloads()
guard let command = args.first else {
    print(usage)
    exit(0)
}
args.removeFirst()

switch (command, args.first) {
case ("programs", let action):
    do {
        guard action == nil || action == "install" else { fail("usage: backuptool programs [install]") }
        if action == "install" { try approve(paths.programsRequest()) }
        for tool in HelperTool.allCases {
            let file = try tool.url()
            let result = try ProcessRunner.check(file, [tool == .restic || tool == .signingHelper ? "version" : "--version"])
            print("\(tool.rawValue): \(result.stdoutText.split(separator: "\n").first ?? "?")  \(file.path)")
        }
    } catch {
        fail("\(error)")
    }

case ("keys", "setup"):
    // Never overwrite: a new password would make every existing Attivo backup unreadable.
    if keychain.exists(.resticPassword) {
        fail("the restic password already exists in the Keychain. Not overwriting it: existing backups would become unreadable.")
    }
    do {
        let terminal = try SecretTerminal()
        let (identity, recipient) = try AgeCipher.generateIdentity()
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { fail("random generator unavailable") }
        try keychain.write(.resticPassword, value: Data(bytes).base64EncodedString())
        terminal.show("""
        age key (Critico and Archivio profiles), shown ONLY NOW and saved nowhere on this Mac:
          \(identity)

        ⚠️  Copy it to paper and to a password manager before you close this window. Without
            it those backups cannot be recovered. `backuptool config init` asks for it next.

        Its public key (config init writes it as ageRecipient):
          \(recipient)

        The restic password is in the Keychain: copy that too, with `backuptool keys recovery`.
        """)
    } catch {
        fail("\(error)")
    }

case ("keys", "import"):
    // A new Mac: put back the restic password from the recovery copy, so the existing
    // backups stay readable. Never overwrites, like `keys setup`.
    if keychain.exists(.resticPassword) {
        fail("the restic password already exists in the Keychain. Not overwriting it.")
    }
    do {
        let password = try readSecret("restic repository password: ")
        guard !password.isEmpty else { fail("empty password") }
        try keychain.write(.resticPassword, value: password)
        print("restic password saved in the Keychain. The age key is not stored: each restore asks for it.")
    } catch {
        fail("\(error)")
    }

case ("catalog", "rebuild"):
    guard args.count >= 2 else { fail("usage: backuptool catalog rebuild <job>") }
    do {
        let count = try await restorer(JobRunner(config: loadConfig())).rebuildCatalog(job: args[1])
        print("Catalog rebuilt from \(count) manifests.")
    } catch {
        fail("\(error)")
    }

case ("keys", "recovery"):
    do {
        let terminal = try SecretTerminal()
        let password = try keychain.read(.resticPassword)
        terminal.show("""
        RECOVERY COPY — keep it off the Mac (paper + a password manager), never in a file.

        restic repository password (Attivo profile):
          \(password)

        The age key is not here: this Mac does not keep it. Your copies are the only ones.
        """)
    } catch {
        fail("\(error)")
    }

case ("keys", "slack"):
    guard paths.isInstalled else { fail("BACKUPTOOL_HOME is set: the real webhook is not touched") }
    print("Paste the Slack webhook URL and press Return:")
    guard let line = readLine(strippingNewline: true)?.trimmingCharacters(in: .whitespaces) else { fail("no input") }
    do {
        _ = try SlackWebhookSender(webhook: line)
        try keychain.write(.slackWebhook, value: line)
        print("Webhook saved in the Keychain.")
    } catch {
        fail("\(error)")
    }

case ("config", "init"):
    if FileManager.default.fileExists(atPath: paths.config.path) { fail("\(paths.config.path) already exists") }
    let account = RolesAnywhere.fromEnvironment()
    do {
        // The private key, not the public one: it proves that you have the copy that will
        // open these backups, before the first of them is made.
        let identity = try readSecret("age key, from your recovery copy (AGE-SECRET-KEY-1…, not shown, not saved): ")
        let recipient = try AgeCipher.recipient(checking: identity)
        let config = Configuration.example(ageRecipient: recipient, rolesAnywhere: account ?? .placeholder)
        try paths.ensureExists()
        try config.save(to: paths.config)
        print("Created \(paths.config.path). Review sources and destinations, then run `backuptool config approve`.")
        if account == nil {
            print("The AWS account and the Roles Anywhere ARNs are placeholders: run `source infra/.env.local` "
                  + "before `config init`, or replace them with the values of `terraform output roles_anywhere`.")
        }
    } catch {
        fail("\(error)")
    }

case ("config", "validate"):
    do {
        let config = try Configuration.load(from: paths.config)
        print("config.json is valid: \(config.jobs.count) jobs, \(config.destinations.count) destinations.")
    } catch {
        fail("\(error)")
    }

case ("config", "approve"):
    do {
        let request = try paths.approvalRequest()
        if request.isEmpty { print("config.json is the approved one, and the programs are those of this app.") }
        try approve(request)
    } catch {
        fail("\(error)")
    }

case ("status", _):
    let config = loadConfig()
    let state = StateStore(url: paths.state).load()
    for job in config.jobs {
        let s = state[job: job.name]
        let due = Scheduler.isDue(job, state: s) ? " · due" : ""
        print("\(job.name) [\(job.profile.rawValue) → \(job.destination)] last success: \(date(s.lastSuccess)) · outcome: \(s.lastOutcome?.rawValue ?? "-")\(due)")
        if let trip = s.guardTrip {
            print("    🚨 guard tripped on \(date(trip.at)): \(trip.description). Run `backuptool guard ack \(job.name)` if it was intended.")
        }
        print("    last check of the stored data: \(date(s.lastVerify))" + (s.verifyProblem.map { " · ❌ \($0)" } ?? ""))
    }
    if let usage = state.verifyUsage {
        print("Downloaded by the monthly checks in \(usage.month): \(usage.bytes / 1_048_576) MiB of \(config.effectiveVerifyMonthlyGiB) GiB")
    }
    let uncovered = Coverage(jobs: config.jobs).uncovered(in: config.watchedFolders ?? [], ignoring: config.ignoredFolders ?? [])
    for path in uncovered { print("📁 not in any backup: \(path)") }
    if let problem = state.recoveryKitProblem { print("⚠️  recovery kit not updated: \(problem)") }
    if let error = state.notifications.lastError { print("⚠️  last Slack send failed: \(error)") }

case ("run", let name?):
    let runner = JobRunner(config: loadConfig())
    var lastLine = ""
    let record = await runner.run(job: name, trigger: .manual) { progress in
        let line = progress.fraction.map { "\(progress.message) \(Int($0 * 100))%" } ?? progress.message
        if line != lastLine { print(line); lastLine = line }
    }
    guard let record else { fail("unknown job \"\(name)\"") }
    printRecord(record)
    exit(record.outcome == .failure ? 1 : 0)

case ("run-due", _):
    let config: Configuration
    do {
        config = try Configuration.approved(paths)
    } catch {
        await BlockedNotice.send(paths: paths)
        fail("\(error)")
    }
    for record in await JobRunner(config: config).runDue() { printRecord(record) }

case ("search", let text?):
    let runner = JobRunner(config: loadConfig())
    let found = await restorer(runner).find(text, in: runner.config.jobs.map(\.name))
    for problem in found.problems { print("⚠️  \(problem)") }
    for version in found.versions {
        let size = ByteCountFormatter.string(fromByteCount: version.size, countStyle: .file)
        print("\(version.job) · \(version.path) · \(size) · modified \(date(version.modified)) · saved in \(version.points) "
              + "point(s), last \(date(version.lastSaved)) · point \(version.point)")
    }
    if found.versions.isEmpty { print("Nothing found.") }

case ("history", _):
    var rest = args
    let limit = option("--limit", in: &rest).last.flatMap(Int.init) ?? 20
    let records = RunHistory(url: paths.history).records(job: rest.first, limit: limit)
    if records.isEmpty { print("No runs recorded.") }
    records.forEach(printRecord)

case ("guard", "ack"):
    guard args.count >= 2 else { fail("usage: backuptool guard ack <job>") }
    do {
        try JobRunner(config: loadConfig()).acknowledgeGuard(job: args[1])
        print("Guard released for \(args[1]): retention resumes with the next backup.")
    } catch {
        fail("\(error)")
    }

case ("points", let name?):
    do {
        let points = try await restorer(JobRunner(config: loadConfig())).points(job: name)
        if points.isEmpty { print("No restore points.") }
        for point in points { print("\(point.id)  \(date(point.date))  \(point.detail)") }
    } catch {
        fail("\(error)")
    }

case ("restore", _):
    var rest = args
    let include = option("--path", in: &rest)
    guard rest.count == 3 else { fail("usage: backuptool restore <job> <point> <folder> [--path P]...") }
    let destination = URL(fileURLWithPath: expandTilde(rest[2])).standardizedFileURL
    do {
        switch try await restorer(JobRunner(config: loadConfig()))
            .restore(job: rest[0], point: rest[1], to: destination, paths: include) {
        case .restored(let message), .waiting(let message): print(message)
        }
    } catch {
        fail("\(error)")
    }

case ("find", let name?):
    guard args.count >= 2 else { fail("usage: backuptool find <job> <text>") }
    let config = loadConfig()
    guard let job = config.job(named: name), job.profile == .archivio else { fail("\(name) is not an archivio job") }
    let engine = try ArchiveEngine(job: job, store: LocalDirectoryStore(root: paths.root),
                                   cipher: AgeCipher(recipient: config.ageRecipient), paths: paths)
    let hits = engine.find(args[1])
    if hits.isEmpty { print("No files found.") }
    for hit in hits.prefix(200) { print("\(hit.bundleId)  \(hit.entry.path)") }

case ("scan", let name?):
    guard let job = loadConfig().job(named: name) else { fail("unknown job \"\(name)\"") }
    let scan = FileScanner.scan(sources: job.sources, excludes: job.excludes)
    let online = scan.files.filter { $0.onlineOnly == true }
    print("\(scan.files.count) files, \(scan.totalBytes / 1_000_000) MB; online only: \(online.count) files, "
          + "\(online.reduce(0) { $0 + $1.size } / 1_000_000) MB")
    var bySource: [String: (Int, Int64)] = [:]
    for file in scan.files {
        let source = job.sources.map { URL(fileURLWithPath: expandTilde($0)).standardizedFileURL.path }
            .first { file.path == $0 || file.path.hasPrefix($0 + "/") } ?? "?"
        let current = bySource[source] ?? (0, 0)
        bySource[source] = (current.0 + 1, current.1 + file.size)
    }
    for (source, value) in bySource.sorted(by: { $0.key < $1.key }) {
        print("  \(value.0) files, \(value.1 / 1_000_000) MB  \(source)")
    }
    if !scan.problems.isEmpty {
        print("\(scan.problems.count) problems:")
        scan.problems.prefix(20).forEach { print("  \($0)") }
    }

case ("storage", nil):
    let summary = await StorageSummary.check(loadConfig())
    try? summary.save(to: paths.storageSummary)
    for line in summary.lines {
        let old = line.oldObjects > 0 ? String(format: " + old %.2f GB", Double(line.oldBytes) / 1e9) : ""
        print(line.area.padding(toLength: 18, withPad: " ", startingAt: 0)
              + (line.job ?? "").padding(toLength: 24, withPad: " ", startingAt: 0)
              + String(format: "%6d objects %9.2f GB", line.objects, Double(line.bytes) / 1e9) + old
              + "  \(line.storageClass)  " + String(format: "$%.3f/month", line.monthlyCost))
    }
    print(String(format: "Total %.2f GB, about $%.2f a month (storage only)", Double(summary.bytes) / 1e9, summary.monthlyCost))
    summary.problems.forEach { print("problem: \($0)") }
    if !summary.problems.isEmpty { exit(1) }

case ("verify", let name?):
    let runner = JobRunner(config: loadConfig())
    do {
        print(try await restorer(runner).verify(job: name))
        try? runner.stateStore.update {
            $0[job: name].lastVerify = Date()
            $0[job: name].verifyProblem = nil
        }
    } catch {
        fail("\(error)")
    }

case ("large", "allow"):
    guard args.count >= 3 else { fail("usage: backuptool large allow <job> <path>") }
    do {
        let config = try JobRunner.allowingLargeFile(args[2], job: args[1], in: loadConfig())
        try paths.put(config, approve: approve)
        print("Added to the exceptions of \(args[1]): backed up from the next run.")
    } catch {
        fail("\(error)")
    }

case ("large", _):
    let config = loadConfig()
    let state = StateStore(url: paths.state).load()
    let only = args.first
    func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
    for job in config.jobs where job.profile != .archivio && (only == nil || job.name == only) {
        let s = state[job: job.name]
        let skipped = (s.skippedLarge ?? [:]).sorted { $0.value > $1.value }
        let large = (s.largeFiles ?? [:]).sorted { $0.value > $1.value }
        guard !skipped.isEmpty || !large.isEmpty else { continue }
        print("\(job.name):")
        for (path, bytes) in skipped { print("  ✗ \(size(bytes))  \(path)  (not backed up: `backuptool large allow \(job.name) <path>`)") }
        let new = Set(s.newLargeFiles ?? [])
        for (path, bytes) in large { print("  ✓ \(size(bytes))  \(path)\(new.contains(path) ? "  [new]" : "")") }
    }

case ("kit", "sync"):
    let runner = JobRunner(config: loadConfig())
    guard runner.config.recoveryKit != nil else { fail("no recoveryKit destination in config.json") }
    let uploaded = await runner.syncRecoveryKit()
    if let problem = runner.stateStore.load().recoveryKitProblem { fail("recovery kit: \(problem)") }
    print(uploaded.isEmpty ? "Recovery kit already up to date." : "Recovery kit updated: \(uploaded.joined(separator: ", ")).")

case ("agent", let action?):
    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
    do {
        switch action {
        case "install":
            try paths.ensureExists()
            try LaunchAgent.install(executable: executable, logs: paths.logs)
            print("Agent installed: \(LaunchAgent.plistURL.path)")
        case "uninstall":
            try LaunchAgent.uninstall()
            print("Agent removed.")
        case "print":
            print(String(decoding: try LaunchAgent.plist(executable: executable, logs: paths.logs), as: UTF8.self))
        default:
            fail("usage: backuptool agent install|uninstall|print")
        }
    } catch {
        fail("\(error)")
    }

default:
    print(usage)
    exit(2)
}
