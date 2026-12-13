import Foundation

/// The mass-change guard. Ransomware encrypts files in place or renames them, so the
/// counts the anti-emptying guard watches do not drop. Instead, an unusual share of files
/// changes in one run: when that happens retention freezes, exactly like a shrink, so the
/// versions from before the attack cannot age out while nobody notices.
public enum ChangeGuard {
    /// Below this many files a few ordinary edits are already a large share: no check.
    public static let minimumFiles = 20
    public static let defaultPercent = 30

    /// path → [size, modification time in whole seconds].
    public typealias Fingerprint = [String: [Int64]]

    public static func fingerprint(_ files: [FileEntry]) -> Fingerprint {
        var result = Fingerprint(minimumCapacity: files.count)
        for file in files {
            result[file.path] = [file.size, Int64(file.modified.timeIntervalSince1970.rounded(.down))]
        }
        return result
    }

    /// Files of `baseline` that were modified or are gone. A rename counts as gone, which is
    /// how ransomware that appends an extension shows up.
    public static func changed(baseline: Fingerprint, current: Fingerprint) -> Int {
        baseline.reduce(0) { total, item in total + (current[item.key] == item.value ? 0 : 1) }
    }

    /// nil when there is no baseline yet, the job is too small, or the share is normal.
    public static func evaluate(baseline: Fingerprint?, current: Fingerprint, percent: Int,
                                now: Date = Date()) -> GuardTrip? {
        guard let baseline, percent > 0, baseline.count >= minimumFiles else { return nil }
        let changed = changed(baseline: baseline, current: current)
        guard changed * 100 > baseline.count * percent else { return nil }
        return GuardTrip(counter: "changedFiles", previous: baseline.count, current: changed, at: now, kind: .changes)
    }

    public static func load(_ url: URL) -> Fingerprint? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Fingerprint.self, from: $0) }
    }

    public static func save(_ fingerprint: Fingerprint, to url: URL) throws {
        try FileManager.default.ensureDirectory(url.deletingLastPathComponent())
        try writeAtomically(try JSONEncoder().encode(fingerprint), to: url)
    }
}
