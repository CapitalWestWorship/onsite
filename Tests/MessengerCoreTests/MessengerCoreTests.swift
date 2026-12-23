import XCTest
import Crypto
@testable import MessengerCore

final class PushEncryptionTests: XCTestCase {
    /// RFC 8291 Appendix A test vector.
    func testRFC8291Vector() throws {
        let serverKey = try P256.KeyAgreement.PrivateKey(
            rawRepresentation: Data(base64URLEncoded: "yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw")!)
        let body = try PushService.encrypt(
            plaintext: Array("When I grow up, I want to be a watermelon".utf8),
            userAgentPublicKey: "BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4",
            authSecret: "BTBZMqHH6r4Tts7J_aSIgg",
            serverKey: serverKey,
            salt: Array(Data(base64URLEncoded: "DGv6ra1nlYgDCS1FRnbzlw")!)
        )
        XCTAssertEqual(Security.base64URL(body),
            "DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPTpK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN")
    }

    func testRejectsBadSubscription() {
        XCTAssertThrowsError(try PushService.encrypt(plaintext: [1], userAgentPublicKey: "nope", authSecret: "nope"))
    }
}

final class SecurityTests: XCTestCase {
    func testPasswordHashing() {
        let h = Security.hashPassword("volunteers2025")
        XCTAssertTrue(Security.verifyPassword("volunteers2025", stored: h))
        XCTAssertFalse(Security.verifyPassword("volunteers2026", stored: h))
        XCTAssertFalse(Security.verifyPassword("x", stored: "garbage"))
    }

    /// RFC 7914 §11 PBKDF2-HMAC-SHA256 vector (1 iteration).
    func testPBKDF2Vector() {
        let out = Security.pbkdf2(Array("passwd".utf8), salt: Array("salt".utf8), iterations: 1)
        XCTAssertEqual(out.map { String(format: "%02x", $0) }.joined(),
                       "55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc")
    }
}

final class StoreTests: XCTestCase {
    func testChannelPasswordsMustBeUnique() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try MessengerStore(directory: dir)
        try await store.createChannel(name: "Volunteers", password: "serve123", announcementsOnly: false)
        do {
            try await store.createChannel(name: "Staff", password: "serve123", announcementsOnly: false)
            XCTFail("duplicate password accepted")
        } catch {}
        try await store.createChannel(name: "Staff", password: "staff456", announcementsOnly: true)
        let channels = await store.channels
        XCTAssertEqual(channels.count, 2)
        let (m, token) = await store.join(channelID: channels[0].id, name: "Ann", existingToken: nil)
        XCTAssertNotNil(token)
        let again = await store.member(token: token!)
        XCTAssertEqual(again?.id, m.id)
        let (m2, token2) = await store.join(channelID: channels[1].id, name: "", existingToken: token)
        XCTAssertNil(token2)
        XCTAssertEqual(m2.channelIDs.count, 2)
        XCTAssertEqual(m2.name, "Ann")
        try? FileManager.default.removeItem(at: dir)
    }

    /// Data files from the first version (no domain, no invite codes) still open.
    func testOpensOlderDataFile() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let old = #"{"settings":{"organizationName":"Grace","adminDisplayName":"Office","contactEmail":"","httpsPort":8443,"setupPort":8080},"channels":[{"id":"c1","name":"Volunteers","passwordHash":"x","announcementsOnly":false,"createdAt":0}],"members":[{"id":"m1","name":"Ann","tokenHash":"h","channelIDs":["c1"],"subscriptions":[],"createdAt":0,"lastSeen":0}],"messages":{}}"#
        try Data(old.utf8).write(to: dir.appendingPathComponent("messenger.json"))
        let store = try MessengerStore(directory: dir)
        let s = await store.settings
        XCTAssertEqual(s.organizationName, "Grace")
        XCTAssertEqual(s.domain, "")
        let c = await store.channels
        XCTAssertNotNil(c.first?.inviteCode)
        let code = c.first!.inviteCode!
        let found = await store.channel(inviteCode: code)
        XCTAssertEqual(found?.id, "c1")
        let none = await store.channel(inviteCode: "short")
        XCTAssertNil(none)
        let ann = await store.member("m1")
        XCTAssertEqual(ann?.isAdmin, false)
        try? FileManager.default.removeItem(at: dir)
    }

    /// The old default name is replaced after the rename; a custom name is kept (above).
    func testKeepsExistingName() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let old = #"{"settings":{"organizationName":"Bell Messenger"},"channels":[],"members":[],"messages":{}}"#
        try Data(old.utf8).write(to: dir.appendingPathComponent("messenger.json"))
        let store = try MessengerStore(directory: dir)
        let name = await store.settings.organizationName
        XCTAssertEqual(name, "Bell Messenger")
        try? FileManager.default.removeItem(at: dir)
    }

    func testOnlyAdminsPostInAnnouncementChannels() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try MessengerStore(directory: dir)
        let news = try await store.createChannel(name: "Event", password: "event123", announcementsOnly: true)
        let chat = try await store.createChannel(name: "Chat", password: "chat1234", announcementsOnly: false)
        let (m, _) = await store.join(channelID: news.id, name: "Ben", existingToken: nil)
        XCTAssertFalse(m.canPost(in: news))
        XCTAssertTrue(m.canPost(in: chat))
        await store.setAdmin(memberID: m.id, true)
        let admin = await store.member(m.id)!
        XCTAssertTrue(admin.canPost(in: news))
        await store.setAdmin(memberID: m.id, false)
        let back = await store.member(m.id)!
        XCTAssertFalse(back.canPost(in: news))
        // Posting in one channel only.
        let other = try await store.createChannel(name: "Other", password: "other123", announcementsOnly: true)
        await store.setCanPost(memberID: m.id, channelID: news.id, true)
        let poster = await store.member(m.id)!
        XCTAssertTrue(poster.canPost(in: news))
        XCTAssertFalse(poster.canPost(in: other))
        // Leaving the channel takes the permission away.
        await store.removeMember(id: m.id, fromChannel: news.id)
        let left = await store.member(m.id)!
        XCTAssertTrue(left.postChannelIDs.isEmpty)
        // Channel admin: post and clear in that channel only.
        _ = await store.join(channelID: news.id, name: "", existingToken: nil)
        await store.setChannelAdmin(memberID: m.id, channelID: other.id, true)
        let chAdmin = await store.member(m.id)!
        XCTAssertTrue(chAdmin.isAdmin(of: other.id))
        XCTAssertTrue(chAdmin.canPost(in: other))
        XCTAssertFalse(chAdmin.isAdmin(of: news.id))
        XCTAssertFalse(chAdmin.canPost(in: news))
        try? FileManager.default.removeItem(at: dir)
    }
}

