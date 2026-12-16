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

/// Reads a pipe while the process that writes to it runs. Reading only after the process has
/// exited blocks for ever once it writes more than the pipe holds (64 KB).
final class PipeCollector {
    /// Shared with the handler, which keeps reading whatever happens to the collector.
    private final class Buffer: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func append(_ read: () -> Data) -> Data {
            lock.lock(); defer { lock.unlock() }
            data.append(read())
            return data
        }
    }

    private let handle: FileHandle
    private let buffer = Buffer()

    init(_ pipe: Pipe) {
        handle = pipe.fileHandleForReading
        handle.readabilityHandler = { [buffer] handle in _ = buffer.append { handle.availableData } }
    }

    /// Everything written, as text. Call it after the process has exited.
    func text() -> String {
        handle.readabilityHandler = nil
        return String(decoding: buffer.append { handle.readDataToEndOfFile() }, as: UTF8.self)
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
        try TrustedProgram.check(executable)
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = Self.environment(environment)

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

    /// What every program is started with: nothing inherited but the language and the
    /// temporary folder. Variables set by whoever started this process (`RESTIC_…`, `AWS_…`,
    /// a `PATH` with other programs in front) would change what restic, age and AWS do.
    static func environment(_ extra: [String: String]) -> [String: String] {
        var env = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": UserAccount.home,
                   "USER": UserAccount.name, "LOGNAME": UserAccount.name]
        let inherited = ProcessInfo.processInfo.environment
        for key in ["TMPDIR", "LANG", "LC_ALL", "LC_CTYPE"] { env[key] = inherited[key] }
        for (key, value) in extra { env[key] = value }
        return env
    }
}
