import Foundation

public struct CipherError: Error, CustomStringConvertible {
    public let message: String
    public var description: String { message }

    public init(message: String) { self.message = message }
}

/// Encryption for the Critico and Archivio profiles, done by the `age` command
/// (age-encryption.org/v1). Encrypting needs only the public recipient; the identity
/// ("AGE-SECRET-KEY-1…") is needed to restore, is typed by you and reaches age
/// through stdin, never through a file or an argument.
public struct AgeCipher: Sendable {
    public let recipient: String
    public let ageBinary: URL
    public let tarBinary: URL

    public init(recipient: String, ageBinary: URL? = nil, tarBinary: URL? = nil) throws {
        self.recipient = recipient
        self.ageBinary = try ageBinary ?? HelperTool.age.url()
        self.tarBinary = tarBinary ?? URL(fileURLWithPath: "/usr/bin/tar")
    }

    /// Streams whatever `body` writes into age, which writes the ciphertext to `output`.
    /// Nothing unencrypted touches the disk.
    /// - Parameter compress: gzip the stream before encrypting it (`age -d | tar xz` reads it).
    public func encrypt<T>(to output: URL, compress: Bool = false, body: (FileHandle) throws -> T) throws -> T {
        try FileManager.default.ensureDirectory(output.deletingLastPathComponent())
        try TrustedProgram.check(ageBinary)
        let process = Process()
        process.executableURL = ageBinary
        process.arguments = ["--encrypt", "--recipient", recipient, "--output", output.path]
        process.environment = ProcessRunner.environment([:])
        let input = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        let errorText = PipeCollector(errors)
        // A dead age process must surface as a write error, not kill this process.
        signal(SIGPIPE, SIG_IGN)
        try process.run()
        // With compression: body → gzip → age. -n leaves names and dates out of the header.
        var gzip: Process?
        var writer = input.fileHandleForWriting
        if compress {
            let zipped = Pipe(), compressor = Process()
            compressor.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
            compressor.arguments = ["-6", "-n", "-c"]
            compressor.standardInput = zipped
            compressor.standardOutput = input.fileHandleForWriting
            compressor.standardError = FileHandle.nullDevice
            do { try compressor.run() } catch {
                try? input.fileHandleForWriting.close()
                process.waitUntilExit()
                try? FileManager.default.removeItem(at: output)
                throw error
            }
            // gzip holds its own copy of age's input: age sees the end when gzip exits.
            try? input.fileHandleForWriting.close()
            gzip = compressor
            writer = zipped.fileHandleForWriting
        }
        let value: T
        do {
            value = try body(writer)
            try writer.close()
            if let gzip {
                gzip.waitUntilExit()
                guard gzip.terminationStatus == 0 else {
                    throw CipherError(message: "gzip failed (exit \(gzip.terminationStatus))")
                }
            } else {
                try input.fileHandleForWriting.close()
            }
        } catch {
            try? writer.close()
            gzip?.waitUntilExit()
            if gzip == nil { try? input.fileHandleForWriting.close() }
            process.waitUntilExit()
            try? FileManager.default.removeItem(at: output)
            // A write that fails because age stopped says only "Broken pipe": age's own
            // message is the useful one.
            if process.terminationStatus != 0 {
                let message = errorText.text()
                throw CipherError(message: "age stopped (exit \(process.terminationStatus)): \(message.prefix(300))")
            }
            throw error
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = errorText.text()
            try? FileManager.default.removeItem(at: output)
            throw CipherError(message: "age failed: \(message.prefix(300))")
        }
        return value
    }

    public func encrypt(data: Data, to output: URL) throws {
        try encrypt(to: output) { try $0.write(contentsOf: data) }
    }

    public func decrypt(file: URL, identity: String) throws -> Data {
        let result = try ProcessRunner.run(ageBinary, ["--decrypt", "--identity", "-", file.path],
                                           stdin: Data((identity + "\n").utf8))
        guard result.status == 0 else {
            throw CipherError(message: "age could not decrypt \(file.lastPathComponent): \(result.stderrText.prefix(300))")
        }
        return result.stdout
    }

