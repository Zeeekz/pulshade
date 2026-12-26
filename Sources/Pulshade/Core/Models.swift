import Foundation
import SwiftUI
import CryptoKit
#if canImport(PulshadeShared)
import PulshadeShared
#endif

struct Profile: Codable, Equatable {
    var name: String = ""
    var avatar: Data?
    /// A wide picture behind your avatar, 3:1.
    var banner: Data?
    /// Your signature colour, an index into `Signature.colors`. Others see your messages glow in it.
    var color: Int?
    /// Your public @handle, if this identity is listed in the directory. Nil means private. With more than one
    /// handle in use, this is the main one: the one shown on your profile.
    var handle: String?
    /// Other @handles in use for this identity at the same time (two at most, three with the main one). Each leads
    /// to the same profile and takes chat requests. A handle belongs to the identity whose key claimed it, so it
    /// can't be moved to another persona.
    var moreHandles: [String]?
    /// Handles in use that are kept off the profile: nobody is told of them, and each one's own listing names no other.
    /// Whoever already knows one still finds the profile by it. Never the main one.
    var quietHandles: [String]?

    /// Every handle in use, the main one first.
    var activeHandles: [String] { (handle.map { [$0] } ?? []) + (moreHandles ?? []).filter { $0 != handle } }
    /// The other handles the profile shows under the main one.
    var shownExtras: [String] { (moreHandles ?? []).filter { $0 != handle && quietHandles?.contains($0) != true } }
    /// A line about you, shown on your public profile.
    var bio: String?
    /// Links and wallets, each shown as an icon on your profile.
    var links: [ProfileLink]?
    /// Text notes on your profile, public or locked with a password.
    var notes: [ProfileNote]?
    /// The collectibles you show at the top of your profile (`Collectible.id`s, up to `AppModel.showcaseLimit`), from the
    /// ones this identity holds.
    var showcase: [String]?
    /// The collectible friends see beside your name in a chat (a `Collectible.id` this identity holds).
    var nameBadge: String?
    /// When any of this last changed, so your devices can agree on the newest version.
    var updatedAt: Date?
    /// The `AppData.currentFormat` of the build that last saved this profile. Devices of one account pass profiles
    /// round, and a build that doesn't know every field would send one back without them, so a profile is only
    /// taken from a device on the same format or newer, never an older one.
    var format: Int?

    var displayName: String { name.isEmpty ? "Anonymous" : name }
}

/// Another identity of yours: its own keys, name and look, unlinkable to the others.
/// A burner is a persona with a self-destruct time.
struct Persona: Codable, Identifiable, Equatable {
    var id = UUID()
    var seed: Data
    var profile: Profile
    /// Burners destroy themselves (keys, contacts, chats) at this moment.
    var burnsAt: Date?
    var createdAt = Date()

    /// Made for a one-time chat link (yours or someone else's). Such chats never send read receipts.
    var oneTimeChat: Bool?

    var isBurner: Bool { burnsAt != nil }
}

/// A mailbox this device read a contact on before it moved to a new one. Still read: until every device of theirs has
/// written to the new one (`until` nil; a device on a build from before never moves, so the old one is read for as long
/// as the friendship lasts), then for as long as mail can wait on the relay (`until`).
struct FormerMailbox: Codable, Equatable {
    var key: Data
    var until: Date?
    /// When the move away from it was last told again to devices of theirs not yet heard on the new one
    /// (`AppModel.tendMailboxMoves`). Nil: only when it was made.
    var retold: Date? = nil
}

/// One of a person's devices, from your side: where to reach it and your encrypted session with it.
/// An envelope from a device you haven't allowed, kept as it came.
struct HeldMail: Codable, Equatable {
    var receiveKey: Data
    var blob: Data
    /// When it arrived, so the oldest can go first across a contact's devices. Nil in vaults from before this.
    var at: Date? = nil
}

struct DeviceLink: Codable {
    /// Their device's id. Empty until we've heard from it (older apps don't send one).
    var id: Data
    /// Where to drop envelopes for this device.
    var sendID: Data
    /// The ratchet once a handshake completes.
    var session: Ratchet?
    /// Our half of a handshake we started and are waiting on.
    var handshake: PendingHandshake?
    /// Our asks for keys before the current one, a few, so an answer to one that a newer ask overtook still opens the
    /// session. A phone asleep when the answer came would otherwise throw it away (see `AppModel.retryStaleHandshakes`).
    var earlierAsks: [PendingHandshake]?
    /// Its keys were dropped (an account recovery) and new ones are being fetched or asked for. Kept on disk, so an app
    /// closed part way through asks again when it next runs instead of leaving the device with no keys at all.
    var needsKeys: Bool?
    /// Things to say once the session can send. Lives in the encrypted vault.
    var pending: [PendingPayload] = []
    /// What the device calls itself (your own linked devices only).
    var name: String?
    /// Your own account's device that introduced itself here without this device having approved it (another of
    /// your devices may have). Shown as a warning in the device list until you confirm or remove it. Nil otherwise,
    /// and for anything saved before this existed. On a contact's device: added while "ask before new devices"
    /// (`SecuritySettings.holdNewDevices`) was on and not allowed yet, so nothing is sent to it; what's for it waits in
    /// `pending` until you allow it.
    var unconfirmed: Bool?
    /// What a held friend's device (`unconfirmed`) sent, still sealed, opened only once you allow it. The newest
    /// `AppModel.maxHeldMail` at most.
    var heldMail: [HeldMail]?
    /// The device that approved this one opens the session; until it does, don't open a competing one.
    var awaitingHello: Bool?
    /// The handshake behind the current session, so a redelivered copy is recognised and ignored.
    var acceptedHello: Data?
    /// When they sent that handshake, by their clock: an ask of theirs sent before it was overtaken by it and is ignored if
    /// it turns up late, instead of replacing newer keys with ones they've moved on from.
    var acceptedHelloAt: Date?
    /// When this device made the ask behind the current session: an answer to an older ask that turns up afterwards is
    /// ignored, for the same reason.
    var sessionAskAt: Date?
    /// Their app reads framed messages (it said so on what it last sent), so big ones go to it without the base64
    /// bloat. Nil for an app from before, which gets everything the old way.
    var readsFrames: Bool?
    /// Their app reads files kept on the relay. Nil for an app from before.
    var readsAttachments: Bool?
    /// Their app takes spare keys (`SpareSlot`): this device leaves them one, and takes theirs. Nil for an app from before.
    var takesSpares: Bool?
    /// Their app takes part in groups that share one mailbox. Nil for an app from before.
    var readsSharedGroups: Bool?
    /// Their app takes photos, voice notes and photo stories as a pointer to a copy on the relay. Nil for an app from before.
    var readsMediaBlobs: Bool?
    /// Their app takes part in channels that share one mailbox. Nil for an app from before.
    var readsChannels: Bool?
    /// Their app shows gifts of collectibles and opens them. Nil for an app from before, which is never sent one.
    var readsGifts: Bool?
    /// Their app takes a newcomer's earlier group posts as their authors signed them (`Payload.groupHistory`). Nil for an
    /// app from before, which is sent none.
    var readsSignedHistory: Bool?
    /// Their app reads pinned messages and votes on polls (`Payload.pin`, `Payload.pollVote`). Nil for an app from
    /// before, which is sent neither in a direct chat.
    var readsPinsAndPolls: Bool?
    /// The pins and votes kept back while their app couldn't read them were sent to this device (`tellPinsAndVotes`):
    /// that happens once. Nil until then, and in data saved before this.
    var toldPinsAndVotes: Bool?
    /// Their app is from before the sparse post-quantum ratchet (bit 7 of what it can read; its messages say so too),
    /// so nothing is sent to it and nothing of its is read, until it updates. Nil: it isn't known to be.
    var needsUpdate: Bool?
    /// When this device answered that device's spare key, by the relay's clock: a hello of theirs sent before then was
    /// overtaken by the answer and isn't taken. Cleared once keys are opened any other way.
    var spareTakenAt: Date?
    /// When this device answered a handshake of ours, by its own clock. A hello of theirs sent no later than this
    /// crossed ours on the way and is not taken (it would replace the session this answer opened).
    var answeredAt: Date?
    /// When something last arrived from this device. One that has been silent for a month while another of the same
    /// person's devices still talks is left out of sending (see `AppModel.isDormant`) until it's heard from again.
    var lastHeard: Date?
    /// The pin of this device's own keys (`DeviceKeyCard.pin`), taken the first time it proved them in a handshake.
    /// Keys that differ later make it a new device: said in the chat, and held if you ask before new devices.
    var keyPin: Data?

    init(id: Data = Data(), sendID: Data) {
        self.id = id
        self.sendID = sendID
    }
}

/// A device a contact's account took off its list (`Payload.devicesUnlinked`): never written to or read from again, and
/// never taken back under this id or these keys. Coming back needs new device keys, which makes it a new device.
struct RevokedDevice: Codable {
    var id: Data
    /// The keys it had, when known, so the same device under another id isn't taken either.
    var pin: Data?
    /// Which of their devices said so. Nil when another of your devices passed it on.
    var by: Data?
    var at: Date
    /// Its session, kept a while only to read one thing from it: the same removal the other way round (`by` taken off
    /// by this device), which makes it a contest (`Contact.contested`). Nothing is ever sent on it.
    var session: Ratchet?
}

/// Someone whose keys you hold: one account, with one or more devices. `hidden` peers came from a group
/// or channel roster and aren't in your contacts list. Your own other devices live in a hidden contact
/// with `isSelf` set.
struct Contact: Codable, Identifiable {
    var id: String { fingerprint }
    var fingerprint: String
    /// The name they chose for themselves.
    var name: String = ""
    /// A local name only you see. Wins over `name` when set.
    var nickname: String = ""
    var avatar: Data?
    var banner: Data?
    /// Their chosen signature colour.
    var color: Int?
    /// A line about them, from their profile.
    var bio: String?
    /// Their links and wallets, checked when they arrived.
    var links: [ProfileLink]?
    /// When a wallet address they had already shown last changed. Nil if it never has.
    var walletChangedAt: Date?
    /// The last address they showed for each kind of wallet, kept after they take it down, so a new one later warns even
    /// after a gap (an account taken over can't wait out the warning).
    var knownWallets: [String: String]?
    /// The stamp of the newest profile taken from them (`Payload.profile`'s `stamp`): an older one arriving late is ignored.
    var profileStamp: UInt64?
    /// Their text notes, checked when they arrived.
    var notes: [ProfileNote]?
    /// The collectibles they show, as they sent them (checked in shape). Only the copies genuine for their key are ever
    /// shown (checked when drawn, against the list's issuer key at the time).
    var showcase: Showcase?
    /// Their public @handle, shown only once the directory confirmed it's signed by their key.
    var handle: String?
    /// Their other @handles in use, each kept only once the directory confirmed it the same way.
    var moreHandles: [String]? = nil
    /// The other handles their newest profile says they use, checked or not. One not in `moreHandles` yet is still to be
    /// checked, which is done again at the next unlock if the app closed first.
    var claimedHandles: [String]? = nil
    /// You checked their safety code in person.
    var verified = false
    var signingKey: Data
    var agreementKey: Data
    /// Their devices. The first one is where a new contact starts.
    var devices: [DeviceLink]
    /// The mailbox this device reads their envelopes from (all their devices write to it).
    var receiveKey: Data?
    /// The relay both mailboxes live on. Nil means your default relay.
    var relay: String?
    var hidden = false
    /// Your own linked devices, for keeping them in sync.
    var isSelf = false
    /// You sent them a request that they haven't accepted yet.
    var awaitingAcceptance = false
    /// They asked for your online status (nil: they haven't), and whether you last told them you want theirs.
    var wantsMyPresence: Bool?
    var toldPresence: Bool?
    var addedAt = Date()
    /// Which of your personas knows them. Nil is your main identity.
    var persona: UUID?
    /// The spare key this device has left for them on the relay (see `SpareSlot`), and ones it replaced lately,
    /// still honoured for a while.
    var spare: SpareKey?
    var oldSpares: [SpareKey]?
    /// Its other spares for them: the second one-time one and the last-resort one (see `SpareSlot.Slot`).
    var moreSpares: [SpareKey]?
    /// You removed them, but the notice that tells their app is still waiting for chat keys, so the record stays (hidden)
    /// until it has gone, or two weeks have passed.
    var departing: Date?
    /// Their post-quantum keys, pinned from the first card that verified (see `PQCard`). From then on only envelopes sealed
    /// to them with these, and signed by them where it counts, are accepted: a classical-only envelope from them is refused.
    /// Nil until they've sent one. The keys come from their seed, so they never change for the same account.
    var pq: PQPin?
    /// What the invite you used to add them committed their post-quantum keys to (`PQPin.commitment`). Until `pq` is set,
    /// the first card is accepted only if its keys match this; nil for someone who didn't come by an invite.
    var pqCommit: Data?
    /// Codes of more of their channels you followed before they answered the first: each hello waits until their
    /// post-quantum keys are known, since a second classical hello would be turned away once the first is read.
    var followLater: [String]?
    /// They have this account's post-quantum card (sent in a hello, a request or an introduction, or they've sealed an
    /// envelope to us, which they can only do with it), so envelopes to them needn't carry it.
    var pqCardSent: Bool?
    /// An envelope from them arrived in the old classical form, so their app is too old: nothing from it is read. When it
    /// last did, so you're told once, not each time.
    var tooOld: Date?
    /// Devices their account unlinked (`RevokedDevice`), the newest `AppModel.maxRevoked` at most.
    var revoked: [RevokedDevice]?
    /// Two of their devices unlinked each other (a phone that was taken, say, against the one it was taken from): both
    /// were dropped, the safety code counts as unchecked, and any new device of theirs is held until you allow it.
    var contested: Date?
    /// When their account last unlinked a device (`Payload.devicesUnlinked`, from a device of theirs still linked). From
    /// then on a new device of theirs is held until you allow it, unless a device of theirs you still trust vouches for it
    /// (`DeviceVouch`): a device they unlinked still holds the account's keys and could otherwise come back as a new one.
    var unlinked: Date?
    /// The channel whose code they said hello on, when that's all this device knows them by. Someone who never got in is
    /// let go once their invite has run out (three days), and only so many such strangers are kept for each channel (a flood of throwaway accounts
    /// can't fill the vault).
    var viaCode: UUID?
    /// When this device started reading them on `receiveKey`. Each week it moves to a fresh mailbox (`AppModel.tendMailboxes`)
    /// so the relay can't follow one pair of mailboxes for the life of a friendship. Nil until first looked at.
    var mailboxSince: Date?
    /// Mailboxes this device read them on before, still read until they're done with (`FormerMailbox`).
    var formerMailboxes: [FormerMailbox]?
    /// Their devices heard from on `receiveKey` since the last move: once every one has, the mailbox before is let go
    /// of when the mail it may still hold has run out.
    var movedHeard: [Data]?

    /// Where a new contact starts: their first device's mailbox.
    var sendID: Data {
        get { devices.first?.sendID ?? Data() }
        set {
            if devices.isEmpty { devices = [DeviceLink(sendID: newValue)] } else { devices[0].sendID = newValue }
        }
    }

    init(fingerprint: String, name: String = "", nickname: String = "", avatar: Data? = nil, signingKey: Data,
         agreementKey: Data, sendID: Data, receiveKey: Data? = nil, hidden: Bool = false, device: Data = Data()) {
        self.fingerprint = fingerprint
        self.name = name
        self.nickname = nickname
        self.avatar = avatar
        self.signingKey = signingKey
        self.agreementKey = agreementKey
        devices = [DeviceLink(id: device, sendID: sendID)]
        self.receiveKey = receiveKey
        self.hidden = hidden
    }

