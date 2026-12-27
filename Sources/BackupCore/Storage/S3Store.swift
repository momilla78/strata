import CryptoKit
import Foundation

public struct S3Error: Error, CustomStringConvertible {
    public let status: Int
    public let code: String
    public let message: String

    public var description: String { "S3 \(status) \(code): \(message)" }

    var isTransient: Bool {
        status >= 500 || status == 429 || code == "SlowDown" || code == "RequestTimeout"
    }
}

/// S3 over plain HTTPS with SigV4. Every call is retried on transient errors and fails
/// loudly otherwise: a backup that silently skips data is the failure this tool exists
/// to prevent.
public final class S3Store: ObjectStore, @unchecked Sendable {
    public let bucket: String
    public let region: String
    private let credentials: CredentialProvider
    private let session: URLSession
    private let signer: SigV4Signer
    /// nil means the real AWS endpoint; tests may point it at a local S3-compatible server.
    private let endpoint: URL?
    private let maxAttempts = 4

    public init(bucket: String, region: String, credentials: CredentialProvider,
                endpoint: URL? = nil, session: URLSession = .shared) {
        self.bucket = bucket
        self.region = region
        self.credentials = credentials
        self.endpoint = endpoint
        self.session = session
        self.signer = SigV4Signer(region: region)
    }

    public var label: String { "s3://\(bucket)" }

    // MARK: Requests

    private func url(key: String?, query: [(String, String)] = []) throws -> URL {
        var components = URLComponents()
        let encodedKey = try key.map { k -> String in
            try validateKey(k)
            return "/" + SigV4Signer.uriEncode(k, keepSlash: true)
        } ?? "/"
        if let endpoint {
            components.scheme = endpoint.scheme
            components.host = endpoint.host
            components.port = endpoint.port
            components.percentEncodedPath = "/\(bucket)" + (encodedKey == "/" ? "" : encodedKey)
        } else {
            components.scheme = "https"
            components.host = "\(bucket).s3.\(region).amazonaws.com"
            components.percentEncodedPath = encodedKey
        }
        if !query.isEmpty {
            components.percentEncodedQuery = query
                .map { $0.1.isEmpty ? SigV4Signer.uriEncode($0.0) : "\(SigV4Signer.uriEncode($0.0))=\(SigV4Signer.uriEncode($0.1))" }
                .joined(separator: "&")
        }
        guard let url = components.url else { throw StorageError("cannot build URL for \(key ?? "/")") }
        return url
    }

    private func send(_ method: String, key: String?, query: [(String, String)] = [],
                      headers: [String: String] = [:], body: Data? = nil,
                      acceptStatus: Set<Int> = [200, 204]) async throws -> (Data, HTTPURLResponse) {
        try await retrying {
            var request = URLRequest(url: try url(key: key, query: query))
            request.httpMethod = method
            request.timeoutInterval = Self.timeout
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            let hash = body.map { $0.sha256Hex } ?? SigV4Signer.emptyPayloadHash
            signer.sign(&request, credentials: try credentials.credentials(), payloadHash: hash)
            let (data, response): (Data, URLResponse)
            if let body {
                (data, response) = try await session.upload(for: request, from: body)
            } else {
                (data, response) = try await session.data(for: request)
            }
            guard let http = response as? HTTPURLResponse else { throw StorageError("not an HTTP response") }
            guard acceptStatus.contains(http.statusCode) else { throw Self.error(status: http.statusCode, data: data) }
            return (data, http)
        }
    }

    /// Seconds without receiving anything before a request is given up (and tried again).
    private static let timeout: TimeInterval = 300

    /// Repeats a request that failed for a passing reason: a transient S3 error or the network.
    private func retrying<T>(_ request: () async throws -> T) async throws -> T {
        var lastError: Error?
        for attempt in 1...maxAttempts {
            do {
                return try await request()
            } catch let error as S3Error where error.isTransient {
                lastError = error
            } catch let error as URLError {
                lastError = StorageError("network error talking to S3 (\(error.code.rawValue))")
            }
            if attempt < maxAttempts {
                try await Task.sleep(nanoseconds: UInt64(pow(2.0, Double(attempt))) * 1_000_000_000)
            }
        }
        throw lastError ?? StorageError("S3 request failed")
    }

    static func error(status: Int, data: Data) -> S3Error {
        let xml = XMLNode.parse(data)
        return S3Error(status: status, code: xml?.value("Code") ?? "HTTP\(status)",
                       message: xml?.value("Message") ?? HTTPURLResponse.localizedString(forStatusCode: status))
    }

    private func metadataHeaders(_ storageClass: StorageClass, _ metadata: [String: String]) -> [String: String] {
        var headers = ["x-amz-storage-class": storageClass.rawValue]
        for (name, value) in metadata { headers["x-amz-meta-\(name)"] = value }
        return headers
    }

    // MARK: ObjectStore

    public func put(key: String, data: Data, storageClass: StorageClass, metadata: [String: String]) async throws {
        var headers = metadataHeaders(storageClass, metadata)
        // The server recomputes it and refuses the upload on mismatch. Buckets with
        // Object Lock also require an integrity header on every PUT.
        headers["x-amz-checksum-sha256"] = data.sha256Base64
        headers["Content-Type"] = "application/octet-stream"
        _ = try await send("PUT", key: key, headers: headers, body: data)
    }

