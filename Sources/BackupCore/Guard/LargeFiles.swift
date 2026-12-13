import Foundation

/// Big files in Attivo and Critico. Above `maxFileMiB` a file is not backed up and you
/// is told (a downloaded model must not inflate every backup); from `largeFileReportMiB`
/// a backed-up file is listed in the app, so he sees what takes the space. Videos and mail
/// are left out of that list: they are expected to be big.
public enum LargeFiles {
    static let videoExtensions: Set<String> = ["mov", "mp4", "m4v", "avi", "mkv", "mts", "m2ts", "3gp",
                                               "wmv", "webm", "mpg", "mpeg"]

    /// Files over the job's limit that are not exceptions: these are not backed up.
    public static func oversized(_ files: [FileEntry], job: Job) -> [FileEntry] {
        guard let limit = job.maxFileMiB else { return [] }
        let bytes = Int64(limit) * 1_048_576
        let allowed = Set(job.largeFileExceptions.map { URL(fileURLWithPath: expandTilde($0)).standardizedFileURL.path })
        return files.filter { $0.size > bytes && !allowed.contains($0.path) }
    }

    /// Backed-up files worth listing: at least `threshold` bytes, not a video, not mail.
    public static func report(_ files: [FileEntry], threshold: Int64) -> [FileEntry] {
        guard threshold > 0 else { return [] }
        return files.filter { file in
            file.size >= threshold
                && !videoExtensions.contains((file.path as NSString).pathExtension.lowercased())
                && !file.path.contains("/Library/Mail/")
        }
    }

    /// One line of a restic `--exclude-file` matching exactly this path. restic reads the
    /// lines as glob patterns and expands `$VARIABLES`, so the glob characters are escaped
    /// and a path with `$` or a line break is returned as nil: that file stays in the
    /// backup, the safe side.
    static func resticExcludeLine(_ path: String) -> String? {
        guard !path.contains("$"), !path.contains("\n") else { return nil }
        var line = ""
        for character in path {
            if "*?[]\\".contains(character) { line.append("\\") }
            line.append(character)
        }
        return line
    }

    /// Stable short id of a set of paths, for notification ids: a new set is news again.
    static func fingerprint(_ paths: [String]) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in paths.sorted().joined(separator: "\n").utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }
}
