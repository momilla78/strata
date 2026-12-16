import CryptoKit
import Foundation

/// What happened to one file while it was written into the archive.
public struct TarEntryResult: Sendable {
    public let path: String
    public let size: Int64
    public let sha256: String
    /// The file was shorter, longer or unreadable compared with what the scan saw: the
    /// archive holds what could be read, padded to the declared size.
    public let problem: String?
}

/// Writes a POSIX (pax) tar stream: readable by any `tar`, including the one in macOS,
/// so a bundle can be restored without this tool.
///
/// Each file is read exactly once, and hashed while it is copied: the source disk of the
/// Archivio profile is old, and reading it twice (once to hash, once to archive) would
/// double the time it spends under load.
public final class TarWriter {
    private let output: FileHandle
    private static let block = 512
    private static let chunk = 1 << 20

    public init(output: FileHandle) {
        self.output = output
    }

    /// - Parameters:
    ///   - file: the file on disk.
    ///   - name: the path stored in the archive, relative (no leading `/`).
    public func append(file: URL, name: String, expectedSize: Int64, modified: Date,
                       mode: Int = 0o644) throws -> TarEntryResult {
        // A file deleted or unreadable since the scan is stored empty. Padding it to the
        // scanned size would write that many zeros: a large zip deleted after the plan once
        // became tens of GB of encrypted zeros and filled the Mac's disk.
        guard let input = try? FileHandle(forReadingFrom: file) else {
            try writeHeader(name: name, size: 0, modified: modified, mode: mode)
            let problem = FileManager.default.fileExists(atPath: file.path)
                ? "unreadable (permission denied)" : "removed since the scan, not archived"
            return TarEntryResult(path: name, size: 0, sha256: Data(SHA256.hash(data: Data())).map { String(format: "%02x", $0) }.joined(),
                                  problem: problem)
        }
        try writeHeader(name: name, size: expectedSize, modified: modified, mode: mode)
        var hasher = SHA256()
        var written: Int64 = 0
        var problem: String?
        do {
            defer { try? input.close() }
            while written < expectedSize {
                let want = Int(min(Int64(Self.chunk), expectedSize - written))
                let data: Data
                do {
                    // A pool per chunk, or the whole file stays in memory (see fileDigest).
                    data = try autoreleasepool { try input.read(upToCount: want) ?? Data() }
                } catch {
                    problem = "read error after \(written) bytes: \(error.localizedDescription)"
                    break
                }
                if data.isEmpty {
                    problem = "file shrank to \(written) bytes while being archived"
                    break
                }
                hasher.update(data: data)
                try output.write(contentsOf: data)
                written += Int64(data.count)
            }
            // SQLite's write-ahead log of a database in use (Mail's index) grows all the time,
            // and what was copied is the log up to the size seen by the scan: reported on
            // every monthly copy of the mail, it was a warning with nothing to do about it.
            if problem == nil, !name.hasSuffix("-wal"), let extra = try? input.read(upToCount: 1), !extra.isEmpty {
                problem = "file grew while being archived: only the first \(expectedSize) bytes were kept"
            }
        }
        if written < expectedSize {
            // The header promised expectedSize bytes: pad so the stream stays valid.
            try writeZeros(Int(expectedSize - written))
        }
        try padToBlock(expectedSize)
        let digest = Data(hasher.finalize()).map { String(format: "%02x", $0) }.joined()
        return TarEntryResult(path: name, size: written, sha256: digest, problem: problem)
    }

    /// A symbolic link, stored as a link (its target is not read).
    public func appendSymlink(name: String, target: String, modified: Date) throws {
        try writeHeader(name: name, size: 0, modified: modified, mode: 0o755, link: target)
    }

    /// Two empty blocks mark the end of a tar archive.
    public func finish() throws {
        try writeZeros(Self.block * 2)
    }

    // MARK: Headers

