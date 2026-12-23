import Foundation
import Hummingbird
import HummingbirdTLS
import NIOCore
import NIOSSL
import ServiceLifecycle
import Logging
import Crypto

/// Request context that remembers the client's address (for rate limiting).
public struct AppContext: RequestContext, RemoteAddressRequestContext {
    public var coreContext: CoreRequestContextStorage
    public let remoteAddress: SocketAddress?

    public init(source: ApplicationRequestContextSource) {
        coreContext = .init(source: source)
        remoteAddress = source.channel.remoteAddress
    }

    public var maxUploadSize: Int { 64 * 1024 }
}

/// The messaging server: an HTTPS server for the phone app and API, plus a
/// plain-HTTP setup page that hands out the local certificate.
public final class MessengerServer: @unchecked Sendable {
    public let store: MessengerStore
    public let dataDirectory: URL
    public let webRoot: URL
    let hub = LiveHub()
    let limiter = AttemptLimiter()
    private let lock = NSLock()
    private var _push: PushService?
    private var _certificates: LocalCertificates?

    private func setRunning(push: PushService?, certificates: LocalCertificates) {
        lock.lock(); _push = push; _certificates = certificates; lock.unlock()
    }

    var push: PushService? { lock.lock(); defer { lock.unlock() }; return _push }
    public var certificates: LocalCertificates? { lock.lock(); defer { lock.unlock() }; return _certificates }

    public init(dataDirectory: URL, webRoot: URL) throws {
        self.dataDirectory = dataDirectory
        self.webRoot = webRoot
        store = try MessengerStore(directory: dataDirectory)
    }

    // MARK: - Addresses shown to the admin

    public struct Addresses: Sendable {
        public var appURL: String
        public var setupURL: String
        public var alternateAppURLs: [String]
    }

    public func addresses(settings: Settings) -> Addresses {
        if let domain = settings.publicDomain, publicFiles.current(domain: domain) != nil {
            // Trusted certificate: phones open the app directly, no setup page needed.
            let app = "https://\(domain)" + (settings.httpsPort == 443 ? "" : ":\(settings.httpsPort)")
            return Addresses(appURL: app, setupURL: app, alternateAppURLs: [])
        }
        let ips = currentIPv4Addresses().filter(isPrivateIPv4)
        let host = ips.first ?? currentHostNames().last ?? "localhost"
        let app = "https://\(host):\(settings.httpsPort)"
        let alternates = (Array(ips.dropFirst()) + currentHostNames().filter { $0 != "localhost" })
            .map { "https://\($0):\(settings.httpsPort)" }
        return Addresses(appURL: app, setupURL: "http://\(host):\(settings.setupPort)", alternateAppURLs: alternates)
    }

    /// Development only (headless server's --test-push-host flag): also allow push
    /// endpoints on this host so delivery can be tested against a local stand-in.
    public static func allowTestPushHost(_ host: String) { PushService.testEndpointHost = host }

    /// The link (and QR code) that adds someone to a channel without typing its password.
    public func inviteURL(for channel: Channel, settings: Settings) -> String? {
        guard let code = channel.inviteCode else { return nil }
        return addresses(settings: settings).appURL + "/?join=" + code
    }

    // MARK: - Running

