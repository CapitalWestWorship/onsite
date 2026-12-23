import Foundation
import Crypto
import X509
import SwiftASN1
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// The local certificate authority that phones install once, plus the HTTPS
/// certificate for this Mac. The server certificate is re-issued automatically
/// whenever the Mac's name or network addresses change.
public struct LocalCertificates: Sendable {
    public let caPEM: String
    public let caDER: [UInt8]
    public let serverChainPEM: String
    public let serverKeyPEM: String
    public let fingerprint: String
    public let hostNames: [String]
    public let ipAddresses: [String]

    public static func load(directory: URL, organizationName: String) throws -> LocalCertificates {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let caCertURL = directory.appendingPathComponent("ca.pem")
        let caKeyURL = directory.appendingPathComponent("ca-key.pem")
        let srvCertURL = directory.appendingPathComponent("server.pem")
        let srvKeyURL = directory.appendingPathComponent("server-key.pem")
        let metaURL = directory.appendingPathComponent("server-names.json")

        // 1. Certificate authority (10 years). Never changes once phones trust it.
        let caKey: P256.Signing.PrivateKey
        let caCert: Certificate
        if fm.fileExists(atPath: caCertURL.path), fm.fileExists(atPath: caKeyURL.path) {
            caKey = try P256.Signing.PrivateKey(pemRepresentation: String(contentsOf: caKeyURL, encoding: .utf8))
            caCert = try Certificate(pemEncoded: String(contentsOf: caCertURL, encoding: .utf8))
        } else {
            caKey = P256.Signing.PrivateKey()
            let name = try DistinguishedName {
                CommonName("\(organizationName) Messaging CA")
                OrganizationName(organizationName)
            }
            let caPublic = Certificate.PublicKey(caKey.publicKey)
            caCert = try Certificate(
                version: .v3,
                serialNumber: Certificate.SerialNumber(),
                publicKey: caPublic,
                notValidBefore: Date().addingTimeInterval(-86_400),
                notValidAfter: Date().addingTimeInterval(3650 * 86_400),
                issuer: name,
                subject: name,
                extensions: try Certificate.Extensions {
                    Critical(BasicConstraints.isCertificateAuthority(maxPathLength: 0))
                    Critical(KeyUsage(keyCertSign: true, cRLSign: true))
                    // Limit this CA to local names and private addresses, so even if its key
                    // were stolen it could not be used to impersonate real websites on phones.
                    Critical(NameConstraints(
                        permittedDNSDomains: ["local", "localhost"],
                        permittedIPRanges: privateIPv4Ranges
                    ))
                    SubjectKeyIdentifier(hash: caPublic)
                },
                issuerPrivateKey: Certificate.PrivateKey(caKey)
            )
            try write(caKey.pemRepresentation, to: caKeyURL, privateFile: true)
            try write(caCert.serializeAsPEM().pemString, to: caCertURL, privateFile: false)
        }

        // 2. Server certificate (820 days; Apple's limit is 825).
        let names = currentHostNames()
        // Only private LAN addresses are allowed by the CA's name constraints.
        let ips = currentIPv4Addresses().filter(isPrivateIPv4)
        let meta = (names + ["|"] + ips).joined(separator: ",")
        var reissue = true
        if fm.fileExists(atPath: srvCertURL.path), fm.fileExists(atPath: srvKeyURL.path),
           let oldMeta = try? String(contentsOf: metaURL, encoding: .utf8), oldMeta == meta,
           let existing = try? Certificate(pemEncoded: String(contentsOf: srvCertURL, encoding: .utf8)),
           existing.notValidAfter.timeIntervalSinceNow > 30 * 86_400 {
            reissue = false
        }
        if reissue {
            let key = P256.Signing.PrivateKey()
            let pub = Certificate.PublicKey(key.publicKey)
            var altNames: [GeneralName] = names.map { .dnsName($0) }
            for ip in ["127.0.0.1"] + ips {
                if let bytes = ipv4Bytes(ip) { altNames.append(.ipAddress(ASN1OctetString(contentBytes: bytes[...]))) }
            }
            let caSKI = try caCert.extensions.subjectKeyIdentifier?.keyIdentifier
            let cert = try Certificate(
                version: .v3,
                serialNumber: Certificate.SerialNumber(),
                publicKey: pub,
                notValidBefore: Date().addingTimeInterval(-86_400),
                notValidAfter: Date().addingTimeInterval(820 * 86_400),
                issuer: caCert.subject,
                subject: try DistinguishedName { CommonName(names.count > 1 ? names[1] : names[0]) },
                extensions: try Certificate.Extensions {
                    Critical(BasicConstraints.notCertificateAuthority)
                    Critical(KeyUsage(digitalSignature: true))
                    try ExtendedKeyUsage([.serverAuth])
                    SubjectAlternativeNames(altNames)
                    SubjectKeyIdentifier(hash: pub)
                    if let caSKI { AuthorityKeyIdentifier(keyIdentifier: caSKI) }
                },
                issuerPrivateKey: Certificate.PrivateKey(caKey)
            )
            try write(key.pemRepresentation, to: srvKeyURL, privateFile: true)
            try write(cert.serializeAsPEM().pemString, to: srvCertURL, privateFile: false)
            try write(meta, to: metaURL, privateFile: false)
        }

        var serializer = DER.Serializer()
        try serializer.serialize(caCert)
        let caDER = serializer.serializedBytes
        let caPEM = try caCert.serializeAsPEM().pemString
        let fingerprint = SHA256.hash(data: caDER).map { String(format: "%02X", $0) }.joined(separator: ":")

        return LocalCertificates(
            caPEM: caPEM,
            caDER: caDER,
            serverChainPEM: try String(contentsOf: srvCertURL, encoding: .utf8) + "\n" + caPEM,
            serverKeyPEM: try String(contentsOf: srvKeyURL, encoding: .utf8),
            fingerprint: fingerprint,
            hostNames: names,
            ipAddresses: ips
        )
    }

