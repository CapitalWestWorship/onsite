import Foundation

public struct Channel: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var passwordHash: String
    /// When true, only the Mac app and people made admin can post. Everyone else just receives.
    public var announcementsOnly: Bool
    public var createdAt: Date
    /// Secret code in the channel's invite link / QR code. Joining with it skips the password.
    public var inviteCode: String?

    /// An open channel has no password: anyone who can reach the server can join it.
    public var isOpen: Bool { passwordHash.isEmpty }
}

public struct StoredSubscription: Codable, Hashable, Sendable {
    public var endpoint: String
    public var p256dh: String
    public var auth: String
    public var createdAt: Date
}

public struct Member: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var tokenHash: String
    public var channelIDs: [String]
    public var subscriptions: [StoredSubscription]
    public var createdAt: Date
    public var lastSeen: Date
    /// Admins can post from their phone in every announcement channel they have joined.
    public var isAdmin: Bool = false
    /// Announcement channels this person may post in, without being an admin.
    public var postChannelIDs: [String] = []
    /// Channels this person is an admin of: they can post and clear messages there.
    public var adminChannelIDs: [String] = []
}

extension Member {
    // Decode older data files that don't have isAdmin yet.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        tokenHash = try c.decode(String.self, forKey: .tokenHash)
        channelIDs = try c.decode([String].self, forKey: .channelIDs)
        subscriptions = try c.decode([StoredSubscription].self, forKey: .subscriptions)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        lastSeen = try c.decode(Date.self, forKey: .lastSeen)
        isAdmin = try c.decodeIfPresent(Bool.self, forKey: .isAdmin) ?? false
        postChannelIDs = try c.decodeIfPresent([String].self, forKey: .postChannelIDs) ?? []
        adminChannelIDs = try c.decodeIfPresent([String].self, forKey: .adminChannelIDs) ?? []
    }

    /// Whether this person can post in the channel.
    public func canPost(in channel: Channel) -> Bool {
        !channel.announcementsOnly || isAdmin(of: channel.id) || postChannelIDs.contains(channel.id)
    }

    /// A global admin, or an admin of just this channel.
    public func isAdmin(of channelID: String) -> Bool { isAdmin || adminChannelIDs.contains(channelID) }
}

public struct Message: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var channelID: String
    public var authorName: String
    public var memberID: String?
    public var fromAdmin: Bool
    public var text: String
    public var sentAt: Date
}

public struct Settings: Codable, Hashable, Sendable {
    public var organizationName: String = "OnSite"
    /// Name shown on messages sent from the Mac app.
    public var adminDisplayName: String = "Church Office"
    /// Contact email sent to Apple/Google push services with each push (required by the Web Push standard).
    public var contactEmail: String = ""
    public var httpsPort: Int = 8443
    public var setupPort: Int = 8080
    /// Public name for this Mac, e.g. bell.example.org. When set (with a Cloudflare
    /// token), the app uses a trusted Let's Encrypt certificate and phones need no setup.
    public var domain: String = ""
    /// Messages older than this many days are deleted. 0 keeps them.
    public var messageRetentionDays: Int = 30

    public init() {}

    // Decode older settings files that don't have every field yet.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Settings()
        organizationName = try c.decodeIfPresent(String.self, forKey: .organizationName) ?? d.organizationName
        adminDisplayName = try c.decodeIfPresent(String.self, forKey: .adminDisplayName) ?? d.adminDisplayName
        contactEmail = try c.decodeIfPresent(String.self, forKey: .contactEmail) ?? d.contactEmail
        httpsPort = try c.decodeIfPresent(Int.self, forKey: .httpsPort) ?? d.httpsPort
        setupPort = try c.decodeIfPresent(Int.self, forKey: .setupPort) ?? d.setupPort
        domain = try c.decodeIfPresent(String.self, forKey: .domain) ?? d.domain
        messageRetentionDays = try c.decodeIfPresent(Int.self, forKey: .messageRetentionDays) ?? d.messageRetentionDays
    }

    /// The cleaned-up domain, or nil when not using a public certificate.
    public var publicDomain: String? {
        let d = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return d.isEmpty ? nil : d
    }
}

/// A message from the Mac that goes out at a set date and time.
public struct ScheduledMessage: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var channelID: String
    public var text: String
    public var sendAt: Date
    public var createdAt: Date
}

struct Database: Codable {
    var settings = Settings()
    /// Raw P-256 private key for VAPID (Web Push server identity), base64url.
    var vapidPrivateKey: String?
    var channels: [Channel] = []
    var members: [Member] = []
    var messages: [String: [Message]] = [:]
    /// Optional so data files from before scheduling still open.
    var scheduled: [ScheduledMessage]? = nil
}

/// Errors that map to HTTP status codes in the API.
public enum MessengerError: Error, LocalizedError, Equatable {
    case badRequest(String)
    case unauthorized
    case forbidden(String)
    case notFound
    case tooManyAttempts

    public var errorDescription: String? {
        switch self {
        case .badRequest(let s): return s
        case .unauthorized: return "Please join again."
        case .forbidden(let s): return s
        case .notFound: return "Not found."
        case .tooManyAttempts: return "Too many wrong passwords. Try again in a few minutes."
        }
    }
}