    /// Runs both servers until the surrounding task is cancelled.
    public func run(shutdownOnSignals: Bool = false, onReady: (@Sendable () -> Void)? = nil) async throws {
        let settings = await store.settings
        let certs = try LocalCertificates.load(
            directory: dataDirectory.appendingPathComponent("certificates"),
            organizationName: settings.organizationName
        )
        let vapidKey = await store.vapidPrivateKey(orCreate: { PushService.newPrivateKey() })
        let push = try PushService(privateKeyBase64URL: vapidKey, contactEmail: settings.contactEmail)
        setRunning(push: push, certificates: certs)
        defer { setRunning(push: nil, certificates: certs) }

        var logger = Logger(label: "messenger")
        logger.logLevel = .info

        // Use the Let's Encrypt certificate when one is set up; otherwise the local one.
        var chainPEM = certs.serverChainPEM
        var keyPEM = certs.serverKeyPEM
        if let domain = settings.publicDomain, let pub = publicFiles.current(domain: domain) {
            chainPEM = pub.chain
            keyPEM = pub.key
        }
        let tls = try TLSConfiguration.makeServerConfiguration(
            certificateChain: NIOSSLCertificate.fromPEMBytes(Array(chainPEM.utf8)).map { .certificate($0) },
            privateKey: .privateKey(NIOSSLPrivateKey(bytes: Array(keyPEM.utf8), format: .pem))
        )

        let httpsApp = Application(
            router: buildAppRouter(),
            server: try .tls(tlsConfiguration: tls),
            configuration: .init(address: .hostname("0.0.0.0", port: settings.httpsPort), serverName: nil),
            onServerRunning: { _ in onReady?() },
            logger: logger
        )
        let setupApp = Application(
            router: buildSetupRouter(certs: certs),
            configuration: .init(address: .hostname("0.0.0.0", port: settings.setupPort), serverName: nil),
            logger: logger
        )
        let group = ServiceGroup(
            services: [httpsApp, setupApp],
            gracefulShutdownSignals: shutdownOnSignals ? [.sigterm, .sigint] : [],
            logger: logger
        )
        defer { Task { await self.hub.closeAll() } }
        // Send scheduled messages when they're due. Anything that came due while the
        // server was off goes out as soon as it starts.
        // Also delete old messages once an hour.
        let scheduler = Task { [weak self] in
            var lastCleanup = Date.distantPast
            while !Task.isCancelled {
                await self?.sendDueScheduled()
                if Date().timeIntervalSince(lastCleanup) > 3600 {
                    lastCleanup = Date()
                    await self?.store.pruneOldMessages()
                }
                try? await Task.sleep(nanoseconds: 15_000_000_000)
            }
        }
        defer { scheduler.cancel() }
        try await withTaskCancellationHandler {
            try await group.run()
        } onCancel: {
            Task { await group.triggerGracefulShutdown() }
        }
    }

    // MARK: - Trusted (Let's Encrypt) certificate

    var publicFiles: PublicCertificateFiles {
        PublicCertificateFiles(directory: dataDirectory.appendingPathComponent("certificates/public", isDirectory: true))
    }
    private var tokenURL: URL { dataDirectory.appendingPathComponent("cloudflare-token") }

    /// Saves the Cloudflare API token (owner-only file). Pass "" to remove it.
    public func setCloudflareToken(_ token: String) throws {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { try? FileManager.default.removeItem(at: tokenURL); return }
        try writeOwnerOnly(t, to: tokenURL)
    }

    public var hasCloudflareToken: Bool { FileManager.default.fileExists(atPath: tokenURL.path) }

    /// Checks a Cloudflare token can manage `domain` without changing anything.
    /// Pass an empty token to check the saved one.
    public func checkCloudflare(token: String, domain: String) async throws -> String {
        var t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { t = (try? String(contentsOf: tokenURL, encoding: .utf8)) ?? "" }
        guard !t.isEmpty else { throw CertificateError.dns("Paste the token from Cloudflare first.") }
        let d = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Self.isValidDomain(d) else { throw CertificateError.dns("\(d) isn't a valid name. Use something like bell.yourdomain.org.") }
        return try await CloudflareDNS(token: t).preflight(name: d)
    }

    /// Expiry of the stored certificate for the configured domain, if any.
    public func publicCertificateExpiry() async -> Date? {
        guard let domain = await store.settings.publicDomain else { return nil }
        return publicFiles.current(domain: domain)?.expires
    }

