import CryptoKit
import Foundation
import Security

/// The folder only an administrator can change. It holds what decides what this app does with
/// its Full Disk Access: the approved copy of config.json, and the programs it runs.
///
/// Any process of yours can write to the home folder, and can also replace the app itself
/// (administrators may write to /Applications): neither can be trusted between a check and a
/// launch. Here nothing changes without the administrator password.
public struct ProtectedFolder: Sendable {
    let url: URL
    /// root; the tests use their own user.
    let owner: uid_t
    /// The programs that must be there. None in debug builds, which use the Homebrew ones.
    let tools: [HelperTool]

    static let system = ProtectedFolder(url: URL(fileURLWithPath: "/Library/Application Support/BackupTool", isDirectory: true),
                                        owner: 0, tools: HelperTool.allCases)

    var config: URL { url.appendingPathComponent("approved-config.json") }
    func program(_ tool: HelperTool) -> URL {
        url.appendingPathComponent("Helpers", isDirectory: true).appendingPathComponent(tool.rawValue)
    }

    /// A plain file that only the owner can change or replace: neither it nor any folder above
    /// it is a link, belongs to someone else, or can be written by a group or by everyone.
    func checkOwnership(of file: URL) throws {
        var path = file.path, isFile = true
        while true {
            var info = stat()
            guard lstat(path, &info) == 0 else { throw ProgramError("\(path) is missing") }
            guard info.st_mode & S_IFMT == (isFile ? S_IFREG : S_IFDIR),
                  info.st_uid == 0 || info.st_uid == owner, info.st_mode & (S_IWGRP | S_IWOTH) == 0 else {
                throw ProgramError("\(path) can be changed without the administrator password")
            }
            if path == "/" { return }
            path = (path as NSString).deletingLastPathComponent
            isFile = false
        }
    }

    /// The approved copy of config.json, if there is one nobody else can write.
    func approvedConfig() -> Data? {
        guard (try? checkOwnership(of: config)) != nil else { return nil }
        return try? Data(contentsOf: config)
    }

    /// The programs to install: missing, writable by others, or not the ones this app was
    /// built with. Quick, for every reading of the configuration: the complete signature check
    /// is at each launch (`TrustedProgram`).
    func programsToInstall() -> [HelperTool] {
        tools.filter { tool in
            let file = program(tool)
            return (try? checkOwnership(of: file)) == nil || tool.expectedHash == nil
                || TrustedProgram.codeHash(of: file) != tool.expectedHash
        }
    }
}

/// config.json, or the programs, are not what an administrator approved. Nothing runs.
public struct NotApproved: Error, CustomStringConvertible {
    public let request: ApprovalRequest

    public var description: String {
        var parts: [String] = []
        if request.config != nil { parts.append("config.json is not the approved one") }
        if !request.programs.isEmpty {
            parts.append("programs to install: " + request.programs.map(\.rawValue).joined(separator: ", "))
        }
        return parts.joined(separator: "; ") + ". Nothing runs until you approve it, in the app or with `backuptool config approve`"
    }
}

/// What waits for the administrator password.
public struct ApprovalRequest: Sendable, Equatable {
    /// The exact bytes to approve; nil when the configuration is already approved.
    public let config: Data?
    /// What changes in them, for the person who approves.
    public let changes: String
    public let programs: [HelperTool]

    public var isEmpty: Bool { config == nil && programs.isEmpty }
}

/// How the administrator password is asked. Never by this app: by macOS, or by sudo.
public enum Administrator: Sendable {
    case dialog
    case terminal
    /// Tests: like `dialog`, but as yourself and without a password.
    case none
}

public struct ApprovalCancelled: Error, CustomStringConvertible {
    public let description = "authorization refused: nothing was changed"
    public init() {}
}

/// The approval was asked from a process an agent started (`CLAUDECODE` is set), so no request
/// for the administrator password was made.
public struct OpenedByAnAgent: Error, CustomStringConvertible {
    public let description = "approving is for a person, in the app or in Terminal, not for an agent"
}