final class OpenChannelTests: XCTestCase {
    func testOpenAndShortPasswordChannels() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try MessengerStore(directory: dir)
        let lobby = try await store.createChannel(name: "Lobby", password: "", announcementsOnly: true)
        XCTAssertTrue(lobby.isOpen)
        // A second open channel is fine; open channels don't count as "password in use".
        let cafe = try await store.createChannel(name: "Cafe", password: "", announcementsOnly: false)
        XCTAssertTrue(cafe.isOpen)
        // Short passwords are allowed now, but still must be unique.
        let team = try await store.createChannel(name: "Team", password: "123", announcementsOnly: false)
        XCTAssertFalse(team.isOpen)
        do { try await store.createChannel(name: "Team2", password: "123", announcementsOnly: false); XCTFail("duplicate") } catch {}
        // An empty password never matches an open channel through the password check.
        XCTAssertFalse(Security.verifyPassword("", stored: lobby.passwordHash))
        // Open -> private needs a password; private -> open clears it.
        do { try await store.updateChannel(id: lobby.id, open: false); XCTFail("needs password") } catch {}
        try await store.updateChannel(id: lobby.id, password: "lobby1", open: false)
        let closed = await store.channel(lobby.id)!
        XCTAssertFalse(closed.isOpen)
        try await store.updateChannel(id: team.id, open: true)
        let opened = await store.channel(team.id)!
        XCTAssertTrue(opened.isOpen)
        try? FileManager.default.removeItem(at: dir)
    }
}

final class SubscriptionTests: XCTestCase {
    /// A phone can only remove its own person's notification subscription.
    func testRemoveSubscriptionOnlyForOwner() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try MessengerStore(directory: dir)
        let c = try await store.createChannel(name: "Lobby", password: "", announcementsOnly: true)
        let (ann, _) = await store.join(channelID: c.id, name: "Ann", existingToken: nil)
        let (ben, _) = await store.join(channelID: c.id, name: "Ben", existingToken: nil)
        try await store.addSubscription(memberID: ann.id, endpoint: "https://push.example/a", p256dh: "k", auth: "a")
        await store.removeSubscription(endpoint: "https://push.example/a", memberID: ben.id)
        let still = await store.member(ann.id)!.subscriptions.count
        XCTAssertEqual(still, 1)
        await store.removeSubscription(endpoint: "https://push.example/a", memberID: ann.id)
        let gone = await store.member(ann.id)!.subscriptions.count
        XCTAssertEqual(gone, 0)
        try? FileManager.default.removeItem(at: dir)
    }
}