    private enum CodingKeys: String, CodingKey {
        case fingerprint, name, nickname, avatar, banner, color, bio, links, walletChangedAt, knownWallets, profileStamp, notes, showcase, handle, moreHandles, claimedHandles, verified, signingKey, agreementKey, devices, receiveKey, relay
        case hidden, isSelf, awaitingAcceptance, addedAt, persona, wantsMyPresence, toldPresence, spare, oldSpares, moreSpares, departing, pq, pqCommit, pqCardSent, tooOld, revoked, contested, unlinked
        case viaCode, mailboxSince, formerMailboxes, movedHeard
        // Single-device fields from before linked devices.
        case sendID, session, handshake, pending
    }

    /// Tolerates fields added after a vault was written, so upgrades don't drop contacts.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fingerprint = try c.decode(String.self, forKey: .fingerprint)
        signingKey = try c.decode(Data.self, forKey: .signingKey)
        agreementKey = try c.decode(Data.self, forKey: .agreementKey)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        nickname = try c.decodeIfPresent(String.self, forKey: .nickname) ?? ""
        avatar = try c.decodeIfPresent(Data.self, forKey: .avatar)
        banner = try c.decodeIfPresent(Data.self, forKey: .banner)
        color = try c.decodeIfPresent(Int.self, forKey: .color)
        bio = try c.decodeIfPresent(String.self, forKey: .bio)
        links = try? c.decodeIfPresent([ProfileLink].self, forKey: .links)
        walletChangedAt = try? c.decodeIfPresent(Date.self, forKey: .walletChangedAt)
        knownWallets = try? c.decodeIfPresent([String: String].self, forKey: .knownWallets)
        profileStamp = try? c.decodeIfPresent(UInt64.self, forKey: .profileStamp)
        notes = try? c.decodeIfPresent([ProfileNote].self, forKey: .notes)
        showcase = try? c.decodeIfPresent(Showcase.self, forKey: .showcase)
        handle = try c.decodeIfPresent(String.self, forKey: .handle)
        moreHandles = try c.decodeIfPresent([String].self, forKey: .moreHandles)
        claimedHandles = try? c.decodeIfPresent([String].self, forKey: .claimedHandles)
        verified = try c.decodeIfPresent(Bool.self, forKey: .verified) ?? false
        receiveKey = try c.decodeIfPresent(Data.self, forKey: .receiveKey)
        relay = try c.decodeIfPresent(String.self, forKey: .relay)
        hidden = try c.decodeIfPresent(Bool.self, forKey: .hidden) ?? false
        isSelf = try c.decodeIfPresent(Bool.self, forKey: .isSelf) ?? false
        awaitingAcceptance = try c.decodeIfPresent(Bool.self, forKey: .awaitingAcceptance) ?? false
        persona = try c.decodeIfPresent(UUID.self, forKey: .persona)
        wantsMyPresence = try c.decodeIfPresent(Bool.self, forKey: .wantsMyPresence)
        toldPresence = try c.decodeIfPresent(Bool.self, forKey: .toldPresence)
        spare = try? c.decodeIfPresent(SpareKey.self, forKey: .spare)
        oldSpares = try? c.decodeIfPresent([SpareKey].self, forKey: .oldSpares)
        moreSpares = try? c.decodeIfPresent([SpareKey].self, forKey: .moreSpares)
        departing = try? c.decodeIfPresent(Date.self, forKey: .departing)
        pq = try? c.decodeIfPresent(PQPin.self, forKey: .pq)
        pqCommit = try? c.decodeIfPresent(Data.self, forKey: .pqCommit)
        pqCardSent = try? c.decodeIfPresent(Bool.self, forKey: .pqCardSent)
        tooOld = try? c.decodeIfPresent(Date.self, forKey: .tooOld)
        revoked = try? c.decodeIfPresent([RevokedDevice].self, forKey: .revoked)
        contested = try? c.decodeIfPresent(Date.self, forKey: .contested)
        unlinked = try? c.decodeIfPresent(Date.self, forKey: .unlinked)
        viaCode = try? c.decodeIfPresent(UUID.self, forKey: .viaCode)
        mailboxSince = try? c.decodeIfPresent(Date.self, forKey: .mailboxSince)
        formerMailboxes = try? c.decodeIfPresent([FormerMailbox].self, forKey: .formerMailboxes)
        movedHeard = try? c.decodeIfPresent([Data].self, forKey: .movedHeard)
        addedAt = try c.decodeIfPresent(Date.self, forKey: .addedAt) ?? Date()
        // A saved list of devices is taken as it is, even an empty one: your own entry once the last linked device leaves,
        // and the members of a group that shares one mailbox, who are never written to directly. (An empty list used to
        // fall through to the old single-device form below and stop the whole account opening.)
        if let devices = try? c.decodeIfPresent([DeviceLink].self, forKey: .devices) {
            self.devices = devices
        } else if !c.contains(.sendID) {
            devices = []
        } else {
            var link = DeviceLink(sendID: try c.decode(Data.self, forKey: .sendID))
            link.session = try? c.decodeIfPresent(Ratchet.self, forKey: .session)
            link.handshake = try? c.decodeIfPresent(PendingHandshake.self, forKey: .handshake)
            link.pending = (try? c.decodeIfPresent([PendingPayload].self, forKey: .pending)) ?? []
            devices = [link]
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(fingerprint, forKey: .fingerprint)
        try c.encode(name, forKey: .name)
        try c.encode(nickname, forKey: .nickname)
        try c.encodeIfPresent(avatar, forKey: .avatar)
        try c.encodeIfPresent(banner, forKey: .banner)
        try c.encodeIfPresent(color, forKey: .color)
        try c.encodeIfPresent(bio, forKey: .bio)
        try c.encodeIfPresent(links, forKey: .links)
        try c.encodeIfPresent(walletChangedAt, forKey: .walletChangedAt)
        try c.encodeIfPresent(knownWallets, forKey: .knownWallets)
        try c.encodeIfPresent(profileStamp, forKey: .profileStamp)
        try c.encodeIfPresent(notes, forKey: .notes)
        try c.encodeIfPresent(showcase, forKey: .showcase)
        try c.encodeIfPresent(handle, forKey: .handle)
        try c.encodeIfPresent(moreHandles, forKey: .moreHandles)
        try c.encodeIfPresent(claimedHandles, forKey: .claimedHandles)
        try c.encode(verified, forKey: .verified)
        try c.encode(signingKey, forKey: .signingKey)
        try c.encode(agreementKey, forKey: .agreementKey)
        try c.encode(devices, forKey: .devices)
        try c.encodeIfPresent(receiveKey, forKey: .receiveKey)
        try c.encodeIfPresent(mailboxSince, forKey: .mailboxSince)
        try c.encodeIfPresent(formerMailboxes, forKey: .formerMailboxes)
        try c.encodeIfPresent(movedHeard, forKey: .movedHeard)
        try c.encodeIfPresent(relay, forKey: .relay)
        try c.encode(hidden, forKey: .hidden)
        try c.encode(isSelf, forKey: .isSelf)
        try c.encode(awaitingAcceptance, forKey: .awaitingAcceptance)
        try c.encode(addedAt, forKey: .addedAt)
        try c.encodeIfPresent(persona, forKey: .persona)
        try c.encodeIfPresent(wantsMyPresence, forKey: .wantsMyPresence)
        try c.encodeIfPresent(toldPresence, forKey: .toldPresence)
        try c.encodeIfPresent(spare, forKey: .spare)
        try c.encodeIfPresent(oldSpares, forKey: .oldSpares)
        try c.encodeIfPresent(moreSpares, forKey: .moreSpares)
        try c.encodeIfPresent(departing, forKey: .departing)
        try c.encodeIfPresent(pq, forKey: .pq)
        try c.encodeIfPresent(pqCommit, forKey: .pqCommit)
        try c.encodeIfPresent(pqCardSent, forKey: .pqCardSent)
        try c.encodeIfPresent(tooOld, forKey: .tooOld)
        try c.encodeIfPresent(revoked, forKey: .revoked)
        try c.encodeIfPresent(contested, forKey: .contested)
        try c.encodeIfPresent(unlinked, forKey: .unlinked)
        try c.encodeIfPresent(viaCode, forKey: .viaCode)
    }

    var displayName: String {
        if !nickname.isEmpty { return nickname }
        return name.isEmpty ? "Anonymous" : name
    }
}

/// An invite you handed out and are waiting on. Contact invites are used once;
/// channel invites stay open for anyone who has them.
struct OpenInvite: Codable, Identifiable {
    var id: Data { receiveKey }
    var receiveKey: Data
    var channel: UUID?
    var createdAt = Date()
    /// The persona this invite introduces. Nil is your main identity.
    var persona: UUID?
    /// The relay its mailbox lives on. Nil means your default relay.
    var relay: String?
    /// The mailbox behind a public profile: reusable, and hellos arriving on it become requests.
    var isPublic = false
    /// When a public mailbox that's been replaced stops being read. Until then, requests already sent to it still arrive.
    var retiresAt: Date?
    /// Its link was copied or shared out of the app, where other apps and servers can read it: whoever uses it arrives
    /// as a message request, not as a contact. A code only shown on screen and scanned adds them at once.
    var sentOut: Bool? = false

    init(receiveKey: Data, channel: UUID? = nil, persona: UUID? = nil, relay: String? = nil, isPublic: Bool = false) {
        self.receiveKey = receiveKey
        self.channel = channel
        self.persona = persona
        self.relay = relay
        self.isPublic = isPublic
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        receiveKey = try c.decode(Data.self, forKey: .receiveKey)
        channel = try c.decodeIfPresent(UUID.self, forKey: .channel)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        persona = try c.decodeIfPresent(UUID.self, forKey: .persona)
        relay = try c.decodeIfPresent(String.self, forKey: .relay)
        isPublic = try c.decodeIfPresent(Bool.self, forKey: .isPublic) ?? false
        retiresAt = try c.decodeIfPresent(Date.self, forKey: .retiresAt)
        sentOut = try c.decodeIfPresent(Bool.self, forKey: .sentOut)
    }
}

/// Someone who found your public profile and wants to talk. Nothing is set up until you accept.

/// What a sealed invite to be friends carries: a one-time invite code for the sender's account, and a note.
struct FriendInviteBody: Codable, Equatable {
    var code: String
    var note: String?
}

/// Someone you share a group with (but aren't friends with) invited you to be friends. Accepting uses their invite code,
/// the same as scanning it.
struct GroupFriendInvite: Codable, Identifiable, Equatable {
    var id = UUID()
    /// Which of your personas they asked, and the group it came through.
    var persona: UUID?
    var group: UUID?
    var groupTitle: String
    /// Who they are in that group, as this device knows them.
    var from: String
    var name: String
    var avatar: Data?
    var code: String
    var note: String?
    var at = Date()

    static let max = 50
}

/// A channel code you followed: its tag (`Invite.codeTag`), which that channel's invite carries, and when. `channel` is
/// the code's commitment to its channel (`Invite.channelCommit`); codes from before have none.
struct FollowedCode: Codable, Equatable {
    var tag: Data
    var at: Date
    var channel: Data? = nil
}

/// Someone invited you to a group or channel you aren't in. Nothing is joined, no card goes back, and nobody becomes the
/// one a channel is followed through, until you say yes.
struct GroupOffer: Codable, Identifiable, Equatable {
    var id = UUID()
    var persona: UUID?
    var from: String
    var name: String
    var avatar: Data?
    var title: String
    var invite: GroupInvite
    var at = Date()

    /// Most kept, and most from one person.
    static let max = 20
    static let perSender = 3
    /// A little under the three days an invite lasts on the inviter's side (`AppModel.inviteLife`), so a yes near the
    /// end (to one that took a while to arrive) still reaches them in time to be let in.
    static let life: TimeInterval = 2 * 86_400
}

struct FriendRequest: Codable, Identifiable, Equatable {
    var id = UUID()
    var fingerprint: String
    var card: PeerCard
    var handshake: SessionInit
    var note: String
    var receivedAt = Date()
    /// Which of your personas they asked for.
    var persona: UUID?
    /// The device that asked.
    var device: Data?
}

enum ConversationKind: String, Codable, CaseIterable, Identifiable {
    /// `broadcast` lists can no longer be made (channels do the same job); ones made before still open and work.
    case direct, group, channel, broadcast
    var id: String { rawValue }

    /// What New offers.
    static let creatable: [ConversationKind] = [.direct, .group, .channel]

    var symbol: String {
        switch self {
        case .direct: "person.fill"
        case .group: "person.3.fill"
        case .channel: "megaphone.fill"
        case .broadcast: "dot.radiowaves.left.and.right"
        }
    }

    var label: String {
        switch self {
        case .direct: "Chat"
        case .group: "Group"
        case .channel: "Channel"
        case .broadcast: "Broadcast"
        }
    }

    /// The word for it in a sentence ("this channel", "the group"): anything that isn't a channel is called a group.
    var noun: String { self == .channel ? "channel" : "group" }
}

enum MessageStatus: String, Codable {
    /// Sealed and waiting on this iPhone until the relay takes it.
    case queued
    /// The relay has it.
    case sent
    /// The recipient's device opened it.
    case delivered
    /// The recipient has seen it in the open chat.
    case read

    var symbol: String {
        switch self {
        case .queued: "clock"
        case .sent: "checkmark"
        case .delivered: "checkmark.circle"
        case .read: "checkmark.circle.fill"
        }
    }

    /// How far along it is. A message only ever moves forward, whatever order receipts arrive in.
    var rank: Int {
        switch self {
        case .queued: 0
        case .sent: 1
        case .delivered: 2
        case .read: 3
        }
    }
}

/// Where a message you sent has got to, as Pulshade's own mark, a pulse line: flat while it waits, one small bump
/// once the relay has it, a full heartbeat once it reached them, and the heartbeat in blue once they've read it (it
/// beats once as it turns). Takes its colour from where it sits, except when read: then a blue chosen for the theme
/// and for what's behind it (`Backdrop`), so it reads on every bubble.
struct StatusTicks: View {
    @Environment(\.theme) private var theme
    var status: MessageStatus
    /// The size of a tick.
    var size: CGFloat = 10
    var on: Backdrop = .plain

    /// What the ticks are drawn over.
    enum Backdrop {
        /// The chat or the chat list: the theme's own background.
        case plain
        /// Your own bubble.
        case bubble
        /// A dark wash over a photo or a card.
        case dark
    }

    /// The blue of read ticks. A WhatsApp-like blue wherever the background allows; on your own bubble, whose colour
    /// differs by theme, a blue that stands apart from it.
    static func readBlue(_ theme: Theme, on backdrop: Backdrop) -> Color {
        switch backdrop {
        case .dark: .hex(0x53BDEB)
        case .plain: theme.scheme == .light ? .hex(0x0A84FF) : .hex(0x53BDEB)
        case .bubble: theme.id == Theme.light.id ? .hex(0x1247C9) : .hex(0x7CD4FF)
        }
    }

    var body: some View {
        StatusPulse(status: status)
            .stroke(style: StrokeStyle(lineWidth: size * (status == .read ? 0.17 : 0.14), lineCap: .round, lineJoin: .round))
            .frame(width: size * 2, height: size)
            .opacity(status == .queued ? 0.55 : 1)
            .scaleEffect(beating ? 1.35 : 1)
            .modifier(ReadColour(colour: status == .read ? Self.readBlue(theme, on: on) : nil))
            .accessibilityElement()
            .accessibilityLabel(label)
            .onChange(of: status) { _, new in
                guard new == .read else { return }
                withAnimation(.easeOut(duration: 0.12)) { beating = true }
                withAnimation(.spring(duration: 0.35, bounce: 0.5).delay(0.12)) { beating = false }
            }
    }

    @State private var beating = false

