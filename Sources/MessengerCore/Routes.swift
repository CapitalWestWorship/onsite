import Foundation
import Hummingbird
import NIOCore

// MARK: - API types

struct ChannelInfo: Codable {
    let id: String; let name: String; let announcementsOnly: Bool; let canPost: Bool; let canClear: Bool
    init(_ c: Channel, for m: Member) {
        id = c.id; name = c.name; announcementsOnly = c.announcementsOnly; canPost = m.canPost(in: c); canClear = m.isAdmin(of: c.id)
    }
}
struct MeResponse: Codable {
    let id: String
    let name: String
    let isAdmin: Bool
    let channels: [ChannelInfo]
    let pushDevices: Int
}
struct InfoResponse: Codable { let organizationName: String; let vapidPublicKey: String }
struct JoinRequest: Codable { let name: String; let password: String?; let invite: String?; let open: String? }
struct OpenChannel: Codable { let id: String; let name: String }
struct JoinResponse: Codable { let token: String?; let joinedChannel: ChannelInfo; let me: MeResponse }
struct MessagesResponse: Codable { let messages: [Message] }
struct PostRequest: Codable { let text: String }
struct RenameRequest: Codable { let name: String }
struct SubscribeRequest: Codable {
    struct Keys: Codable { let p256dh: String; let auth: String }
    let endpoint: String
    let keys: Keys
}
struct UnsubscribeRequest: Codable { let endpoint: String }
struct OK: Codable { var ok = true; var message: String? = nil }

extension MessengerServer {
    func meResponse(_ m: Member) async -> MeResponse {
        var channels: [ChannelInfo] = []
        for id in m.channelIDs {
            if let c = await store.channel(id) { channels.append(ChannelInfo(c, for: m)) }
        }
        channels.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return MeResponse(id: m.id, name: m.name, isAdmin: m.isAdmin, channels: channels, pushDevices: m.subscriptions.count)
    }

    func buildAppRouter() -> Router<AppContext> {
        let router = Router(context: AppContext.self)
        router.add(middleware: SecurityHeadersMiddleware())
        router.add(middleware: FileMiddleware(webRoot.appendingPathComponent("app").path, searchForIndexHtml: true))

        let api = router.group("api")

        api.get("info", use: Self.handle { [self] _, _ in
            let s = await store.settings
            return Self.json(InfoResponse(organizationName: s.organizationName, vapidPublicKey: push?.publicKey ?? ""))
        })

        // Channels anyone can join, listed on the join screen. Only their names are shown.
        api.get("open-channels", use: Self.handle { [self] _, _ in
            let open = await store.channels.filter(\.isOpen)
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                .map { OpenChannel(id: $0.id, name: $0.name) }
            return Self.json(open)
        })

        // Join a channel with its password. Also used to add more channels later.
        api.post("join", use: Self.handle { [self] req, ctx in
            let key = Self.clientKey(ctx)
            guard await !limiter.isBlocked(key) else { throw MessengerError.tooManyAttempts }
            let body = try await req.decode(as: JoinRequest.self, context: ctx)
            var existingToken: String?
            if let auth = req.headers[.authorization], auth.hasPrefix("Bearer ") { existingToken = String(auth.dropFirst(7)) }
            let name = body.name.trimmingCharacters(in: .whitespacesAndNewlines)
            var found: Channel?
            if let invite = body.invite, !invite.isEmpty {
                found = await store.channel(inviteCode: invite)
            } else if let openID = body.open, !openID.isEmpty {
                found = await store.channel(openID).flatMap { $0.isOpen ? $0 : nil }
            } else if let password = body.password, !password.isEmpty {
                found = await store.channels.first { Security.verifyPassword(password, stored: $0.passwordHash) }
            }
            guard let channel = found else {
                await limiter.recordFailure(key)
                throw MessengerError.forbidden(body.invite?.isEmpty == false
                    ? "This invite link isn't valid anymore. Ask for a new one."
                    : body.open?.isEmpty == false
                        ? "That channel isn't open anymore."
                        : "That password doesn't match any channel.")
            }
            let hasValidToken = await existingToken.asyncFlatMap { await self.store.member(token: $0) } != nil
            if name.isEmpty && !hasValidToken { throw MessengerError.badRequest("Please enter your name.") }
            if !name.isEmpty, await store.isReservedName(name) {
                throw MessengerError.badRequest("That name is reserved for the church office.")
            }
            await limiter.reset(key)
            let (member, token) = await store.join(channelID: channel.id, name: name, existingToken: existingToken)
            return Self.json(JoinResponse(
                token: token,
                joinedChannel: ChannelInfo(channel, for: member),
                me: await meResponse(member)
            ))
        })

        // Web app manifest. With ?join=CODE the Home Screen app starts with the invite,
        // because iPhone keeps Safari's storage separate from Home Screen apps.
        api.get("manifest", use: Self.handle { [self] req, _ in
            let s = await store.settings
            var start = "/"
            if let code = req.uri.queryParameters.get("join"), code.count <= 64,
               code.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) {
                start = "/?join=\(code)"
            }
            let manifest: [String: Any] = [
                "name": s.organizationName, "short_name": "OnSite", "start_url": start, "scope": "/",
                "display": "standalone", "background_color": "#f4f6f9", "theme_color": "#2f5d8c",
                "icons": [
                    ["src": "/icons/icon-192.png", "sizes": "192x192", "type": "image/png"],
                    ["src": "/icons/icon-512.png", "sizes": "512x512", "type": "image/png"],
                    ["src": "/icons/icon-maskable-512.png", "sizes": "512x512", "type": "image/png", "purpose": "maskable"],
                ],
            ]
            let data = try JSONSerialization.data(withJSONObject: manifest)
            return Response(status: .ok, headers: [.contentType: "application/manifest+json", .cacheControl: "no-store"],
                            body: .init(byteBuffer: ByteBuffer(bytes: data)))
        })