    /// Decrypts a tar bundle straight into `tar -x`, so restored files appear in
    /// `destination` without a plaintext copy of the bundle on disk.
    public func extract(bundle: URL, identity: String, into destination: URL, members: [String] = []) throws {
        try FileManager.default.ensureDirectory(destination)
        try TrustedProgram.check(ageBinary)
        let age = Process(), tar = Process()
        age.executableURL = ageBinary
        age.arguments = ["--decrypt", "--identity", "-", bundle.path]
        tar.executableURL = tarBinary
        tar.arguments = ["-x", "-f", "-", "-C", destination.path]
        // Members go through a NUL-separated list, not arguments: thousands of paths would
        // exceed the command line, and tar reads each name as a pattern, so `[`, `*`, `?`
        // and `\` are escaped to match only that exact name (and what is under it).
        let list = FileManager.default.temporaryDirectory.appendingPathComponent("backuptool-members-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: list) }
        if !members.isEmpty {
            try Data(members.map { ConfigEditing.escapingGlob($0) + "\0" }.joined().utf8).write(to: list)
            tar.arguments! += ["--null", "-T", list.path]
        }
        let identityPipe = Pipe(), stream = Pipe(), ageErrors = Pipe(), tarErrors = Pipe()
        age.standardInput = identityPipe
        age.standardOutput = stream
        age.standardError = ageErrors
        tar.standardInput = stream
        tar.standardOutput = FileHandle.nullDevice
        tar.standardError = tarErrors
        let ageText = PipeCollector(ageErrors), tarText = PipeCollector(tarErrors)
        signal(SIGPIPE, SIG_IGN)
        try tar.run()
        do { try age.run() } catch {
            try? stream.fileHandleForWriting.close()  // tar sees the end of its input and exits
            tar.waitUntilExit()
            throw error
        }
        // Only the two processes keep the stream open: if tar stops early, age gets a write
        // error instead of waiting for ever for someone to read.
        try? stream.fileHandleForReading.close()
        try? stream.fileHandleForWriting.close()
        // Fails only if age has already stopped: its own message, below, says why.
        try? identityPipe.fileHandleForWriting.write(contentsOf: Data((identity + "\n").utf8))
        try? identityPipe.fileHandleForWriting.close()
        age.waitUntilExit()
        tar.waitUntilExit()
        let ageMessage = ageText.text().prefix(300), tarMessage = tarText.text().prefix(300)
        if age.terminationStatus != 0 {
            // tar stopping early makes age fail too: its message is then the useful one.
            let cause = tar.terminationStatus == 0 ? "" : "; tar (exit \(tar.terminationStatus)): \(tarMessage)"
            throw CipherError(message: "age could not decrypt the bundle: \(ageMessage)\(cause)")
        }
        if tar.terminationStatus != 0 {
            throw CipherError(message: "tar could not extract the bundle: \(tarMessage)")
        }
    }

    /// The public key of a typed private key. The messages never repeat what was typed.
    public static func recipient(checking identity: String) throws -> String {
        guard identity.hasPrefix("AGE-SECRET-KEY-1") else {
            throw CipherError(message: "that is not an age key (it starts with AGE-SECRET-KEY-1)")
        }
        guard let derived = try? Self.recipient(forIdentity: identity) else {
            throw CipherError(message: "age does not accept that key: check that it was copied whole")
        }
        return derived
    }

    /// Stops when `identity` is not the private key of `recipient`, the key the backups are
    /// encrypted with.
    public static func check(identity: String, opens recipient: String) throws {
        guard try Self.recipient(checking: identity) == recipient else {
            throw CipherError(message: "that age key does not open these backups: they are encrypted for \(recipient)")
        }
    }

    /// Creates a new classic (X25519) identity with `age-keygen`. Returns (identity, recipient).
    ///
    /// age 1.4 makes post-quantum hybrid keys by default (`AGE-SECRET-KEY-PQ-1`, a recipient
    /// of about 2,000 characters), which validation, `config init` and the recovery
    /// instructions do not accept: `-pq=false` keeps the classic kind. Versions before 1.4
    /// do not know the flag and make classic keys anyway.
    public static func generateIdentity() throws -> (identity: String, recipient: String) {
        let keygen = try HelperTool.ageKeygen.url()
        let result = try (try? ProcessRunner.check(keygen, ["-pq=false"])) ?? ProcessRunner.check(keygen, [])
        let lines = result.stdoutText.split(separator: "\n").map(String.init)
        guard let identity = lines.first(where: { $0.hasPrefix("AGE-SECRET-KEY-1") }) else {
            throw CipherError(message: "age-keygen returned no identity")
        }
        let recipientResult = try ProcessRunner.check(keygen, ["-y"], stdin: Data((identity + "\n").utf8))
        let recipient = recipientResult.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        return (identity, recipient)
    }
}
