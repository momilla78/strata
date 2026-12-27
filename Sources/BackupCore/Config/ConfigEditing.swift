import Foundation

/// Changes to the configuration made from the app. They start from the one in use, not from
/// the file, so nothing that someone else wrote there comes along.
public enum ConfigEditing {
    /// Adds a job, or replaces the job called `original`.
    ///
    /// Name, profile and destination of an existing job cannot change: the stored backups
    /// live under the job's name, in its profile's format, on its destination. Changing one
    /// of them would leave those backups behind without a job that knows them.
    public static func saving(_ job: Job, replacing original: String?, in current: Configuration) throws -> Configuration {
        var config = current
        if let original {
            guard let index = config.jobs.firstIndex(where: { $0.name == original }) else {
                throw ConfigurationError(["the backup \"\(original)\" no longer exists in config.json"])
            }
            let old = config.jobs[index]
            var problems: [String] = []
            if job.name != old.name { problems.append("the name of an existing backup cannot change") }
            if job.profile != old.profile { problems.append("the type of an existing backup cannot change") }
            if job.destination != old.destination { problems.append("the destination of an existing backup cannot change") }
            if !problems.isEmpty {
                throw ConfigurationError(problems + ["to change them, create a new backup and remove this one"])
            }
            config.jobs[index] = job
        } else {
            guard config.job(named: job.name) == nil else {
                throw ConfigurationError(["a backup called \"\(job.name)\" already exists"])
            }
            config.jobs.append(job)
        }
        try config.validate()
        return config
    }

    /// Removes a job from the configuration. Its stored backups stay where they are, and
    /// nothing is deleted: they are simply no longer updated.
    public static func removing(job name: String, from current: Configuration) -> Configuration {
        var config = current
        config.jobs.removeAll { $0.name == name }
        return config
    }

    /// A path for config.json: inside the home folder it is written with `~`, so the
    /// configuration reads the same on a new Mac with another user name.
    public static func displayPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        let home = UserAccount.home
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    // MARK: Folders left out of a source

    /// An exclusion that names one folder or file ("~/Drive/DEVOPS/ISO Images"), not a
    /// pattern applied everywhere ("node_modules", "*.tmp").
    public static func isPathExclusion(_ exclude: String) -> Bool {
        exclude.hasPrefix("/") || exclude.hasPrefix("~/")
    }

    /// The folder an exclusion names, as a plain path. Written with glob characters escaped
    /// ("\[Anime\] X"), because the scanner and restic read every exclusion as a pattern.
    static func excludedPath(_ exclude: String) -> String {
        var path = "", escaped = false
        for character in exclude {
            if escaped || character != "\\" { path.append(character); escaped = false } else { escaped = true }
        }
        return expandTilde(path)
    }

    /// One line of a restic pattern file that matches exactly `path`. Besides reading globs,
    /// restic expands `$NAME` and cuts the blanks at both ends of a line. Nil for a path with a
    /// line break: a line cannot hold it.
    static func resticLine(_ path: String) -> String? {
        guard !path.contains(where: \.isNewline) else { return nil }
        var line = escapingGlob(path).replacingOccurrences(of: "$", with: "$$")
        if let last = line.last, last.isWhitespace { line = line.dropLast() + "[\(last)]" }
        return line
    }

    static func escapingGlob(_ path: String) -> String {
        path.reduce(into: "") { result, character in
            if "[]*?\\".contains(character) { result.append("\\") }
            result.append(character)
        }
    }

    /// The exclusions inside `source`, relative to it ("Training", "Car/Old"), sorted.
    public static func exclusions(in source: String, excludes: [String]) -> [String] {
        let root = expandTilde(source)
        return excludes.filter(isPathExclusion).compactMap { exclude -> String? in
            let path = excludedPath(exclude)
            guard path.hasPrefix(root + "/") else { return nil }
            return String(path.dropFirst(root.count + 1))
        }
        .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Path exclusions that do nothing any more, so the editor can offer to remove them: in
    /// none of the sources (a source removed), or naming a folder that is gone from a source
    /// that is there (the folder was moved). A source on a disk that is not connected keeps
    /// its exclusions: they are not gone, just out of reach.
    public static func strayExclusions(_ excludes: [String], sources: [String]) -> [String] {
        let roots = sources.map(expandTilde)
        let files = FileManager.default
        return excludes.filter(isPathExclusion).filter { exclude in
            let path = excludedPath(exclude)
            guard let root = roots.first(where: { path.hasPrefix($0 + "/") }) else { return true }
            return files.fileExists(atPath: root) && !files.fileExists(atPath: path)
        }
    }

    /// True when `path`, or a folder above it, is excluded.
    public static func isExcluded(_ path: URL, excludes: [String]) -> Bool {
        let target = path.standardizedFileURL.path
        return excludes.filter(isPathExclusion).map(excludedPath).contains { target == $0 || target.hasPrefix($0 + "/") }
    }

    /// Adds or removes the exclusion of exactly `path`, written like the sources ("~/…").
    /// What is left out inside it stays as it was, so ticking a folder again brings back
    /// the choices made inside it.
    public static func setExcluded(_ path: URL, _ excluded: Bool, in excludes: [String]) -> [String] {
        let target = path.standardizedFileURL.path
        var result = excludes.filter { !isPathExclusion($0) || excludedPath($0) != target }
        if excluded { result.append(escapingGlob(displayPath(path))) }
        return result
    }
}

