import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Crypto

/// Web Push sender, written against the published standards so it can be read
/// and audited in one place:
///   RFC 8030 (HTTP Web Push), RFC 8291 (message encryption, aes128gcm),
///   RFC 8188 (encrypted content encoding), RFC 8292 (VAPID).
/// Each message is encrypted to the phone's own key, so Apple's and Google's
/// push services deliver it without being able to read it.
final class PushService: @unchecked Sendable {
    private let vapidKey: P256.Signing.PrivateKey
    private let subject: String
    private let session: URLSession
    private let lock = NSLock()
    private var jwtCache: [String: (token: String, expires: Date)] = [:]

    /// The VAPID public key (base64url, uncompressed point) the phones subscribe with.
    let publicKey: String

    init(privateKeyBase64URL: String, contactEmail: String) throws {
        guard let raw = Data(base64URLEncoded: privateKeyBase64URL) else { throw MessengerError.badRequest("Bad push key") }
        vapidKey = try P256.Signing.PrivateKey(rawRepresentation: raw)
        publicKey = Security.base64URL(vapidKey.publicKey.x963Representation)
        let email = contactEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        // The push services use this only to contact the sender if something is wrong.
        subject = email.contains("@") ? "mailto:\(email)" : "mailto:admin@example.com"
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.httpCookieStorage = nil
        config.urlCache = nil
        session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }

    /// Only the real browser push services are contacted. This stops a member from
    /// registering an arbitrary URL and making the Mac send requests to it.
    static let allowedPushHosts = ["push.apple.com", "fcm.googleapis.com", "push.services.mozilla.com",
                                   "notify.windows.com"]

    static func isAllowedEndpoint(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, let host = url.host?.lowercased() else { return false }
        return allowedPushHosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Only set by the headless test server (--test-push-host) to exercise delivery locally.
    nonisolated(unsafe) static var testEndpointHost: String?

    static func newPrivateKey() -> String {
        Security.base64URL(P256.Signing.PrivateKey().rawRepresentation)
    }

    struct Payload: Codable {
        var title: String
        var body: String
        var channelId: String
        var messageId: String
        var url: String
    }

    enum Outcome: Equatable { case delivered, gone, failed(String) }

    func send(_ payload: Payload, to sub: StoredSubscription) async -> Outcome {
        guard let endpoint = URL(string: sub.endpoint), let host = endpoint.host,
              Self.isAllowedEndpoint(endpoint) || Self.testEndpointHost == host else { return .gone }
        do {
            let body = try Self.encrypt(
                plaintext: Array(JSONEncoder().encode(payload)),
                userAgentPublicKey: sub.p256dh,
                authSecret: sub.auth
            )
            var req = URLRequest(url: endpoint)
            req.httpMethod = "POST"
            let audience = "https://\(host)" + (endpoint.port.map { ":\($0)" } ?? "")
            req.setValue("vapid t=\(try vapidToken(audience: audience)), k=\(publicKey)", forHTTPHeaderField: "Authorization")
            req.setValue("aes128gcm", forHTTPHeaderField: "Content-Encoding")
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            req.setValue("172800", forHTTPHeaderField: "TTL")   // keep for up to 2 days if the phone is offline
            req.setValue("high", forHTTPHeaderField: "Urgency")
            req.httpBody = Data(body)
            let (_, response) = try await session.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            switch status {
            case 200...299: return .delivered
            case 404, 410: return .gone          // phone unsubscribed or app removed
            default: return .failed("push service answered HTTP \(status)")
            }
        } catch let e as PushCryptoError {
            return e == .badSubscription ? .gone : .failed("\(e)")
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // MARK: - VAPID (RFC 8292)

    private func vapidToken(audience: String) throws -> String {
        lock.lock(); defer { lock.unlock() }
        if let cached = jwtCache[audience], cached.expires.timeIntervalSinceNow > 3600 { return cached.token }
        let expires = Date().addingTimeInterval(12 * 3600)
        let header = #"{"typ":"JWT","alg":"ES256"}"#
        let claims: [String: Any] = ["aud": audience, "exp": Int(expires.timeIntervalSince1970), "sub": subject]
        let claimsData = try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys])
        let signingInput = Security.base64URL(Array(header.utf8)) + "." + Security.base64URL(claimsData)
        let signature = try vapidKey.signature(for: Array(signingInput.utf8))
        let token = signingInput + "." + Security.base64URL(signature.rawRepresentation)
        jwtCache[audience] = (token, expires)
        return token
    }

    // MARK: - Encryption (RFC 8291 / RFC 8188)

    enum PushCryptoError: Error, Equatable { case badSubscription, tooLarge }

    /// Encrypts one push message. `serverKey` and `salt` are only passed in tests.
    static func encrypt(plaintext: [UInt8], userAgentPublicKey: String, authSecret: String,
                        serverKey: P256.KeyAgreement.PrivateKey = P256.KeyAgreement.PrivateKey(),
                        salt: [UInt8] = Security.randomBytes(16)) throws -> [UInt8] {
        guard let uaData = Data(base64URLEncoded: userAgentPublicKey),
              let auth = Data(base64URLEncoded: authSecret), auth.count == 16,
              let uaKey = try? P256.KeyAgreement.PublicKey(x963Representation: uaData)
        else { throw PushCryptoError.badSubscription }
        guard plaintext.count <= 3993 else { throw PushCryptoError.tooLarge }

        let uaPublic = Array(uaKey.x963Representation)          // 65 bytes
        let asPublic = Array(serverKey.publicKey.x963Representation) // 65 bytes
        let shared = try serverKey.sharedSecretFromKeyAgreement(with: uaKey)

        // IKM = HKDF(auth_secret, ecdh_secret, "WebPush: info" || 0x00 || ua_public || as_public, 32)
        let keyInfo = Array("WebPush: info".utf8) + [0] + uaPublic + asPublic
        let ikm = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: auth, sharedInfo: keyInfo, outputByteCount: 32)

        let cek = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt,
                                          info: Array("Content-Encoding: aes128gcm".utf8) + [0], outputByteCount: 16)
        let nonceKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt,
                                               info: Array("Content-Encoding: nonce".utf8) + [0], outputByteCount: 12)
        let nonce = try AES.GCM.Nonce(data: nonceKey.withUnsafeBytes { Array($0) })

        // Single record: plaintext followed by the 0x02 "last record" delimiter.
        let sealed = try AES.GCM.seal(plaintext + [2], using: cek, nonce: nonce)

        // Header: salt(16) || record size(4) || key id length(1) || key id (server public key)
        let recordSize: UInt32 = 4096
        var out = salt
        out += [UInt8(recordSize >> 24), UInt8((recordSize >> 16) & 0xff), UInt8((recordSize >> 8) & 0xff), UInt8(recordSize & 0xff)]
        out.append(UInt8(asPublic.count))
        out += asPublic
        out += Array(sealed.ciphertext) + Array(sealed.tag)
        return out
    }
}

/// Refuses HTTP redirects from push services.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

extension Data {
    init?(base64URLEncoded s: String) {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        self.init(base64Encoded: b)
    }
}
