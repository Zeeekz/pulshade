import Testing
import Foundation
@testable import Pulshade

/// Saved data must never be opened by a build that doesn't know all of it: it would drop what it can't read and
/// save the rest back, and the missing parts would be gone for good. (Once, an older build did exactly that to
/// profile links.)
struct AppDataFormatTests {
    /// Every saved field, empty ones too.
    private func keys(_ value: Any) -> [String] {
        Mirror(reflecting: value).children.compactMap(\.label).map { $0.hasPrefix("_") ? String($0.dropFirst()) : $0 }.sorted()
    }

    @Test func aBuildRefusesDataSavedByANewerOne() throws {
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder.pulshade.encode(AppData())) as? [String: Any])
        json["format"] = AppData.currentFormat + 1
        let newer = try JSONSerialization.data(withJSONObject: json)
        #expect(throws: DecodingError.self) { try JSONDecoder.pulshade.decode(AppData.self, from: newer) }
        // The same data at this build's own format, and data from before there was a format, both open.
        json["format"] = AppData.currentFormat
        _ = try JSONDecoder.pulshade.decode(AppData.self, from: JSONSerialization.data(withJSONObject: json))
        json["format"] = nil
        let old = try JSONDecoder.pulshade.decode(AppData.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old.format == 0, "and keeps its own until the first unlock brings it up to date")
    }

    /// A member of a group that shares one mailbox is kept as a contact with no devices. Saved, that was an empty list,
    /// which loading took for data from before linked devices, so it looked for a `sendID` that wasn't there and the
    /// whole account refused to open ("this account's data couldn't be read") for everyone in such a group.
    @Test func aContactWithNoDevicesOpensAgain() throws {
        var member = Contact(fingerprint: "f", signingKey: Data(), agreementKey: Data(), sendID: Data(), hidden: true)
        member.devices = []
        var data = AppData()
        data.contacts = [member]
        let opened = try JSONDecoder.pulshade.decode(AppData.self, from: JSONEncoder.pulshade.encode(data))
        #expect(opened.contacts.count == 1 && opened.contacts[0].devices.isEmpty && opened.contacts[0].hidden)
    }

    /// What a build from before collectibles were removed saved, at the same format: a worn one and a list on the profile
    /// (and a persona's), the backup code, a contact's, and one shown in a chat. It opens as it is, not through the rescue
    /// (`AppData.rescue`), with nothing set aside and everything else there.
    @Test func dataSavedWithCollectiblesStillOpens() throws {
        let worn: [String: Any] = ["item": "bonfire", "serial": 12, "owner": Data(repeating: 1, count: 32).base64EncodedString(),
                                   "sig": Data(repeating: 2, count: 64).base64EncodedString(), "edition": 100]
        let collected: [String: Any] = ["badge": worn, "collectibles": [worn], "collectionCode": "ABCD-EFGH-JKMN-PQRS",
                                        "collectibleCodes": ["bonfire#12": "ABCD-EFGH-JKMN-PQRS"]]
        var data = AppData()
        data.profile = Profile(name: "Me", handle: "me")
        data.personas = [Persona(seed: Data(repeating: 3, count: 32), profile: Profile(name: "Other"))]
        data.contacts = [Contact(fingerprint: "a", name: "Ann", signingKey: Data([1]), agreementKey: Data([2]), sendID: Data([3]))]
        data.conversations = [Conversation(kind: .direct, title: "", members: ["a"],
                                           messages: [Message(sender: "a", text: "Bonfire #12"), Message(sender: "me", text: "nice")])]
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder.pulshade.encode(data)) as? [String: Any])
        #expect(json["format"] as? Int == AppData.currentFormat)
        json["profile"] = try #require(json["profile"] as? [String: Any]).merging(collected) { $1 }
        var persona = try #require((json["personas"] as? [[String: Any]])?.first)
        persona["profile"] = try #require(persona["profile"] as? [String: Any]).merging(collected) { $1 }
        json["personas"] = [persona]
        var contact = try #require((json["contacts"] as? [[String: Any]])?.first)
        contact["badge"] = worn
        contact["collectibles"] = [worn]
        json["contacts"] = [contact]
        var chat = try #require((json["conversations"] as? [[String: Any]])?.first)
        var messages = try #require(chat["messages"] as? [[String: Any]])
        messages[0]["collectible"] = worn
        chat["messages"] = messages
        json["conversations"] = [chat]

        let opened = try JSONDecoder.pulshade.decode(AppData.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(opened.setAside == nil && opened.setAsideUnseen == nil, "nothing was set aside")
        #expect(opened.profile.name == "Me" && opened.profile.handle == "me" && opened.personas.map(\.profile.name) == ["Other"])
        #expect(opened.contacts.map(\.name) == ["Ann"] && opened.contacts[0].sendID == Data([3]))
        #expect(opened.conversations.count == 1 && opened.conversations[0].messages.map(\.text) == ["Bonfire #12", "nice"])
        // Saved again, the old keys are gone.
        let saved = String(decoding: try JSONEncoder.pulshade.encode(opened), as: UTF8.self)
        #expect(!saved.contains("\"badge\"") && !saved.contains("collectible") && !saved.contains("collectionCode"))
    }

    /// Fails when a field is added to what's saved without raising `AppData.currentFormat`. Change the lists below
    /// together with it.
    @Test func changingWhatIsSavedMeansRaisingTheFormat() throws {
        #expect(AppData.currentFormat == 34)
        let app = keys(AppData())
        let profile = keys(Profile())
        #expect(app == Self.appKeys, "AppData's saved fields changed: raise AppData.currentFormat, then update this list")
        #expect(profile == Self.profileKeys, "Profile's saved fields changed: raise AppData.currentFormat, then update this list")
        let contact = keys(Contact(fingerprint: "f", signingKey: Data(), agreementKey: Data(), sendID: Data()))
        #expect(contact == Self.contactKeys, "Contact's saved fields changed: raise AppData.currentFormat, then update this list")
    }

    /// `setAside` and `setAsideUnseen` came without a format bump on purpose (see `AppData.setAside`): a build before
    /// them only drops pieces it couldn't read anyway, and a bump would lock out anyone who ends up back on that build.
    /// `awaitingKeys` and `collectWatch` joined in 31 before that format shipped, so no bump.
    static let appKeys = ["activePersona", "announcementsSeen", "autoJoins", "awaitingKeys", "backupDeleteOwed", "backupDigest", "backupSavedAt",
                          "backupStamp", "blobSpends", "blobWipes", "blocked", "blockedNames", "bornAt", "chatBackground", "chatCodes", "clipParts",
                          "collectWatch", "collectibleList", "collectibleListTag", "collectiblePictures", "collectibles", "contacts",
                          "conversations", "decoySeed", "deviceID", "deviceKey", "deviceVouch", "facade", "followsAsked", "format", "friendInvites",
                          "gifts", "groupOffers", "groupRenewAfter", "groupSecret", "handlesTidied", "hideCollection", "hybridLinks", "inviteFetches",
                          "inviteRelay", "invites", "joinAsks", "mediaFillers", "nameAlerts", "nameChain", "nameHeadMisses", "nameLetGo",
                          "nameReports", "nameSlips", "nameTrouble", "nameUnchecked", "nameUncheckedAt", "nameWaiting", "nameWitnessAsked",
                          "nameWitnessed", "namesToRelease", "outbox", "ownNameVersions", "panicSeed", "partingPosts", "pendingBackupForget",
                          "personas", "profile", "profileShared", "publicNames", "pushConfirmed", "recoveryUnsaved", "relay", "reportsCheckedAt", "reportsIssued", "requests", "scheduled", "security", "seenEnvelopes",
                          "seenNames", "sentDigests", "setAside", "setAsideUnseen", "shortLinks", "stories", "storyChoices", "theme"]
    /// `nameBadge` joined in 30 before that format shipped, so no bump.
    /// The collectible fields (`badge`, `collectibles`, `collectionCode`, `collectibleCodes`) were removed without a bump on
    /// purpose: data that still has them opens, the keys are just ignored (see `dataSavedWithCollectiblesStillOpens`).
    /// `quietHandles` joined in 33 before that format shipped, so no bump.
    static let profileKeys = ["avatar", "banner", "bio", "color", "format", "handle", "links",
                              "moreHandles", "name", "nameBadge", "notes", "quietHandles", "showcase", "updatedAt"]
    /// A contact's `moreHandles` and `claimedHandles` joined in 33 before that format shipped, so no bump.
    static let contactKeys = ["addedAt", "agreementKey", "avatar", "awaitingAcceptance", "banner", "bio", "claimedHandles", "color", "contested", "departing", "devices",
                              "fingerprint", "followLater", "formerMailboxes", "handle", "hidden", "isSelf", "knownWallets", "links", "mailboxSince", "moreHandles", "moreSpares", "movedHeard", "name", "nickname", "notes", "oldSpares", "persona", "pq", "pqCardSent", "pqCommit", "profileStamp", "receiveKey", "relay", "revoked",
                              "showcase", "signingKey", "spare", "toldPresence", "tooOld", "unlinked", "verified", "viaCode", "walletChangedAt", "wantsMyPresence"]
}
