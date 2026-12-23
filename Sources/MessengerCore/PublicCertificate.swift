import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Crypto
import X509
import SwiftASN1

// A publicly trusted certificate from Let's Encrypt, so phones need no setup.
//
// The Mac gets a name like bell.example.org. A DNS "A" record points that
// name at the Mac's private LAN address, so it only works on the church
// network. Let's Encrypt checks domain ownership with a temporary DNS TXT
// record (the ACME "dns-01" challenge, RFC 8555), so nothing on the Mac is
// ever exposed to the internet.

// MARK: - DNS provider

public protocol DNSProvider: Sendable {
    /// Creates a TXT record and returns its ID.
    func createTXT(name: String, value: String) async throws -> String
    func deleteRecord(id: String, name: String) async
    /// Creates or updates the A record for `name`.
    func setA(name: String, ipv4: String) async throws
}

/// Cloudflare DNS, using an API token limited to "Edit zone DNS" on one zone.
public struct CloudflareDNS: DNSProvider {
    let token: String
    let session: URLSession
    let base = URL(string: "https://api.cloudflare.com/client/v4")!
    /// Comment on the DNS records this app creates, so it only ever changes its own.
    // Kept as-is after the rename: existing Cloudflare records carry this exact text.
    static let marker = "Bell Messenger (local network address)"

    public init(token: String) {
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        session = makeSession()
    }

    private func api(_ method: String, _ path: String, query: [URLQueryItem] = [], body: [String: Any]? = nil) async throws -> Any? {
        var comps = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { comps.queryItems = query }
        var req = URLRequest(url: comps.url!)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, _) = try await session.data(for: req)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CertificateError.dns("Cloudflare sent an unexpected answer.")
        }
        guard json["success"] as? Bool == true else {
            let errors = (json["errors"] as? [[String: Any]])?.compactMap { $0["message"] as? String } ?? []
            throw CertificateError.dns("Cloudflare: " + (errors.isEmpty ? "request failed" : errors.joined(separator: "; ")))
        }
        return json["result"]
    }

    /// Finds the zone that contains `name` (e.g. example.org for bell.example.org).
    private func zone(for name: String) async throws -> [String: Any] {
        let labels = name.lowercased().split(separator: ".").map(String.init)
        for i in 0..<max(labels.count - 1, 0) {
            let candidate = labels[i...].joined(separator: ".")
            let result = try await api("GET", "zones", query: [URLQueryItem(name: "name", value: candidate)])
            if let zones = result as? [[String: Any]], let z = zones.first, z["id"] is String { return z }
        }
        throw CertificateError.dns("Cloudflare doesn't manage a domain for \(name), or the token can't see it.")
    }

    private func zoneID(for name: String) async throws -> String {
        try await zone(for: name)["id"] as! String
    }

    /// Checks, without changing anything, that this token can manage `name`.
    /// Returns a short description of what was found.
    public func preflight(name: String) async throws -> String {
        let z: [String: Any]
        do {
            z = try await zone(for: name)
        } catch CertificateError.dns(let message) where message.hasPrefix("Cloudflare:") {
            throw CertificateError.dns("Cloudflare didn't accept the token. Check that you copied all of it. (\(message))")
        }
        let zoneName = z["name"] as? String ?? name
        if let status = z["status"] as? String, status != "active" {
            throw CertificateError.dns("Cloudflare is still waiting for \(zoneName) to switch over (status: \(status)). "
                + "Check that the nameservers at your registrar are the two Cloudflare gave you. It can take a few hours.")
        }
        let id = z["id"] as! String
        let records = try await api("GET", "zones/\(id)/dns_records", query: [URLQueryItem(name: "name", value: name)])
        for r in (records as? [[String: Any]]) ?? [] {
            let type = r["type"] as? String ?? ""
            if ["A", "AAAA", "CNAME"].contains(type), r["comment"] as? String != Self.marker {
                throw CertificateError.dns("\(name) is already used in Cloudflare (a \(type) record). Pick a different name for this Mac.")
            }
        }
        return "The token works, and \(zoneName) is active in Cloudflare."
    }

    public func createTXT(name: String, value: String) async throws -> String {
        let zone = try await zoneID(for: name)
        let result = try await api("POST", "zones/\(zone)/dns_records",
                                   body: ["type": "TXT", "name": name, "content": value, "ttl": 60])
        guard let id = (result as? [String: Any])?["id"] as? String else { throw CertificateError.dns("Cloudflare didn't return a record ID.") }
        return id
    }

    public func deleteRecord(id: String, name: String) async {
        guard let zone = try? await zoneID(for: name) else { return }
        _ = try? await api("DELETE", "zones/\(zone)/dns_records/\(id)")
    }

    public func setA(name: String, ipv4: String) async throws {
        let zone = try await zoneID(for: name)
        let existing = try await api("GET", "zones/\(zone)/dns_records",
                                     query: [URLQueryItem(name: "type", value: "A"), URLQueryItem(name: "name", value: name)])
        if let record = (existing as? [[String: Any]])?.first, let id = record["id"] as? String {
            // Never take over a record someone else made (e.g. an existing website).
            guard record["comment"] as? String == Self.marker else {
                throw CertificateError.dns("\(name) already exists in Cloudflare and wasn't made by OnSite. Pick a new name, like bell.yourdomain.org.")
            }
            if record["content"] as? String == ipv4 { return }
            _ = try await api("PATCH", "zones/\(zone)/dns_records/\(id)", body: ["content": ipv4, "proxied": false])
        } else {
            _ = try await api("POST", "zones/\(zone)/dns_records",
                              body: ["type": "A", "name": name, "content": ipv4, "ttl": 300, "proxied": false,
                                     "comment": Self.marker])
        }
    }
}

