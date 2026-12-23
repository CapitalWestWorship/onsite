import Foundation
import Crypto

enum Security {
    static let iterations = 210_000  // OWASP 2023+ guidance for PBKDF2-HMAC-SHA256 is 600k; balanced against join speed

    /// PBKDF2-HMAC-SHA256, stored as "pbkdf2$<iterations>$<salt b64>$<hash b64>".
    static func hashPassword(_ password: String) -> String {
        let salt = randomBytes(16)
        let hash = pbkdf2(Array(password.utf8), salt: salt, iterations: iterations)
        return "pbkdf2$\(iterations)$\(Data(salt).base64EncodedString())$\(Data(hash).base64EncodedString())"
    }

    static func verifyPassword(_ password: String, stored: String) -> Bool {
        let parts = stored.split(separator: "$").map(String.init)
        guard parts.count == 4, parts[0] == "pbkdf2",
              let iters = Int(parts[1]),
              let salt = Data(base64Encoded: parts[2]),
              let expected = Data(base64Encoded: parts[3]) else { return false }
        let actual = pbkdf2(Array(password.utf8), salt: Array(salt), iterations: iters)
        return constantTimeEqual(Array(expected), actual)
    }

    static func pbkdf2(_ password: [UInt8], salt: [UInt8], iterations: Int) -> [UInt8] {
        let key = SymmetricKey(data: password)
        var u = Array(HMAC<SHA256>.authenticationCode(for: salt + [0, 0, 0, 1], using: key))
        var t = u
        if iterations > 1 {
            for _ in 1..<iterations {
                u = Array(HMAC<SHA256>.authenticationCode(for: u, using: key))
                for i in 0..<t.count { t[i] ^= u[i] }
            }
        }
        return t
    }

    static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }

    static func randomBytes(_ count: Int) -> [UInt8] {
        var g = SystemRandomNumberGenerator()
        return (0..<count).map { _ in UInt8.random(in: 0...255, using: &g) }
    }

    static func newID() -> String { base64URL(randomBytes(9)) }
    static func newToken() -> String { base64URL(randomBytes(32)) }

    static func sha256Hex(_ s: String) -> String {
        SHA256.hash(data: Array(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func base64URL<D: DataProtocol>(_ bytes: D) -> String {
        Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Limits wrong channel-password attempts per client address.
actor AttemptLimiter {
    private var failures: [String: [Date]] = [:]
    private let maxFailures: Int
    private let window: TimeInterval

    init(maxFailures: Int = 8, window: TimeInterval = 600) {
        self.maxFailures = maxFailures
        self.window = window
    }

    func isBlocked(_ key: String) -> Bool {
        prune(key)
        return (failures[key]?.count ?? 0) >= maxFailures
    }

    func recordFailure(_ key: String) {
        prune(key)
        failures[key, default: []].append(Date())
    }

    func reset(_ key: String) { failures[key] = nil }

    private func prune(_ key: String) {
        let cutoff = Date().addingTimeInterval(-window)
        failures[key] = failures[key]?.filter { $0 > cutoff }
        if failures[key]?.isEmpty == true { failures[key] = nil }
    }
}
