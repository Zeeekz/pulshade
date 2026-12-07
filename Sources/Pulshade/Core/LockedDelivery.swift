import Foundation
import CryptoKit

/// Two ticks while the phone is locked, without the phone holding any keys. Each message wake-up the relay sends
/// carries a random one-time code (`c`). When the push arrives, iOS runs Pulshade's notification helper for a few
/// seconds even if the phone is locked or the app was swiped away; the helper hands the code back to the relay
/// (`/v1/rang`), which then counts the stamped mail waiting in that mailbox as having reached this phone. The sender's
/// app asks the relay about its own envelopes (`AppModel.askCollected`) and shows two ticks.
///
/// The helper opens nothing, collects nothing and signs nothing: what it gets is `HelperBundle`, the relay's address and
/// nothing else. Builds before 24 gave it this account's signing and agreement keys to confirm by itself; those are
/// overwritten at the first launch of this build (`HelperStore.forgetOldKeys`).
/// Shared by the app, its tests and the helper, so nothing here touches Tor, the vault or the chats.
struct HelperBundle: Codable, Equatable {
    /// The relay, reached directly: the helper can't run Tor.
    var relay: String
}

enum LockedDelivery {
    /// How an envelope is named, by both sides: the first 16 bytes of the SHA-256 of the envelope exactly as it sat
    /// on the relay. The sender works it out when the relay takes it; this phone when it collects it.
    static func digest(of blob: Data) -> Data { Data(SHA256.hash(data: blob).prefix(16)) }

    /// Same as `Identity.fingerprint(of:)`, without needing the rest of `Identity`.
    static func fingerprint(of signingKey: Data) -> String {
        SHA256.hash(data: signingKey).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// The one-time code a wake-up push carries for the helper to hand back, if it carries a well-formed one.
    static func wakeCode(in userInfo: [AnyHashable: Any]) -> String? {
        guard let code = userInfo["c"] as? String, code.count == 32,
              code.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return nil }
        return code
    }

    /// Whether a payload is something sent within a chat (a ratchet message), the only kind an older build's helper
    /// confirmed. A frame only ever carries a ratchet message or a story piece.
    static func isChatMessage(_ body: Data) -> Bool {
        if body.first == Frame.mark { return true }
        return body.starts(with: Data(#"{"ratchet""#.utf8))
    }

    /// `Payload.collected(digests:)` as it travels, written by hand so the helper needs no more of the app.
    static func collectedBody(_ digests: [Data]) -> Data {
        let json: [String: Any] = ["collected": ["digests": digests.map { $0.base64EncodedString() }]]
        return (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
    }
}

/// What the switch for confirming delivery while locked says, the same wherever it shows.
enum LockedDeliveryWarning {
    static let title = "Confirm delivery when locked"
    static let short = "Friends see the delivered pulse as soon as their message reaches this iPhone, even while it's locked. Nothing that can open or send your messages is kept for this: the helper only tells the server the wake-up arrived. It connects directly, so it stays off with Tor. Off, the server isn't told when your mail was collected either; friends get their ticks from your iPhone itself."
}