    public static func isValidDomain(_ d: String) -> Bool {
        let labels = d.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 3, d.count <= 253, labels.last?.allSatisfy({ $0.isLetter }) == true else { return false }
        return labels.allSatisfy { l in
            !l.isEmpty && l.count <= 63 && !l.hasPrefix("-") && !l.hasSuffix("-")
                && l.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }

    /// Points the domain at this Mac's LAN address and gets or renews the certificate
    /// when needed. Returns true when a new certificate was installed (restart to use it).
    @discardableResult
    public func refreshPublicCertificate(force: Bool = false, log: @escaping @Sendable (String) -> Void = { _ in }) async throws -> Bool {
        guard let domain = await store.settings.publicDomain else { return false }
        guard Self.isValidDomain(domain) else {
            throw CertificateError.dns("\(domain) isn't a valid name. Use something like bell.yourdomain.org.")
        }
        let existing = publicFiles.current(domain: domain)
        guard let token = try? String(contentsOf: tokenURL, encoding: .utf8), !token.isEmpty else {
            // Without a token we can't update DNS or renew, but a good certificate keeps working.
            if !force, let existing, existing.expires.timeIntervalSinceNow > 30 * 86_400 { return false }
            throw CertificateError.dns("Add your Cloudflare API token in Settings.")
        }
        let dns = CloudflareDNS(token: token)

        // Keep the name pointing at this Mac's current private address.
        guard let ip = currentIPv4Addresses().first(where: { isPrivateIPv4($0) && !$0.hasPrefix("127.") }) else {
            throw CertificateError.dns("This Mac has no local network address. Is it connected to the network?")
        }
        try await dns.setA(name: domain, ipv4: ip)

        if !force, let existing, existing.expires.timeIntervalSinceNow > 30 * 86_400 {
            return false
        }

        let files = publicFiles
        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: files.directory.path)
        let accountKey: P256.Signing.PrivateKey
        if let pem = try? String(contentsOf: files.accountKeyURL, encoding: .utf8) {
            accountKey = try P256.Signing.PrivateKey(pemRepresentation: pem)
        } else {
            accountKey = P256.Signing.PrivateKey()
            try writeOwnerOnly(accountKey.pemRepresentation, to: files.accountKeyURL)
            try? FileManager.default.removeItem(at: files.accountURLFile)   // belongs to the old key
        }
        let acme = ACMEClient(accountKey: accountKey,
                              accountURL: try? String(contentsOf: files.accountURLFile, encoding: .utf8))
        let result = try await acme.issue(domain: domain, dns: dns, log: log)
        if let url = acme.accountURL { try? url.write(to: files.accountURLFile, atomically: true, encoding: .utf8) }
        // Chain first, then key: current() checks they match, so a half-finished write is ignored.
        try result.chain.write(to: files.chainURL, atomically: true, encoding: .utf8)
        try writeOwnerOnly(result.key, to: files.keyURL)
        return true
    }