    public func createMultipartUpload(key: String, storageClass: StorageClass, metadata: [String: String]) async throws -> String {
        var headers = metadataHeaders(storageClass, metadata)
        headers["x-amz-checksum-algorithm"] = "SHA256"
        let (data, _) = try await send("POST", key: key, query: [("uploads", "")], headers: headers)
        guard let id = XMLNode.parse(data)?.value("UploadId"), !id.isEmpty else {
            throw StorageError("CreateMultipartUpload returned no UploadId")
        }
        return id
    }

    public func uploadPart(key: String, uploadId: String, number: Int, data: Data) async throws -> UploadedPart {
        let sha = data.sha256Base64
        let (_, response) = try await send("PUT", key: key,
                                           query: [("partNumber", String(number)), ("uploadId", uploadId)],
                                           headers: ["x-amz-checksum-sha256": sha], body: data)
        guard let etag = response.value(forHTTPHeaderField: "ETag") else {
            throw StorageError("UploadPart \(number) returned no ETag")
        }
        return UploadedPart(number: number, etag: etag, sha256: sha)
    }

    public func listParts(key: String, uploadId: String) async throws -> [UploadedPart] {
        var parts: [UploadedPart] = []
        var marker: String?
        repeat {
            var query = [("uploadId", uploadId)]
            if let marker { query.append(("part-number-marker", marker)) }
            let data: Data
            do { (data, _) = try await send("GET", key: key, query: query) } catch let error as S3Error where error.code == "NoSuchUpload" {
                throw UploadGone()
            }
            guard let xml = XMLNode.parse(data) else { throw StorageError("ListParts: unreadable response") }
            for part in xml.all("Part") {
                guard let number = part.value("PartNumber").flatMap(Int.init), let etag = part.value("ETag") else { continue }
                parts.append(UploadedPart(number: number, etag: etag, sha256: part.value("ChecksumSHA256") ?? ""))
            }
            marker = xml.value("IsTruncated") == "true" ? xml.value("NextPartNumberMarker") : nil
        } while marker != nil
        return parts
    }

    /// Every version in the bucket, current and old (left by deletes and overwrites while
    /// versioning keeps them), for the storage summary. Delete markers have no size and are
    /// left out.
    public func listVersions(prefix: String = "") async throws -> [StoredVersion] {
        var result: [StoredVersion] = []
        var keyMarker: String?, versionMarker: String?
        repeat {
            var query = [("versions", ""), ("prefix", prefix)]
            if let keyMarker { query.append(("key-marker", keyMarker)) }
            if let versionMarker { query.append(("version-id-marker", versionMarker)) }
            let (data, _) = try await send("GET", key: nil, query: query)
            guard let xml = XMLNode.parse(data) else { throw StorageError("ListObjectVersions: unreadable response") }
            for item in xml.all("Version") {
                guard let key = item.value("Key") else { continue }
                result.append(StoredVersion(key: key, size: Int64(item.value("Size") ?? "0") ?? 0,
                                            storageClass: item.value("StorageClass") ?? "STANDARD",
                                            isLatest: item.value("IsLatest") == "true"))
            }
            let truncated = xml.value("IsTruncated") == "true"
            keyMarker = truncated ? xml.value("NextKeyMarker") : nil
            versionMarker = truncated ? xml.value("NextVersionIdMarker") : nil
        } while keyMarker != nil
        return result
    }

    /// Uploads started and never finished, with the size of the parts already sent: they
    /// are billed until the bucket's rule removes them (7 days).
    public func unfinishedUploads() async throws -> [StoredVersion] {
        let (data, _) = try await send("GET", key: nil, query: [("uploads", "")])
        guard let xml = XMLNode.parse(data) else { throw StorageError("ListMultipartUploads: unreadable response") }
        var result: [StoredVersion] = []
        for upload in xml.all("Upload") {
            guard let key = upload.value("Key"), let id = upload.value("UploadId") else { continue }
            let (parts, _) = try await send("GET", key: key, query: [("uploadId", id)])
            let size = XMLNode.parse(parts)?.all("Part").reduce(Int64(0)) { $0 + (Int64($1.value("Size") ?? "0") ?? 0) } ?? 0
            result.append(StoredVersion(key: key, size: size, storageClass: upload.value("StorageClass") ?? "STANDARD",
                                        isLatest: false))
        }
        return result
    }

    public func completeMultipartUpload(key: String, uploadId: String, parts: [UploadedPart]) async throws {
        let body = "<CompleteMultipartUpload>"
            + parts.sorted { $0.number < $1.number }.map {
                "<Part><PartNumber>\($0.number)</PartNumber><ETag>\(xmlEscape($0.etag))</ETag>"
                    + "<ChecksumSHA256>\(xmlEscape($0.sha256))</ChecksumSHA256></Part>"
            }.joined()
            + "</CompleteMultipartUpload>"
        let (data, _) = try await send("POST", key: key, query: [("uploadId", uploadId)],
                                       headers: ["Content-Type": "application/xml"], body: Data(body.utf8))
        // S3 can answer 200 with an error document in the body.
        if let xml = XMLNode.parse(data), xml.name == "Error" {
            throw S3Error(status: 200, code: xml.value("Code") ?? "Error", message: xml.value("Message") ?? "")
        }
    }

