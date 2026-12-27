import Foundation
import Testing
@testable import BackupCore

/// Answers requests from a list of scripted replies, one per request.
private final class ScriptedS3: URLProtocol, @unchecked Sendable {
    enum Reply { case fail(URLError.Code), status(Int, String) }
    nonisolated(unsafe) static var replies: [Reply] = []
    nonisolated(unsafe) static var requests = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.requests += 1
        switch Self.replies.isEmpty ? .fail(.badServerResponse) : Self.replies.removeFirst() {
        case .fail(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case .status(let status, let body):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}

private struct FixedCredentials: CredentialProvider {
    func credentials() throws -> AWSCredentials {
        AWSCredentials(accessKeyId: "test", secretAccessKey: "test", sessionToken: nil, expiration: nil)
    }
}

@Suite(.serialized) struct S3StoreTests {
    private func store(_ replies: [ScriptedS3.Reply]) -> S3Store {
        ScriptedS3.replies = replies
        ScriptedS3.requests = 0
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScriptedS3.self]
        return S3Store(bucket: "b", region: "eu-central-1", credentials: FixedCredentials(),
                       endpoint: URL(string: "http://s3.test"), session: URLSession(configuration: configuration))
    }

    @Test func downloadTriesAgainAfterANetworkErrorAndABusyServer() async throws {
        let tmp = TempDir()
        let file = tmp.url.appendingPathComponent("object")
        try await store([.fail(.networkConnectionLost), .status(503, ""), .status(200, "content")]).download(key: "k", to: file)
        #expect(try String(contentsOf: file, encoding: .utf8) == "content")
        #expect(ScriptedS3.requests == 3)
    }

    @Test func downloadDoesNotInsistOnARefusal() async {
        let file = TempDir().url.appendingPathComponent("object")
        await #expect(throws: S3Error.self) { try await store([.status(403, "")]).download(key: "k", to: file) }
        #expect(ScriptedS3.requests == 1)
    }

    @Test func aFinishedUploadIsReportedAsGone() async {
        let body = "<?xml version=\"1.0\"?><Error><Code>NoSuchUpload</Code><Message>gone</Message></Error>"
        await #expect(throws: UploadGone.self) { _ = try await store([.status(404, body)]).listParts(key: "k", uploadId: "u") }
        await #expect(throws: S3Error.self) { _ = try await store([.status(403, "<Error><Code>AccessDenied</Code></Error>")]).listParts(key: "k", uploadId: "u") }
    }
}
