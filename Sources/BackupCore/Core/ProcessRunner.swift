import Foundation

public struct ProcessResult: Sendable {
    public let status: Int32
    public let stdout: Data
    public let stderr: Data

    public var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    public var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}

public struct ProcessError: Error, CustomStringConvertible {
    public let tool: String
    public let status: Int32
    public let stderr: String

    public var description: String {
        let tail = stderr.split(separator: "\n").suffix(5).joined(separator: "\n")
        return "\(tool) exited with status \(status): \(tail)"
    }
}

/// Runs external tools (restic, age, tar, security) with an argument vector, never through
/// a shell: paths and patterns from the config reach the tool as single arguments, so a
/// file name containing `;` or `$(...)` cannot become a command.
public enum ProcessRunner {
    public static func run(_ executable: URL, _ arguments: [String],
                           environment: [String: String] = [:],
                           stdin: Data? = nil,
                           onStdoutLine: ((String) -> Void)? = nil) throws -> ProcessResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = mergedEnvironment(environment)

        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let input = Pipe()
        process.standardInput = stdin == nil ? FileHandle.nullDevice : input

        var collected = Data()
        var pending = Data()
        let lock = NSLock()
        out.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            lock.lock(); defer { lock.unlock() }
            collected.append(chunk)
            guard let onStdoutLine else { return }
            pending.append(chunk)
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = pending[pending.startIndex..<newline]
                pending.removeSubrange(pending.startIndex...newline)
                onStdoutLine(String(decoding: line, as: UTF8.self))
            }
        }
        var errData = Data()
        err.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            lock.lock(); errData.append(chunk); lock.unlock()
        }

        try process.run()
        if let stdin {
            input.fileHandleForWriting.write(stdin)
            try? input.fileHandleForWriting.close()
        }
        process.waitUntilExit()
        out.fileHandleForReading.readabilityHandler = nil
        err.fileHandleForReading.readabilityHandler = nil
        // Drain whatever arrived after the last handler call.
        let restOut = out.fileHandleForReading.readDataToEndOfFile()
        let restErr = err.fileHandleForReading.readDataToEndOfFile()
        lock.lock(); defer { lock.unlock() }
        collected.append(restOut)
        errData.append(restErr)
        if let onStdoutLine {
            pending.append(restOut)
            for line in pending.split(separator: 0x0A) where !line.isEmpty {
                onStdoutLine(String(decoding: line, as: UTF8.self))
            }
        }
        return ProcessResult(status: process.terminationStatus, stdout: collected, stderr: errData)
    }

    /// Same as `run`, but a non-zero exit becomes an error.
    @discardableResult
    public static func check(_ executable: URL, _ arguments: [String],
                             environment: [String: String] = [:],
                             stdin: Data? = nil,
                             onStdoutLine: ((String) -> Void)? = nil) throws -> ProcessResult {
        let result = try run(executable, arguments, environment: environment, stdin: stdin,
                             onStdoutLine: onStdoutLine)
        guard result.status == 0 else {
            throw ProcessError(tool: executable.lastPathComponent, status: result.status,
                               stderr: result.stderrText)
        }
        return result
    }

    static func mergedEnvironment(_ extra: [String: String]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        // A launchd agent starts with a minimal PATH: Homebrew tools must stay reachable.
        let path = env["PATH"] ?? "/usr/bin:/bin"
        if !path.contains("/opt/homebrew/bin") {
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + path
        }
        for (key, value) in extra { env[key] = value }
        return env
    }

    /// Finds a tool in the usual install locations. A launchd agent does not inherit the
    /// interactive PATH, so `which` is not enough.
    public static func locate(_ name: String) -> URL? {
        let candidates = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin"]
        for dir in candidates {
            let url = URL(fileURLWithPath: dir).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }
}
