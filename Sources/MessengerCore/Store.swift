import Foundation

/// A read-only copy of everything the Mac app shows.
public struct StoreSnapshot: Sendable {
    public var settings: Settings
    public var channels: [Channel]
    public var members: [Member]
    public var messageCounts: [String: Int]
    /// Pending scheduled messages, soonest first.
    public var scheduled: [ScheduledMessage]
}

/// JSON-file backed store. Plenty for a church-sized group (hundreds of people,
/// thousands of messages). Writes are debounced and atomic.
public actor MessengerStore {
    public static let maxMessagesPerChannel = 1000

    private let fileURL: URL
    private var db: Database
    private var saveScheduled = false
    private var changeHandlers: [@Sendable () -> Void] = []

    public init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        fileURL = directory.appendingPathComponent("messenger.json")
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let data = try Data(contentsOf: fileURL)
            db = try JSONDecoder().decode(Database.self, from: data)
        } else {
            db = Database()
        }
        // Channels made before invite links existed get a code now.
        for i in db.channels.indices where db.channels[i].inviteCode == nil {
            db.channels[i].inviteCode = Self.newInviteCode()
        }
    }

    static func newInviteCode() -> String { Security.base64URL(Security.randomBytes(12)) }

    /// The channel whose invite code matches, if any.
    func channel(inviteCode: String) -> Channel? {
        guard inviteCode.count >= 12 else { return nil }
        return db.channels.first { c in
            guard let code = c.inviteCode else { return false }
            return Security.constantTimeEqual(Array(code.utf8), Array(inviteCode.utf8))
        }
    }

    /// Makes a new invite link for a channel; the old link and QR code stop working.
    public func resetInviteCode(channelID: String) {
        guard let i = db.channels.firstIndex(where: { $0.id == channelID }) else { return }
        db.channels[i].inviteCode = Self.newInviteCode()
        changed()
    }

    public func onChange(_ handler: @escaping @Sendable () -> Void) {
        changeHandlers.append(handler)
    }

    // MARK: - Persistence

    private func changed() {
        for h in changeHandlers { h() }
        guard !saveScheduled else { return }
        saveScheduled = true
        Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            self.saveNow()
        }
    }

    public func saveNow() {
        saveScheduled = false
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(db)
            try data.write(to: fileURL, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            print("[store] save failed: \(error)")
        }
    }

    // MARK: - Snapshot / settings

    public func snapshot() -> StoreSnapshot {
        StoreSnapshot(
            settings: db.settings,
            channels: db.channels.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending },
            members: db.members.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending },
            messageCounts: db.messages.mapValues(\.count),
            scheduled: (db.scheduled ?? []).sorted { $0.sendAt < $1.sendAt }
        )
    }

    public var settings: Settings { db.settings }

    public func updateSettings(_ s: Settings) {
        db.settings = s
        changed()
    }

    func vapidPrivateKey(orCreate make: () -> String) -> String {
        if let k = db.vapidPrivateKey { return k }
        let k = make()
        db.vapidPrivateKey = k
        saveNow()
        return k
    }

    // MARK: - Channels

    public var channels: [Channel] { db.channels }

    public func channel(_ id: String) -> Channel? { db.channels.first { $0.id == id } }

    /// Channel passwords double as the "join code", so they must be unique.
    private func passwordInUse(_ password: String, except id: String? = nil) -> Bool {
        db.channels.contains { $0.id != id && !$0.isOpen && Security.verifyPassword(password, stored: $0.passwordHash) }
    }

    /// An empty password makes an open channel that anyone can join.
    @discardableResult
    public func createChannel(name: String, password: String, announcementsOnly: Bool) throws -> Channel {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw MessengerError.badRequest("Channel name is required.") }
        guard !db.channels.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw MessengerError.badRequest("A channel with that name already exists.")
        }
        if !password.isEmpty, passwordInUse(password) {
            throw MessengerError.badRequest("Another channel already uses that password. Each channel needs its own.")
        }
        let c = Channel(id: Security.newID(), name: name,
                        passwordHash: password.isEmpty ? "" : Security.hashPassword(password),
                        announcementsOnly: announcementsOnly, createdAt: Date(), inviteCode: Self.newInviteCode())
        db.channels.append(c)
        changed()
        return c
    }

    /// `open: true` removes the password. A new password makes the channel password-protected again.
    public func updateChannel(id: String, name: String? = nil, password: String? = nil, announcementsOnly: Bool? = nil,
                              open: Bool? = nil) throws {
        guard let i = db.channels.firstIndex(where: { $0.id == id }) else { throw MessengerError.notFound }
        if let name {
            let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !n.isEmpty else { throw MessengerError.badRequest("Channel name is required.") }
            guard !db.channels.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(n) == .orderedSame }) else {
                throw MessengerError.badRequest("A channel with that name already exists.")
            }
            db.channels[i].name = n
        }
        if open == true {
            db.channels[i].passwordHash = ""
        } else if let password, !password.isEmpty {
            guard !passwordInUse(password, except: id) else {
                throw MessengerError.badRequest("Another channel already uses that password.")
            }
            db.channels[i].passwordHash = Security.hashPassword(password)
        } else if open == false, db.channels[i].isOpen {
            throw MessengerError.badRequest("Enter a password to make this channel private.")
        }
        if let announcementsOnly { db.channels[i].announcementsOnly = announcementsOnly }
        changed()
    }

    public func deleteChannel(id: String) {
        db.channels.removeAll { $0.id == id }
        db.messages[id] = nil
        db.scheduled?.removeAll { $0.channelID == id }
        for i in db.members.indices {
            db.members[i].channelIDs.removeAll { $0 == id }
            db.members[i].postChannelIDs.removeAll { $0 == id }
            db.members[i].adminChannelIDs.removeAll { $0 == id }
        }
        changed()
    }

    // MARK: - Automatic cleanup

    /// Deletes messages older than the period set in Settings. Returns how many were removed.
    @discardableResult
    func pruneOldMessages(now: Date = Date()) -> Int {
        let days = db.settings.messageRetentionDays
        guard days > 0 else { return 0 }
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        var removed = 0
        for key in db.messages.keys {
            let before = db.messages[key]?.count ?? 0
            db.messages[key]?.removeAll { $0.sentAt < cutoff }
            removed += before - (db.messages[key]?.count ?? 0)
        }
        if removed > 0 { changed() }
        return removed
    }

    // MARK: - Scheduled messages

    @discardableResult
    public func schedule(channelID: String, text: String, at date: Date) throws -> ScheduledMessage {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw MessengerError.badRequest("Message is empty.") }
        guard text.count <= 2000 else { throw MessengerError.badRequest("Message is too long (2000 characters max).") }
        guard channel(channelID) != nil else { throw MessengerError.notFound }
        guard date > Date() else { throw MessengerError.badRequest("Pick a time in the future.") }
        let s = ScheduledMessage(id: Security.newID(), channelID: channelID, text: text, sendAt: date, createdAt: Date())
        db.scheduled = (db.scheduled ?? []) + [s]
        changed()
        return s
    }

    public func updateScheduled(id: String, text: String, at date: Date) throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw MessengerError.badRequest("Message is empty.") }
        guard text.count <= 2000 else { throw MessengerError.badRequest("Message is too long (2000 characters max).") }
        guard date > Date() else { throw MessengerError.badRequest("Pick a time in the future.") }
        guard let i = db.scheduled?.firstIndex(where: { $0.id == id }) else { throw MessengerError.notFound }
        db.scheduled![i].text = text
        db.scheduled![i].sendAt = date
        changed()
    }

    public func cancelScheduled(id: String) {
        db.scheduled?.removeAll { $0.id == id }
        changed()
    }

    /// Removes and returns one scheduled message (to send it now).
    func takeScheduled(id: String) -> ScheduledMessage? {
        guard let i = db.scheduled?.firstIndex(where: { $0.id == id }) else { return nil }
        let s = db.scheduled!.remove(at: i)
        changed()
        return s
    }

    /// Removes and returns every scheduled message that is due.
    func takeDueScheduled(now: Date = Date()) -> [ScheduledMessage] {
        let due = (db.scheduled ?? []).filter { $0.sendAt <= now }
        guard !due.isEmpty else { return [] }
        db.scheduled?.removeAll { $0.sendAt <= now }
        changed()
        return due.sorted { $0.sendAt < $1.sendAt }
    }

    // MARK: - Members

    public var members: [Member] { db.members }

    public func member(_ id: String) -> Member? { db.members.first { $0.id == id } }

    public func member(token: String) -> Member? {
        guard !token.isEmpty else { return nil }
        let h = Security.sha256Hex(token)
        return db.members.first { $0.tokenHash == h }
    }

    /// Adds the member (new or existing) to a channel. Returns the member and,
    /// for a new member, the token the phone must keep.
    /// Members can't take the name used for office messages.
    func isReservedName(_ name: String) -> Bool {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return n.caseInsensitiveCompare(db.settings.adminDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
    }

    func join(channelID: String, name: String, existingToken: String?) -> (Member, String?) {
        let cleanName = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        if let token = existingToken, let m = member(token: token),
           let i = db.members.firstIndex(where: { $0.id == m.id }) {
            if !db.members[i].channelIDs.contains(channelID) { db.members[i].channelIDs.append(channelID) }
            if !cleanName.isEmpty { db.members[i].name = cleanName }
            db.members[i].lastSeen = Date()
            changed()
            return (db.members[i], nil)
        }
        let token = Security.newToken()
        let m = Member(id: Security.newID(), name: cleanName, tokenHash: Security.sha256Hex(token),
                       channelIDs: [channelID], subscriptions: [], createdAt: Date(), lastSeen: Date())
        db.members.append(m)
        changed()
        return (m, token)
    }

    func touch(memberID: String) {
        guard let i = db.members.firstIndex(where: { $0.id == memberID }) else { return }
        // Only persist occasionally; lastSeen is informational.
        if Date().timeIntervalSince(db.members[i].lastSeen) > 300 {
            db.members[i].lastSeen = Date()
            changed()
        }
    }

    func rename(memberID: String, to name: String) throws {
        let n = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        guard !n.isEmpty else { throw MessengerError.badRequest("Name is required.") }
        guard !isReservedName(n) else { throw MessengerError.badRequest("That name is reserved for the church office.") }
        guard let i = db.members.firstIndex(where: { $0.id == memberID }) else { throw MessengerError.unauthorized }
        db.members[i].name = n
        changed()
    }

    public func setAdmin(memberID: String, _ isAdmin: Bool) {
        guard let i = db.members.firstIndex(where: { $0.id == memberID }) else { return }
        db.members[i].isAdmin = isAdmin
        changed()
    }

    /// Lets one person post in one announcement channel (or takes it away).
    public func setCanPost(memberID: String, channelID: String, _ allowed: Bool) {
        guard let i = db.members.firstIndex(where: { $0.id == memberID }) else { return }
        db.members[i].postChannelIDs.removeAll { $0 == channelID }
        if allowed { db.members[i].postChannelIDs.append(channelID) }
        changed()
    }

    /// Makes someone an admin of one channel (or takes it away).
    public func setChannelAdmin(memberID: String, channelID: String, _ isAdmin: Bool) {
        guard let i = db.members.firstIndex(where: { $0.id == memberID }) else { return }
        db.members[i].adminChannelIDs.removeAll { $0 == channelID }
        if isAdmin { db.members[i].adminChannelIDs.append(channelID) }
        changed()
    }

    public func removeMember(id: String) {
        db.members.removeAll { $0.id == id }
        changed()
    }

    public func removeMember(id: String, fromChannel channelID: String) {
        guard let i = db.members.firstIndex(where: { $0.id == id }) else { return }
        db.members[i].channelIDs.removeAll { $0 == channelID }
        db.members[i].postChannelIDs.removeAll { $0 == channelID }
        db.members[i].adminChannelIDs.removeAll { $0 == channelID }
        changed()
    }

    func addSubscription(memberID: String, endpoint: String, p256dh: String, auth: String) throws {
        guard let i = db.members.firstIndex(where: { $0.id == memberID }) else { throw MessengerError.unauthorized }
        // A device belongs to one member at a time.
        for j in db.members.indices { db.members[j].subscriptions.removeAll { $0.endpoint == endpoint } }
        db.members[i].subscriptions.append(StoredSubscription(endpoint: endpoint, p256dh: p256dh, auth: auth, createdAt: Date()))
        changed()
    }

    /// Removes one person's device subscription (a phone can only remove its own person's).
    func removeSubscription(endpoint: String, memberID: String) {
        guard let i = db.members.firstIndex(where: { $0.id == memberID }) else { return }
        let before = db.members[i].subscriptions.count
        db.members[i].subscriptions.removeAll { $0.endpoint == endpoint }
        if db.members[i].subscriptions.count != before { changed() }
    }

    func removeSubscription(endpoint: String) {
        for j in db.members.indices { db.members[j].subscriptions.removeAll { $0.endpoint == endpoint } }
        changed()
    }

    /// Members of a channel, excluding one member (usually the sender).
    func members(inChannel channelID: String, excluding memberID: String? = nil) -> [Member] {
        db.members.filter { $0.channelIDs.contains(channelID) && $0.id != memberID }
    }

    // MARK: - Messages

    public func messages(channelID: String, since: Date? = nil, limit: Int = 200) -> [Message] {
        let all = db.messages[channelID] ?? []
        let filtered = since.map { s in all.filter { $0.sentAt > s } } ?? all
        return Array(filtered.suffix(limit))
    }

    @discardableResult
    func addMessage(channelID: String, authorName: String, memberID: String?, fromAdmin: Bool, text: String) -> Message {
        let m = Message(id: Security.newID(), channelID: channelID, authorName: authorName, memberID: memberID,
                        fromAdmin: fromAdmin, text: text, sentAt: Date())
        var list = db.messages[channelID] ?? []
        list.append(m)
        if list.count > Self.maxMessagesPerChannel { list.removeFirst(list.count - Self.maxMessagesPerChannel) }
        db.messages[channelID] = list
        changed()
        return m
    }

    public func deleteMessage(channelID: String, messageID: String) {
        db.messages[channelID]?.removeAll { $0.id == messageID }
        changed()
    }

    /// Deletes every message in a channel. Scheduled messages are kept.
    func clearMessages(channelID: String) {
        db.messages[channelID] = nil
        changed()
    }
}
