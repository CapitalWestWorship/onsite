#if os(macOS)
import Foundation
import SwiftUI
import MessengerCore

/// Owns the messaging server and exposes its state to the SwiftUI views.
@MainActor
final class ServerController: ObservableObject {
    @Published private(set) var snapshot: StoreSnapshot?
    @Published private(set) var isRunning = false
    @Published private(set) var isStarting = false
    @Published var lastError: String?
    @Published private(set) var addresses: MessengerServer.Addresses?
    @Published private(set) var fingerprint: String?
    @Published private(set) var liveConnections = 0
    /// People who have the app open right now.
    @Published private(set) var openMemberIDs = Set<String>()
    /// Status of the trusted (Let's Encrypt) certificate, shown in the app.
    @Published private(set) var certificateStatus: String?
    @Published private(set) var certificateBusy = false
    @Published private(set) var hasCloudflareToken = false
    /// True once a trusted certificate for the saved address is installed.
    @Published private(set) var certificateReady = false
    private var renewTimer: Timer?

    let server: MessengerServer
    let dataDirectory: URL
    private var runTask: Task<Void, Never>?
    private var refreshPending = false
    private var sleepActivity: NSObjectProtocol?
    private var pollTimer: Timer?

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        dataDirectory = support.appendingPathComponent("OnSite", isDirectory: true)
        // Inside the built app the web files are in Contents/Resources/Web;
        // when run with `swift run` they are in ./Web.
        var webRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Web")
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("Web", isDirectory: true),
           FileManager.default.fileExists(atPath: bundled.path) {
            webRoot = bundled
        }
        do {
            server = try MessengerServer(dataDirectory: dataDirectory, webRoot: webRoot)
        } catch {
            fatalError("Could not open the data folder at \(dataDirectory.path): \(error)")
        }
        // The controller lives as long as the app, so these closures hold it directly.
        Task {
            await server.store.onChange {
                Task { @MainActor in self.scheduleRefresh() }
            }
            await server.onConnectionsChanged {
                Task { @MainActor in self.scheduleRefresh() }
            }
            await refresh()
            start()
            await refreshCertificate()
        }
        // Check twice a day; the certificate is renewed when it has under 30 days left.
        renewTimer = Timer.scheduledTimer(withTimeInterval: 12 * 3600, repeats: true) { _ in
            Task { @MainActor in await self.refreshCertificate() }
        }
        // Light polling for the "connected now" count and network changes.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in
            Task { @MainActor in await self.refresh() }
        }
    }

    // MARK: - Server lifecycle

    func start() {
        guard runTask == nil else { return }
        lastError = nil
        isStarting = true
        let server = self.server
        runTask = Task {
            do {
                try await server.run(onReady: {
                    Task { @MainActor in self.serverDidStart() }
                })
            } catch {
                self.lastError = Self.describe(error)
            }
            self.isRunning = false
            self.isStarting = false
            self.runTask = nil
            self.preventSleep(false)
        }
    }

    private func serverDidStart() {
        isRunning = true
        isStarting = false
        fingerprint = server.certificates?.fingerprint
        preventSleep(true)
    }

    func stop() async {
        guard let task = runTask else { return }
        task.cancel()
        await task.value
    }

    func restart() {
        Task {
            await stop()
            start()
        }
    }

    private static func describe(_ error: Error) -> String {
        let text = String(describing: error)
        if text.contains("Address already in use") || text.contains("EADDRINUSE") || text.contains("errno: 48") {
            return "A port is already in use. Another copy of the app may be running, or change the ports in Settings."
        }
        return text
    }

    /// Keeps the Mac from idle-sleeping while the server runs (the display can still sleep).
    private func preventSleep(_ on: Bool) {
        if on, sleepActivity == nil {
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .suddenTerminationDisabled],
                reason: "OnSite server is running")
        } else if !on, let a = sleepActivity {
            ProcessInfo.processInfo.endActivity(a)
            sleepActivity = nil
        }
    }

    // MARK: - Refresh

    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        Task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            refreshPending = false
            await refresh()
        }
    }

    private var lastLANAddress: String?

    func refresh() async {
        let snap = await server.store.snapshot()
        snapshot = snap
        addresses = server.addresses(settings: snap.settings)
        liveConnections = await server.liveConnections
        openMemberIDs = await server.openMemberIDs
        // If the Mac's network address changes, update the DNS record (and certificate if needed).
        let lan = currentIPv4Addresses().first { isPrivateIPv4($0) && !$0.hasPrefix("127.") }
        if lan != lastLANAddress {
            let first = lastLANAddress == nil
            lastLANAddress = lan
            if !first, lan != nil, snap.settings.publicDomain != nil { await refreshCertificate() }
        }
    }

    // MARK: - Actions

    func messages(in channelID: String) async -> [Message] {
        await server.store.messages(channelID: channelID, limit: 500)
    }

    func createChannel(name: String, password: String, announcementsOnly: Bool) async throws {
        try await server.store.createChannel(name: name, password: password, announcementsOnly: announcementsOnly)
    }

    func updateChannel(id: String, name: String, password: String?, announcementsOnly: Bool, open: Bool) async throws {
        try await server.store.updateChannel(id: id, name: name, password: password, announcementsOnly: announcementsOnly, open: open)
        await server.notifyChanged(channelID: id)
    }

    func inviteURL(for channel: Channel) -> String? {
        guard let settings = snapshot?.settings else { return nil }
        return server.inviteURL(for: channel, settings: settings)
    }

    func resetInvite(for channelID: String) async {
        await server.store.resetInviteCode(channelID: channelID)
        await refresh()
    }

    func deleteChannel(id: String) async {
        await server.store.deleteChannel(id: id)
    }

    func post(_ text: String, in channelID: String) async throws {
        try await server.postAsAdmin(channelID: channelID, text: text)
    }

    func schedule(_ text: String, in channelID: String, at date: Date) async throws {
        try await server.store.schedule(channelID: channelID, text: text, at: date)
    }

    func updateScheduled(_ id: String, text: String, at date: Date) async throws {
        try await server.store.updateScheduled(id: id, text: text, at: date)
    }

    func cancelScheduled(_ id: String) async {
        await server.store.cancelScheduled(id: id)
    }

    func sendScheduledNow(_ id: String) async throws {
        try await server.sendScheduledNow(id: id)
    }

    func deleteMessage(_ message: Message) async {
        await server.deleteMessage(channelID: message.channelID, messageID: message.id)
    }

    func clearChannel(_ channelID: String) async {
        await server.clearChannel(channelID)
    }

    func setChannelAdmin(_ id: String, of channelID: String, _ isAdmin: Bool) async {
        await server.store.setChannelAdmin(memberID: id, channelID: channelID, isAdmin)
        await server.notifyChanged(memberIDs: [id])
    }

    func setAdmin(_ id: String, _ isAdmin: Bool) async {
        await server.store.setAdmin(memberID: id, isAdmin)
        await server.notifyChanged(memberIDs: [id])
    }

    func setCanPost(_ id: String, in channelID: String, _ allowed: Bool) async {
        await server.store.setCanPost(memberID: id, channelID: channelID, allowed)
        await server.notifyChanged(memberIDs: [id])
    }

    func removeMembers(_ ids: Set<String>) async {
        for id in ids { await server.store.removeMember(id: id) }
    }

    func removeMembers(_ ids: Set<String>, from channelID: String) async {
        for id in ids { await server.store.removeMember(id: id, fromChannel: channelID) }
        await server.notifyChanged(memberIDs: ids)
    }

    func removeMember(_ id: String) async {
        await server.store.removeMember(id: id)
    }

    func removeMember(_ id: String, from channelID: String) async {
        await server.store.removeMember(id: id, fromChannel: channelID)
        await server.notifyChanged(memberIDs: [id])
    }

    func sendTest(to memberID: String) async -> String {
        await server.sendTestPush(to: memberID)
    }

    func saveSettings(_ newSettings: MessengerCore.Settings, cloudflareToken: String) async {
        var settings = newSettings
        settings.domain = settings.domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let old = await server.store.settings
        // With a real domain, use the standard HTTPS port so the address has no ":8443".
        if old.publicDomain == nil, settings.publicDomain != nil, settings.httpsPort == 8443 {
            settings.httpsPort = 443
        }
        await server.store.updateSettings(settings)
        await server.store.saveNow()
        let cloudflareToken = cloudflareToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cloudflareToken.isEmpty {
            do { try server.setCloudflareToken(cloudflareToken) } catch { certificateStatus = "Couldn't save the token: \(error.localizedDescription)" }
            hasCloudflareToken = server.hasCloudflareToken
        }
        await refresh()
        let needsRestart = old.httpsPort != settings.httpsPort || old.setupPort != settings.setupPort
            || old.contactEmail != settings.contactEmail || old.publicDomain != settings.publicDomain
        if needsRestart && (isRunning || isStarting) { restart() }
        if settings.publicDomain != nil, settings.publicDomain != old.publicDomain || !cloudflareToken.isEmpty {
            await refreshCertificate()
        }
    }

    /// Checks the token and address with Cloudflare without saving or changing anything.
    func checkCloudflare(token: String, domain: String) async -> (ok: Bool, message: String) {
        do {
            return (true, try await server.checkCloudflare(token: token, domain: domain))
        } catch {
            return (false, error.localizedDescription)
        }
    }

    /// Saves the address (and a new token, if given) and gets the trusted certificate.
    func setUpPhoneAccess(domain: String, token: String) async {
        let d = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard var settings = snapshot?.settings else { return }
        if settings.publicDomain == d && token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            await refreshCertificate()   // nothing new to save; just try again
            return
        }
        settings.domain = d
        await saveSettings(settings, cloudflareToken: token)
    }

    func removeCloudflareToken() {
        try? server.setCloudflareToken("")
        hasCloudflareToken = server.hasCloudflareToken
    }

    /// Points the domain at this Mac and gets or renews the trusted certificate if needed.
    func refreshCertificate() async {
        hasCloudflareToken = server.hasCloudflareToken
        guard let domain = snapshot?.settings.publicDomain else { certificateStatus = nil; certificateReady = false; return }
        guard !certificateBusy else { return }
        certificateBusy = true
        defer { certificateBusy = false }
        do {
            let renewed = try await server.refreshPublicCertificate(log: { message in
                // Ignore progress that arrives after the final result.
                Task { @MainActor in if self.certificateBusy { self.certificateStatus = message } }
            })
            if renewed, isRunning || isStarting { restart() }
            let expiry = await server.publicCertificateExpiry()
            certificateReady = expiry != nil
            if let expires = expiry {
                certificateStatus = "Trusted certificate for \(domain) is valid until \(expires.formatted(date: .abbreviated, time: .omitted)). It renews automatically."
            }
        } catch {
            certificateStatus = error.localizedDescription
            certificateReady = await server.publicCertificateExpiry() != nil
        }
    }

    func revealDataFolder() {
        NSWorkspace.shared.activateFileViewerSelecting([dataDirectory])
    }

    func shutdown() async {
        await stop()
        await server.store.saveNow()
    }
}
#endif
