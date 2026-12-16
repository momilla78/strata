import Foundation
import Testing
@testable import BackupCore

/// A scratch folder removed when the test object goes away.
final class TempDir {
    let url: URL

    init() {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("backuptool-tests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func sub(_ name: String) -> URL {
        let dir = url.appendingPathComponent(name, isDirectory: true)
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    func write(_ relative: String, _ contents: String, in base: URL? = nil) -> URL {
        let file = (base ?? url).appendingPathComponent(relative)
        try! FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data(contents.utf8).write(to: file)
        return file
    }

    @discardableResult
    func writeRandom(_ relative: String, bytes: Int, in base: URL? = nil) -> URL {
        let file = (base ?? url).appendingPathComponent(relative)
        try! FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            for i in 0..<bytes { buffer[i] = UInt8.random(in: 0...255) }
        }
        try! data.write(to: file)
        return file
    }
}

enum Tools {
    static var hasAge: Bool { (try? HelperTool.age.url()) != nil && (try? HelperTool.ageKeygen.url()) != nil }
    static var hasRestic: Bool { (try? HelperTool.restic.url()) != nil }
}

/// One age identity for the whole test run: age-keygen is fast, but there is no reason
/// to call it for every test.
let testIdentity: (identity: String, recipient: String)? = try? AgeCipher.generateIdentity()

/// A restorer whose person at the Mac types the right age key.
func testRestorer(_ runner: JobRunner) throws -> Restorer {
    let identity = try #require(testIdentity).identity
    return Restorer(runner: runner, askAgeKey: { identity })
}

/// Wraps a store and fails the Nth part upload, to simulate a dropped connection.
final class FlakyStore: ObjectStore, @unchecked Sendable {
    let inner: ObjectStore
    var failOnPartCall: Int?
    private(set) var partCalls = 0

    init(_ inner: ObjectStore, failOnPartCall: Int?) {
        self.inner = inner
        self.failOnPartCall = failOnPartCall
    }

    var label: String { inner.label }
    func put(key: String, data: Data, storageClass: StorageClass, metadata: [String: String]) async throws {
        try await inner.put(key: key, data: data, storageClass: storageClass, metadata: metadata)
    }
    func createMultipartUpload(key: String, storageClass: StorageClass, metadata: [String: String]) async throws -> String {
        try await inner.createMultipartUpload(key: key, storageClass: storageClass, metadata: metadata)
    }
    func uploadPart(key: String, uploadId: String, number: Int, data: Data) async throws -> UploadedPart {
        partCalls += 1
        if partCalls == failOnPartCall { throw StorageError("simulated network failure") }
        return try await inner.uploadPart(key: key, uploadId: uploadId, number: number, data: data)
    }
    func listParts(key: String, uploadId: String) async throws -> [UploadedPart] {
        try await inner.listParts(key: key, uploadId: uploadId)
    }
    func completeMultipartUpload(key: String, uploadId: String, parts: [UploadedPart]) async throws {
        try await inner.completeMultipartUpload(key: key, uploadId: uploadId, parts: parts)
    }
    func abortMultipartUpload(key: String, uploadId: String) async throws {
        try await inner.abortMultipartUpload(key: key, uploadId: uploadId)
    }
    func head(key: String) async throws -> ObjectInfo? { try await inner.head(key: key) }
    func list(prefix: String) async throws -> [ObjectInfo] { try await inner.list(prefix: prefix) }
    func get(key: String) async throws -> Data { try await inner.get(key: key) }
    func download(key: String, to file: URL) async throws { try await inner.download(key: key, to: file) }
    func delete(key: String) async throws { try await inner.delete(key: key) }
    func requestRestore(key: String, days: Int) async throws { try await inner.requestRestore(key: key, days: days) }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func add() { lock.lock(); count += 1; lock.unlock() }
}