public enum CertificateError: Error, LocalizedError {
    case acme(String)
    case dns(String)
    public var errorDescription: String? {
        switch self {
        case .acme(let s): return "Let's Encrypt: \(s)"
        case .dns(let s): return s
        }
    }
}

func makeSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 30
    config.httpCookieStorage = nil
    config.urlCache = nil
    return URLSession(configuration: config)
}

// MARK: - ACME client (RFC 8555)

final class ACMEClient: @unchecked Sendable {
    static let letsEncrypt = URL(string: "https://acme-v02.api.letsencrypt.org/directory")!

    private let directoryURL: URL
    private let accountKey: P256.Signing.PrivateKey
    private let session: URLSession
    private var directory: [String: Any] = [:]
    private var nonce: String?
    private(set) var accountURL: String?

    init(directoryURL: URL = ACMEClient.letsEncrypt, accountKey: P256.Signing.PrivateKey,
         accountURL: String?, session: URLSession = makeSession()) {
        self.directoryURL = directoryURL
        self.accountKey = accountKey
        self.accountURL = accountURL
        self.session = session
    }

    struct Reply {
        var status: Int
        var headers: [String: String]
        var body: Data
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
    }

    private func send(_ req: URLRequest) async throws -> Reply {
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw CertificateError.acme("no response") }
        var headers: [String: String] = [:]
        for (k, v) in http.allHeaderFields { headers[String(describing: k).lowercased()] = String(describing: v) }
        if let n = headers["replay-nonce"] { nonce = n }
        return Reply(status: http.statusCode, headers: headers, body: data)
    }

    private func url(_ key: String) throws -> URL {
        guard let s = directory[key] as? String, let u = URL(string: s) else { throw CertificateError.acme("directory has no \(key)") }
        return u
    }

    private func loadDirectory() async throws {
        guard directory.isEmpty else { return }
        let r = try await send(URLRequest(url: directoryURL))
        guard r.status == 200 else { throw CertificateError.acme("couldn't load the directory (HTTP \(r.status))") }
        directory = r.json
    }

    private func freshNonce() async throws -> String {
        if let n = nonce { nonce = nil; return n }
        var req = URLRequest(url: try url("newNonce"))
        req.httpMethod = "HEAD"
        _ = try await send(req)
        guard let n = nonce else { throw CertificateError.acme("no nonce") }
        nonce = nil
        return n
    }

    var jwk: [String: String] {
        let raw = accountKey.publicKey.x963Representation   // 0x04 || X || Y
        return ["crv": "P-256", "kty": "EC",
                "x": Security.base64URL(raw.dropFirst().prefix(32)),
                "y": Security.base64URL(raw.suffix(32))]
    }

    /// RFC 7638 JWK thumbprint (members in lexicographic order, no whitespace).
    var thumbprint: String {
        let j = jwk
        let canonical = #"{"crv":"P-256","kty":"EC","x":"\#(j["x"]!)","y":"\#(j["y"]!)"}"#
        return Security.base64URL(Data(SHA256.hash(data: Array(canonical.utf8))))
    }

    /// Signed POST. `payload == nil` means POST-as-GET.
    @discardableResult
    func post(_ target: URL, _ payload: [String: Any]?, accept: String? = nil, useJWK: Bool = false) async throws -> Reply {
        for attempt in 0..<3 {
            var protected: [String: Any] = ["alg": "ES256", "nonce": try await freshNonce(), "url": target.absoluteString]
            if useJWK || accountURL == nil { protected["jwk"] = jwk } else { protected["kid"] = accountURL! }
            let p64 = Security.base64URL(try JSONSerialization.data(withJSONObject: protected, options: [.sortedKeys]))
            let b64 = try payload.map { Security.base64URL(try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys])) } ?? ""
            let sig = try accountKey.signature(for: Array("\(p64).\(b64)".utf8))
            let jws = ["protected": p64, "payload": b64, "signature": Security.base64URL(sig.rawRepresentation)]
            var req = URLRequest(url: target)
            req.httpMethod = "POST"
            req.setValue("application/jose+json", forHTTPHeaderField: "Content-Type")
            if let accept { req.setValue(accept, forHTTPHeaderField: "Accept") }
            req.httpBody = try JSONSerialization.data(withJSONObject: jws)
            let r = try await send(req)
            if r.status == 400, (r.json["type"] as? String)?.hasSuffix(":badNonce") == true, attempt < 2 { continue }
            if r.status >= 400 {
                let detail = r.json["detail"] as? String ?? "HTTP \(r.status)"
                throw CertificateError.acme(detail)
            }
            return r
        }
        throw CertificateError.acme("server kept rejecting requests")
    }

    func ensureAccount() async throws {
        try await loadDirectory()
        guard accountURL == nil else { return }
        let r = try await post(try url("newAccount"), ["termsOfServiceAgreed": true], useJWK: true)
        guard let loc = r.headers["location"] else { throw CertificateError.acme("no account URL") }
        accountURL = loc
    }

    /// Runs the whole dns-01 flow and returns (private key PEM, certificate chain PEM).
    func issue(domain: String, dns: DNSProvider, propagationDelay: UInt64 = 20,
               log: @Sendable (String) -> Void = { _ in }) async throws -> (key: String, chain: String) {
        try await ensureAccount()
        log("Requesting a certificate for \(domain)…")
        let orderReply = try await post(try url("newOrder"), ["identifiers": [["type": "dns", "value": domain]]])
        guard let orderURLString = orderReply.headers["location"], let orderURL = URL(string: orderURLString) else {
            throw CertificateError.acme("no order URL")
        }
        var order = orderReply.json

        for authzString in order["authorizations"] as? [String] ?? [] {
            guard let authzURL = URL(string: authzString) else { continue }
            let authz = try await post(authzURL, nil).json
            if authz["status"] as? String == "valid" { continue }
            guard let challenge = (authz["challenges"] as? [[String: Any]])?.first(where: { $0["type"] as? String == "dns-01" }),
                  let token = challenge["token"] as? String,
                  let challengeURL = (challenge["url"] as? String).flatMap(URL.init(string:)) else {
                throw CertificateError.acme("no dns-01 challenge offered")
            }
            let txtName = "_acme-challenge.\(domain)"
            let txtValue = Security.base64URL(Data(SHA256.hash(data: Array("\(token).\(thumbprint)".utf8))))
            log("Adding the verification record in DNS…")
            let recordID = try await dns.createTXT(name: txtName, value: txtValue)
            do {
                try await Task.sleep(nanoseconds: propagationDelay * 1_000_000_000)
                log("Asking Let's Encrypt to check it…")
                try await post(challengeURL, [:])
                try await poll(authzURL, until: "valid", failOn: "invalid")
            } catch {
                await dns.deleteRecord(id: recordID, name: txtName)
                throw error
            }
            await dns.deleteRecord(id: recordID, name: txtName)
        }

        log("Creating the certificate…")
        let key = P256.Signing.PrivateKey()
        let csr = try CertificateSigningRequest(
            version: .v1,
            subject: try DistinguishedName { CommonName(domain) },
            privateKey: Certificate.PrivateKey(key),
            attributes: CertificateSigningRequest.Attributes([
                try .init(ExtensionRequest(extensions: try Certificate.Extensions {
                    SubjectAlternativeNames([.dnsName(domain)])
                }))
            ]),
            signatureAlgorithm: .ecdsaWithSHA256
        )
        var ser = DER.Serializer()
        try ser.serialize(csr)
        guard let finalize = (order["finalize"] as? String).flatMap(URL.init(string:)) else { throw CertificateError.acme("no finalize URL") }
        try await post(finalize, ["csr": Security.base64URL(ser.serializedBytes)])
        order = try await poll(orderURL, until: "valid", failOn: "invalid")
        guard let certURL = (order["certificate"] as? String).flatMap(URL.init(string:)) else { throw CertificateError.acme("no certificate URL") }
        let chain = try await post(certURL, nil, accept: "application/pem-certificate-chain").body
        guard let chainPEM = String(data: chain, encoding: .utf8), chainPEM.contains("BEGIN CERTIFICATE") else {
            throw CertificateError.acme("certificate download failed")
        }
        log("Certificate issued.")
        return (key.pemRepresentation, chainPEM)
    }

    @discardableResult
    private func poll(_ target: URL, until good: String, failOn bad: String) async throws -> [String: Any] {
        for _ in 0..<40 {
            let j = try await post(target, nil).json
            let status = j["status"] as? String
            if status == good { return j }
            if status == bad {
                let detail = ((j["challenges"] as? [[String: Any]])?.compactMap { ($0["error"] as? [String: Any])?["detail"] as? String }.first)
                    ?? (j["error"] as? [String: Any])?["detail"] as? String ?? "validation failed"
                throw CertificateError.acme(detail)
            }
            try await Task.sleep(nanoseconds: 3_000_000_000)
        }
        throw CertificateError.acme("timed out waiting for Let's Encrypt")
    }
}