final class ScheduleTests: XCTestCase {
    func testScheduledMessagesComeDueOnce() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try MessengerStore(directory: dir)
        let c = try await store.createChannel(name: "Event", password: "", announcementsOnly: true)
        do { try await store.schedule(channelID: c.id, text: "past", at: Date().addingTimeInterval(-60)); XCTFail("past time") } catch {}
        let soon = try await store.schedule(channelID: c.id, text: "Doors open", at: Date().addingTimeInterval(60))
        try await store.schedule(channelID: c.id, text: "Later", at: Date().addingTimeInterval(3600))
        let none = await store.takeDueScheduled()
        XCTAssertTrue(none.isEmpty)
        let due = await store.takeDueScheduled(now: Date().addingTimeInterval(120))
        XCTAssertEqual(due.map(\.id), [soon.id])
        let again = await store.takeDueScheduled(now: Date().addingTimeInterval(120))
        XCTAssertTrue(again.isEmpty, "a message must only be sent once")
        let left = await store.snapshot().scheduled
        XCTAssertEqual(left.map(\.text), ["Later"])
        await store.deleteChannel(id: c.id)
        let afterDelete = await store.snapshot().scheduled
        XCTAssertTrue(afterDelete.isEmpty)
        try? FileManager.default.removeItem(at: dir)
    }
}

final class CleanupTests: XCTestCase {
    func testPrunesOldMessagesOnly() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try MessengerStore(directory: dir)
        let c = try await store.createChannel(name: "Lobby", password: "", announcementsOnly: false)
        let (ann, _) = await store.join(channelID: c.id, name: "Ann", existingToken: nil)
        _ = await store.addMessage(channelID: c.id, authorName: "Ann", memberID: ann.id, fromAdmin: false, text: "hi")
        let none = await store.pruneOldMessages()
        XCTAssertEqual(none, 0)
        // 40 days later the message is gone (30-day default), but people are never removed.
        let later = await store.pruneOldMessages(now: Date().addingTimeInterval(40 * 86_400))
        XCTAssertEqual(later, 1)
        let people = await store.members.count
        XCTAssertEqual(people, 1)
        // "Never" keeps messages.
        var s = await store.settings
        s.messageRetentionDays = 0
        await store.updateSettings(s)
        _ = await store.addMessage(channelID: c.id, authorName: "Ann", memberID: ann.id, fromAdmin: false, text: "hi")
        let kept = await store.pruneOldMessages(now: Date().addingTimeInterval(1000 * 86_400))
        XCTAssertEqual(kept, 0)
        try? FileManager.default.removeItem(at: dir)
    }
}

final class LiveUpdateTests: XCTestCase {
    /// Changing someone's permissions tells only their open app to reload.
    func testNotifyChangedReachesOnlyThatPerson() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let server = try MessengerServer(dataDirectory: dir, webRoot: dir)
        let (_, ann) = await server.hub.subscribe(memberID: "ann")
        let (_, ben) = await server.hub.subscribe(memberID: "ben")
        await server.notifyChanged(memberIDs: ["ann"])
        await server.hub.send(event: "marker", json: "{}", toMembers: ["ann", "ben"])
        var a = ann.makeAsyncIterator()
        var b = ben.makeAsyncIterator()
        let first = await a.next()
        XCTAssertEqual(first, "event: me\ndata: {}\n\n")
        let benFirst = await b.next()
        XCTAssertEqual(benFirst, "event: marker\ndata: {}\n\n")
        await server.hub.closeAll()
        try? FileManager.default.removeItem(at: dir)
    }

    func testOpenMemberIDs() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let server = try MessengerServer(dataDirectory: dir, webRoot: dir)
        let (id, _) = await server.hub.subscribe(memberID: "ann")
        let open = await server.openMemberIDs
        XCTAssertEqual(open, ["ann"])
        await server.hub.remove(id)
        let closed = await server.openMemberIDs
        XCTAssertTrue(closed.isEmpty)
        try? FileManager.default.removeItem(at: dir)
    }
}