    /// Writes a secret so it is never readable by others, even briefly: a new 0600 temp file, then rename.
    private func writeOwnerOnly(_ s: String, to url: URL) throws {
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: tmp.path, contents: Data(s.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw CertificateError.acme("couldn't write \(url.lastPathComponent)")
        }
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: url)
        }
    }

    // MARK: - Messaging (used by both the API and the Mac app)

    /// Posts a message from the church office (the Mac app).
    func sendDueScheduled() async {
        for s in await store.takeDueScheduled() {
            do { try await postAsAdmin(channelID: s.channelID, text: s.text) }
            catch { print("[schedule] couldn't send a scheduled message: \(error.localizedDescription)") }
        }
    }

    /// Deletes all of a channel's messages, here and on phones that have the app open.
    public func clearChannel(_ channelID: String) async {
        await store.clearMessages(channelID: channelID)
        let ids = await store.members(inChannel: channelID).map(\.id)
        await hub.send(event: "cleared", json: Self.jsonString(["channelID": channelID]), toMembers: Set(ids))
    }

    /// Deletes one message, here and on phones that have the app open.
    public func deleteMessage(channelID: String, messageID: String) async {
        await store.deleteMessage(channelID: channelID, messageID: messageID)
        let ids = await store.members(inChannel: channelID).map(\.id)
        await hub.send(event: "deleted", json: Self.jsonString(["channelID": channelID, "id": messageID]),
                       toMembers: Set(ids))
    }

    static func jsonString(_ dict: [String: String]) -> String {
        (try? String(data: JSONEncoder().encode(dict), encoding: .utf8)) ?? "{}"
    }

    /// Sends a scheduled message right away instead of waiting.
    public func sendScheduledNow(id: String) async throws {
        guard let s = await store.takeScheduled(id: id) else { throw MessengerError.notFound }
        try await postAsAdmin(channelID: s.channelID, text: s.text)
    }

    public func postAsAdmin(channelID: String, text: String) async throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw MessengerError.badRequest("Message is empty.") }
        guard let channel = await store.channel(channelID) else { throw MessengerError.notFound }
        let name = await store.settings.adminDisplayName
        let msg = await store.addMessage(channelID: channelID, authorName: name, memberID: nil, fromAdmin: true, text: text)
        await deliver(msg, in: channel)
    }

    func deliver(_ msg: Message, in channel: Channel) async {
        let members = await store.members(inChannel: channel.id)
        if let json = try? String(data: Self.apiEncoder.encode(msg), encoding: .utf8) {
            await hub.send(event: "message", json: json, toMembers: Set(members.map(\.id)))
        }
        guard let push else { return }
        let body = msg.text.count > 180 ? String(msg.text.prefix(177)) + "…" : msg.text
        let payload = PushService.Payload(
            title: channel.name,
            body: "\(msg.authorName): \(body)",
            channelId: channel.id,
            messageId: msg.id,
            url: "/?c=\(channel.id)"
        )
        let targets = members.filter { $0.id != msg.memberID }.flatMap(\.subscriptions)
        // Send in the background so the sender isn't kept waiting.
        Task.detached { [store] in
            await withTaskGroup(of: (String, PushService.Outcome).self) { group in
                for sub in targets {
                    group.addTask { (sub.endpoint, await push.send(payload, to: sub)) }
                }
                for await (endpoint, outcome) in group {
                    switch outcome {
                    case .gone: await store.removeSubscription(endpoint: endpoint)
                    case .failed(let reason): print("[push] failed for a device: \(reason)")
                    case .delivered: break
                    }
                }
            }
        }
    }

    public func sendTestPush(to memberID: String) async -> String {
        guard let push else { return "Server is not running." }
        guard let m = await store.member(memberID) else { return "Unknown member." }
        if m.subscriptions.isEmpty { return "This person has not turned on notifications yet." }
        let org = await store.settings.organizationName
        let payload = PushService.Payload(title: org, body: "Test notification. Notifications are working!",
                                          channelId: "", messageId: Security.newID(), url: "/")
        var delivered = 0
        for sub in m.subscriptions {
            let r = await push.send(payload, to: sub)
            if r == .delivered { delivered += 1 }
            if r == .gone { await store.removeSubscription(endpoint: sub.endpoint) }
        }
        return "Delivered to \(delivered) of \(m.subscriptions.count) device(s)."
    }

    public var liveConnections: Int { get async { await hub.connectionCount } }

    /// People who have the app open on a phone right now.
    public var openMemberIDs: Set<String> { get async { await hub.openMemberIDs } }

    /// Called when a phone opens or closes the app.
    public func onConnectionsChanged(_ handler: @escaping @Sendable () -> Void) async {
        await hub.setOnConnectionsChanged(handler)
    }

    /// Tells these people's open apps to reload their channels and permissions.
    public func notifyChanged(memberIDs: Set<String>) async {
        await hub.send(event: "me", json: "{}", toMembers: memberIDs)
    }

    /// Same, for everyone in a channel.
    public func notifyChanged(channelID: String) async {
        let ids = await store.members(inChannel: channelID).map(\.id)
        await notifyChanged(memberIDs: Set(ids))
    }

    // MARK: - JSON helpers

    static let apiEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .millisecondsSince1970
        return e
    }()

    static func json<T: Encodable>(_ value: T, status: HTTPResponse.Status = .ok) -> Response {
        let data = (try? apiEncoder.encode(value)) ?? Data("{}".utf8)
        return Response(
            status: status,
            headers: [.contentType: "application/json; charset=utf-8", .cacheControl: "no-store"],
            body: .init(byteBuffer: ByteBuffer(bytes: data))
        )
    }

    static func errorResponse(_ error: Error) -> Response {
        struct Body: Encodable { let error: String }
        if let e = error as? MessengerError {
            let status: HTTPResponse.Status
            switch e {
            case .badRequest: status = .badRequest
            case .unauthorized: status = .unauthorized
            case .forbidden: status = .forbidden
            case .notFound: status = .notFound
            case .tooManyAttempts: status = .tooManyRequests
            }
            return json(Body(error: e.errorDescription ?? "Error"), status: status)
        }
        if let e = error as? HTTPError {
            return json(Body(error: e.body ?? "Error"), status: e.status)
        }
        if error is DecodingError {
            return json(Body(error: "Invalid request."), status: .badRequest)
        }
        return json(Body(error: "Something went wrong."), status: .internalServerError)
    }

    /// Wraps a handler so errors become JSON responses.
    static func handle(_ body: @escaping @Sendable (Request, AppContext) async throws -> Response)
        -> @Sendable (Request, AppContext) async throws -> Response {
        return { req, ctx in
            do { return try await body(req, ctx) } catch { return errorResponse(error) }
        }
    }

    func authenticate(_ req: Request) async throws -> Member {
        var token: String?
        if let auth = req.headers[.authorization], auth.hasPrefix("Bearer ") {
            token = String(auth.dropFirst(7))
        } else if req.uri.path == "/api/events" {
            // EventSource can't send headers, so only the live-updates stream takes it in the URL.
            token = req.uri.queryParameters.get("token")
        }
        guard let token, let m = await store.member(token: token) else { throw MessengerError.unauthorized }
        await store.touch(memberID: m.id)
        return m
    }

    static func clientKey(_ ctx: AppContext) -> String {
        ctx.remoteAddress?.ipAddress ?? "unknown"
    }
}
