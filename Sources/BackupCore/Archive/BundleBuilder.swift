import CryptoKit
import Foundation

public struct BuiltBundle: Sendable {
    public let file: URL
    public let sha256: String
    public let size: Int64
    public let entries: [ManifestEntry]

    public var problems: [String] {
        entries.compactMap { entry in entry.problem.map { "\(entry.path): \($0)" } }
    }
}

/// tar → age → encrypted file in the staging folder, with a manifest entry per file.
public enum BundleBuilder {
    /// Links go into the archive as links, not into the manifest (it lists file contents).
    /// `progress` gets the source bytes read so far, after each file.
    public static func build(files: [FileEntry], links: [LinkEntry] = [], to output: URL, cipher: AgeCipher,
                             compress: Bool = false, progress: (Int64) -> Void = { _ in }) throws -> BuiltBundle {
        let entries: [ManifestEntry] = try cipher.encrypt(to: output, compress: compress) { handle in
            let tar = TarWriter(output: handle)
            var entries: [ManifestEntry] = []
            var read: Int64 = 0
            for file in files {
                let result = try tar.append(file: URL(fileURLWithPath: file.path), name: file.archiveName,
                                            expectedSize: file.size, modified: file.modified, mode: file.mode)
                entries.append(ManifestEntry(path: file.path, size: result.size, modified: file.modified,
                                             sha256: result.sha256, problem: result.problem))
                read += file.size
                progress(read)
            }
            for link in links {
                try tar.appendSymlink(name: link.archiveName, target: link.target, modified: link.modified)
            }
            try tar.finish()
            return entries
        }
        let (sha, size) = try fileDigest(output)
        return BuiltBundle(file: output, sha256: sha, size: size, entries: entries)
    }

    public static func fileDigest(_ url: URL) throws -> (sha256: String, size: Int64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var size: Int64 = 0
        // Each chunk read is autoreleased: without a pool per chunk the whole file stays in
        // memory until the loop ends: a bundle of tens of GB once filled the Mac's disk with
        // swap this way.
        while try autoreleasepool(invoking: {
            guard let data = try handle.read(upToCount: 1 << 22), !data.isEmpty else { return false }
            hasher.update(data: data)
            size += Int64(data.count)
            return true
        }) {}
        return (Data(hasher.finalize()).map { String(format: "%02x", $0) }.joined(), size)
    }
}