    private var label: String {
        switch status {
        case .queued: "Waiting to send"
        case .sent: "Sent"
        case .delivered: "Delivered"
        case .read: "Read"
        }
    }

    private struct ReadColour: ViewModifier {
        var colour: Color?
        func body(content: Content) -> some View {
            if let colour { content.foregroundStyle(colour) } else { content }
        }
    }
}

/// The line `StatusTicks` draws: flat, a small bump, or a heartbeat.
struct StatusPulse: Shape {
    var status: MessageStatus

    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        let base = rect.minY + h * 0.62
        func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + w * x, y: rect.minY + h * y) }
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: base))
        switch status {
        case .queued: break
        case .sent:
            path.addLine(to: CGPoint(x: rect.minX + w * 0.36, y: base))
            path.addLine(to: at(0.5, 0.26))
            path.addLine(to: CGPoint(x: rect.minX + w * 0.64, y: base))
        case .delivered, .read:
            path.addLine(to: CGPoint(x: rect.minX + w * 0.24, y: base))
            path.addLine(to: at(0.33, 0.42))
            path.addLine(to: at(0.45, 0.04))
            path.addLine(to: at(0.6, 0.96))
            path.addLine(to: at(0.7, 0.5))
            path.addLine(to: CGPoint(x: rect.minX + w * 0.76, y: base))
        }
        path.addLine(to: CGPoint(x: rect.maxX, y: base))
        return path
    }
}

/// A recorded voice note. Lives only in memory and in the encrypted vault, never as a loose file.
struct VoiceNote: Codable, Equatable {
    var audio: Data
    /// Where the sound lives when it is in the sealed media pool; `audio` is then empty.
    var audioFile: MediaFileRef? = nil
    var duration: TimeInterval
    /// 0...255 loudness samples for drawing the waveform.
    var levels: [UInt8]

    /// The longest a voice note is taken to be, and the most loudness samples kept: what a sender claims is not
    /// trusted, since a length that isn't a real number (or is absurdly large) can't be shown and stops the app.
    static let longest: TimeInterval = 6 * 3600
    static let mostLevels = 512

    /// What someone sent, with its claimed length and samples brought within bounds.
    var checked: VoiceNote {
        VoiceNote(audio: audio, duration: duration.isFinite ? min(max(duration, 0), Self.longest) : 0,
                  levels: Array(levels.prefix(Self.mostLevels)))
    }
}

/// The message a reply quotes: enough to show it even if the original has gone.
struct ReplyRef: Codable, Equatable {
    var id: UUID
    /// Who wrote the quoted message: a fingerprint, or "me".
    var author: String
    var snippet: String
    /// A small picture of what's quoted, for a story liked or replied to (it's gone by the time anyone scrolls
    /// back). Builds from before it show the words alone.
    var picture: Data? = nil

    /// Pictures bigger than this, or that aren't pictures, are left off what arrives.
    static let maxPicture = 48_000
}

/// A link preview, built on the sender's iPhone and sent inside the encrypted message,
/// so whoever receives it never contacts the website.
struct LinkPreview: Codable, Equatable {
    var url: String
    var title: String?
    var site: String?
    var image: Data?
}

struct Message: Codable, Identifiable, Equatable {
    var id = UUID()
    /// Fingerprint of the sender, "me", or "system" for timeline notes.
    var sender: String
    var text: String
    var image: Data?
    /// Where a photo lives in the sealed media pool; `image` is then empty.
    var imageFile: MediaFileRef? = nil
    var voice: VoiceNote?
    var date = Date()
    var status: MessageStatus = .queued
    /// When it disappears from this device, if the chat has a timer. Your own: counted from when you sent it.
    var expiresAt: Date?
    /// A received message whose timer hasn't started: how long it stays once you have seen it (`AppModel.startTimers`).
    /// Counted from when it was sent, as it used to be, a message that took a while to arrive showed for a moment and
    /// went, or never showed at all.
    var expiresAfter: TimeInterval? = nil
    /// On a timer, started or not.
    var hasTimer: Bool { expiresAt != nil || expiresAfter != nil }
    /// Who reacted with what: fingerprint or "me" → emoji.
    var reactions: [String: String] = [:]
    var reply: ReplyRef?
    var preview: LinkPreview?
    /// A video's clip. Nil when the message isn't a video; empty while its pieces are still arriving (`image` is a
    /// still from it meanwhile). A whole clip lives in the pool and leaves `video` empty with a
    /// `videoFile` reference.
    var video: Data?
    var videoFile: MediaFileRef? = nil
    /// How long the video runs.
    var clipSeconds: Double?
    /// A note of the sender's profile, shown as a card: only its title travels. Opening it reads the note from their
    /// profile, behind its password or the access they gave.
    var note: NoteCard?
    /// People @-mentioned in a group message. On a received message your own mention names "me".
    var mentions: [Mention] = []
    /// A file kept on the relay, sealed: this message holds only where it is and the key. Opened in memory when tapped.
    var attachment: Attachment?
    /// For one of your messages in a group: the members whose device has confirmed it. Nil for a direct chat or
    /// channel, where one receipt covers everyone, and for messages from before this, which confirmed once for all.
    var deliveredTo: [String]?
    /// Its sender asked that it isn't forwarded (see `WireMessage.noForward`).
    var noForward: Bool?
    /// Forwarded from another chat; nothing says from where.
    var forwarded: Bool?
    /// A photo or voice note whose bytes are still on their way (from the relay, or in pieces): what's here until then
    /// is a tiny preview, or a voice note's length and waveform without its sound.
    var awaiting: Attachment.Kind?
    /// Received media that was not stored because this device is holding too much already. The words remain.
    var mediaDropped: Bool? = nil
    /// A dropped item that can no longer be fetched: the sender no longer has it, or it would not fit even on request.
    var mediaGone: Bool? = nil
    /// A collectible given in this chat, shown as a card (`GiftCard`). The token that opens it is kept apart, in
    /// `AppData.gifts`.
    var gift: GiftCard? = nil
    /// In a group or channel: this post as its author signed it in the mailbox, and their signed pointer to its photo,
    /// voice note or video when that followed on its own (`SignedGroupPost`). Kept for the newest posts only
    /// (`ChannelHistory.maxPosts`), to hand a newcomer posts they can check (`Payload.groupHistory`). Nil on posts from
    /// before build 24, which are never handed on.
    var signedPost: SignedGroupPost? = nil
    var signedMedia: SignedGroupPost? = nil
    /// On one of your messages: when the relay took it, when their device confirmed it, and when they read it (only
    /// with read receipts on, on both sides). Shown by holding the message and choosing Info. Kept in the vault like the
    /// rest of the message; nil on messages from before build 24 and for steps not reached yet.
    var sentAt: Date? = nil
    var deliveredAt: Date? = nil
    var readAt: Date? = nil
    /// When the relay said it reached their phone (`AppModel.askCollected`): picked up, or woken for while locked. Shown as
    /// two ticks, but `status` stays where it is: only their app's own receipt says it could be opened, and until then it
    /// is still sent again when due.
    var reachedAt: Date? = nil
    /// On one of your messages: when it was last sent again because no receipt came, and how far it has got in the
    /// timetable for that (`AppModel.resendGaps`). Kept with the message, so a lock or a launch doesn't start the wait over.
    var resentAt: Date? = nil
    var resends: Int? = nil
    /// On a file of yours: true once it was all on the relay and its pointer went out (`AppModel.finishUpload`). Until
    /// then (false) there's nothing to send again: the pointer would name a file that isn't (all) there. Nil on files from
    /// before build 26, which count as uploaded: their pointers may already be waiting to go.
    var fileUploaded: Bool? = nil
    /// On a file of yours: each person's token for collecting it (by `AppModel.personKey`), so a copy sent again still
    /// lets the relay erase the file once they all have it.
    var readerTokens: [String: Data]? = nil
    /// A poll: what was asked, and who answered what (`Poll`). `text` holds the same question and options in plain
    /// words, for search, copying and forwarding. Nil on anything that isn't a poll.
    var poll: Poll? = nil

    /// What the ticks show: delivered once the relay said it reached their phone, even before their app's receipt.
    var shownStatus: MessageStatus { status == .sent && reachedAt != nil ? .delivered : status }
    /// When it was delivered, the earlier of the relay's word and their app's receipt.
    var shownDeliveredAt: Date? { [deliveredAt, reachedAt].compactMap { $0 }.min() }

    /// Moves a message of yours on to `status`, noting when each step was first reached. Never moves it back.
    mutating func advance(to new: MessageStatus, at now: Date = Date()) {
        guard new.rank > status.rank else { return }
        status = new
        // A later step implies the earlier ones: a read receipt that arrives first also says it was delivered.
        if new.rank >= MessageStatus.sent.rank, sentAt == nil { sentAt = now }
        if new.rank >= MessageStatus.delivered.rank, deliveredAt == nil { deliveredAt = now }
        if new == .read, readAt == nil { readAt = now }
    }

    var isVideo: Bool { video != nil || videoFile != nil }
    /// Whether this message @-mentions you.
    var mentionsMe: Bool { mentions.contains { $0.fingerprint == "me" } }
    var isMine: Bool { sender == "me" }
    var isSystem: Bool { sender == "system" }

    init(id: UUID = UUID(), sender: String, text: String, image: Data? = nil, voice: VoiceNote? = nil, date: Date = Date(),
         status: MessageStatus = .queued, expiresAt: Date? = nil, reply: ReplyRef? = nil, preview: LinkPreview? = nil) {
        self.reply = reply
        self.preview = preview
        self.id = id
        self.sender = sender
        self.text = text
        self.image = image
        self.voice = voice
        self.date = date
        self.status = status
        self.expiresAt = expiresAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        sender = try c.decode(String.self, forKey: .sender)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        image = try c.decodeIfPresent(Data.self, forKey: .image)
        voice = try c.decodeIfPresent(VoiceNote.self, forKey: .voice)
        date = try c.decodeIfPresent(Date.self, forKey: .date) ?? Date()
        status = try c.decodeIfPresent(MessageStatus.self, forKey: .status) ?? .sent
        expiresAt = try c.decodeIfPresent(Date.self, forKey: .expiresAt)
        expiresAfter = try? c.decodeIfPresent(TimeInterval.self, forKey: .expiresAfter)
        reactions = try c.decodeIfPresent([String: String].self, forKey: .reactions) ?? [:]
        reply = try? c.decodeIfPresent(ReplyRef.self, forKey: .reply)
        preview = try? c.decodeIfPresent(LinkPreview.self, forKey: .preview)
        video = try? c.decodeIfPresent(Data.self, forKey: .video)
        imageFile = try? c.decodeIfPresent(MediaFileRef.self, forKey: .imageFile)
        videoFile = try? c.decodeIfPresent(MediaFileRef.self, forKey: .videoFile)
        clipSeconds = try? c.decodeIfPresent(Double.self, forKey: .clipSeconds)
        note = try? c.decodeIfPresent(NoteCard.self, forKey: .note)
        mentions = (try? c.decodeIfPresent([Mention].self, forKey: .mentions)) ?? []
        attachment = try? c.decodeIfPresent(Attachment.self, forKey: .attachment)
        deliveredTo = try? c.decodeIfPresent([String].self, forKey: .deliveredTo)
        noForward = try? c.decodeIfPresent(Bool.self, forKey: .noForward)
        forwarded = try? c.decodeIfPresent(Bool.self, forKey: .forwarded)
        awaiting = try? c.decodeIfPresent(Attachment.Kind.self, forKey: .awaiting)
        mediaDropped = try? c.decodeIfPresent(Bool.self, forKey: .mediaDropped)
        mediaGone = try? c.decodeIfPresent(Bool.self, forKey: .mediaGone)
        gift = try? c.decodeIfPresent(GiftCard.self, forKey: .gift)
        signedPost = try? c.decodeIfPresent(SignedGroupPost.self, forKey: .signedPost)
        signedMedia = try? c.decodeIfPresent(SignedGroupPost.self, forKey: .signedMedia)
        sentAt = try? c.decodeIfPresent(Date.self, forKey: .sentAt)
        deliveredAt = try? c.decodeIfPresent(Date.self, forKey: .deliveredAt)
        readAt = try? c.decodeIfPresent(Date.self, forKey: .readAt)
        reachedAt = try? c.decodeIfPresent(Date.self, forKey: .reachedAt)
        resentAt = try? c.decodeIfPresent(Date.self, forKey: .resentAt)
        resends = try? c.decodeIfPresent(Int.self, forKey: .resends)
        fileUploaded = try? c.decodeIfPresent(Bool.self, forKey: .fileUploaded)
        readerTokens = try? c.decodeIfPresent([String: Data].self, forKey: .readerTokens)
        poll = try? c.decodeIfPresent(Poll.self, forKey: .poll)
    }

    /// A file of yours whose upload never finished: its pointer must not go out.
    var fileNotUp: Bool {
        isMine && attachment?.kind == .file && fileUploaded == false && status == .queued
    }
}

/// A gift of a collectible as a chat shows it: which one, the giver's words, and how far it got.
struct GiftCard: Codable, Equatable {
    enum State: String, Codable {
        /// Sent and not opened yet.
        case waiting
        /// The receiver has it in their collection.
        case opened
        /// The relay no longer holds it: taken already, or it waited too long.
        case gone
        /// The giver took it back.
        case takenBack
    }
    var item: String
    var serial: UInt32
    var note: String?
    var state: State = .waiting

    static let maxNote = 100
}

/// A gift this account gave or was given, by the id its message carries. While `token` is here the gift is still
/// open: the giver can take it back with it and the receiver can open it. Once settled the token is erased and only
/// the id stays for a while, so the same gift arriving again is ignored.
struct GiftRecord: Codable, Equatable, Identifiable {
    var id: UUID
    /// Who it went to or came from, and the identity of yours they know.
    var peer: String
    var persona: UUID?
    var mine: Bool
    var item: String
    var serial: UInt32
    var token: Data?
    var at: Date
    /// On a gift of yours: the relay said it holds the copy. Nil while that isn't known (the app closed mid-way, or the
    /// answer never came), and then the token is tried once more to find out.
    var parked: Bool?
    /// On a gift to you: opened without a tap, at `claimAt`, because a friend sent it.
    var auto: Bool?
    var claimAt: Date?
    /// On a gift of yours that is parked but whose message hasn't gone yet: when it goes (`Gift.sendDelay`).
    var sendAt: Date?
    /// On a gift to you that you opened: when the sender's app is told (`Gift.autoOpenDelay`), so the word doesn't
    /// leave straight after the opening.
    var notifyAt: Date?

    var isOpen: Bool { token != nil }
}

/// Someone @-mentioned in a message: which part of its text (UTF-16 offsets, so it maps onto `NSRange`) names them.
/// It travels inside the encrypted message, so only the people in the chat learn who was mentioned.
struct Mention: Codable, Equatable {
    var fingerprint: String
    var start: Int
    var length: Int

    static let maxPerMessage = 20

    /// The pieces of `text` that read "@Name" for each person picked, in the order they appear. A pick whose
    /// "@Name" was edited away since is simply left out.
    static func locate(_ picks: [(fingerprint: String, name: String)], in text: String) -> [Mention] {
        let ns = text as NSString
        var found: [Mention] = []
        for pick in picks where !pick.name.isEmpty {
            let token = "@" + pick.name
            var from = 0
            while from < ns.length {
                let r = ns.range(of: token, options: [.literal], range: NSRange(location: from, length: ns.length - from))
                if r.location == NSNotFound { break }
                from = r.location + r.length
                // Not the front of a longer word ("@Nova" inside "@Novak"), and not inside an email address.
                let after = from < ns.length ? ns.substring(with: NSRange(location: from, length: 1)) : ""
                let before = r.location > 0 ? ns.substring(with: NSRange(location: r.location - 1, length: 1)) : " "
                if after.first.map({ $0.isLetter || $0.isNumber }) == true { continue }
                if before.first.map({ $0.isLetter || $0.isNumber }) == true { continue }
                found.append(Mention(fingerprint: pick.fingerprint, start: r.location, length: r.length))
            }
        }
        return Array(found.sorted { $0.start < $1.start }.prefix(maxPerMessage))
    }

