import Foundation

public struct ConfigurationError: Error, CustomStringConvertible, Equatable {
    public let problems: [String]

    public init(_ problems: [String]) {
        self.problems = problems
    }

    public var description: String {
        "invalid configuration:\n" + problems.map { "  - \($0)" }.joined(separator: "\n")
    }
}

/// Paths the tool refuses to back up: macOS itself, which is out of scope and would also
/// fill the repository with files that change on every update.
let systemPrefixes = ["/System", "/usr", "/bin", "/sbin", "/private/var", "/Library/Apple",
                      "/cores", "/dev"]

extension Configuration {
    /// Collects every problem instead of stopping at the first, so one edit fixes all.
    public func validate() throws {
        var problems: [String] = []
        if version != 1 { problems.append("version must be 1") }
        if !isValidAgeRecipient(ageRecipient) {
            problems.append("ageRecipient must be an age public key (age1…)")
        }

        var destinationNames = Set<String>()
        for destination in destinations {
            let label = "destination \"\(destination.name)\""
            if !isValidName(destination.name) {
                problems.append("\(label): name must be 1-40 lowercase letters, digits or '-'")
            }
            if !destinationNames.insert(destination.name).inserted {
                problems.append("\(label): duplicate name")
            }
            if let prefix = destination.prefix, !isValidPrefix(prefix) {
                problems.append("\(label): prefix may contain only letters, digits, '-', '_', '/'")
            }
            switch destination.kind {
            case .s3:
                if !isValidBucket(destination.bucket ?? "") {
                    problems.append("\(label): bucket is missing or not a valid S3 bucket name")
                }
                if !isValidRegion(destination.region ?? "") {
                    problems.append("\(label): region is missing or malformed (e.g. eu-central-1)")
                }
                if let command = destination.credentialProcess, !CredentialProcessProvider.isAllowed(command) {
                    problems.append("\(label): credentialProcess must be aws_signing_helper credential-process …")
                }
                if destination.path != nil { problems.append("\(label): path is for disk destinations") }
            case .disk:
                guard let path = destination.path, path.hasPrefix("/") else {
                    problems.append("\(label): path must be an absolute folder")
                    break
                }
                if destination.bucket != nil { problems.append("\(label): bucket is for S3 destinations") }
            }
        }

        var jobNames = Set<String>()
        for job in jobs {
            let label = "job \"\(job.name)\""
            if !isValidName(job.name) {
                problems.append("\(label): name must be 1-40 lowercase letters, digits or '-'")
            }
            if !jobNames.insert(job.name).inserted { problems.append("\(label): duplicate name") }
            if let title = job.title, !isValidTitle(title) {
                problems.append("\(label): title must be 1-60 characters on one line")
            }
            if job.sources.isEmpty && !job.exportContacts && !job.exportBirthdays {
                problems.append("\(label): no sources")
            }
            for source in job.sources {
                let expanded = expandTilde(source)
                if !expanded.hasPrefix("/") {
                    problems.append("\(label): source \"\(source)\" must be absolute or start with ~")
                } else if systemPrefixes.contains(where: { expanded == $0 || expanded.hasPrefix($0 + "/") }) {
                    problems.append("\(label): source \"\(source)\" is a system folder, out of scope")
                }
            }
            for exclude in job.excludes where exclude.isEmpty || exclude.contains("\n") {
                problems.append("\(label): exclude patterns must be non-empty single lines")
            }
            guard destination(named: job.destination) != nil else {
                problems.append("\(label): unknown destination \"\(job.destination)\"")
                continue
            }
            problems += validate(job.schedule, label: label)
            if let retention = job.retention {
                if [retention.daily, retention.weekly, retention.monthly].contains(where: { $0 < 0 || $0 > 1000 }) {
                    problems.append("\(label): retention values must be between 0 and 1000")
                } else if retention.daily + retention.weekly + retention.monthly == 0 {
                    problems.append("\(label): retention would keep nothing")
                }
            }
            if let bandwidth = job.bandwidthKiBps, bandwidth <= 0 {
                problems.append("\(label): bandwidthKiBps must be positive (omit it for no limit)")
            }
            if let size = job.bundleSizeMiB, !(16...16384).contains(size) {
                problems.append("\(label): bundleSizeMiB must be between 16 and 16384")
            }
            switch job.profile {
            case .archivio:
                if job.retention != nil {
                    problems.append("\(label): the archivio profile keeps everything, retention does not apply")
                }
                if job.exportContacts || job.exportBirthdays {
                    problems.append("\(label): contacts/birthdays change over time, use attivo or critico")
                }
            case .attivo, .critico:
                if job.priority != nil { problems.append("\(label): priority applies to archivio only") }
            }
            if let limit = job.maxFileMiB {
                if job.profile == .archivio {
                    problems.append("\(label): the archivio profile keeps every file, maxFileMiB does not apply")
                } else if limit < 1 {
                    problems.append("\(label): maxFileMiB must be at least 1 (omit it for no limit)")
                }
            }
            for path in job.largeFileExceptions where !expandTilde(path).hasPrefix("/") {
                problems.append("\(label): largeFileExceptions needs absolute paths, not \"\(path)\"")
            }
            if let percent = job.changeGuardPercent {
                if job.profile == .archivio {
                    problems.append("\(label): the archivio profile never deletes, changeGuardPercent does not apply")
                } else if !(0...100).contains(percent) {
                    problems.append("\(label): changeGuardPercent must be between 0 (off) and 100")
                }
            }
            if job.profile != .archivio && job.bundleSizeMiB != nil {
                problems.append("\(label): critico makes one archive per run, bundleSizeMiB does not apply")
            }
            for counter in job.guardCounters {
                switch counter.kind {
                case .mailMessages, .files:
                    if counter.path.map({ expandTilde($0).hasPrefix("/") }) != true {
                        problems.append("\(label): guard counter \(counter.kind.rawValue) needs an absolute path")
                    }
                case .contacts:
                    if !job.exportContacts {
                        problems.append("\(label): the contacts guard needs exportContacts: true")
                    }
                }
            }
        }

        if let budget = verifyMonthlyGiB, !(0...90).contains(budget) {
            problems.append("verifyMonthlyGiB must be between 0 (off) and 90: AWS gives 100 GB a month for free")
        }
        if let report = largeFileReportMiB, report < 0 {
            problems.append("largeFileReportMiB must be 0 (off) or more")
        }
        if let kit = recoveryKit, destination(named: kit) == nil {
            problems.append("recoveryKit: unknown destination \"\(kit)\"")
        }
        if let history = historyDestination, destination(named: history) == nil {
            problems.append("historyDestination: unknown destination \"\(history)\"")
        }

        let weekday = notifications.digestWeekday
        if !(1...7).contains(weekday) { problems.append("notifications.digestWeekday must be 1-7") }
        if notifications.staleAfterDays < 1 { problems.append("notifications.staleAfterDays must be ≥ 1") }

        if !problems.isEmpty { throw ConfigurationError(problems) }
    }

