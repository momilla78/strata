import Foundation

/// Keeps uploads under a bandwidth limit by pausing between chunks. Coarse, but the
/// average is what matters on a home connection, and it needs no networking hooks.
public struct Throttle: Sendable {
    public let bytesPerSecond: Int64?
    private let start = Date()

    public init(kibPerSecond: Int?) {
        bytesPerSecond = kibPerSecond.map { Int64($0) * 1024 }
    }

    public func pace(sent totalBytes: Int64) async throws {
        guard let bytesPerSecond, bytesPerSecond > 0 else { return }
        let due = Double(totalBytes) / Double(bytesPerSecond)
        let elapsed = Date().timeIntervalSince(start)
        if due > elapsed {
            try await Task.sleep(nanoseconds: UInt64((due - elapsed) * 1_000_000_000))
        }
    }
}

/// Checkpoint of a multipart upload, saved after every part: an interrupted upload of a
/// 2 GB bundle resumes from the last part instead of starting over.
public struct UploadCheckpoint: Codable, Equatable, Sendable {
    public var uploadId: String
    public var parts: [UploadedPart]
}

public enum ResumableUploader {
    public static let defaultPartSize = 64 * 1024 * 1024

    /// Uploads `file` to `key`. `checkpoint` is the state of a previous attempt, if any;
    /// `save` is called after each part so the caller can persist it.
    public static func upload(file: URL, to key: String, store: ObjectStore,
                              storageClass: StorageClass, metadata: [String: String],
                              checkpoint: UploadCheckpoint?, throttle: Throttle, partSize: Int = defaultPartSize,
                              save: (UploadCheckpoint) throws -> Void,
                              progress: (Int64, Int64) -> Void) async throws {
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        if size <= Int64(partSize) {
            let data = try Data(contentsOf: file)
            try await store.put(key: key, data: data, storageClass: storageClass, metadata: metadata)
            try await throttle.pace(sent: size)
            progress(size, size)
            return
        }

        var state: UploadCheckpoint
        var resumed = checkpoint
        var remote: [UploadedPart] = []
        if let checkpoint {
            do {
                remote = try await store.listParts(key: key, uploadId: checkpoint.uploadId)
            } catch is UploadGone {
                // Completed just before the Mac stopped, or removed by the bucket's 7-day rule.
                if let info = try await store.head(key: key), info.size == size,
                   let sha = metadata["sha256"], info.metadata["sha256"] == sha {
                    progress(size, size)
                    return
                }
                resumed = nil
            }
        }
        if let checkpoint = resumed {
            // The server is the truth: keep only the parts it actually has.
            let byNumber = Dictionary(remote.map { ($0.number, $0) }, uniquingKeysWith: { a, _ in a })
            let kept = checkpoint.parts.filter { local in byNumber[local.number]?.etag == local.etag }
            state = UploadCheckpoint(uploadId: checkpoint.uploadId, parts: kept)
        } else {
            let id = try await store.createMultipartUpload(key: key, storageClass: storageClass, metadata: metadata)
            state = UploadCheckpoint(uploadId: id, parts: [])
            try save(state)
        }

        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let partCount = Int((size + Int64(partSize) - 1) / Int64(partSize))
        let done = Set(state.parts.map(\.number))
        var sent: Int64 = Int64(done.count) * Int64(partSize)
        for number in 1...partCount where !done.contains(number) {
            try Task.checkCancellation()
            try handle.seek(toOffset: UInt64(number - 1) * UInt64(partSize))
            // A pool per part, or every part read stays in memory (see BundleBuilder.fileDigest).
            guard let data = try autoreleasepool(invoking: { try handle.read(upToCount: partSize) }), !data.isEmpty else {
                throw StorageError("\(file.lastPathComponent) is shorter than expected at part \(number)")
            }
            let part = try await store.uploadPart(key: key, uploadId: state.uploadId, number: number, data: data)
            state.parts.append(part)
            try save(state)
            sent += Int64(data.count)
            progress(min(sent, size), size)
            try await throttle.pace(sent: sent)
        }
        try await store.completeMultipartUpload(key: key, uploadId: state.uploadId,
                                                parts: state.parts.sorted { $0.number < $1.number })
    }
}