    /// What arrived, kept only where it fits the text: inside it, starting on an "@", not overlapping another.
    static func cleaned(_ mentions: [Mention]?, in text: String) -> [Mention] {
        let ns = text as NSString
        var out: [Mention] = []
        var end = 0
        for m in (mentions ?? []).sorted(by: { $0.start < $1.start }) {
            guard out.count < maxPerMessage, !m.fingerprint.isEmpty, m.fingerprint.count <= 128,
                  // Compared without adding: a start near the largest number would overflow, and that stops the app.
                  m.start >= end, m.length >= 2, m.length <= 200, m.length <= ns.length, m.start <= ns.length - m.length,
                  ns.substring(with: NSRange(location: m.start, length: 1)) == "@" else { continue }
            out.append(m)
            end = m.start + m.length
        }
        return out
    }
}

/// A note sent into a chat as a card. It carries no words: those stay on the sender's profile.
struct NoteCard: Codable, Equatable {
    var id: String
    var title: String
    /// Whether the note has a password, so the card can say so before it's opened.
    var locked: Bool
    /// Whether the note is only for chosen contacts, so the card can say so.
    var restricted: Bool

    init(id: String, title: String, locked: Bool, restricted: Bool) {
        self.id = id
        self.title = title
        self.locked = locked
        self.restricted = restricted
    }

    /// Never fails on one odd entry, so a newer app's card still opens in an older one.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? ""
        title = (try? c.decode(String.self, forKey: .title)) ?? ""
        locked = (try? c.decode(Bool.self, forKey: .locked)) ?? false
        restricted = (try? c.decode(Bool.self, forKey: .restricted)) ?? false
    }

    init(_ note: ProfileNote) {
        self.init(id: note.id, title: note.title, locked: note.isLocked, restricted: note.isRestricted)
    }

    /// What someone sent as a card, checked: a short plain title and an id, or nothing.
    static func cleaned(_ card: NoteCard) -> NoteCard? {
        guard !card.id.isEmpty, card.id.count <= 32, let title = ProfileNote.cleanTitle(card.title) else { return nil }
        return NoteCard(id: card.id, title: title, locked: card.locked, restricted: card.restricted)
    }

    /// The words an app from before cards shows instead.
    var fallbackText: String { "📄 \(title)" }
}

/// Disappearing-message timers on offer. Apps before build 25 know only 5m, 1h, 1d and 1w: a chat set to another length
/// isn't switched on their side, and a message they get with a longer one is cut to a week (the cap there).
enum Disappear: TimeInterval, CaseIterable, Identifiable {
    case thirtySeconds = 30, minute = 60, fiveMinutes = 300, hour = 3600, eightHours = 28_800
    case day = 86_400, week = 604_800, month = 2_592_000
    var id: TimeInterval { rawValue }

    /// How long, in words, for whatever length a chat has ("1 day").
    static func name(_ seconds: TimeInterval) -> String {
        Disappear(rawValue: seconds)?.label ?? Duration.seconds(seconds).formatted(.units(width: .wide, maximumUnitCount: 1))
    }

    /// Short, for the note in a chat when it changes.
    var short: String {
        switch self {
        case .thirtySeconds: "30s"
        case .minute: "1m"
        case .fiveMinutes: "5m"
        case .hour: "1h"
        case .eightHours: "8h"
        case .day: "1d"
        case .week: "1w"
        case .month: "30d"
        }
    }

    /// In the menu.
    var label: String {
        switch self {
        case .thirtySeconds: "30 seconds"
        case .minute: "1 minute"
        case .fiveMinutes: "5 minutes"
        case .hour: "1 hour"
        case .eightHours: "8 hours"
        case .day: "1 day"
        case .week: "1 week"
        case .month: "30 days"
        }
    }

    /// The longest on offer: what a message's own timer is held to.
    static let longest = Disappear.allCases.map(\.rawValue).max()!

    static func short(_ seconds: TimeInterval?) -> String {
        seconds.flatMap(Disappear.init(rawValue:))?.short ?? "Off"
    }
}

/// Who may post in a group or channel.
enum PostPolicy: String, Codable, CaseIterable, Identifiable {
    case everyone, admins, owner
    var id: String { rawValue }

    var label: String {
        switch self {
        case .everyone: "Everyone"
        case .admins: "Admins"
        case .owner: "Owner only"
        }
    }
}

struct Conversation: Codable, Identifiable, Equatable {
    /// Most people a broadcast list can hold. Every message goes out as one envelope per person.
    static let maxMembers = 300

    var id = UUID()
    /// The group's own id, when this copy is kept under another: one device can be in the same group as two of its
    /// personas, and each keeps its own copy. Nil when `id` is the group's id (always, for a direct chat).
    var groupID: UUID?
    var kind: ConversationKind
    var title: String
    var avatar: Data?
    /// Fingerprints of everyone else in it. In a channel you run, the followers and admins; in one you
    /// follow, just the people who can post.
    var members: [String]
    var messages: [Message] = []
    var createdAt = Date()
    /// A look for this chat alone, one of the built-in ones; nil follows the app's chat background. Only on this device.
    var backdrop: ChatBackground.Style?
    var pinned = false
    var muted = false
    /// Kept out of the chat list, under Archived. A new message brings it back, unless it's muted.
    var archived = false
    var unread = 0
    /// Disappearing-message timer in seconds, or nil for off.
    var disappearAfter: TimeInterval?
    /// In a direct chat: the order stamp of the timer change in force, and whose it was (your fingerprint for yours), so
    /// both phones settle on the same change when two cross or arrive out of order (`AppModel.timerChangeWins`).
    var timerStamp: UInt64? = nil
    var timerBy: String? = nil
    /// Which of your personas this chat belongs to. Nil is your main identity.
    var persona: UUID?
    /// The description shown on a group or channel.
    var about: String?
    /// Who created it: a fingerprint, or "me".
    var owner = "me"
    /// Admins besides the owner: fingerprints, and "me" if you're one.
    var admins: [String] = []
    /// Moderators in a group: fingerprints, and "me" if you're one. They can post when only admins can, and take
    /// ordinary members out, nothing else.
    var mods: [String] = []
    var postPolicy: PostPolicy = .everyone
    /// The version of the group's settings this conversation was last set from (`GroupSettings.version`). Kept in saved
    /// data, but nothing reads it: the version that counts is the one in `shared`.
    var version = 0
    /// Set for a group or channel that shares one mailbox on the relay (see docs/groups-design.md). Nil for a direct chat,
    /// a broadcast list, Announcements, and a group saved from before groups shared a mailbox (see `isOldFormat`).
    var shared: SharedGroup?
    /// A channel you post in: ask followers' apps not to offer Copy, Forward or Save on what you post here. Off unless
    /// chosen, so a channel's posts can be copied and passed on whatever your own chats are set to; your account's
    /// "Allow forwarding" is for one-to-one chats and groups. Kept on this device only.
    var protectPosts: Bool?
    /// A chat someone not in your contacts started after finding your username: kept under Message requests, with no read
    /// receipts or typing, until you reply or add them.
    var isRequest: Bool?
    /// Messages pinned in this chat, and pins taken away again (`PinMark`): what `Payload.pin` changes. Nil when
    /// nothing was ever pinned. A mark goes with its message.
    var pins: [PinMark]? = nil