        api.get("me", use: Self.handle { [self] req, _ in
            let m = try await authenticate(req)
            return Self.json(await meResponse(m))
        })

        api.patch("me", use: Self.handle { [self] req, ctx in
            let m = try await authenticate(req)
            let body = try await req.decode(as: RenameRequest.self, context: ctx)
            try await store.rename(memberID: m.id, to: body.name)
            return Self.json(await meResponse(await store.member(m.id) ?? m))
        })

        api.get("channels/:id/messages", use: Self.handle { [self] req, ctx in
            let m = try await authenticate(req)
            let id = try ctx.parameters.require("id")
            guard m.channelIDs.contains(id) else { throw MessengerError.forbidden("You're not in this channel.") }
            let since = req.uri.queryParameters.get("since").flatMap(Double.init).map { Date(timeIntervalSince1970: $0 / 1000) }
            return Self.json(MessagesResponse(messages: await store.messages(channelID: id, since: since)))
        })

        api.post("channels/:id/messages", use: Self.handle { [self] req, ctx in
            let m = try await authenticate(req)
            let id = try ctx.parameters.require("id")
            guard m.channelIDs.contains(id), let channel = await store.channel(id) else {
                throw MessengerError.forbidden("You're not in this channel.")
            }
            guard m.canPost(in: channel) else { throw MessengerError.forbidden("Only admins can post in this channel.") }
            let body = try await req.decode(as: PostRequest.self, context: ctx)
            let text = body.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw MessengerError.badRequest("Message is empty.") }
            guard text.count <= 2000 else { throw MessengerError.badRequest("Message is too long (2000 characters max).") }
            let msg = await store.addMessage(channelID: id, authorName: m.name, memberID: m.id, fromAdmin: false, text: text)
            await deliver(msg, in: channel)
            return Self.json(msg, status: .created)
        })

        // Admins can clear a channel's messages from their phone.
        api.post("channels/:id/clear", use: Self.handle { [self] req, ctx in
            let m = try await authenticate(req)
            let id = try ctx.parameters.require("id")
            guard m.channelIDs.contains(id), await store.channel(id) != nil else {
                throw MessengerError.forbidden("You're not in this channel.")
            }
            guard m.isAdmin(of: id) else { throw MessengerError.forbidden("Only admins can clear a channel.") }
            await clearChannel(id)
            return Self.json(OK())
        })

        api.post("channels/:id/leave", use: Self.handle { [self] req, ctx in
            let m = try await authenticate(req)
            let id = try ctx.parameters.require("id")
            await store.removeMember(id: m.id, fromChannel: id)
            return Self.json(await meResponse(await store.member(m.id) ?? m))
        })

        api.post("push/subscribe", use: Self.handle { [self] req, ctx in
            let m = try await authenticate(req)
            let body = try await req.decode(as: SubscribeRequest.self, context: ctx)
            guard let url = URL(string: body.endpoint),
                  PushService.isAllowedEndpoint(url) || (url.host != nil && url.host == PushService.testEndpointHost) else {
                throw MessengerError.badRequest("This browser's push service isn't supported.")
            }
            guard body.endpoint.count < 1024, body.keys.p256dh.count < 200, body.keys.auth.count < 100 else {
                throw MessengerError.badRequest("Invalid subscription.")
            }
            try await store.addSubscription(memberID: m.id, endpoint: body.endpoint, p256dh: body.keys.p256dh, auth: body.keys.auth)
            return Self.json(OK())
        })

        api.post("push/unsubscribe", use: Self.handle { [self] req, ctx in
            let m = try await authenticate(req)
            let body = try await req.decode(as: UnsubscribeRequest.self, context: ctx)
            await store.removeSubscription(endpoint: body.endpoint, memberID: m.id)
            return Self.json(OK())
        })

        api.post("push/test", use: Self.handle { [self] req, _ in
            let m = try await authenticate(req)
            return Self.json(OK(message: await sendTestPush(to: m.id)))
        })

        // Live updates while the app is open.
        api.get("events", use: Self.handle { [self] req, _ in
            let m = try await authenticate(req)
            let (id, stream) = await hub.subscribe(memberID: m.id)
            let hub = self.hub
            return Response(
                status: .ok,
                headers: [.contentType: "text/event-stream", .cacheControl: "no-store", .init("X-Accel-Buffering")!: "no"],
                body: ResponseBody { writer in
                    do {
                        try await writer.write(ByteBuffer(string: "retry: 3000\n: connected\n\n"))
                        for await frame in stream {
                            try await writer.write(ByteBuffer(string: frame))
                        }
                    } catch {}
                    await hub.remove(id)
                    try? await writer.finish(nil)
                }
            )
        })

        return router
    }

    /// Plain HTTP on the setup port: only the setup page and the CA certificate.
    func buildSetupRouter(certs: LocalCertificates) -> Router<AppContext> {
        let router = Router(context: AppContext.self)
        let webRoot = self.webRoot
        let store = self.store

        router.get("/", use: { [self] req, _ -> Response in
            let s = await store.settings
            if let domain = s.publicDomain, publicFiles.current(domain: domain) != nil {
                // Trusted certificate in use: send phones straight to the app.
                return Response(status: .found, headers: [.location: addresses(settings: s).appURL])
            }
            let template = (try? String(contentsOf: webRoot.appendingPathComponent("setup.html"), encoding: .utf8)) ?? "Setup page missing."
            let host = req.head.authority.map { $0.split(separator: ":").first.map(String.init) ?? $0 } ?? addresses(settings: s).appURL
            let appURL = "https://\(host):\(s.httpsPort)"
            let html = template
                .replacingOccurrences(of: "{{ORG}}", with: htmlEscape(s.organizationName))
                .replacingOccurrences(of: "{{APP_URL}}", with: htmlEscape(appURL))
                .replacingOccurrences(of: "{{FINGERPRINT}}", with: certs.fingerprint)
            return Response(status: .ok, headers: [.contentType: "text/html; charset=utf-8", .cacheControl: "no-store"],
                            body: .init(byteBuffer: ByteBuffer(string: html)))
        })

        router.get("ca.crt", use: { _, _ -> Response in
            Response(status: .ok,
                     headers: [.contentType: "application/x-x509-ca-cert",
                               .contentDisposition: "attachment; filename=\"OnSite-CA.crt\""],
                     body: .init(byteBuffer: ByteBuffer(bytes: certs.caDER)))
        })

        router.get("ca.pem", use: { _, _ -> Response in
            Response(status: .ok,
                     headers: [.contentType: "application/x-pem-file",
                               .contentDisposition: "attachment; filename=\"OnSite-CA.pem\""],
                     body: .init(byteBuffer: ByteBuffer(string: certs.caPEM)))
        })

        return router
    }
}

struct SecurityHeadersMiddleware: RouterMiddleware {
    typealias Context = AppContext
    func handle(_ request: Request, context: AppContext, next: (Request, AppContext) async throws -> Response) async throws -> Response {
        var res = try await next(request, context)
        res.headers[.init("X-Content-Type-Options")!] = "nosniff"
        res.headers[.init("Referrer-Policy")!] = "no-referrer"
        res.headers[.init("X-Frame-Options")!] = "DENY"
        res.headers[.init("Content-Security-Policy")!] =
            "default-src 'self'; img-src 'self' data:; style-src 'self'; script-src 'self'; connect-src 'self'; " +
            "worker-src 'self'; manifest-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'"
        if request.uri.path == "/sw.js" || request.uri.path == "/" || request.uri.path.hasSuffix(".html") {
            res.headers[.cacheControl] = "no-cache"
        }
        return res
    }
}

func htmlEscape(_ s: String) -> String {
    s.replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
}

extension Optional {
    func asyncFlatMap<U>(_ transform: (Wrapped) async throws -> U?) async rethrows -> U? {
        guard let w = self else { return nil }
        return try await transform(w)
    }
}