// MARK: - Stored certificate

public struct PublicCertificateFiles {
    let directory: URL
    var keyURL: URL { directory.appendingPathComponent("key.pem") }
    var chainURL: URL { directory.appendingPathComponent("chain.pem") }
    var accountKeyURL: URL { directory.appendingPathComponent("account-key.pem") }
    var accountURLFile: URL { directory.appendingPathComponent("account-url.txt") }

    /// The stored certificate, if it is for `domain`.
    func current(domain: String) -> (chain: String, key: String, expires: Date)? {
        guard let chain = try? String(contentsOf: chainURL, encoding: .utf8),
              let key = try? String(contentsOf: keyURL, encoding: .utf8),
              let leaf = try? Certificate(pemEncoded: firstPEMCertificate(chain)) else { return nil }
        let names = (try? leaf.extensions.subjectAlternativeNames)??.compactMap { name -> String? in
            if case .dnsName(let n) = name { return n.lowercased() }
            return nil
        } ?? []
        guard names.contains(domain.lowercased()), leaf.notValidAfter > Date(),
              let privateKey = try? P256.Signing.PrivateKey(pemRepresentation: key),
              Certificate.PublicKey(privateKey.publicKey) == leaf.publicKey else { return nil }
        return (chain, key, leaf.notValidAfter)
    }
}

/// The first certificate in a PEM chain (the server's own certificate).
func firstPEMCertificate(_ chain: String) -> String {
    let end = "-----END CERTIFICATE-----"
    guard let start = chain.range(of: "-----BEGIN CERTIFICATE-----"),
          let stop = chain.range(of: end, range: start.upperBound..<chain.endIndex) else { return chain }
    return String(chain[start.lowerBound..<stop.upperBound])
}