    init(id: UUID = UUID(), kind: ConversationKind, title: String, avatar: Data? = nil, members: [String],
         messages: [Message] = [], pinned: Bool = false, unread: Int = 0, disappearAfter: TimeInterval? = nil) {
        self.id = id
        self.kind = kind
        self.title = title
        self.avatar = avatar
        self.members = members
        self.messages = messages
        self.pinned = pinned
        self.unread = unread
        self.disappearAfter = disappearAfter
        postPolicy = kind == .channel ? .admins : .everyone
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, title, avatar, members, messages, createdAt, pinned, muted, archived, unread, disappearAfter, persona
        case about, owner, admins, mods, postPolicy, version, isOwner, shared, groupID, protectPosts, isRequest
        case timerStamp, timerBy, backdrop, pins
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        kind = try c.decode(ConversationKind.self, forKey: .kind)
        title = try c.decode(String.self, forKey: .title)
        avatar = try c.decodeIfPresent(Data.self, forKey: .avatar)
        members = try c.decode([String].self, forKey: .members)
        messages = try c.decodeIfPresent([Message].self, forKey: .messages) ?? []
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        muted = try c.decodeIfPresent(Bool.self, forKey: .muted) ?? false
        backdrop = (try? c.decodeIfPresent(ChatBackground.Style.self, forKey: .backdrop)).flatMap { $0 }
        archived = try c.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        unread = try c.decodeIfPresent(Int.self, forKey: .unread) ?? 0
        disappearAfter = try c.decodeIfPresent(TimeInterval.self, forKey: .disappearAfter)
        persona = try c.decodeIfPresent(UUID.self, forKey: .persona)
        about = try c.decodeIfPresent(String.self, forKey: .about)
        admins = try c.decodeIfPresent([String].self, forKey: .admins) ?? []
        mods = try c.decodeIfPresent([String].self, forKey: .mods) ?? []
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 0
        shared = try c.decodeIfPresent(SharedGroup.self, forKey: .shared)
        groupID = try c.decodeIfPresent(UUID.self, forKey: .groupID)
        protectPosts = try? c.decodeIfPresent(Bool.self, forKey: .protectPosts)
        isRequest = try? c.decodeIfPresent(Bool.self, forKey: .isRequest)
        timerStamp = try? c.decodeIfPresent(UInt64.self, forKey: .timerStamp)
        timerBy = try? c.decodeIfPresent(String.self, forKey: .timerBy)
        pins = try? c.decodeIfPresent([PinMark].self, forKey: .pins)
        if let owner = try c.decodeIfPresent(String.self, forKey: .owner) {
            self.owner = owner
            postPolicy = (try? c.decodeIfPresent(PostPolicy.self, forKey: .postPolicy)) ?? .everyone
        } else {
            // Saved before roles existed: channels you followed had their owner as the only member.
            let ownedByMe = try c.decodeIfPresent(Bool.self, forKey: .isOwner) ?? true
            owner = kind == .channel && !ownedByMe ? (members.first ?? "") : "me"
            postPolicy = kind == .channel ? .admins : .everyone
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        try c.encode(title, forKey: .title)
        try c.encodeIfPresent(avatar, forKey: .avatar)
        try c.encode(members, forKey: .members)
        try c.encode(messages, forKey: .messages)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(pinned, forKey: .pinned)
        try c.encode(muted, forKey: .muted)
        try c.encodeIfPresent(backdrop, forKey: .backdrop)
        if archived { try c.encode(archived, forKey: .archived) }
        try c.encode(unread, forKey: .unread)
        try c.encodeIfPresent(disappearAfter, forKey: .disappearAfter)
        try c.encodeIfPresent(persona, forKey: .persona)
        try c.encodeIfPresent(about, forKey: .about)
        try c.encode(owner, forKey: .owner)
        try c.encode(admins, forKey: .admins)
        if !mods.isEmpty { try c.encode(mods, forKey: .mods) }
        try c.encode(postPolicy, forKey: .postPolicy)
        try c.encode(version, forKey: .version)
        try c.encodeIfPresent(shared, forKey: .shared)
        try c.encodeIfPresent(groupID, forKey: .groupID)
        if protectPosts == true { try c.encode(true, forKey: .protectPosts) }
        if isRequest == true { try c.encode(true, forKey: .isRequest) }
        try c.encodeIfPresent(timerStamp, forKey: .timerStamp)
        try c.encodeIfPresent(timerBy, forKey: .timerBy)
        if let pins, !pins.isEmpty { try c.encode(pins, forKey: .pins) }
    }

    /// The id the group goes by between devices: in every payload, settings and key.
    var wireID: UUID { groupID ?? id }

    /// Where a second persona's copy of a group is kept on this device: worked out from the group and the persona, so
    /// it's the same every time.
    static func localID(group: UUID, persona: UUID?) -> UUID {
        var input = Data("pulshade.local-group.v1".utf8)
        withUnsafeBytes(of: group.uuid) { input.append(contentsOf: $0) }
        if let persona { withUnsafeBytes(of: persona.uuid) { input.append(contentsOf: $0) } }
        var bytes = Array(SHA256.hash(data: input).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// The newest date among the last messages, not the last one's: an old message that arrives late goes to the end of the
    /// chat with the date it was written, and must not sink the chat to that date in the list.
    var lastActivity: Date {
        guard var latest = messages.last?.date else { return createdAt }
        for m in messages.indices.suffix(50) where messages[m].date > latest { latest = messages[m].date }
        return latest
    }

    /// A group or channel saved from before groups shared one mailbox: a copy used to go to each member. Its past messages
    /// stay readable, but nothing is sent in it or read for it any more. Announcements is not one: it is not a group on
    /// the wire, only a chat of its own kind with no members.
    var isOldFormat: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["PULSHADE_DEMO"] == "1" { return false } // the sample groups have no keys, but should look usable
        #endif
        return shared == nil && !isAnnouncements && (kind == .group || kind == .channel)
    }

    var amOwner: Bool { owner == "me" }
    /// A group or a channel of people (not Announcements): shown with the group card.
    var isGroupLike: Bool { kind == .group || (kind == .channel && !isAnnouncements) }
    var amAdmin: Bool { amOwner || admins.contains("me") }

    func isAdmin(_ fingerprint: String) -> Bool { owner == fingerprint || admins.contains(fingerprint) }
    var amMod: Bool { mods.contains("me") }

    /// Whether `actor` may take `target` out. The owner can't be removed; the owner removes anyone else, admins
    /// remove anyone who isn't an admin, and mods (groups only) remove only ordinary members.
    func canRemove(_ target: String, by actor: String) -> Bool {
        guard target != owner, target != actor else { return false }
        if actor == owner { return true }
        if admins.contains(actor) { return !isAdmin(target) }
        if kind == .group, mods.contains(actor) { return !isAdmin(target) && !mods.contains(target) }
        return false
    }

    func canPost(_ fingerprint: String) -> Bool {
        switch postPolicy {
        case .everyone: true
        case .admins: isAdmin(fingerprint) || mods.contains(fingerprint)
        case .owner: owner == fingerprint
        }
    }

    /// The chat Pulshade's announcements arrive in. The same id everywhere, so linked devices agree on it.
    static let announcementsID = UUID(uuidString: "A770C3E5-0000-4000-8000-000000000001")!
    var isAnnouncements: Bool { id == Self.announcementsID }

    static func announcements() -> Conversation {
        var c = Conversation(id: announcementsID, kind: .channel, title: "Announcements", members: [])
        c.owner = Announcement.handle
        c.postPolicy = .owner
        c.about = "News from PULSHADE, for everyone. Only PULSHADE can post here."
        return c
    }

    /// What deleting this chat does, in plain words. Only the owner can delete a group or
    /// channel for everyone; anyone else leaves it.
    var deleteWarning: (title: String, detail: String) {
        if isRequest == true { return ("Delete this message request?", "It's removed from this device only. They aren't told.") }
        return switch kind {
        case .direct: ("Delete this chat for both of you?", "It disappears from their side too. This can't be undone.")
        case .group where amOwner: ("Delete this group for everyone?", "Every member loses it. This can't be undone.")
        case .group: ("Leave this group?", "It's removed from your iPhone and the others are told you left.")
        case .channel where amOwner: ("Delete this channel for everyone?", "Every follower loses it. This can't be undone.")
        case .channel where isAnnouncements: ("Delete Announcements?", "It comes back with the next announcement.")
        case .channel where !amAdmin: ("Leave this channel?", "It's removed from this device and its staff are told you left, so you stop getting its posts. The channel stays for everyone else.")
        case .channel: ("Leave this channel?", "The channel stays for everyone else.")
        case .broadcast: ("Delete this broadcast list?", "Messages already sent stay in each person's chat with you.")
        }
    }

    /// What deleting several chats at once does, said once for all of them.
    static func deleteWarning(_ chats: [Conversation]) -> (title: String, detail: String) {
        if chats.count == 1, let only = chats.first { return only.deleteWarning }
        var lines: [String] = []
        if chats.contains(where: { $0.kind == .direct && $0.isRequest != true }) { lines.append("One-to-one chats disappear for both sides.") }
        if chats.contains(where: { $0.isRequest == true }) { lines.append("Message requests are removed from this device only, and they aren't told.") }
        if chats.contains(where: { ($0.kind == .group || $0.kind == .channel) && $0.amOwner && !$0.isAnnouncements }) {
            lines.append("Groups and channels you own are deleted for everyone in them.")
        }
        if chats.contains(where: { ($0.kind == .group || $0.kind == .channel) && !$0.amOwner && !$0.isAnnouncements }) {
            lines.append("Ones you're only in, you leave.")
        }
        lines.append("This can't be undone.")
        return ("Delete \(chats.count) chats?", lines.joined(separator: " "))
    }
}

enum StoryStyle: Codable, Equatable {
    case text(String, palette: Int)
    case image(Data, caption: String)
    /// A short H.264 clip (MP4 bytes), with its look already baked in.
    case video(Data, caption: String)
}

/// A story's words, whether a text story or a caption. One limit for what is typed and what is kept.
enum StoryText {
    static let maxLength = 2_000
    static func clipped(_ text: String) -> String { String(text.prefix(maxLength)) }
}

/// Who sees a story you post. Fingerprints of the persona's contacts.
enum StoryAudience: Codable, Equatable, Hashable {
    case everyone
    case only([String])
    case except([String])

    func includes(_ fingerprint: String) -> Bool {
        switch self {
        case .everyone: true
        case let .only(list): list.contains(fingerprint)
        case let .except(list): !list.contains(fingerprint)
        }
    }

    var people: [String] {
        switch self {
        case .everyone: []
        case let .only(list), let .except(list): list
        }
    }
}

/// How long a story stays up.
enum StoryLifetime: TimeInterval, CaseIterable, Identifiable {
    case sixHours = 21_600, twelveHours = 43_200, day = 86_400, twoDays = 172_800
    var id: TimeInterval { rawValue }

    var label: String {
        switch self {
        case .sixHours: "6 hours"
        case .twelveHours: "12 hours"
        case .day: "24 hours"
        case .twoDays: "48 hours"
        }
    }
}

/// What you last chose for a story, offered again for the next one.
struct StoryChoice: Codable, Equatable {
    var audience: StoryAudience = .everyone
    var lifetime: TimeInterval = StoryLifetime.day.rawValue
}

/// Where sending one of your stories stands, kept on the device that posted it: who has said they have it, and how
/// many times it's been sent again since. A build that doesn't know this field simply doesn't keep it.
/// Someone a story is still to be queued for.
struct StoryTarget: Codable, Equatable {
    var fingerprint: String
    var persona: UUID?
    var withClip: Bool
}

struct StoryDelivery: Codable, Equatable {
    var confirmed: [String] = []
    var resends = 0
    var last: Date?
    /// Every copy sealed for the story has been handed to the relay once. Sending it again later, to someone who
    /// hasn't confirmed, isn't the story uploading.
    var uploaded: Bool?
    /// The people it hasn't been queued for yet (it's queued for a few at a time). Saved, so a story that was still
    /// going out when Pulshade was closed carries on from here the next time it's open. Nil once everyone is queued.
    var left: [StoryTarget]?
}

/// Someone else's story, on the device that viewed it: whether the author's app has confirmed the view, and how many
/// times the receipt has been sent again since. A build that doesn't know this field simply doesn't keep it.
struct StoryViewReport: Codable, Equatable {
    var confirmed = false
    var resends = 0
    var last: Date?
}

struct Story: Codable, Identifiable, Equatable {
    var id = UUID()
    /// Fingerprint of the author, or "me".
    var author: String
    var style: StoryStyle
    var date = Date()
    var seen = false
    /// Which of your personas posted or received it.
    var persona: UUID?
    /// Seconds it stays up. Nil is a day, as before lifetimes could be chosen.
    var lifetime: TimeInterval?
    /// Your own stories only: who it was shared with. Nil is everyone.
    var audience: StoryAudience?
    /// Your own stories only: who viewed it, and when.
    var viewers: [String: Date]?
    /// Someone else's story only: you've liked it.
    var liked: Bool?
    /// Someone else's story only: whether the author has been told, and until then, that they still need telling.
    var viewReport: StoryViewReport?

    var expires: Date { date.addingTimeInterval(lifetime ?? StoryLifetime.day.rawValue) }
    var isLive: Bool { expires > Date() }
    var shownTo: StoryAudience { audience ?? .everyone }
    /// Your own stories only, on the device that posted it: whether contacts have it yet.
    var delivery: StoryDelivery?
    /// Your own video story only: the clip kept sealed on the relay, once it has been uploaded, so each contact is sent
    /// a pointer to it instead of the clip. Erased when the story is taken back or runs out.
    var clipBlob: Attachment?
    /// A video story only: when it ends it plays again from the start, until the viewer moves on. Nil is no.
    var loops: Bool?
    /// Where a story's picture or clip lives in the sealed media pool; the style's `Data` is then empty.
    var mediaFile: MediaFileRef? = nil
    /// Received media that was not stored because this device is holding too much already.
    var mediaDropped: Bool? = nil
    /// A dropped story that can no longer be fetched.
    var mediaGone: Bool? = nil

    /// A video story is only shown once its whole clip has arrived, and a photo one once its picture has.
    var isReady: Bool {
        if mediaFile != nil { return true }
        return switch style {
        case let .video(clip, _): !clip.isEmpty
        case let .image(photo, _): !photo.isEmpty
        case .text: true
        }
    }
}

/// A clip being received: its story or message id, and the persona it came in on. One friend can send the same
/// story to two of your personas, so the id alone isn't enough to tell the two copies apart.
struct ClipKey: Hashable {
    var id: UUID
    var persona: UUID?
    init(_ id: UUID, _ persona: UUID?) { self.id = id; self.persona = persona }
    /// The key it is saved under: the id itself without a persona, else the id mixed with the persona's.
    var stored: UUID {
        guard let persona else { return id }
        var a = id.uuid, b = persona.uuid
        withUnsafeMutableBytes(of: &a) { x in withUnsafeBytes(of: &b) { y in for i in 0..<16 { x[i] ^= y[i] } } }
        return UUID(uuid: a)
    }
}

/// The pieces of a clip that have arrived so far, waiting for the rest.
struct ClipParts: Codable {
    /// The story or message the pieces belong to. Nil in pieces saved by older builds, which are asked for again.
    var id: UUID?
    var author: String
    var persona: UUID?
    var date = Date()
    var of: Int
    var parts: [Int: Data] = [:]
    var isComplete: Bool { parts.count == of }
}

struct PendingPayload: Codable {
    var payload: Payload
    var message: UUID?
    /// The message this is a copy of, sent again because no receipt came: it replaces the previous copy still waiting on
    /// the relay (`AppModel.resendTag`).
    var resendOf: UUID?
}

/// One of your messages as it was handed to the relay for one device: which message, and when.
struct SentDigest: Codable, Equatable {
    var message: UUID
    var at: Date
}

/// One of your messages the relay has taken, waiting to hear that it reached their phone: the relay is asked by the
/// hash in the envelope's recall stamp (`RelayClient.collected`), which only it and this phone know.
struct CollectWatch: Codable, Equatable {
    var message: UUID
    /// The relay it was left at; nil is the default one.
    var relay: String?
    var at: Date
}

/// A sealed envelope waiting to go out. Kept in the vault so restarts don't lose it.
struct Outgoing: Codable, Identifiable {
    var id = UUID()
    var sendID: Data
    var blob: Data
    /// Which relay to drop it at. Nil means your default relay.
    var relay: String?
    /// The local message this envelope carries, so its tick can update.
    var message: UUID?
    /// A signal that's worthless late (see `Payload.isEphemeral`): dropped if it can't be sent.
    var ephemeral: Bool?
    /// The message this is a copy of, sent again because no receipt came, so it goes with the message (unsent, timed out,
    /// its chat deleted). Nil for anything else, and for copies queued by builds from before.
    var resendOf: UUID?
    /// The story this carries, so its upload can show progress.
    var story: UUID?
    /// The story whose view this carries, so a receipt waiting on an answer can be told from one already sent.
    var viewReport: UUID?
    /// The connection it's sent on. Each persona sends on its own, as it reads on its own, so the relay can't tell
    /// from one connection that two personas are the same person. Nil is the main persona's.
    var lane: String?
    /// This starts a call, so the relay rings the other phone instead of showing a banner. Nil for anything else.
    var rings: Bool?
    /// This is worth waking a locked phone for although it isn't a chat message: a friend request. Nil for anything else.
    var wakes: Bool?
    /// When it was queued, for the Network page. Nil for those queued by builds from before.
    var queued: Date? = Date()
    /// The stamp that lets a Burn take this envelope back from the relay (see `Recall`). Nil for a signal, or one made before.
    var recallN: UInt64?
    var recallHash: Data?
    /// Seconds the relay keeps it if nobody collects it, for a signal that means nothing late (typing, "I'm here").
    /// Nil is the relay's usual seven days. Relays from before this ignore it.
    var life: Int?
    /// A tag (16 bytes) the relay uses to replace this sender's older copy of the same kind of thing in the same
    /// mailbox (a key request asked again, the latest "I'm here"). Made from this device and the mailbox, so it says
    /// nothing the relay can't already see. Nil for anything that must arrive in full.
    var collapse: Data?
    /// The kind behind `collapse` ("hello", "typing"), kept so a queued ask can be found after its tag has moved on.
    var collapseKind: String?
    /// A control message (key setup, an introduction, anything signed) or one carrying this account's post-quantum keys. It can be
    /// as big as a photo's envelope, but what follows it needs it: it goes on the ordinary lane and ahead of what follows.
    var introduces: Bool?

    /// Over the bucket of a short message: a photo or a story piece, sent on a lane of its own.
    var isBulk: Bool { blob.count > Self.smallEnvelope && introduces != true }
    /// What the sender goes by when picking the next one to send: smallest first, introductions before anything.
    var weight: Int { introduces == true ? 0 : blob.count }
    static let smallEnvelope = 32_768

    /// The sending lane for a persona (nil is the main one).
    static func lane(for persona: UUID?) -> String {
        persona.map { "send|" + $0.uuidString } ?? "send"
    }
}

/// How much a notification reveals. The system keeps notifications outside our encryption, so less is safer.
enum NotificationContent: String, Codable, CaseIterable, Identifiable {
    case hidden, name, full
    var id: String { rawValue }

    var label: String {
        switch self {
        case .hidden: "Hidden"
        case .name: "Name"
        case .full: "Message"
        }
    }
}

/// Privacy choices made on the sign-up screens, before any account exists. Kept in memory only, and applied to the
/// account made next (or recovered with no backup); one logged in from a backup or another device keeps its own.
enum PendingPrivacy {
    nonisolated(unsafe) static var chosen: SecuritySettings?
    /// Asked once per launch, however many times the first screen is shown.
    nonisolated(unsafe) static var asked = false
}

extension SecuritySettings {
    /// For someone who used Tor and has agreed to connect directly. What Tor kept off, whatever the switches said, stays off
    /// until it is turned on: link previews visit websites from this phone, and collecting mail while the phone is locked
    /// connects by itself.
    mutating func leaveTor() {
        usedTor = false
        linkPreviews = false
        if lockedDeliveryChoice == nil { lockedDeliveryChoice = false }
    }

    /// The settings the sign-up screen offers, copied from what was chosen there.
    mutating func adopt(_ c: SecuritySettings) {
        readReceipts = c.readReceipts
        typingIndicators = c.typingIndicators
        onlineStatus = c.onlineStatus
        linkPreviews = c.linkPreviews
        notifications = c.notifications
        notificationContent = c.notificationContent
        autoLockMinutes = c.autoLockMinutes
        lockImmediately = c.lockImmediately
        fullLock = c.fullLock
        blockCapture = c.blockCapture
        blurWhenInactive = c.blurWhenInactive
        keepBackup = c.keepBackup
        allowForwarding = c.allowForwarding
        holdNewDevices = c.holdNewDevices
        lockedDeliveryChoice = c.lockedDeliveryChoice
    }

    /// The strictest choice for each, short of turning off the backup that makes Detach and recovery work.
    static var strictest: SecuritySettings {
        var s = SecuritySettings()
        s.readReceipts = false
        s.typingIndicators = false
        s.onlineStatus = false
        s.linkPreviews = false
        s.notifications = false
        s.notificationContent = .hidden
        s.autoLockMinutes = 1
        s.lockImmediately = true
        s.blockCapture = true
        s.blurWhenInactive = true
        s.allowForwarding = false
        s.holdNewDevices = true
        s.lockedDeliveryChoice = false
        return s
    }
}

struct SecuritySettings: Codable, Equatable {
    /// Minutes of inactivity before locking. 0 means never.
    var autoLockMinutes = 5
    /// "Immediately": also lock the moment you leave Pulshade (the iPhone goes back to the home screen or locks).
    /// Saved with `autoLockMinutes` at 1, so idling locks after a minute too.
    var lockImmediately = false
    /// An automatic lock closes everything, as a lock you press does: the account's keys and chats leave memory, and
    /// nothing is received until the passcode is typed again (no second ticks for friends, no new messages counted).
    /// Off, an automatic lock only hides PULSHADE behind the passcode and keeps it running, so a locked phone still takes
    /// in messages and sends delivery receipts, as other messengers do, while the keys stay in memory. Either way it
    /// behaves the same whether or not a decoy or panic passcode is set (`AppModel.canCover`).
    var fullLock = false
    /// Auto-lock keeps PULSHADE running behind the passcode (see `fullLock`). A lock you press yourself always closes
    /// everything.
    var keepReceivingLocked: Bool { !fullLock }
    /// Hide the window from screenshots and screen recording.
    var blockCapture = true
    /// Blur chats whenever Pulshade isn't the front app.
    var blurWhenInactive = true
    var notifications = true
    var notificationContent: NotificationContent = .hidden
    var notificationSound = true
    /// The sound of a new message, when sound is on.
    var messageTone: MessageTone = .standard
    /// Let the relay wake this iPhone through Apple when mail arrives, so a locked phone hears about it. Always, with
    /// notifications (from build 19 there's no switch of its own): without it a locked iPhone hears about nothing.
    /// Apple learns that the device was woken and when, and the relay holds its push token. Turning notifications off
    /// stops it (`AppModel.pushWanted`).
    var pushWake: Bool { true }
    /// Also wake a locked iPhone for friend requests. Always, with notifications (from build 19): a request arrives at
    /// the public mailbox of your @handle, so the relay is told that this device owns that mailbox as well as the ones
    /// for your contacts.
    var pushRequests: Bool { true }
    /// Build a preview when you send a link. Off by default: building one visits the website from your own
    /// connection. Received previews never contact the website.
    var linkPreviews = false
    // Delivery receipts can't be turned off (from build 16): a sender that never hears back keeps sending again, and
    // the tick is how people trust that a message got there. A saved "off" from an older build is ignored. Read
    // receipts stay a choice.
    /// Tell people when you've seen their messages, and see when they've seen yours. Never in one-time chats.
    var readReceipts = true
    /// Show people when you're typing, and see when they are. Off for accounts made from build 22: each typing signal is
    /// a deposit the relay sees, seconds before the message it announces. Accounts from before keep what they had.
    var typingIndicators = false
    /// Let people forward your messages to other chats. Off, your messages ask their apps not to offer Forward or Copy.
    var allowForwarding = true
    /// Who can start a chat with you after finding your username: everyone (it waits under Message requests), or only
    /// people you accept as contacts first (a request, as before build 23).
    var messagesFrom: MessagesFrom = .everyone
    /// When a contact's account adds a device, nothing of yours goes to it until you allow it in their chat (it waits in
    /// the vault meanwhile). Off by default, as in other messengers: the new device is announced and gets messages at once.
    var holdNewDevices = false
    /// Show people when you have Pulshade open, and see when they do. Off by default: the relay can tell when
    /// the signals go out, even though it can't read them.
    var onlineStatus = false
    /// Unused; still read so older saved data decodes.
    var menuBarIcon = true
    /// Say what saving a photo or video out of Pulshade means before it's saved (`SaveWarning`), until "Don't ask
    /// again" is chosen.
    var warnBeforeSaving = true
    /// This account reached the relay over Tor in a build that had it, and hasn't agreed to connect directly yet: nothing
    /// connects until it has (`Connection`). Read from the switch those builds saved, `tor`.
    var usedTor = false
    /// Keep a sealed copy of your profile, contacts, groups, handles, settings and chat keys (never messages) on the relay, so Detach
    /// can be an instant wipe and your recovery code still brings them back. The relay can't open it.
    var keepBackup = true
    /// How long the Burn tab's ring must be held, in seconds, for each action. Lock from instant to 2, Detach and Burn
    /// from 2 to 5, so the ones that can't be undone always need a deliberate hold.
    var lockHold: Double = 2
    var detachHold: Double = 5
    var burnHold: Double = 5
    /// The hold times have been chosen: the Burn tab stops showing the picker, so someone holding your phone can't
    /// shorten them there. They're changed from Privacy & Security after that.
    var holdTimesChosen = false
    /// The note in Privacy & Security suggesting a longer passcode than a short, digits-only one was put away. It is
    /// shown once, not every visit.
    var shortPasscodeNoteSeen = false
    static let lockHoldRange: ClosedRange<Double> = 0...2
    static let leaveHoldRange: ClosedRange<Double> = 2...5
    static func clamp(_ value: Double, to range: ClosedRange<Double>) -> Double {
        value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : range.upperBound
    }
    /// Let the notification helper tell the relay a wake-up reached this iPhone while it's locked, so friends get their
    /// second tick (see `LockedDelivery`). It holds no keys (from build 24), so nil (never chosen) means on. It never
    /// runs before the person has agreed to connect (`AppModel.lockedDeliveryOn` checks), whatever is chosen here.
    /// Saved under a new name from build 25: builds before it saved "off" whenever Tor had been on, and before 24 (when
    /// the helper held keys) by default, so nearly every phone that had used either kept it off without anyone choosing.
    var lockedDeliveryChoice: Bool?
    /// `lockedDeliveryChoice` as it stands, for the switch.
    var lockedDeliveryChosen: Bool {
        get { lockedDeliveryChoice ?? true }
        set { lockedDeliveryChoice = newValue }
    }

    /// A new account's settings.
    init() {}

    private enum Older: String, CodingKey { case tor }

    /// Tolerates settings added after a vault was written.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SecuritySettings()
        autoLockMinutes = try c.decodeIfPresent(Int.self, forKey: .autoLockMinutes) ?? d.autoLockMinutes
        lockImmediately = try c.decodeIfPresent(Bool.self, forKey: .lockImmediately) ?? d.lockImmediately
        fullLock = try c.decodeIfPresent(Bool.self, forKey: .fullLock) ?? d.fullLock
        lockedDeliveryChoice = try? c.decodeIfPresent(Bool.self, forKey: .lockedDeliveryChoice)
        blockCapture = try c.decodeIfPresent(Bool.self, forKey: .blockCapture) ?? d.blockCapture
        blurWhenInactive = try c.decodeIfPresent(Bool.self, forKey: .blurWhenInactive) ?? d.blurWhenInactive
        notifications = try c.decodeIfPresent(Bool.self, forKey: .notifications) ?? d.notifications
        notificationContent = (try? c.decodeIfPresent(NotificationContent.self, forKey: .notificationContent)) ?? d.notificationContent
        notificationSound = try c.decodeIfPresent(Bool.self, forKey: .notificationSound) ?? d.notificationSound
        messageTone = (try? c.decodeIfPresent(MessageTone.self, forKey: .messageTone)) ?? d.messageTone
        linkPreviews = try c.decodeIfPresent(Bool.self, forKey: .linkPreviews) ?? d.linkPreviews
        menuBarIcon = try c.decodeIfPresent(Bool.self, forKey: .menuBarIcon) ?? d.menuBarIcon
        warnBeforeSaving = try c.decodeIfPresent(Bool.self, forKey: .warnBeforeSaving) ?? d.warnBeforeSaving
        readReceipts = try c.decodeIfPresent(Bool.self, forKey: .readReceipts) ?? d.readReceipts
        // Saved by every build that had the setting; one missing is from before it existed, when typing was shown.
        typingIndicators = try c.decodeIfPresent(Bool.self, forKey: .typingIndicators) ?? true
        allowForwarding = try c.decodeIfPresent(Bool.self, forKey: .allowForwarding) ?? d.allowForwarding
        messagesFrom = (try? c.decodeIfPresent(MessagesFrom.self, forKey: .messagesFrom)) ?? d.messagesFrom
        holdNewDevices = try c.decodeIfPresent(Bool.self, forKey: .holdNewDevices) ?? d.holdNewDevices
        onlineStatus = try c.decodeIfPresent(Bool.self, forKey: .onlineStatus) ?? d.onlineStatus
        // The builds with Tor saved `tor`. Neither is in data from before there was a switch, when Tor was always on.
        let older = try decoder.container(keyedBy: Older.self)
        usedTor = try c.decodeIfPresent(Bool.self, forKey: .usedTor) ?? older.decodeIfPresent(Bool.self, forKey: .tor)
            ?? Connection.torWasOnByDefault
        keepBackup = try c.decodeIfPresent(Bool.self, forKey: .keepBackup) ?? d.keepBackup
        lockHold = Self.clamp(try c.decodeIfPresent(Double.self, forKey: .lockHold) ?? d.lockHold, to: Self.lockHoldRange)
        detachHold = Self.clamp(try c.decodeIfPresent(Double.self, forKey: .detachHold) ?? d.detachHold, to: Self.leaveHoldRange)
        burnHold = Self.clamp(try c.decodeIfPresent(Double.self, forKey: .burnHold) ?? d.burnHold, to: Self.leaveHoldRange)
        holdTimesChosen = try c.decodeIfPresent(Bool.self, forKey: .holdTimesChosen) ?? false
        shortPasscodeNoteSeen = try c.decodeIfPresent(Bool.self, forKey: .shortPasscodeNoteSeen) ?? false
    }
}

/// Who can start a chat with you after finding your username (`SecuritySettings.messagesFrom`).
enum MessagesFrom: String, Codable, CaseIterable {
    case everyone, contacts