/// Why an approval did not happen, in words for the approval screen.
public enum ApprovalRefusal {
    public static func explanation(for error: Error) -> String {
        switch error {
        case is OpenedByAnAgent:
            return "This app was opened by an AI agent, so it cannot ask for the administrator password. "
                + "Quit it and open it again from the Finder."
        case is ApprovalCancelled:
            return "Approval cancelled. Nothing was changed."
        default:
            var text = String(describing: error).trimmingCharacters(in: .whitespacesAndNewlines)
            while text.hasSuffix(".") { text.removeLast() }
            return "\(text). Nothing was changed."
        }
    }
}

extension AppPaths {
    /// What must be approved for `proposed` (by default, config.json as it is) to be in use.
    /// Refuses a configuration that is not valid.
    public func approvalRequest(for proposed: Data? = nil) throws -> ApprovalRequest {
        let data = try proposed ?? Configuration.read(config)
        _ = try Configuration.decode(data)
        guard let protected else { return ApprovalRequest(config: nil, changes: "", programs: []) }
        let approved = protected.approvedConfig()
        return ApprovalRequest(config: approved == data ? nil : data,
                               changes: try approved == data ? "" : ConfigChanges.describe(from: approved, to: data),
                               programs: protected.programsToInstall())
    }

    /// The programs alone: on a new Mac they are needed before there is a configuration.
    public func programsRequest() -> ApprovalRequest {
        ApprovalRequest(config: nil, changes: "", programs: protected?.programsToInstall() ?? [])
    }

    /// Puts a changed configuration in use: first `approve` has it approved, then config.json
    /// is written. Not approved, it leaves everything as it was.
    public func put(_ changed: Configuration, approve: (ApprovalRequest) throws -> Void) throws {
        let data = try changed.encoded()
        try approve(approvalRequest(for: data))
        try writeAtomically(data, to: config)
    }

    /// Has root install what `request` shows, exactly: the files are in folders that any process
    /// can write to, so root copies them first and then checks the copies.
    public func install(_ request: ApprovalRequest, as administrator: Administrator,
                        from programs: URL = HelperTool.bundled) throws {
        guard let protected, !request.isEmpty else { return }
        try administrator.checkAPersonIsAsking()
        let pending = root.appendingPathComponent("config.pending.json")
        defer { try? FileManager.default.removeItem(at: pending) }
        var arguments = [protected.url.path, administrator == .none ? "\(getuid())" : "root",
                         administrator == .none ? "\(getgid())" : "wheel"]
        if let config = request.config {
            try writeAtomically(config, to: pending)
            arguments += [pending.path, SHA256.hash(data: config).map { String(format: "%02x", $0) }.joined()]
        } else {
            arguments += ["", ""]
        }
        for tool in request.programs {
            guard let requirement = tool.requirement else {
                throw ProgramError("this app was not built with scripts/build-app.sh: it does not know its programs")
            }
            arguments += [tool.rawValue, programs.appendingPathComponent(tool.rawValue).path, requirement]
        }
        try administrator.run(Self.installScript, arguments)
    }

    /// Runs as root, so it is here, in the signed program, and not in a file that someone
    /// could edit. It uses only programs of macOS, by their full path.
    static let installScript = """
    set -eu
    umask 022
    new=""
    # 3: the installation failed. sudo answers 1 when the password is not given.
    trap '[ $? = 0 ] || failed=3; [ -z "$new" ] || /bin/rm -rf "$new"; exit "${failed:-0}"' EXIT
    dir="$1" owner="$2" group="$3" config="$4" sum="$5"
    shift 5
    [ ! -L "$dir" ] && [ ! -L "$dir/Helpers" ] || { echo "$dir is a link" >&2; exit 1; }
    /bin/mkdir -p "$dir/Helpers"
    /usr/sbin/chown "$owner:$group" "$dir" "$dir/Helpers"
    /bin/chmod -N "$dir" "$dir/Helpers"
    /bin/chmod 755 "$dir" "$dir/Helpers"
    new="$(/usr/bin/mktemp -d "$dir/.new.XXXXXX")"
    /bin/mkdir "$new/Helpers"
    if [ -n "$config" ]; then
      /bin/cp "$config" "$new/approved-config.json"
      got="$(/usr/bin/shasum -a 256 < "$new/approved-config.json")"
      [ "${got%% *}" = "$sum" ] || { echo "the configuration changed while you were approving it" >&2; exit 1; }
      /usr/sbin/chown "$owner:$group" "$new/approved-config.json"
      /bin/chmod 644 "$new/approved-config.json"
    fi
    while [ $# -gt 0 ]; do
      /bin/cp "$2" "$new/Helpers/$1"
      /usr/bin/codesign --verify --strict -R="$3" "$new/Helpers/$1" || { echo "$1 is not the program of this app" >&2; exit 1; }
      /usr/sbin/chown "$owner:$group" "$new/Helpers/$1"
      /bin/chmod 755 "$new/Helpers/$1"
      shift 3
    done
    for file in "$new/Helpers/"*; do
      [ ! -f "$file" ] || /bin/mv -f "$file" "$dir/Helpers/"
    done
    [ -z "$config" ] || /bin/mv -f "$new/approved-config.json" "$dir/approved-config.json"
    """
}

