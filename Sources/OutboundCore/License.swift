import Foundation

/// A license key on this Mac: activated, or pasted while the store couldn't be reached and waiting to be.
public struct LicenseRecord: Codable, Equatable, Sendable {
    public var key: String
    /// This Mac's activation of the key, or empty while a key pasted offline waits to be activated.
    public var activationID: String
    /// When the store last confirmed the key, or, for a key not activated yet, when it was pasted.
    public var validatedAt: Date
    public var expiresAt: Date?
    /// When the store last said the key is no longer active, say after a refund. The record is kept rather
    /// than deleted, so a mistaken answer is undone by the next good check.
    public var revokedAt: Date?
    /// Activated without learning which of the key's activations were already this Mac's, as when the site couldn't
    /// be reached: the next check gives back any it finds besides this one.
    public var checkStrays: Bool?

    public init(key: String, activationID: String, validatedAt: Date, expiresAt: Date? = nil, revokedAt: Date? = nil,
                checkStrays: Bool? = nil) {
        self.key = key
        self.activationID = activationID
        self.validatedAt = validatedAt
        self.expiresAt = expiresAt
        self.revokedAt = revokedAt
        self.checkStrays = checkStrays
    }

    public var isActivated: Bool { !activationID.isEmpty }
}

public enum LicenseStatus: Equatable, Sendable {
    case unlicensed
    /// Confirmed within the last day.
    case valid
    /// Still fine, but worth confirming, or for a key pasted offline, activating, when the store can be reached.
    case needsCheck
    /// Refused by the store, expired, or pasted offline and never activated within the grace period.
    case lapsed

    /// How long a confirmed key goes before it is checked again.
    public static let recheckAfter: TimeInterval = 24 * 3600
    /// How long a key pasted while the store couldn't be reached works before it has to be activated.
    public static let unconfirmedGrace: TimeInterval = 30 * 24 * 3600

    public init(_ record: LicenseRecord?, now: Date = .now) {
        guard let record else {
            self = .unlicensed
            return
        }
        if record.revokedAt != nil {
            self = .lapsed
            return
        }
        if let expiry = record.expiresAt, expiry < now {
            self = .lapsed
            return
        }
        let age = now.timeIntervalSince(record.validatedAt)
        guard record.isActivated else {
            // A clock set back by more than a day can't be trusted to measure the grace period.
            self = age > -Self.recheckAfter && age < Self.unconfirmedGrace ? .needsCheck : .lapsed
            return
        }
        // Once the store has confirmed it, a key keeps working however long the Mac stays offline: only the store
        // saying no stops it.
        self = abs(age) < Self.recheckAfter ? .valid : .needsCheck
    }

    public var unlocksWallpaper: Bool {
        self == .valid || self == .needsCheck
    }

    /// Whether a cleaned key has the shape of Polar's keys, a prefix and a UUID, as one pasted offline must before it
    /// unlocks anything.
    public static func looksLikeKey(_ key: String) -> Bool {
        key.wholeMatch(of: /(?:[A-Z0-9]+-)?[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}/) != nil
    }

    /// Keys are pasted from an email or a web page, and come with stray spaces, line breaks, invisible characters
    /// or the words around them. Polar makes every key a prefix and a UUID in capitals, and only takes it exactly.
    public static func clean(_ key: String) -> String {
        let visible = key.unicodeScalars.filter { $0.properties.generalCategory != .format }
        // Rich text sometimes swaps hyphens for dashes that look the same.
        let words = String(String.UnicodeScalarView(visible)).uppercased().replacing(/\p{Pd}/, with: "-")
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        // A key on its own among other words, or one broken across lines.
        let shape = /(?:[A-Z0-9]+-)?[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}/
        for text in words + [words.joined()] {
            if let match = text.firstMatch(of: shape) { return String(match.output) }
        }
        return words.joined()
    }
}