    var label: String {
        switch self {
        case .everyone: "Everyone"
        case .contacts: "Only people I accept"
        }
    }
}

/// What a decoy's settings say it has set up. Nothing behind it is real.
struct Facade: Codable, Equatable {
    var decoy = false
    var panic = false
}

struct AppData: Codable {
    /// Which shape this data was saved in. Bumped whenever a field is added, so a build that doesn't know the newest
    /// fields refuses the data instead of opening it, dropping them and saving it back without. Data from before
    /// this was written has none, which reads as 0.
    var format = AppData.currentFormat
    /// The newest shape this build understands. Raise it, and update `AppDataFormatTests`, with any change to what
    /// `AppData`, `Profile` or `Contact` save.
    /// 4: a profile note can list the contacts it is for.
    /// 5: a sealed backup is kept on the relay, and when it was last saved.
    /// 7: a profile can have more than one @handle in use; messages can be videos; a device says if it reads frames.
    /// 8: a message can show a collectible or carry a note as a card.
    /// 9: a message can carry a file kept on the relay, and files still to be erased there are remembered.
    /// 10: a waiting envelope can carry a recall stamp.
    /// 11: when the account was made on this device, for a fresh-start order to tell old accounts from new ones.
    /// 12: your sent envelopes by digest, so a friend's locked phone can confirm delivery (`Payload.collected`).
    /// 13: the spare keys a device leaves for each friend (`SpareSlot`), and which friends' apps take them.
    /// 14: a chat background, built in or a photo of your own.
    /// 15: a photo or voice note can still be on its way (`Message.awaiting`); a device says if it takes them apart.
    /// 16: invites to be friends from people you share a group with.
    /// 17: a group can be kept twice on one device, once per persona in it (`Conversation.groupID`).
    /// 18: requests to join groups through links; a shared group's links, bans and requests waiting for an admin.
    /// 19: a removed friend kept hidden until the notice reaches their app (`Contact.departing`).
    /// 20: a ratchet session carries the sparse post-quantum ratchet's state (its refresh fields from before are gone), a
    /// device can be marked as needing to update (`DeviceLink.needsUpdate`), and post-quantum keys are pinned per contact
    /// (`Contact.pq`, `pqCommit`, `pqCardSent`, `tooOld`).
    /// 21: shared groups with per-sender chains and announce keys (`GroupEpoch.announce`), member cards with an ML-KEM key,
    /// group keys handed out sealed with X25519 and ML-KEM-768. Groups saved before can't be used: they are kept read-only,
    /// as left, with their keys erased.
    /// 22: a ratchet session's post-quantum state no longer waits for the other side's word before mixing a secret in, and
    /// its sending chain can wait to be derived until the first message on it.
    /// 23: each device has keys of its own (`deviceKey`), and the keys of every device you know are pinned
    /// (`DeviceLink.keyPin`). A handshake without device keys isn't taken, so devices on builds before can't talk to this one.
    /// 24: group chains are handed to each member device over pairwise sessions (`GroupPeer`), with no announce keys;
    /// groups saved before are set aside like those before 21.
    /// 25: the account's group secret (`groupSecret`), which group keys are made from and which is replaced when a
    /// device is unlinked; a group can still be on the one before (`SharedGroup.memberSecret`).
    /// 26: devices a contact's account unlinked are remembered and refused (`Contact.revoked`, `contested`).
    /// 27: a deleted or left group's last posts, kept until they reach its mailbox (`partingPosts`); a chat can be
    /// archived (`Conversation.archived`); whether to warn before saving a photo or video out of Pulshade
    /// (`SecuritySettings.warnBeforeSaving`). Waking a locked iPhone, friend request wake-ups and receiving while
    /// auto-locked stop being saved: they're always on.
    /// 28: invites to groups and channels wait for a yes (`groupOffers`), channel codes followed (`followsAsked`, with the tag channel invites carry), and
    /// the channel a stranger said hello on (`Contact.viaCode`); up to three spare keys per friend, one of them reusable
    /// (`Contact.moreSpares`, `SpareKey.slot`, `SpareKey.answers`).
    /// 29: the newest sealed backup this device made or restored (`backupStamp`), which the backup itself carries too;
    /// a session's kept keys of skipped messages say when they were kept, and it counts messages since its last
    /// post-quantum secret.
    /// Also in 29: auto-lock can lock the moment you leave (`SecuritySettings.lockImmediately`), and can close everything
    /// (`SecuritySettings.fullLock`).
    /// Also in 29: a contact's account unlinking a device holds their unvouched new devices (`Contact.unlinked`), a linked
    /// device keeps its approver's vouch (`deviceVouch`), followed channel codes keep the channel they name
    /// (`FollowedCode.channel`), and shared groups keep moves to new keys and disputes over them (`SharedGroup.renewals`,
    /// `disputed`, `renewing`, `foreignMove`) and which passed-on chains are unproven (`GroupReader.unproven`).
    /// Also in 29 (build 22): a contact's mailbox moves every week (`Contact.mailboxSince`, `formerMailboxes`, `movedHeard`);
    /// reader uses of your files this device still has to spend (`blobSpends`), and a file's padded
    /// size on the relay (`Attachment.padded`).
    /// Also in 29: public names for groups and channels (`publicNames`, `namesToRelease`), and short links (`shortLinks`).
    /// 30: collectibles: the copies your identities hold (`collectibles`), the signed list and its pictures in the media
    /// pool (`collectibleList`, `collectiblePictures`), a profile's showcase (`Profile.showcase`, `Contact.showcase`) and
    /// whether friends see your collection (`hideCollection`).
    /// Also in 30: a contact's last-seen wallets (`Contact.knownWallets`) and newest profile stamp (`profileStamp`); whether a channel you post in protects its posts from copying (`Conversation.protectPosts`), and how long the Burn tab's ring is held for Lock, Detach and Burn (`SecuritySettings.lockHold`,
    /// `detachHold`, `burnHold`) and whether they've been chosen (`holdTimesChosen`).
    /// Also in 30: the collectible shown beside your name (`Profile.nameBadge`).
    /// 31: gifts of collectibles: the tokens of the ones still open and the ids of the ones settled (`gifts`), a message
    /// can be a gift card (`Message.gift`), a copy keeps the week the relay last dated it (`Collectible.stamp`, `fresh`),
    /// and a device says if it opens gifts (`DeviceLink.readsGifts`). Also the groups a friend put you in without asking,
    /// counted per day (`autoJoins`), and whether an invite's link left the app (`OpenInvite.sentOut`). Also in 31, before
    /// it shipped: a group's members waiting to be taken out after leaving (`SharedGroup.leaving`) and where this device's
    /// own chains were (`SharedGroup.chainMarks`), both optional.
    /// Also in 31: group posts kept as their authors signed them (`Message.signedPost`, `signedMedia`), the media hashes a
    /// newcomer's earlier posts must match (`ChannelHistoryWindow.media`), whether a group shows newcomers earlier posts
    /// (`GroupSettings.history`), and whether a device takes signed earlier posts (`DeviceLink.readsSignedHistory`).
    /// Also in 31: group settings too big to go inline travel on the blob store: a group's uploads of them and the
    /// references waiting to be fetched (`SharedGroup.settingsUploads`, `settingsFetches`), posts waiting for an upload
    /// (`GroupOutgoing.waits`, `settings`), and invites waiting for theirs (`inviteFetches`).
    /// Also in 31: mail from a friend that came before their keys did, kept sealed until it can be read (`awaitingKeys`).
    /// Also in 31: your messages waiting to hear from the relay that they reached their phone (`collectWatch`), and when
    /// each of your messages was sent, delivered and read (`Message.sentAt`, `deliveredAt`, `readAt`, `reachedAt`).
    /// 32: the record of which key each username belongs to and what this device has seen of it (`nameChain`, `seenNames`,
    /// `nameAlerts` and the other `name…` fields, `ownNameVersions`), wake-up registrations the relay has taken
    /// (`pushConfirmed`), a relay backup still to be deleted (`backupDeleteOwed`), a received message's timer waiting to
    /// be seen (`Message.expiresAfter`), whether a file is up (`Message.fileUploaded`) and timer changes in order
    /// (`timerStamp`, `timerBy`). All optional.
    /// 33: join requests already dealt with, each kept for a request's whole life (`SharedGroup.handledJoinsTimed`, in
    /// place of `handledJoins`), and a group's settings may name the version they were made from
    /// (`GroupSettings.previous`, read and checked, not yet written). Both optional.
    /// 34: pinned messages and polls (`Conversation.pins`, `Message.poll`) and whether a device reads them and was sent
    /// the ones kept back (`DeviceLink.readsPinsAndPolls`, `toldPinsAndVotes`); the join links seen with a second key
    /// (`hybridLinks`); and the newest reports mailbox seen and when this device last looked (`reportsIssued`,
    /// `reportsCheckedAt`). All optional. Also in 34, before it shipped: whether a new account's recovery code is still
    /// to be saved (`recoveryUnsaved`).
    /// 35: your own photos, clips, voice notes and stories are kept in the sealed media pool, where only received ones were
    /// (`Message.imageFile`, `videoFile`, `VoiceNote.audioFile`, `Story.mediaFile`). No new fields, but a build before shows
    /// them and then sends them again without their picture or sound, so it has to refuse the data.
    /// `Message.resentAt` and `resends` came without a bump on purpose: a build before them only loses its place in the
    /// resend timetable, and a bump would lock out anyone who ends up back on that build.
    /// 36: whether the account is still waiting for a yes to connect directly (`SecuritySettings.usedTor`, in place of `tor`,
    /// `torSince` and `torFromStart`). A build before doesn't know it, and would go over Tor.
    static let currentFormat = 36
    var profile = Profile()
    var contacts: [Contact] = []
    var invites: [OpenInvite] = []
    var conversations: [Conversation] = []
    var stories: [Story] = []
    var outbox: [Outgoing] = []
    /// New accounts start in Light. Data saved before the theme was kept opens in Dark, as it always has.
    var theme: String = Theme.light.id
    /// What sits behind the messages in every chat.
    var chatBackground = ChatBackground()
    var relay = AppData.defaultRelay
    /// A relay to put in new invites, from builds that had crew relays. Only ever used if it's an allowed one.
    var inviteRelay: String?
    var security = SecuritySettings()
    /// The decoy identity's seed, kept here (inside the real vault) so it can be removed cleanly later.
    /// This device's id, sent with every envelope so people can tell your devices apart.
    var deviceID = Data.random(16)
    /// The seed of this device's own keys (`DeviceKey`), sealed with a key in this device's Keychain
    /// (`Vault.sealDeviceSeed`). Never in the backup or anything sent to another device.
    var deviceKey: Data?
    /// Links you're offering to new devices, waiting for them to scan.
    /// Chat codes you made whose chats haven't ended yet.
    var chatCodes: [ChatCodeOffer] = []
    var personas: [Persona] = []
    var requests: [FriendRequest] = []
    /// Fingerprints whose requests are dropped without a trace.
    var blocked: [String] = []
    /// The names people had when you blocked them, so the blocked list can show who they are.
    var blockedNames: [String: String] = [:]
    /// The persona you're currently acting as. Nil is your main identity.
    var activePersona: UUID?
    var decoySeed: Data?
    /// The identity the panic passcode opens, kept so it can be removed cleanly.
    var panicSeed: Data?
    /// Only in the panic passcode's landing account: the public key a relay backup is filed under, to erase it with
    /// the delete-only token (see `forgetToken`). Kept until the relay has answered, then dropped.
    var pendingBackupForget: Data?
    /// Inside a decoy: the decoy and panic passcodes it pretends to have.
    var facade = Facade()
    /// Hashes of envelopes that came outside a ratchet session, so a replayed one is ignored.
    var seenEnvelopes: [String: Date] = [:]
    /// Where `seenEnvelopes` keeps the newest time among the digests a pool had to let go of when it was full
    /// (`SeenPool`): an envelope of that pool sent no later than it may have been one of them, so it is refused. Kept in
    /// `seenEnvelopes` under names no digest can have, so the saved format is unchanged: an older build just keeps
    /// them as more entries, and they age out with the rest.
    static let seenFloorKeys: Set<String> = [SeenPool.contact.floorKey!, SeenPool.stranger.floorKey!, SeenPool.ratchet.floorKey!]
    /// Your messages' envelopes the relay took, by `LockedDelivery.digest(of:)`, so a friend's phone can confirm one
    /// while locked (`Payload.collected`). Kept as long as `seenEnvelopes`.
    var sentDigests: [String: SentDigest] = [:]
    /// Your messages the relay has, by their stamp's hash in hex, until it says they reached their phone or a week
    /// passes (`CollectWatch`). Nil when there are none.
    var collectWatch: [String: CollectWatch]?
    /// Your own usernames that the relay answered for with a key that isn't yours, when this device last checked
    /// (`AppModel.auditOwnNames`). Nil when there are none.
    var nameAlerts: [String]?
    /// Usernames you have looked up, each as a short hash, with the fingerprint that answered: a later answer under
    /// another key is pointed out (`AppModel.nameChanged`). Never in a backup.
    var seenNames: [String: String]?
    /// The newest heads of the relay's name record this device has checked (`NameRecord`), oldest first and numbered
    /// one after another: each newer one has to follow from the last, and friends' heads are compared against these.
    /// Never in a backup.
    var nameChain: [SeenHead]?
    var nameHead: SeenHead? { nameChain?.last }
    /// How often lately a head couldn't be followed because the relay held back the heads in between or answered with
    /// an old one: up one each time, down one for each that could. Never in a backup.
    var nameUnchecked: Int?
    /// The newest head of this device's that the outside witnesses were found to have signed, and when; and the head
    /// this device had when it last asked, which they are waited on to reach. Never in a backup.
    var nameWitnessed: SeenHead?
    var nameWitnessAsked: SeenHead?
    /// When a head last couldn't be followed; how many days running the daily fetch of the newest head has failed; and
    /// when this device let go of each of its names lately, by short hash. Never in a backup.
    var nameUncheckedAt: Date?
    var nameHeadMisses: Int?
    var nameLetGo: [String: Date]?
    /// Which mailboxes the relay has taken this phone's wake-up registration for, and when (`PushConfirmed`), so a round
    /// cut short carries on where it stopped and a mailbox never registered goes first. Never in a backup.
    var pushConfirmed: PushConfirmed?
    /// Friends' heads that are ahead of this device's, by friend, until its record reaches them. Never in a backup.
    var nameWaiting: [String: WaitingHead]?
    /// The head each identity tells its friends, by persona id ("" for the main one). Each is fetched on its own, at
    /// its own time, so two personas never tell the same friend the same stale head. Never in a backup.
    var nameReports: [String: SeenHead]?
    /// How many times each of your usernames has changed owner by the record, by short hash: a higher count than this
    /// device remembers means the name was somewhere else in between.
    var ownNameVersions: [String: UInt64]?
    /// Your usernames whose count went up without this device letting go of them, until you have seen it.
    var nameSlips: [String]?
    /// Something wrong with the record itself, until you have seen it. Never in a backup.
    var nameTrouble: NameTrouble?
    /// Backups were turned off and the relay hasn't yet confirmed its copy is erased: asked again until it has.
    var backupDeleteOwed: Bool?
    /// Leftover handles from older versions have been looked for. Done once, not at every unlock.
    var handlesTidied = false
    /// Which profile fields have been sent to contacts once since they started travelling with profiles: 1 bios,
    /// 2 @handles. Before, contacts only had them after an edit.
    var profileShared = 0
    /// The audience and lifetime last chosen for a story, by persona ("main" for your main identity).
    var storyChoices: [String: StoryChoice] = [:]
    /// Video clips still arriving, by story.
    var clipParts: [UUID: ClipParts] = [:]
    /// Announcements already shown, so one deleted here doesn't come back.
    var announcementsSeen: [String] = []
    /// When this account was made or recovered on this device. Accounts from before it was kept have none, which
    /// counts as older than any fresh-start order (see `Announcement.isFreshStart`).
    var bornAt: Date?
    /// When the sealed backup on the relay was last saved, and a hash of what it held (without these two fields),
    /// so an unchanged account isn't uploaded again. Neither is ever in the backup itself.
    var backupSavedAt: Date?
    var backupDigest: Data?
    /// The newest sealed backup this device made or restored: its count and when it was made. Every backup carries its
    /// own inside the seal, counting higher than the one before, so a copy older than one this device already had is
    /// recognised at recovery (`AppModel.backup(of:)`). Nil before the first.
    var backupStamp: BackupStamp?
    /// Files of yours kept on the relay that still have to be erased there (a message of yours was deleted while the
    /// relay couldn't be reached). Each is tried again until the relay says it's gone, or its time is up.
    var blobWipes: [BlobWipe] = []
    /// Uses of your files' reader tokens that this device spends itself, so a reader list can have a fixed shape and still
    /// let the relay erase the file once everyone has it (`BlobReaders`, `BlobSpend`).
    var blobSpends: [BlobSpend] = []
    /// Invites whose group settings are on the blob store, waiting to be fetched (`InviteFetch`).
    var inviteFetches: [InviteFetch] = []
    /// Your requests to join groups through their links, until each is answered.
    var joinAsks: [JoinAsk] = []
    /// Join links whose preview this device has seen carry the ML-KEM key requests are sealed to (each by
    /// `JoinSlot.tag` of the link's secret; the `maxHybridLinks` seen most lately). From then on a preview for the same link
    /// without that key isn't taken, so an older preview put back in its place can't have a request sealed to the
    /// X25519 key alone.
    var hybridLinks: [Data] = []
    static let maxHybridLinks = 500
    /// When the newest reports mailbox this device has seen was published (`ReportInbox.issued`): one published before
    /// it isn't used. And when this device last looked (`AppModel.noteReportsMailbox`, once a day).
    var reportsIssued: Int?
    var reportsCheckedAt: Date?
    /// Invites to be friends from people you share a group with, until you answer.
    var friendInvites: [GroupFriendInvite] = []
    /// Invites to groups and channels you aren't in, until you answer (`GroupOffer`).
    var groupOffers: [GroupOffer] = []
    /// "persona|fingerprint" → the codes of that person's channels you followed lately (`FollowedCode`): the invite for
    /// each code's own channel is taken without asking again, for two weeks after you followed it.
    var followsAsked: [String: [FollowedCode]] = [:]
    /// "persona|fingerprint" → when that friend put this account in a group or channel without asking, in the last day:
    /// kept here so closing the app doesn't start the daily count again.
    var autoJoins: [String: [Date]] = [:]
    /// Public names this device claimed for groups and channels (`PublicName`), to keep them in step and let them go.
    var publicNames: [PublicName] = []
    /// Names given up that the relay may still list, tried again until it doesn't (`releasePendingNames`).
    var namesToRelease: [NameRelease] = []
    /// Short links this device made (`ShortLinkRecord`), kept to keep them listed and to mark them no longer good.
    var shortLinks: [ShortLinkRecord] = []
    /// Random bytes every linked device of the account holds, which group keys are made from with the seed
    /// (`GroupMemberKeys`). Replaced when a device is unlinked, and every group then moves to keys made with the new one.
    /// Nil: the seed alone (an account from before; its lead device makes one at unlock).
    var groupSecret: Data?
    /// The device that approved this one vouching for it (`DeviceVouch`), shown to the main persona's contacts whenever
    /// this device introduces itself. Nil on a device that made the account, or was linked by a build before.
    var deviceVouch: DeviceVouch?
    /// When this device may move groups still on an older group secret to the current one: at once on the device that
    /// made it, a while after on the others (so the one that made it goes first).
    var groupRenewAfter: Date?
    /// The last posts of groups deleted or left on this device (the owner's "deleted", a member's "left", and anything
    /// still waiting to go), kept after the group itself is gone and tried with the rest of the outbox until they're on
    /// the relay, for a week at most. Without them one failed try (no signal, say) meant nobody was told.
    var partingPosts: [PartingPost] = []
    /// Envelopes from a friend this device can't open yet: their keys, or the device that sent them, haven't arrived (a
    /// hello still in another mailbox, say). Kept here, sealed as they came, instead of on the relay (where they'd be
    /// fetched again on every check) or thrown away after a few minutes, and read as soon as what they wait for is known
    /// (`AppModel.retryAwaitingKeys`). A week at most. This device only: never in a backup or a detached copy.
    var awaitingKeys: [HeldMail]?
    /// Pieces of saved data this build couldn't read (one chat, one contact, one message...), kept exactly as they were
    /// saved instead of locking the whole account out (`AppData.rescue`). Inside the sealed vault only: never in the
    /// backup and never sent anywhere. A later build that reads them can bring them back. Keyed by where they came from.
    /// Not a format bump on purpose: a build before this drops them, which loses nothing it could have read anyway, while
    /// a bump would lock out anyone who ends up on the build before (a TestFlight copy and an App Store copy, say).
    var setAside: [String: [Data]]?
    /// How many pieces the last unlock set aside that haven't been mentioned yet.
    var setAsideUnseen: Int?
    /// The sealed media pool's filler files this account made (`MediaPool.ownFillers`): the only ones it may reuse. Files
    /// it doesn't know may be another account's on this device, so it never touches them. This device only: not in a
    /// backup.
    var mediaFillers: [String]?
    /// The collectibles every identity on this account holds (each copy names its holder's key), as the relay last said.
    /// Not in a backup: they live on the relay under each identity's key and come back from there.
    var collectibles: [Collectible]?
    /// The collectibles list as the relay sent it, signed by the Pulshade Admin key, and its tag for asking again.
    var collectibleList: CollectibleList.Signed?
    var collectibleListTag: String?
    /// Collectible pictures fetched so far, sealed in the media pool, by their SHA-256. This device only.
    var collectiblePictures: [String: MediaFileRef]?
    /// Gifts of collectibles given and received (`GiftRecord`): the open ones with their tokens, and the ids of settled
    /// ones for a while.
    var gifts: [GiftRecord]?
    /// Messages written to go out later (`ScheduledMessage`). In the vault like everything else, wiped with it, and never
    /// in the relay backup: they are chat, and chat stays on the device.
    var scheduled: [ScheduledMessage]?
    /// This account was made on this device and its recovery code hasn't been confirmed as saved yet: the chats list
    /// says so until it is (`AppModel.markRecoverySaved`). Nil once saved, on a recovered account, and in data from
    /// before sign-up stopped showing the code.
    var recoveryUnsaved: Bool?
    /// Friends don't see your collection or showcase.
    var hideCollection: Bool?
    init() {}

