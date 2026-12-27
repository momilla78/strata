import Foundation

public enum StorageClass: String, Codable, Sendable {
    case standard = "STANDARD"
    case deepArchive = "DEEP_ARCHIVE"
}

public enum RestoreState: Equatable, Sendable {
    /// Readable right away.
    case online
    /// In Deep Archive: a restore must be requested first.
    case archived
    /// Restore requested, not ready yet (Bulk takes up to 48 hours).
    case inProgress
    /// Temporary copy readable until the given date.
    case restored(until: Date?)

    public var isReadable: Bool {
        switch self {
        case .online, .restored: return true
        case .archived, .inProgress: return false
        }
    }
}

public struct ObjectInfo: Equatable, Sendable {
    public let key: String
    public let size: Int64
    public let lastModified: Date?
    public let storageClass: StorageClass
    public let restore: RestoreState
    public let metadata: [String: String]

    public init(key: String, size: Int64, lastModified: Date?, storageClass: StorageClass,
                restore: RestoreState, metadata: [String: String] = [:]) {
        self.key = key
        self.size = size
        self.lastModified = lastModified
        self.storageClass = storageClass
        self.restore = restore
        self.metadata = metadata
    }
}

public struct UploadedPart: Codable, Equatable, Sendable {
    public let number: Int
    public let etag: String
    /// Base64 SHA-256 of the part, verified by the server on upload.
    public let sha256: String

    public init(number: Int, etag: String, sha256: String) {
        self.number = number
        self.etag = etag
        self.sha256 = sha256
    }
}

public struct StorageError: Error, CustomStringConvertible, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// The multipart upload no longer exists on the server: completed, or aborted.
public struct UploadGone: Error, CustomStringConvertible {
    public var description: String { "the interrupted upload no longer exists" }
}

/// Where backups end up: an S3 bucket or a folder on a disk. Engines only see this
/// protocol, so the same archive and retention logic serves both, and tests run against
/// a temporary folder instead of AWS.
public protocol ObjectStore: Sendable {
    var label: String { get }

    func put(key: String, data: Data, storageClass: StorageClass, metadata: [String: String]) async throws
    func createMultipartUpload(key: String, storageClass: StorageClass, metadata: [String: String]) async throws -> String
    func uploadPart(key: String, uploadId: String, number: Int, data: Data) async throws -> UploadedPart
    func listParts(key: String, uploadId: String) async throws -> [UploadedPart]
    func completeMultipartUpload(key: String, uploadId: String, parts: [UploadedPart]) async throws
    func abortMultipartUpload(key: String, uploadId: String) async throws
    func head(key: String) async throws -> ObjectInfo?
    func list(prefix: String) async throws -> [ObjectInfo]
    func get(key: String) async throws -> Data
    func download(key: String, to file: URL) async throws
    func delete(key: String) async throws
    /// Deep Archive only: asks for a temporary readable copy. Bulk is the cheapest tier.
    func requestRestore(key: String, days: Int) async throws
}

/// Keys come from job names, timestamps and bundle ids, never from file paths, but the
/// check stays: a key with `..` would escape a disk destination's folder.
func validateKey(_ key: String) throws {
    let components = key.split(separator: "/", omittingEmptySubsequences: false)
    guard !key.isEmpty, !key.hasPrefix("/"), key.utf8.count <= 1024,
          !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
        throw StorageError("invalid object key: \(key)")
    }
}

func joinKey(_ prefix: String?, _ rest: String) -> String {
    guard let prefix, !prefix.isEmpty else { return rest }
    return prefix.hasSuffix("/") ? prefix + rest : prefix + "/" + rest
}