    private func validate(_ schedule: Schedule, label: String) -> [String] {
        var problems: [String] = []
        switch schedule.kind {
        case .daily, .weekly:
            if !(0...23).contains(schedule.hour ?? -1) { problems.append("\(label): schedule.hour must be 0-23") }
            if !(0...59).contains(schedule.minute ?? 0) { problems.append("\(label): schedule.minute must be 0-59") }
            if schedule.kind == .weekly && !(1...7).contains(schedule.weekday ?? 0) {
                problems.append("\(label): schedule.weekday must be 1-7")
            }
        case .interval:
            if !(1...720).contains(schedule.everyHours ?? 0) {
                problems.append("\(label): schedule.everyHours must be 1-720")
            }
        case .manual:
            break
        }
        return problems
    }
}

func isValidName(_ name: String) -> Bool {
    name.range(of: "^[a-z0-9][a-z0-9-]{0,39}$", options: .regularExpression) != nil
}

func isValidTitle(_ title: String) -> Bool {
    let trimmed = title.trimmingCharacters(in: .whitespaces)
    return !trimmed.isEmpty && trimmed == title && title.count <= 60
        && !title.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
}

func isValidBucket(_ bucket: String) -> Bool {
    bucket.range(of: "^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", options: .regularExpression) != nil
        && !bucket.contains("..")
}

func isValidRegion(_ region: String) -> Bool {
    region.range(of: "^[a-z]{2}(-[a-z]+)+-[0-9]$", options: .regularExpression) != nil
}

func isValidPrefix(_ prefix: String) -> Bool {
    prefix.range(of: "^[A-Za-z0-9_/-]{0,200}$", options: .regularExpression) != nil
        && !prefix.contains("//")
}

func isValidAgeRecipient(_ recipient: String) -> Bool {
    recipient.range(of: "^age1[02-9ac-hj-np-z]{58}$", options: .regularExpression) != nil
}

public func expandTilde(_ path: String) -> String {
    let full = path == "~" || path.hasPrefix("~/") ? UserAccount.home + path.dropFirst() : path
    return (full as NSString).expandingTildeInPath
}