    public func abortMultipartUpload(key: String, uploadId: String) async throws {
        _ = try await send("DELETE", key: key, query: [("uploadId", uploadId)], acceptStatus: [200, 204, 404])
    }

    public func head(key: String) async throws -> ObjectInfo? {
        let (_, response) = try await send("HEAD", key: key, acceptStatus: [200, 404])
        guard response.statusCode == 200 else { return nil }
        var metadata: [String: String] = [:]
        for (name, value) in response.allHeaderFields {
            guard let name = (name as? String)?.lowercased(), name.hasPrefix("x-amz-meta-") else { continue }
            metadata[String(name.dropFirst("x-amz-meta-".count))] = value as? String
        }
        let storageClass = StorageClass(rawValue: response.value(forHTTPHeaderField: "x-amz-storage-class") ?? "STANDARD") ?? .standard
        return ObjectInfo(key: key,
                          size: Int64(response.value(forHTTPHeaderField: "Content-Length") ?? "0") ?? 0,
                          lastModified: response.value(forHTTPHeaderField: "Last-Modified").flatMap(Self.httpDate),
                          storageClass: storageClass,
                          restore: Self.restoreState(storageClass: storageClass,
                                                     header: response.value(forHTTPHeaderField: "x-amz-restore")),
                          metadata: metadata)
    }

    static func restoreState(storageClass: StorageClass, header: String?) -> RestoreState {
        guard storageClass == .deepArchive else { return .online }
        guard let header else { return .archived }
        if header.contains("ongoing-request=\"true\"") { return .inProgress }
        let expiry = header.range(of: "expiry-date=\"").flatMap { start -> Date? in
            let rest = header[start.upperBound...]
            guard let end = rest.firstIndex(of: "\"") else { return nil }
            return httpDate(String(rest[..<end]))
        }
        return .restored(until: expiry)
    }

    public func list(prefix: String) async throws -> [ObjectInfo] {
        var result: [ObjectInfo] = []
        var token: String?
        repeat {
            var query = [("list-type", "2"), ("prefix", prefix)]
            if let token { query.append(("continuation-token", token)) }
            let (data, _) = try await send("GET", key: nil, query: query)
            guard let xml = XMLNode.parse(data) else { throw StorageError("ListObjectsV2: unreadable response") }
            for item in xml.all("Contents") {
                guard let key = item.value("Key") else { continue }
                let storageClass = StorageClass(rawValue: item.value("StorageClass") ?? "STANDARD") ?? .standard
                result.append(ObjectInfo(key: key, size: Int64(item.value("Size") ?? "0") ?? 0,
                                         lastModified: item.value("LastModified").flatMap { ISO8601DateFormatter.withFractions.date(from: $0) },
                                         storageClass: storageClass,
                                         restore: storageClass == .deepArchive ? .archived : .online))
            }
            token = xml.value("IsTruncated") == "true" ? xml.value("NextContinuationToken") : nil
        } while token != nil
        return result
    }

    public func get(key: String) async throws -> Data {
        let (data, _) = try await send("GET", key: key)
        return data
    }

    public func download(key: String, to file: URL) async throws {
        let temporary = try await retrying {
            var request = URLRequest(url: try url(key: key))
            request.httpMethod = "GET"
            request.timeoutInterval = Self.timeout
            signer.sign(&request, credentials: try credentials.credentials(), payloadHash: SigV4Signer.emptyPayloadHash)
            let (temporary, response) = try await session.download(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                defer { try? FileManager.default.removeItem(at: temporary) }
                let data = (try? Data(contentsOf: temporary)) ?? Data()
                throw Self.error(status: (response as? HTTPURLResponse)?.statusCode ?? 0, data: data)
            }
            return temporary
        }
        try FileManager.default.ensureDirectory(file.deletingLastPathComponent())
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        try FileManager.default.moveItem(at: temporary, to: file)
    }

    public func delete(key: String) async throws {
        _ = try await send("DELETE", key: key, acceptStatus: [200, 204])
    }

    public func requestRestore(key: String, days: Int) async throws {
        let body = Data(("<RestoreRequest><Days>\(days)</Days><GlacierJobParameters><Tier>Bulk</Tier>"
                         + "</GlacierJobParameters></RestoreRequest>").utf8)
        let md5 = Data(Insecure.MD5.hash(data: body)).base64EncodedString()
        // 409 RestoreAlreadyInProgress is not an error for us.
        _ = try await send("POST", key: key, query: [("restore", "")],
                           headers: ["Content-MD5": md5, "Content-Type": "application/xml"],
                           body: body, acceptStatus: [200, 202, 409])
    }

    static func httpDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value)
    }
}

extension ISO8601DateFormatter {
    static let withFractions: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}
