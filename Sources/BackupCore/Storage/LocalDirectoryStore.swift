import Foundation

/// A folder used as an object store: a backup disk, or a temporary folder in tests.
/// Objects are plain files under `root`; storage class and metadata live in a sidecar
/// file under `.meta/`, multipart uploads under `.multipart/`.
public final class LocalDirectoryStore: ObjectStore, @unchecked Sendable {
    public let root: URL
    /// Tests only: objects written as DEEP_ARCHIVE behave as offline until restored.
    private let simulateArchiveTier: Bool
    private let lock = NSLock()

    public init(root: URL, simulateArchiveTier: Bool = false) {
        self.root = root
        self.simulateArchiveTier = simulateArchiveTier
    }

    public var label: String { root.path }

    private struct Sidecar: Codable {
        var storageClass: StorageClass
        var metadata: [String: String]
        var restoredUntil: Date?
        var restoreRequested: Bool?
    }

    private func objectURL(_ key: String) throws -> URL {
        try validateKey(key)
        return root.appendingPathComponent(key)
    }

    private func sidecarURL(_ key: String) -> URL {
        root.appendingPathComponent(".meta").appendingPathComponent(key + ".json")
    }

    private func uploadDir(_ uploadId: String) throws -> URL {
        guard uploadId.range(of: "^[A-Za-z0-9-]+$", options: .regularExpression) != nil else {
            throw StorageError("invalid upload id")
        }
        return root.appendingPathComponent(".multipart").appendingPathComponent(uploadId)
    }