    private func writeHeader(name: String, size: Int64, modified: Date, mode: Int, link: String? = nil) throws {
        let mtime = Int64(max(0, modified.timeIntervalSince1970))
        let nameBytes = Array(name.utf8)
        let longLink = link.map { $0.utf8.count > 100 || !$0.allSatisfy(\.isASCII) } ?? false
        let needsPax = nameBytes.count > 100 || !name.allSatisfy { $0.isASCII }
            || size > 0o77777777777 || longLink
        if needsPax {
            var records = Data()
            records.append(Self.paxRecord("path", name))
            if let link, longLink { records.append(Self.paxRecord("linkpath", link)) }
            if size > 0o77777777777 { records.append(Self.paxRecord("size", String(size))) }
            records.append(Self.paxRecord("mtime", String(mtime)))
            let paxName = "PaxHeader/" + String(name.unicodeScalars.filter { $0.isASCII && $0 != "/" }
                .map(Character.init).suffix(80))
            try output.write(contentsOf: Self.header(name: paxName, size: Int64(records.count),
                                                     mtime: mtime, mode: 0o644, type: "x"))
            try output.write(contentsOf: records)
            try padToBlock(Int64(records.count))
        }
        let shortName = needsPax ? Self.ascii(name) : name
        try output.write(contentsOf: Self.header(name: shortName, size: min(size, 0o77777777777),
                                                 mtime: mtime, mode: mode, type: link == nil ? "0" : "2",
                                                 link: Self.ascii(link ?? "")))
    }

    /// What fits in an old-style header field; the full value is in the pax records.
    private static func ascii(_ text: String) -> String {
        String(decoding: text.utf8.prefix(100).filter { $0 < 0x80 }, as: UTF8.self)
    }

    static func header(name: String, size: Int64, mtime: Int64, mode: Int, type: Character, link: String = "") -> Data {
        var block = [UInt8](repeating: 0, count: Self.block)
        func put(_ string: String, at offset: Int, length: Int) {
            for (i, byte) in string.utf8.prefix(length).enumerated() { block[offset + i] = byte }
        }
        func octal(_ value: Int64, at offset: Int, length: Int) {
            put(String(format: "%0\(length - 1)llo", value), at: offset, length: length - 1)
        }
        put(name, at: 0, length: 100)
        octal(Int64(mode), at: 100, length: 8)
        octal(Int64(getuid()), at: 108, length: 8)
        octal(Int64(getgid()), at: 116, length: 8)
        octal(size, at: 124, length: 12)
        octal(mtime, at: 136, length: 12)
        for i in 148..<156 { block[i] = 0x20 }  // checksum field counts as spaces
        block[156] = type.asciiValue ?? 0x30
        put(link, at: 157, length: 100)
        put("ustar", at: 257, length: 6)
        put("00", at: 263, length: 2)
        let checksum = block.reduce(0) { $0 + Int($1) }
        put(String(format: "%06o", checksum), at: 148, length: 6)
        block[154] = 0
        block[155] = 0x20
        return Data(block)
    }

    /// "<length> <key>=<value>\n", where length counts the whole record, itself included.
    static func paxRecord(_ key: String, _ value: String) -> Data {
        let body = " \(key)=\(value)\n"
        let bodyLength = body.utf8.count
        var length = bodyLength + 1
        while String(length).utf8.count + bodyLength != length {
            length = String(length).utf8.count + bodyLength
        }
        return Data("\(length)\(body)".utf8)
    }

    private func padToBlock(_ size: Int64) throws {
        let remainder = Int(size % Int64(Self.block))
        if remainder != 0 { try writeZeros(Self.block - remainder) }
    }

    private func writeZeros(_ count: Int) throws {
        var left = count
        let zeros = Data(count: min(count, Self.chunk))
        while left > 0 {
            let n = min(left, zeros.count)
            try output.write(contentsOf: zeros.prefix(n))
            left -= n
        }
    }
}