    /// The relay new identities use. A build can set `PulshadeRelay` in its Info.plist (a development
    /// build can point at the relay on your computer); otherwise it's a relay on this machine.
    /// The relay's https address, the one Pulshade connects to. Nil in a build with a relay of its own, which is reached at
    /// `defaultRelay` itself.
    static var directRelay: String? {
        #if DEBUG
        if let test = ProcessInfo.processInfo.environment["PULSHADE_TEST_RELAY_DIRECT"] { return Invite.validRelay(test) }
        #endif
        guard let configured = Bundle.main.object(forInfoDictionaryKey: "PulshadeRelayDirect") as? String,
              let relay = Invite.validRelay(configured), !Invite.isOnion(relay) else { return nil }
        return relay
    }

    static var defaultRelay: String {
        #if DEBUG
        // Tests run against their own throwaway relay, never the real one.
        if let test = Invite.validRelay(ProcessInfo.processInfo.environment["PULSHADE_TEST_RELAY"]) { return test }
        #endif
        let configured = Bundle.main.object(forInfoDictionaryKey: "PulshadeRelay") as? String
        #if DEBUG
        return Invite.validRelay(configured) ?? "http://127.0.0.1:7878"
        #else
        if let relay = Invite.validRelay(configured) { return relay }
        // A release app bundle with no usable relay would fall back to this machine. Stop rather than run on
        // with a server that isn't there. (A test
        // run or a command-line binary has no `.app` bundle; it keeps the local fallback.)
        guard Bundle.main.bundleURL.pathExtension != "app" else {
            preconditionFailure("PulshadeRelay is missing or invalid in this build")
        }
        return "http://127.0.0.1:7878"
        #endif
    }

