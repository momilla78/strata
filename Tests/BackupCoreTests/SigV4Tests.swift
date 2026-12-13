import Foundation
import Testing
@testable import BackupCore

@Suite struct SigV4Tests {
    /// The "GET Object" example from the AWS documentation (Signature Version 4,
    /// "Authenticating Requests: Using the Authorization Header").
    @Test func matchesAWSPublishedExample() {
        var request = URLRequest(url: URL(string: "https://examplebucket.s3.amazonaws.com/test.txt")!)
        request.httpMethod = "GET"
        request.setValue("bytes=0-9", forHTTPHeaderField: "Range")
        let credentials = AWSCredentials(accessKeyId: "AKIAIOSFODNN7EXAMPLE",
                                         secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY")
        let date = ISO8601DateFormatter().date(from: "2013-05-24T00:00:00Z")!
        SigV4Signer(region: "us-east-1").sign(&request, credentials: credentials,
                                              payloadHash: SigV4Signer.emptyPayloadHash, date: date)
        let authorization = request.value(forHTTPHeaderField: "Authorization") ?? ""
        #expect(authorization == "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, "
                + "SignedHeaders=host;range;x-amz-content-sha256;x-amz-date, "
                + "Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41")
    }

    @Test func sortsAndEncodesQuery() {
        let url = URL(string: "https://b.s3.eu-central-1.amazonaws.com/?prefix=a%20b&list-type=2&uploads")!
        #expect(SigV4Signer.canonicalQuery(url) == "list-type=2&prefix=a%20b&uploads=")
    }

    @Test func sessionTokenIsSigned() {
        var request = URLRequest(url: URL(string: "https://b.s3.eu-central-1.amazonaws.com/k")!)
        let credentials = AWSCredentials(accessKeyId: "A", secretAccessKey: "S", sessionToken: "T")
        SigV4Signer(region: "eu-central-1").sign(&request, credentials: credentials,
                                                 payloadHash: SigV4Signer.emptyPayloadHash)
        #expect(request.value(forHTTPHeaderField: "x-amz-security-token") == "T")
        #expect(request.value(forHTTPHeaderField: "Authorization")?.contains("x-amz-security-token") == true)
    }

    @Test func parsesRestoreHeader() {
        #expect(S3Store.restoreState(storageClass: .deepArchive, header: nil) == .archived)
        #expect(S3Store.restoreState(storageClass: .deepArchive, header: "ongoing-request=\"true\"") == .inProgress)
        let restored = S3Store.restoreState(storageClass: .deepArchive,
                                            header: "ongoing-request=\"false\", expiry-date=\"Fri, 21 Dec 2012 00:00:00 GMT\"")
        if case .restored(let until) = restored { #expect(until != nil) } else { Issue.record("expected restored") }
        #expect(S3Store.restoreState(storageClass: .standard, header: nil) == .online)
    }

    @Test func parsesCredentialProcessOutput() throws {
        let json = #"{"Version":1,"AccessKeyId":"AK","SecretAccessKey":"SK","SessionToken":"ST","Expiration":"2030-01-01T00:00:00Z"}"#
        let credentials = try CredentialProcessProvider.parse(Data(json.utf8))
        #expect(credentials.accessKeyId == "AK")
        #expect(credentials.sessionToken == "ST")
        #expect(credentials.expiration != nil)
        #expect(throws: CredentialError.self) { try CredentialProcessProvider.parse(Data("{}".utf8)) }
    }
}