    private static func write(_ s: String, to url: URL, privateFile: Bool) throws {
        try s.write(to: url, atomically: true, encoding: .utf8)
        if privateFile { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
    }
}

// MARK: - Network helpers

public func currentHostNames() -> [String] {
    var buf = [CChar](repeating: 0, count: 256)
    gethostname(&buf, buf.count)
    var host = String(cString: buf)
    if host.lowercased().hasSuffix(".local") { host = String(host.dropLast(6)) }
    var names = ["localhost"]
    if !host.isEmpty, host != "localhost" { names.append("\(host).local") }
    return names
}

/// Non-loopback IPv4 addresses of this machine (Wi-Fi, Ethernet).
public func currentIPv4Addresses() -> [String] {
    var result: [String] = []
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
    defer { freeifaddrs(ifaddr) }
    var ptr: UnsafeMutablePointer<ifaddrs>? = first
    while let p = ptr {
        defer { ptr = p.pointee.ifa_next }
        guard let sa = p.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) || Int32(sa.pointee.sa_family) == AF_INET else { continue }
        let flags = Int32(p.pointee.ifa_flags)
        guard flags & Int32(IFF_UP) != 0, flags & Int32(IFF_LOOPBACK) == 0 else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let len = socklen_t(MemoryLayout<sockaddr_in>.size)
        if getnameinfo(sa, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
            let s = String(cString: host)
            if !s.hasPrefix("169.254."), !result.contains(s) { result.append(s) }
        }
    }
    return result.sorted { lhs, rhs in
        // Prefer typical home/church LAN ranges first.
        func rank(_ s: String) -> Int { s.hasPrefix("192.168.") ? 0 : s.hasPrefix("10.") ? 1 : s.hasPrefix("172.") ? 2 : 3 }
        return rank(lhs) == rank(rhs) ? lhs < rhs : rank(lhs) < rank(rhs)
    }
}

/// 10/8, 172.16/12, 192.168/16, 127/8 as address+mask pairs (RFC 5280 §4.2.1.10).
let privateIPv4Ranges: [ASN1OctetString] = [
    [10, 0, 0, 0, 255, 0, 0, 0],
    [172, 16, 0, 0, 255, 240, 0, 0],
    [192, 168, 0, 0, 255, 255, 0, 0],
    [127, 0, 0, 0, 255, 0, 0, 0],
].map { ASN1OctetString(contentBytes: $0[...]) }

public func isPrivateIPv4(_ s: String) -> Bool {
    guard let b = ipv4Bytes(s) else { return false }
    return b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168) || b[0] == 127
}

func ipv4Bytes(_ s: String) -> [UInt8]? {
    let parts = s.split(separator: ".").compactMap { UInt8($0) }
    return parts.count == 4 ? parts : nil
}