    /// Tolerates fields added after a vault was written.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Saved by a newer build: leave it exactly as it is rather than lose what this one can't read.
        let written = try c.decodeIfPresent(Int.self, forKey: .format) ?? 0
        guard written <= Self.currentFormat else {
            throw DecodingError.dataCorruptedError(forKey: .format, in: c, debugDescription: "Saved by a newer version of PULSHADE")
        }
        // Kept as written until the first unlock has brought it up to date (`AppModel.didUnlock`), which sets it to the
        // current format.
        format = written
        profile = try c.decodeIfPresent(Profile.self, forKey: .profile) ?? Profile()
        contacts = try c.decodeIfPresent([Contact].self, forKey: .contacts) ?? []
        invites = try c.decodeIfPresent([OpenInvite].self, forKey: .invites) ?? []
        conversations = try c.decodeIfPresent([Conversation].self, forKey: .conversations) ?? []
        if written < 24 {
            for k in conversations.indices where conversations[k].shared != nil {
                conversations[k].shared?.gone = true
                conversations[k].shared?.epochs = []
                conversations[k].shared?.chains = [:]
                conversations[k].shared?.candidates = []
                conversations[k].shared?.reader = GroupReader()
                conversations[k].shared?.outbox = []
                conversations[k].shared?.kept = nil
                conversations[k].shared?.heldMail = nil
                conversations[k].shared?.pendingSettings = nil
                conversations[k].shared?.linkSecrets = nil
                conversations[k].shared?.chainStarts = nil
                conversations[k].shared?.peers = nil
            }
        }
        stories = try c.decodeIfPresent([Story].self, forKey: .stories) ?? []
        outbox = try c.decodeIfPresent([Outgoing].self, forKey: .outbox) ?? []
        theme = try c.decodeIfPresent(String.self, forKey: .theme) ?? Theme.dark.id
        chatBackground = (try? c.decodeIfPresent(ChatBackground.self, forKey: .chatBackground)) ?? ChatBackground()
        relay = try c.decodeIfPresent(String.self, forKey: .relay) ?? AppData.defaultRelay
        inviteRelay = try c.decodeIfPresent(String.self, forKey: .inviteRelay)
        // Settings that couldn't be read say nothing of whether Tor was on, so whoever may have used it is asked.
        security = try c.decodeIfPresent(SecuritySettings.self, forKey: .security) ?? {
            var unknown = SecuritySettings()
            unknown.usedTor = Connection.torWasOnByDefault
            return unknown
        }()
        decoySeed = try c.decodeIfPresent(Data.self, forKey: .decoySeed)
        deviceID = try c.decodeIfPresent(Data.self, forKey: .deviceID) ?? .random(16)
        deviceKey = try c.decodeIfPresent(Data.self, forKey: .deviceKey)
        chatCodes = (try? c.decodeIfPresent([ChatCodeOffer].self, forKey: .chatCodes)) ?? []
        blobWipes = (try? c.decodeIfPresent([BlobWipe].self, forKey: .blobWipes)) ?? []
        blobSpends = (try? c.decodeIfPresent([BlobSpend].self, forKey: .blobSpends)) ?? []
        inviteFetches = (try? c.decodeIfPresent([InviteFetch].self, forKey: .inviteFetches)) ?? []
        joinAsks = (try? c.decodeIfPresent([JoinAsk].self, forKey: .joinAsks)) ?? []
        hybridLinks = (try? c.decodeIfPresent([Data].self, forKey: .hybridLinks)) ?? []
        reportsIssued = try? c.decodeIfPresent(Int.self, forKey: .reportsIssued)
        reportsCheckedAt = try? c.decodeIfPresent(Date.self, forKey: .reportsCheckedAt)
        friendInvites = (try? c.decodeIfPresent([GroupFriendInvite].self, forKey: .friendInvites)) ?? []
        groupOffers = (try? c.decodeIfPresent([GroupOffer].self, forKey: .groupOffers)) ?? []
        followsAsked = (try? c.decodeIfPresent([String: [FollowedCode]].self, forKey: .followsAsked)) ?? [:]
        autoJoins = (try? c.decodeIfPresent([String: [Date]].self, forKey: .autoJoins)) ?? [:]
        publicNames = (try? c.decodeIfPresent([PublicName].self, forKey: .publicNames)) ?? []
        namesToRelease = (try? c.decodeIfPresent([NameRelease].self, forKey: .namesToRelease)) ?? []
        shortLinks = (try? c.decodeIfPresent([ShortLinkRecord].self, forKey: .shortLinks)) ?? []
        personas = try c.decodeIfPresent([Persona].self, forKey: .personas) ?? []
        requests = (try? c.decodeIfPresent([FriendRequest].self, forKey: .requests)) ?? []
        blocked = try c.decodeIfPresent([String].self, forKey: .blocked) ?? []
        blockedNames = (try? c.decodeIfPresent([String: String].self, forKey: .blockedNames)) ?? [:]
        activePersona = try c.decodeIfPresent(UUID.self, forKey: .activePersona)
        panicSeed = try c.decodeIfPresent(Data.self, forKey: .panicSeed)
        pendingBackupForget = try c.decodeIfPresent(Data.self, forKey: .pendingBackupForget)
        facade = (try? c.decodeIfPresent(Facade.self, forKey: .facade)) ?? Facade()
        seenEnvelopes = (try? c.decodeIfPresent([String: Date].self, forKey: .seenEnvelopes)) ?? [:]
        sentDigests = (try? c.decodeIfPresent([String: SentDigest].self, forKey: .sentDigests)) ?? [:]
        collectWatch = try? c.decodeIfPresent([String: CollectWatch].self, forKey: .collectWatch)
        backupDeleteOwed = try? c.decodeIfPresent(Bool.self, forKey: .backupDeleteOwed)
        nameAlerts = try? c.decodeIfPresent([String].self, forKey: .nameAlerts)
        seenNames = try? c.decodeIfPresent([String: String].self, forKey: .seenNames)
        nameChain = try? c.decodeIfPresent([SeenHead].self, forKey: .nameChain)
        nameWaiting = try? c.decodeIfPresent([String: WaitingHead].self, forKey: .nameWaiting)
        nameUnchecked = try? c.decodeIfPresent(Int.self, forKey: .nameUnchecked)
        nameWitnessed = try? c.decodeIfPresent(SeenHead.self, forKey: .nameWitnessed)
        nameWitnessAsked = try? c.decodeIfPresent(SeenHead.self, forKey: .nameWitnessAsked)
        nameUncheckedAt = try? c.decodeIfPresent(Date.self, forKey: .nameUncheckedAt)
        nameHeadMisses = try? c.decodeIfPresent(Int.self, forKey: .nameHeadMisses)
        nameLetGo = try? c.decodeIfPresent([String: Date].self, forKey: .nameLetGo)
        pushConfirmed = try? c.decodeIfPresent(PushConfirmed.self, forKey: .pushConfirmed)
        nameReports = try? c.decodeIfPresent([String: SeenHead].self, forKey: .nameReports)
        ownNameVersions = try? c.decodeIfPresent([String: UInt64].self, forKey: .ownNameVersions)
        nameSlips = try? c.decodeIfPresent([String].self, forKey: .nameSlips)
        nameTrouble = try? c.decodeIfPresent(NameTrouble.self, forKey: .nameTrouble)
        handlesTidied = (try? c.decodeIfPresent(Bool.self, forKey: .handlesTidied)) ?? false
        profileShared = (try? c.decodeIfPresent(Int.self, forKey: .profileShared)) ?? 0
        storyChoices = (try? c.decodeIfPresent([String: StoryChoice].self, forKey: .storyChoices)) ?? [:]
        clipParts = (try? c.decodeIfPresent([UUID: ClipParts].self, forKey: .clipParts)) ?? [:]
        announcementsSeen = (try? c.decodeIfPresent([String].self, forKey: .announcementsSeen)) ?? []
        bornAt = try? c.decodeIfPresent(Date.self, forKey: .bornAt)
        backupSavedAt = try? c.decodeIfPresent(Date.self, forKey: .backupSavedAt)
        backupDigest = try? c.decodeIfPresent(Data.self, forKey: .backupDigest)
        backupStamp = try? c.decodeIfPresent(BackupStamp.self, forKey: .backupStamp)
        groupSecret = try c.decodeIfPresent(Data.self, forKey: .groupSecret)
        deviceVouch = try? c.decodeIfPresent(DeviceVouch.self, forKey: .deviceVouch)
        groupRenewAfter = try? c.decodeIfPresent(Date.self, forKey: .groupRenewAfter)
        partingPosts = (try? c.decodeIfPresent([PartingPost].self, forKey: .partingPosts)) ?? []
        awaitingKeys = try? c.decodeIfPresent([HeldMail].self, forKey: .awaitingKeys)
        setAside = try? c.decodeIfPresent([String: [Data]].self, forKey: .setAside)
        setAsideUnseen = try? c.decodeIfPresent(Int.self, forKey: .setAsideUnseen)
        mediaFillers = try? c.decodeIfPresent([String].self, forKey: .mediaFillers)
        collectibles = try? c.decodeIfPresent([Collectible].self, forKey: .collectibles)
        collectibleList = try? c.decodeIfPresent(CollectibleList.Signed.self, forKey: .collectibleList)
        collectibleListTag = try? c.decodeIfPresent(String.self, forKey: .collectibleListTag)
        collectiblePictures = try? c.decodeIfPresent([String: MediaFileRef].self, forKey: .collectiblePictures)
        gifts = try? c.decodeIfPresent([GiftRecord].self, forKey: .gifts)
        hideCollection = try? c.decodeIfPresent(Bool.self, forKey: .hideCollection)
        scheduled = try? c.decodeIfPresent([ScheduledMessage].self, forKey: .scheduled)
        recoveryUnsaved = try? c.decodeIfPresent(Bool.self, forKey: .recoveryUnsaved)
    }
}

/// What a sealed backup says about itself, inside the seal, where the relay can't change it: a count that only goes up
/// (`next`), and when it was made, which is shown before it is restored.
struct BackupStamp: Codable, Equatable {
    var counter: UInt64
    var madeAt: Date

    /// The stamp for the next backup after `last`: one more than it, or the time in seconds if that is more, so backups
    /// made by an account's different devices still count up roughly in the order they were made.
    static func next(after last: BackupStamp?, now: Date = Date()) -> BackupStamp {
        BackupStamp(counter: max((last?.counter ?? 0) &+ 1, UInt64(max(0, now.timeIntervalSince1970))), madeAt: now)
    }
}

extension Announcement {
    /// Signed by the Pulshade Admin key this build carries.
    @MainActor var isGenuine: Bool { isGenuine(adminKey: AppModel.adminKey) }
}

/// The replay table (`AppData.seenEnvelopes`) in three parts, each full on its own, so whoever can write to one can't
/// push the others' digests out: what strangers can send (friend requests to a public username, hellos to a channel's
/// code), what only contacts can (everything else outside a session), and ratchet messages read once already. A replayed
/// ratchet message can't be opened anyway; its pool's floor only stops one the relay replays after its digest was let go
/// from starting new keys over a healthy chat.
enum SeenPool {
    case contact, stranger, ratchet

    var prefix: String {
        switch self { case .contact: "" case .stranger: "s:" case .ratchet: "r:" }
    }
    var floorKey: String? {
        switch self { case .contact: "floor" case .stranger: "floor.s" case .ratchet: "floor.r" }
    }
    /// Whether a key of the table belongs to this pool (floors belong to none).
    func holds(_ key: String) -> Bool {
        if AppData.seenFloorKeys.contains(key) { return false }
        switch self {
        case .contact: return !key.contains(":")
        case .stranger, .ratchet: return key.hasPrefix(prefix)
        }
    }
}

// MARK: - Opening saved data that won't read in one go

extension AppData {
    /// Opens saved data that didn't decode as a whole: everything that still reads is kept, and each piece that doesn't
    /// (a contact, a chat, a message, a setting) is set aside exactly as it was saved (`setAside`) instead of the whole
    /// account staying locked. Nil when the data was saved by a newer build (that stays refused, so nothing it wrote is
    /// lost) or isn't account data at all. Only ever tried after the ordinary decode has failed.
    static func rescue(_ json: Data) -> AppData? {
        guard var top = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else { return nil }
        let written = (top["format"] as? NSNumber)?.intValue ?? 0
        guard written <= currentFormat else { return nil }
        let decoder = JSONDecoder.pulshade
        var aside: [String: [Data]] = [:]
        // Whatever an earlier rescue set aside stays set aside.
        if let earlier = top["setAside"],
           let bytes = fragment(earlier), let kept = try? decoder.decode([String: [Data]].self, from: bytes) {
            aside = kept
        }
        top["setAside"] = nil
        top["setAsideUnseen"] = nil
        var newlyAside = 0
        func setAside(_ value: Any, as key: String) {
            guard let bytes = fragment(value) else { return }
            aside[key, default: []].append(bytes)
            newlyAside += 1
        }
        func reads<T: Decodable>(_ value: Any, as type: T.Type) -> Bool {
            guard let bytes = fragment(value) else { return false }
            return (try? decoder.decode(type, from: bytes)) != nil
        }

        // Lists, one entry at a time. `rescuing` may give a repaired entry and the parts it left out to set aside.
        func filter<T: Decodable>(_ key: String, _ type: T.Type,
                                  rescuing: ((Any) -> (fixed: Any, left: [(Any, String)])?)? = nil) {
            guard let items = top[key] as? [Any] else { return }
            var kept: [Any] = []
            for item in items {
                if reads(item, as: type) {
                    kept.append(item)
                } else if let repair = rescuing?(item), reads(repair.fixed, as: type) {
                    kept.append(repair.fixed)
                    for (part, partKey) in repair.left { setAside(part, as: partKey) }
                } else {
                    setAside(item, as: key)
                }
            }
            top[key] = kept
        }
        filter("contacts", Contact.self)
        filter("invites", OpenInvite.self)
        filter("stories", Story.self)
        filter("outbox", Outgoing.self)
        filter("personas", Persona.self)
        // A chat that won't read often has one message that won't: keep the chat and set that message aside.
        filter("conversations", Conversation.self) { item in
            guard var convo = item as? [String: Any], let messages = convo["messages"] as? [Any] else { return nil }
            var good: [Any] = [], bad: [(Any, String)] = []
            for message in messages {
                if reads(message, as: Message.self) { good.append(message) } else { bad.append((message, "messages")) }
            }
            guard !bad.isEmpty else { return nil }
            convo["messages"] = good
            return (convo, bad)
        }

        // Then every other field on its own: one that won't read goes aside, and the account starts with its default.
        for key in top.keys.sorted() where key != "format" {
            guard let value = top[key] else { continue }
            let alone: [String: Any] = ["format": written, key: value]
            guard let bytes = try? JSONSerialization.data(withJSONObject: alone),
                  (try? decoder.decode(AppData.self, from: bytes)) == nil else { continue }
            setAside(value, as: key)
            top[key] = nil
        }

        guard let bytes = try? JSONSerialization.data(withJSONObject: top),
              var data = try? decoder.decode(AppData.self, from: bytes) else { return nil }
        data.setAside = aside.isEmpty ? nil : aside
        data.setAsideUnseen = newlyAside > 0 ? newlyAside : nil
        return data
    }

    private static func fragment(_ value: Any) -> Data? {
        guard JSONSerialization.isValidJSONObject([value]) else { return nil }
        return try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])
    }
}

/// The wake-up registrations the relay has answered yes to. `mark` is a hash of what they were made with (the device
/// token, sound, tone, call token): anything else and they all count as not made. `keys` are receive keys in hex, each
/// with when the relay last took it.
struct PushConfirmed: Codable, Equatable {
    var mark: String
    var keys: [String: Date]
}