extension Administrator {
    /// An agent must not start requests for the administrator password: whoever sees one has
    /// to have asked for it.
    func checkAPersonIsAsking(_ environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        if self != .none, environment["CLAUDECODE"] != nil {
            throw OpenedByAnAgent()
        }
    }

    func run(_ script: String, _ arguments: [String]) throws {
        try checkAPersonIsAsking()
        let shell = ["/bin/sh", "-c", script, "backuptool"] + arguments
        switch self {
        case .dialog, .none:
            let command = shell.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
            let result = try ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/osascript"), [
                "-e", "on run argv",
                "-e", "do shell script (item 1 of argv) with prompt (item 2 of argv)" + (self == .dialog ? " with administrator privileges" : ""),
                "-e", "end run", command, "BackupTool: install the configuration and the programs you have just approved.",
            ])
            try Self.checkDialog(result)
        case .terminal:
            // -k: always asks, even if sudo was used a minute ago.
            let sudo = ["/usr/bin/sudo", "-k", "-p", "Administrator password, to approve this: ", "--"] + shell
            try Self.checkSudo(try Self.runInTerminal(sudo))
        }
    }

    /// osascript: -128 is its error for Cancel.
    static func checkDialog(_ result: ProcessResult) throws {
        if result.status == 0 { return }
        if result.stderrText.contains("(-128)") { throw ApprovalCancelled() }
        throw ProcessError(tool: "the installation", status: result.status, stderr: result.stderrText)
    }

    static func checkSudo(_ status: Int32) throws {
        if status == 0 { return }
        if status == 3 { throw ProcessError(tool: "the installation", status: 3, stderr: "nothing was changed (the reason is above)") }
        throw ApprovalCancelled()
    }

    /// With this terminal as input and output, so that sudo can ask in it. Returns its exit
    /// status. Ctrl-C stops the program, not this one, which still has to clean up and say so.
    static func runInTerminal(_ command: [String]) throws -> Int32 {
        let environment = ProcessRunner.environment(["TERM": "dumb"])
        var arguments = command.map { strdup($0) } + [nil]
        var variables = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (arguments + variables).forEach { free($0) } }
        let previous = signal(SIGINT, SIG_IGN)
        defer { signal(SIGINT, previous) }
        var attributes: posix_spawnattr_t?, interrupts = sigset_t()
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        sigemptyset(&interrupts)
        sigaddset(&interrupts, SIGINT)
        posix_spawnattr_setsigdefault(&attributes, &interrupts)
        // Background threads block signals, and the program would inherit that too.
        var blocked = sigset_t()
        sigemptyset(&blocked)
        posix_spawnattr_setsigmask(&attributes, &blocked)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        var pid = pid_t(), status: Int32 = 0
        let failure = posix_spawn(&pid, command[0], nil, &attributes, &arguments, &variables)
        guard failure == 0 else { throw ProgramError("\(command[0]) did not start: \(String(cString: strerror(failure)))") }
        while waitpid(pid, &status, 0) == -1 {
            guard errno == EINTR else { throw ProgramError("\(command[0]): \(String(cString: strerror(errno)))") }
        }
        return status & 0x7f == 0 ? (status >> 8) & 0xff : -1   // -1: stopped by a signal
    }
}
