import CryptoKit
import Foundation
import MachO
import Security

/// The programs BackupTool runs that are not part of macOS, at the versions of
/// Support/helpers.lock. They run only from the protected folder, where an administrator
/// installed them: whoever replaces a program elsewhere (Homebrew folders and the app itself
/// can be written without a password) must not get the app's Full Disk Access, the restic
/// password or the AWS session with it. The app carries them only to install them.
public enum HelperTool: String, CaseIterable, Sendable {
    case restic
    case age
    case ageKeygen = "age-keygen"
    case signingHelper = "aws_signing_helper"

    public func url() throws -> URL {
        #if DEBUG
        // Tests and `swift run`: the Homebrew copies.
        let file = URL(fileURLWithPath: "/opt/homebrew/bin").appendingPathComponent(rawValue)
        #else
        let file = ProtectedFolder.system.program(self)
        #endif
        if FileManager.default.isExecutableFile(atPath: file.path) { return file }
        throw ProgramError("\(rawValue) is not installed: run `backuptool programs install`")
    }

    /// Contents/Helpers next to the running program, which the kernel names: `Bundle.main`
    /// can be moved with an environment variable. Only copied from, never run.
    public static let bundled: URL = {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(getpid(), &buffer, UInt32(buffer.count)) > 0 else { return URL(fileURLWithPath: "/var/empty") }
        return URL(fileURLWithPath: String(cString: buffer)).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Helpers", isDirectory: true)
    }()

    /// The code hash (cdhash) of this program as scripts/build-app.sh signed it. The list is
    /// linked into this executable, so the signature of the app covers it.
    var expectedHash: String? { Self.expectedHashes[rawValue] }

    private static let expectedHashes: [String: String] = {
        guard let header = _dyld_get_image_header(0) else { return [:] }
        var size: UInt = 0
        let start = header.withMemoryRebound(to: mach_header_64.self, capacity: 1) {
            getsectiondata($0, "__TEXT", "__helpers", &size)
        }
        guard let start else { return [:] }
        return parse(String(decoding: UnsafeBufferPointer(start: start, count: Int(size)), as: UTF8.self))
    }()

    /// Lines of "name cdhash".
    static func parse(_ list: String) -> [String: String] {
        var hashes: [String: String] = [:]
        for line in list.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ")
            if parts.count == 2, parts[1].count == 40, parts[1].allSatisfy(\.isHexDigit) { hashes[String(parts[0])] = String(parts[1]) }
        }
        return hashes
    }

    /// For this app: its certificate and the program it was built with.
    var requirement: String? {
        expectedHash.map { requirement(leaf: TrustedProgram.ownLeaf, hash: $0) }
    }

    /// What the signature must say: who signed, and exactly which program. restic and age are
    /// signed with the app's certificate; aws_signing_helper keeps Amazon's signature, because
    /// macOS lets that signature, not ours, use the Mac's private key in the Keychain. Without
    /// a certificate (ad hoc builds) only the program is checked.
    func requirement(leaf: String?, hash: String) -> String {
        if self == .signingHelper {
            return "identifier \"com.amazon.aws.rolesanywhere\" and anchor apple generic "
                + "and certificate leaf[subject.OU] = \"94KV3E626L\" and cdhash H\"\(hash)\""
        }
        return "identifier \"com.momillalab.backuptool.\(rawValue)\" "
            + (leaf.map { "and certificate leaf = H\"\($0)\" " } ?? "") + "and cdhash H\"\(hash)\""
    }
}

public struct ProgramError: Error, CustomStringConvertible {
    public let description: String
    init(_ description: String) { self.description = description }
}

/// Decides what this process may launch: the programs of the protected folder, checked every
/// time, and those of macOS, in folders only Apple can write to.
enum TrustedProgram {
    static func check(_ program: URL) throws {
        #if !DEBUG
        let path = program.path
        if ["/usr/bin/", "/bin/"].contains(where: { path.hasPrefix($0) }), !path.contains("/../") { return }
        guard let helper = HelperTool(rawValue: program.lastPathComponent),
              path == ProtectedFolder.system.program(helper).path, let requirement = helper.requirement else {
            throw ProgramError("\(path) is not a program BackupTool may run")
        }
        try ProtectedFolder.system.checkOwnership(of: program)
        try checkSignature(of: program, requirement: requirement)
        #endif
    }

    /// The seal is intact and, with a requirement, the signer is the expected one.
    static func checkSignature(of program: URL, requirement text: String?) throws {
        var code: SecStaticCode?, requirement: SecRequirement?
        var status = SecStaticCodeCreateWithPath(program as CFURL, [], &code)
        if status == errSecSuccess, let text { status = SecRequirementCreateWithString(text as CFString, [], &requirement) }
        if status == errSecSuccess, let code {
            status = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), requirement)
        }
        guard status == errSecSuccess else {
            throw ProgramError("\(program.lastPathComponent) is not the copy this app was built with "
                               + "(signature check: \(status)): run `backuptool programs install`")
        }
    }

    /// The cdhash of a signed program, read without checking its contents.
    static func codeHash(of program: URL) -> String? {
        var code: SecStaticCode?, info: CFDictionary?
        guard SecStaticCodeCreateWithPath(program as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
              let hash = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data else { return nil }
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    /// SHA-1 of the certificate that signed this process, as requirements write it. Nil for an
    /// ad hoc signature, which names no one: then only the integrity of a helper is checked.
    static let ownLeaf: String? = {
        var me: SecCode?, code: SecStaticCode?, info: CFDictionary?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
              SecCodeCopyStaticCode(me, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let leaf = ((info as? [String: Any])?[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first
        else { return nil }
        return Insecure.SHA1.hash(data: SecCertificateCopyData(leaf) as Data).map { String(format: "%02x", $0) }.joined()
    }()
}