    private func checkMounted() throws {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
            throw StorageError("destination folder \(root.path) is not available (disk not connected?)")
        }
    }

    private func writeSidecar(_ key: String, _ sidecar: Sidecar) throws {
        try writeAtomically(try JSONEncoder.backup.encode(sidecar), to: sidecarURL(key))
    }

    private func readSidecar(_ key: String) -> Sidecar? {
        guard let data = try? Data(contentsOf: sidecarURL(key)) else { return nil }
        return try? JSONDecoder.backup.decode(Sidecar.self, from: data)
    }

    public func put(key: String, data: Data, storageClass: StorageClass, metadata: [String: String]) async throws {
        try checkMounted()
        let url = try objectURL(key)
        try writeAtomically(data, to: url)
        try writeSidecar(key, Sidecar(storageClass: storageClass, metadata: metadata))
    }

    public func createMultipartUpload(key: String, storageClass: StorageClass, metadata: [String: String]) async throws -> String {
        try checkMounted()
        _ = try objectURL(key)
        let id = UUID().uuidString
        let dir = try uploadDir(id)
        try FileManager.default.ensureDirectory(dir)
        try writeAtomically(try JSONEncoder.backup.encode(Sidecar(storageClass: storageClass, metadata: metadata)),
                            to: dir.appendingPathComponent("sidecar.json"))
        return id
    }

    public func uploadPart(key: String, uploadId: String, number: Int, data: Data) async throws -> UploadedPart {
        try checkMounted()
        let dir = try uploadDir(uploadId)
        guard FileManager.default.fileExists(atPath: dir.path) else { throw StorageError("no such upload") }
        try writeAtomically(data, to: dir.appendingPathComponent(String(format: "%05d.part", number)))
        return UploadedPart(number: number, etag: data.sha256Hex, sha256: data.sha256Base64)
    }

    public func listParts(key: String, uploadId: String) async throws -> [UploadedPart] {
        let dir = try uploadDir(uploadId)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else {
            throw StorageError("no such upload")
        }
        return try names.filter { $0.hasSuffix(".part") }.sorted().map { name in
            let data = try Data(contentsOf: dir.appendingPathComponent(name))
            return UploadedPart(number: Int(name.prefix(5))!, etag: data.sha256Hex, sha256: data.sha256Base64)
        }
    }

    public func completeMultipartUpload(key: String, uploadId: String, parts: [UploadedPart]) async throws {
        try checkMounted()
        let dir = try uploadDir(uploadId)
        let url = try objectURL(key)
        try FileManager.default.ensureDirectory(url.deletingLastPathComponent())
        let tmp = url.appendingPathExtension("partial")
        FileManager.default.createFile(atPath: tmp.path, contents: nil)
        let out = try FileHandle(forWritingTo: tmp)
        defer { try? out.close() }
        for part in parts.sorted(by: { $0.number < $1.number }) {
            let data = try Data(contentsOf: dir.appendingPathComponent(String(format: "%05d.part", part.number)))
            guard data.sha256Base64 == part.sha256 else {
                throw StorageError("part \(part.number) does not match its checksum")
            }
            try out.write(contentsOf: data)
        }
        try out.close()
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        try FileManager.default.moveItem(at: tmp, to: url)
        let sidecar = try JSONDecoder.backup.decode(Sidecar.self, from: Data(contentsOf: dir.appendingPathComponent("sidecar.json")))
        try writeSidecar(key, sidecar)
        try FileManager.default.removeItem(at: dir)
    }

    public func abortMultipartUpload(key: String, uploadId: String) async throws {
        let dir = try uploadDir(uploadId)
        if FileManager.default.fileExists(atPath: dir.path) { try FileManager.default.removeItem(at: dir) }
    }

    public func head(key: String) async throws -> ObjectInfo? {
        let url = try objectURL(key)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let sidecar = readSidecar(key) ?? Sidecar(storageClass: .standard, metadata: [:])
        return ObjectInfo(key: key, size: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
                          lastModified: attributes[.modificationDate] as? Date,
                          storageClass: sidecar.storageClass, restore: restoreState(sidecar),
                          metadata: sidecar.metadata)
    }

    private func restoreState(_ sidecar: Sidecar) -> RestoreState {
        guard simulateArchiveTier, sidecar.storageClass == .deepArchive else { return .online }
        if let until = sidecar.restoredUntil { return .restored(until: until) }
        return sidecar.restoreRequested == true ? .inProgress : .archived
    }

    public func list(prefix: String) async throws -> [ObjectInfo] {
        try checkMounted()
        let keys = objectKeys(prefix: prefix)
        var result: [ObjectInfo] = []
        for key in keys.sorted() {
            if let info = try await head(key: key) { result.append(info) }
        }
        return result
    }

    private func objectKeys(prefix: String) -> [String] {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return []
        }
        var keys: [String] = []
        let rootPath = root.standardizedFileURL.path + "/"
        while let url = enumerator.nextObject() as? URL {
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(rootPath) else { continue }
            let key = String(path.dropFirst(rootPath.count))
            if key.hasPrefix(".meta/") || key.hasPrefix(".multipart/") || key.hasSuffix(".partial") { continue }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            if key.hasPrefix(prefix) { keys.append(key) }
        }
        return keys
    }

    public func get(key: String) async throws -> Data {
        guard let info = try await head(key: key) else { throw StorageError("no such object: \(key)") }
        guard info.restore.isReadable else { throw StorageError("\(key) is archived: request a restore first") }
        return try Data(contentsOf: try objectURL(key))
    }

    public func download(key: String, to file: URL) async throws {
        let data = try await get(key: key)
        try writeAtomically(data, to: file)
    }

    public func delete(key: String) async throws {
        let url = try objectURL(key)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        try? FileManager.default.removeItem(at: sidecarURL(key))
    }

    public func requestRestore(key: String, days: Int) async throws {
        guard var sidecar = readSidecar(key) else { throw StorageError("no such object: \(key)") }
        sidecar.restoreRequested = true
        try writeSidecar(key, sidecar)
    }

    /// Tests only: completes a requested restore, as AWS would after some hours.
    public func completeSimulatedRestore(key: String) throws {
        guard var sidecar = readSidecar(key) else { throw StorageError("no such object: \(key)") }
        sidecar.restoredUntil = Date().addingTimeInterval(7 * 86_400)
        try writeSidecar(key, sidecar)
    }
}
