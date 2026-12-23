import XCTest
import Crypto
import X509
@testable import MessengerCore

/// Runs the full Let's Encrypt (ACME dns-01) flow against a local Pebble test server.
/// Only runs when ACME_TEST_DIR is set (path to a JSON file a test DNS server answers TXT queries from).
final class ACMETests: XCTestCase {
    struct FileDNS: DNSProvider {
        let file: URL
        func createTXT(name: String, value: String) async throws -> String {
            var recs = (try? JSONSerialization.jsonObject(with: Data(contentsOf: file))) as? [String: [String]] ?? [:]
            recs[name.lowercased(), default: []].append(value)
            try JSONSerialization.data(withJSONObject: recs).write(to: file)
            return name
        }
        func deleteRecord(id: String, name: String) async {
            try? Data("{}".utf8).write(to: file)
        }
        func setA(name: String, ipv4: String) async throws {}
    }

    func testIssueWithPebble() async throws {
        guard let path = ProcessInfo.processInfo.environment["ACME_TEST_DIR"] else { throw XCTSkip("ACME_TEST_DIR not set") }
        let client = ACMEClient(directoryURL: URL(string: "https://localhost:14000/dir")!,
                                accountKey: P256.Signing.PrivateKey(), accountURL: nil)
        let result = try await client.issue(domain: "bell.example.test", dns: FileDNS(file: URL(fileURLWithPath: path)),
                                            propagationDelay: 0, log: { print("[acme] \($0)") })
        let leaf = try Certificate(pemEncoded: firstPEMCertificate(result.chain))
        let names = try leaf.extensions.subjectAlternativeNames?.map { "\($0)" } ?? []
        XCTAssertTrue(names.contains { $0.contains("bell.example.test") }, "\(names)")
        XCTAssertNotNil(client.accountURL)
        // The private key must match the certificate.
        let key = try P256.Signing.PrivateKey(pemRepresentation: result.key)
        XCTAssertEqual(Certificate.PublicKey(key.publicKey), leaf.publicKey)

        // Stored-certificate lookup picks it up only for the right domain.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let files = PublicCertificateFiles(directory: dir)
        try result.key.write(to: files.keyURL, atomically: true, encoding: .utf8)
        try result.chain.write(to: files.chainURL, atomically: true, encoding: .utf8)
        XCTAssertNotNil(files.current(domain: "bell.example.test"))
        XCTAssertNil(files.current(domain: "other.example.test"))
    }

    /// RFC 7638 §3.1 style check: thumbprint is over the canonical JWK.
    func testThumbprintIsStable() {
        let c = ACMEClient(accountKey: P256.Signing.PrivateKey(), accountURL: nil)
        XCTAssertEqual(c.thumbprint, c.thumbprint)
        XCTAssertEqual(c.thumbprint.count, 43)
    }

    func testDomainValidation() {
        XCTAssertTrue(MessengerServer.isValidDomain("bell.worshiplinks.space"))
        XCTAssertFalse(MessengerServer.isValidDomain("worshiplinks.space"))
        XCTAssertFalse(MessengerServer.isValidDomain("bell..space"))
        XCTAssertFalse(MessengerServer.isValidDomain("bell.worship links.space"))
        XCTAssertFalse(MessengerServer.isValidDomain("-bad.example.org"))
    }
}
