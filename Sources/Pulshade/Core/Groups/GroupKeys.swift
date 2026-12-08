import Foundation
import CryptoKit
import os

// Groups that share one mailbox on the relay (see docs/groups-design.md).
//
// A message is sealed once, with the sender's own chain key for the current *epoch*, and posted once into the group's
// mailbox; every member reads it from there. Each sender device starts its chain from random bytes of its own, and hands
// where it starts to each other member device over a pairwise session (`GroupPeer`: the same post-quantum Double Ratchet
// 1:1 chats use, set up between the two members' group keys and carried in the group's mailbox). Readers keep only each
// chain's next position and forget every key once used, so whoever takes a member's phone opens nothing it already read.
// A new epoch is started whenever someone
// leaves or is removed: they don't get the new key, and can't read what follows. Group keys are handed out sealed with
// X25519 and ML-KEM-768 together, so a recording broken later by a quantum computer opens none of them.
// Each member signs as a key made for this group alone, so two groups can't tell they share someone, and nobody in a
// group can pass a message off as another member's.

private func derive(_ key: Data, _ label: String, salt: Data = Data()) -> Data {
    HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: key), salt: salt, info: Data(label.utf8), outputByteCount: 32)
        .withUnsafeBytes { Data($0) }
}

private func hmac(_ key: Data, _ byte: UInt8) -> Data {
    Data(HMAC<SHA256>.authenticationCode(for: Data([byte]), using: SymmetricKey(data: key)))
}

private func bytes(_ uuid: UUID) -> Data {
    withUnsafeBytes(of: uuid.uuid) { Data($0) }
}

private func be32(_ n: UInt32) -> Data { withUnsafeBytes(of: n.bigEndian) { Data($0) } }

/// Epoch and version numbers that arrive from others are only taken in this range, so nothing can overflow on them.
let groupNumberRange = 1..<Int(Int32.max)

/// This account's keys in one group: made from the account's seed, the group's id and the account's group secret
/// (`AppData.groupSecret`), so every device of the account (and a recovered one) has the same, and they are tied to
/// nothing outside the group. The group secret is random, held only by the account's linked devices, and replaced when
/// one is unlinked, so a device that was taken out can't work out the keys the account moves to. An empty secret is
/// the seed alone, as accounts had before they first made one.
struct GroupMemberKeys {
    let signing: Curve25519.Signing.PrivateKey
    let agreement: Curve25519.KeyAgreement.PrivateKey
    private let root: Data

    init(seed: Data, group: UUID, secret: Data? = nil) {
        if let secret, !secret.isEmpty {
            root = derive(seed, "pulshade.group.member.v2", salt: bytes(group) + secret)
        } else {
            root = derive(seed, "pulshade.group.member.v1", salt: bytes(group))
        }
        signing = try! .init(rawRepresentation: derive(root, "signing"))
        agreement = try! .init(rawRepresentation: derive(root, "agreement"))
    }

    var publicKey: Data { signing.publicKey.rawRepresentation }
    var fingerprint: String { Identity.fingerprint(of: publicKey) }

    /// The post-quantum half of this account's keys in the group (ML-KEM-768, and ML-DSA-65 for the envelope join answers
    /// travel in). Made from the same root when needed, never stored.
    var pq: PQKeys {
        let kemSeed = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: root), info: Data("kem".utf8), outputByteCount: 64)
        return try! PQKeys(kemSeed: kemSeed.withUnsafeBytes { Data($0) }, sigSeed: derive(root, "pq.signing"))
    }

    /// As the group's owner: the second secret (`LinkSecrets.pq`) of a join link with these public parts. Made from this
    /// account's root in the group, which is never sent anywhere and is not a key anyone could work back from a public
    /// one (it comes from the account's seed and the group's secret), so the owner's phone makes the same secret again
    /// after a reinstall: requests waiting in the mailbox that comes from it are not left behind.
    func linkSecond(requestPublic: Data, mailboxSendID: Data) -> Data {
        derive(root, "pulshade.group.link.second.v1", salt: requestPublic + mailboxSendID)
    }

    /// Just the ML-KEM private key (cheaper than `pq`, which also makes the signing key).
    var kem: MLKEM768.PrivateKey {
        let kemSeed = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: root), info: Data("kem".utf8), outputByteCount: 64)
        return try! MLKEM768.PrivateKey(seedRepresentation: kemSeed.withUnsafeBytes { Data($0) }, publicKey: nil)
    }
}

/// Sealing a small secret to one member's group keys with X25519 and ML-KEM-768 together: a copy opens only for whoever
/// holds both private keys, and breaking X25519 later (a quantum computer) opens nothing recorded.
enum GroupPQ {
    /// The extra bytes a copy has over the secret it carries: the ML-KEM ciphertext, a nonce and a tag.
    static let overhead = EnvelopeCore.kemCiphertextSize + 12 + 16

    /// One member's copy of `secret`, made with the one-off key `ephemeral`; also the X25519 secret, for a tag to file it
    /// under. Nil when the card's keys are no good.
    static func seal(_ secret: Data, ephemeral: Curve25519.KeyAgreement.PrivateKey, to member: MemberCard, context: Data) -> (shared: Data, box: Data)? {
        guard let kemKey = member.kem, let theirs = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: member.agreementKey),
              let x = try? ephemeral.sharedSecretFromKeyAgreement(with: theirs),
              let encapsulation = try? MLKEM768.PublicKey(rawRepresentation: kemKey).encapsulate() else { return nil }
        let shared = x.withUnsafeBytes { Data($0) }
        let kemSecret = encapsulation.sharedSecret.withUnsafeBytes { Data($0) }
        let key = wrapKey(shared, kemSecret, ephemeral: ephemeral.publicKey.rawRepresentation, ciphertext: encapsulation.encapsulated,
                          member: member.signingKey, context: context)
        guard let box = try? ChaChaPoly.seal(secret, using: key).combined else { return nil }
        return (shared, encapsulation.encapsulated + box)
    }

    /// The X25519 secret between `ephemeral` and this member, to find their copy's tag before opening it.
    static func shared(ephemeral: Data, keys: GroupMemberKeys) -> Data? {
        guard let eph = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: ephemeral),
              let x = try? keys.agreement.sharedSecretFromKeyAgreement(with: eph) else { return nil }
        return x.withUnsafeBytes { Data($0) }
    }

    static func open(_ copy: Data, ephemeral: Data, shared: Data, keys: GroupMemberKeys, kem: MLKEM768.PrivateKey, context: Data) -> Data? {
        let n = EnvelopeCore.kemCiphertextSize
        guard copy.count > overhead else { return nil }
        let ciphertext = Data(copy.prefix(n))
        guard let kemSecret = try? kem.decapsulate(ciphertext).withUnsafeBytes({ Data($0) }),
              let box = try? ChaChaPoly.SealedBox(combined: copy.dropFirst(n)) else { return nil }
        let key = wrapKey(shared, kemSecret, ephemeral: ephemeral, ciphertext: ciphertext, member: keys.publicKey, context: context)
        return try? ChaChaPoly.open(box, using: key)
    }

    private static func wrapKey(_ shared: Data, _ kemSecret: Data, ephemeral: Data, ciphertext: Data, member: Data, context: Data) -> SymmetricKey {
        SymmetricKey(data: derive(shared + kemSecret, "pulshade.group.pq-wrap.v1", salt: context + ephemeral + Data(SHA256.hash(data: ciphertext)) + member))
    }
}

/// One period of a group's keys. Everything the group says in it is sealed with keys that come from `key`.
struct GroupEpoch: Codable, Equatable {
    var number: Int
    var key: Data
    /// How long the relay keeps the group's mail, in days (1 to 7).
    var days: Int = 7
    var started: Date
    /// Whose new-epoch hand-out this came in (a candidate's), so one member can't crowd out another's.
    var from: Data? = nil

    /// Well-formed as received: a number in range and a whole key.
    var isValid: Bool { groupNumberRange.contains(number) && key.count == 32 && (1...7).contains(days) }

    /// How long the relay keeps a group's mail, in days: the most it takes (7), so a member whose phone was off over a
    /// long weekend still gets every post and photo (build 16; it was 3 from build 14). It holds mail even after
    /// everyone has read it (it mustn't learn who has); a member away longer asks the others for what they missed
    /// (`Payload.groupCatchUp`), which carries text but little else.
    static let defaultDays = 7

    static func fresh(number: Int, days: Int = defaultDays) -> GroupEpoch {
        GroupEpoch(number: number, key: .random(32), days: min(max(days, 1), 7), started: Date())
    }

    /// The mailbox this epoch's mail goes to. A new epoch means a new mailbox, so the relay can't line the two up by it.
    var receiveKey: Data { derive(key, "pulshade.group.mailbox.v1") }
    /// A check of the key that the signed settings carry, so a key handed over (in an invite, a new epoch, or from
    /// another of your devices) is only used if it is the one the group's settings name.
    var check: Data { derive(key, "pulshade.group.epoch-check.v1") }
    var sendID: Data { Mailbox.sendID(for: receiveKey) }
    fileprivate var outerKey: SymmetricKey { SymmetricKey(data: derive(key, "pulshade.group.outer.v2")) }
}

/// A member's sending chain: each message takes the next key, and the chain moves on, so a key once used can't be
/// worked out again from what's kept. Each sender device starts one from random bytes in each epoch (`fresh`).
struct SenderChain: Codable, Equatable {
    var key: Data
    var index: UInt32

    static func fresh() -> SenderChain { SenderChain(key: .random(32), index: 0) }

    /// The key for message `index`, and the chain after it.
    func step() -> (messageKey: Data, next: SenderChain) {
        // Never trap on an exhausted counter. 2^32 messages on one chain is unreachable in practice.
        (hmac(key, 1), SenderChain(key: hmac(key, 2), index: index == .max ? index : index + 1))
    }
}

/// What a member says about themselves in a group: the keys they use there and the name they show. Signed by those
/// keys, so whoever passes the card on (an admin) can include it or leave it out, but not change it.
struct MemberCard: Codable, Equatable {
    var signingKey: Data
    var agreementKey: Data
    var name: String
    /// The picture itself travels only in the member's own card posts; the settings carry the card without it, and
    /// the hash (which is signed) says which picture belongs.
    var avatar: Data?
    var avatarHash: Data?
    var color: Int?
    var signature: Data
    /// The member's ML-KEM-768 key in this group (1,184 bytes), which group keys are sealed to next to `agreementKey`.
    /// Every card has one: a card without is not taken.
    var kem: Data?

    var fingerprint: String { Identity.fingerprint(of: signingKey) }

    private static func signable(group: UUID, signingKey: Data, agreementKey: Data, kem: Data?, name: String, avatarHash: Data?, color: Int?) -> Data {
        var d = Data("pulshade.group.card.v3".utf8)
        d += bytes(group) + signingKey + agreementKey + Data(SHA256.hash(data: kem ?? Data()))
        d += Data(SHA256.hash(data: Data(name.utf8))) + (avatarHash ?? Data(count: 32))
        d += be32(UInt32(truncatingIfNeeded: color ?? -1))
        return d
    }

    /// A card's picture is a small thumbnail.
    static let maxAvatar = 16 * 1024

    /// The card as the settings carry it: everything but the picture.
    var withoutAvatar: MemberCard {
        var c = self
        c.avatar = nil
        return c
    }

    /// The same card, picture and signature aside (signatures differ each time a card is signed).
    func sameCard(as other: MemberCard) -> Bool {
        signingKey == other.signingKey && agreementKey == other.agreementKey && kem == other.kem && name == other.name
            && avatarHash == other.avatarHash && color == other.color
    }

    static func make(_ keys: GroupMemberKeys, group: UUID, name: String, avatar: Data?, color: Int?) -> MemberCard {
        let name = String(name.prefix(64))
        let avatar = avatar.flatMap { $0.count <= maxAvatar ? $0 : nil }
        let hash = avatar.map { Data(SHA256.hash(data: $0)) }
        let kem = keys.kem.publicKey.rawRepresentation
        let message = signable(group: group, signingKey: keys.publicKey, agreementKey: keys.agreement.publicKey.rawRepresentation,
                               kem: kem, name: name, avatarHash: hash, color: color)
        return MemberCard(signingKey: keys.publicKey, agreementKey: keys.agreement.publicKey.rawRepresentation, name: name,
                          avatar: avatar, avatarHash: hash, color: color, signature: (try? keys.signing.signature(for: message)) ?? Data(),
                          kem: kem)
    }

    func verified(group: UUID) -> Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: signingKey), agreementKey.count == 32,
              let kem, kem.count == PQPin.kemSize, name.count <= 64, name.utf8.count <= 256, (avatar?.count ?? 0) <= Self.maxAvatar, avatarHash.map({ $0.count == 32 }) ?? true else { return false }
        // A picture, when it comes, must be the one the signed hash names.
        if let avatar, avatarHash != Data(SHA256.hash(data: avatar)) { return false }
        let signed = Self.signable(group: group, signingKey: signingKey, agreementKey: agreementKey, kem: kem,
                                   name: name, avatarHash: avatarHash, color: color)
        // A big group's settings carry every card, and each new version brings them all again: a card that has already
        // checked out (same bytes, same signature) isn't checked twice. Only passes are remembered, in memory only.
        let digest = Data(SHA256.hash(data: signed + signature))
        if Self.checked.withLock({ $0.contains(digest) }) { return true }
        guard key.isValidSignature(signature, for: signed), (try? MLKEM768.PublicKey(rawRepresentation: kem)) != nil else { return false }
        Self.checked.withLock {
            if $0.count >= 20_000 { $0.removeAll() }
            $0.insert(digest)
        }
        return true
    }

    private static let checked = OSAllocatedUnfairLock(initialState: Set<Data>())
}

/// A new epoch's key, sealed to each remaining member's group keys (X25519 and ML-KEM-768 together), so
/// whoever was taken out (who can still read the old epoch's mail) can't open it, even with a quantum computer later.
///
/// In a channel the copies are filed under a short tag worked out from each reader's own key instead of the key itself,
/// and padded with copies nobody can open up to a power of two, so followers can't list each other from it and learn
/// only roughly how many there are.
struct GroupRekey: Codable, Equatable {
    var group: UUID
    var epoch: Int
    var days: Int
    /// The one-off public key the copies were sealed with.
    var ephemeral: Data
    /// Each member's copy, by the member's signing key (hex), or by their tag (hex) when `tagged`.
    var sealed: [String: Data]
    /// Filed by tag, with padding (channels).
    var tagged: Bool?

    /// Copies a tagged rekey holds at least, and the most it may hold.
    static let minTagged = 8
    static let maxTagged = 1_024
    /// What a copy carries: the epoch key.
    static let copySize = 32 + GroupPQ.overhead

    static func make(_ epoch: GroupEpoch, group: UUID, for members: [MemberCard], tagged: Bool = false) -> GroupRekey {
        let eph = Curve25519.KeyAgreement.PrivateKey()
        let secret = epoch.key
        let context = Self.context(group: group, epoch: epoch.number)
        var sealed: [String: Data] = [:]
        for member in members {
            guard let (shared, box) = GroupPQ.seal(secret, ephemeral: eph, to: member, context: context) else { continue }
            let name = tagged ? Self.tag(shared, group: group, epoch: epoch.number).hex : member.signingKey.hex
            sealed[name] = box
        }
        if tagged {
            var size = minTagged
            while size < sealed.count, size < maxTagged { size *= 2 }
            // Same length as a real copy, so none stands out.
            while sealed.count < size { sealed[Data.random(8).hex] = Data.random(copySize) }
        }
        return GroupRekey(group: group, epoch: epoch.number, days: epoch.days, ephemeral: eph.publicKey.rawRepresentation,
                          sealed: sealed, tagged: tagged ? true : nil)
    }

    /// This member's copy, opened.
    func open(with keys: GroupMemberKeys) -> GroupEpoch? {
        guard let shared = GroupPQ.shared(ephemeral: ephemeral, keys: keys) else { return nil }
        let name = tagged == true ? Self.tag(shared, group: group, epoch: epoch).hex : keys.publicKey.hex
        guard let box = sealed[name], box.count == Self.copySize,
              let raw = GroupPQ.open(box, ephemeral: ephemeral, shared: shared, keys: keys, kem: keys.kem,
                                     context: Self.context(group: group, epoch: epoch)),
              raw.count == 32 else { return nil }
        return GroupEpoch(number: epoch, key: raw, days: min(max(days, 1), 7), started: Date())
    }

    /// Whether the number of copies is one a rekey may have (so a huge one can't be used to fill someone's phone).
    var isReasonable: Bool { tagged == true ? sealed.count <= Self.maxTagged : sealed.count <= GroupSettings.maxMembers }

    private static func context(group: UUID, epoch: Int) -> Data {
        Data("pulshade.group.rekey.v3".utf8) + bytes(group) + be32(UInt32(truncatingIfNeeded: epoch))
    }

    /// The eight bytes a reader's copy is filed under: only the reader (and whoever sealed it) can work them out.
    private static func tag(_ shared: Data, group: UUID, epoch: Int) -> Data {
        Data(derive(shared, "pulshade.group.rekey.tag.v1", salt: bytes(group) + be32(UInt32(truncatingIfNeeded: epoch))).prefix(8))
    }
}

/// The people following a channel, kept by its staff and hidden from everyone else: the staff need them to hand each a new
/// epoch's key when someone is taken out. One document, posted in the channel's mailbox, that only a staff member can open:
/// the list is sealed under a random key, and that key is sealed to each staff member's group key. A copy is padded to a
/// power of two, so the size tells followers little more than "roughly this many".
///
/// Admins merge what they get: an entry stays unless a later removal names it (`removed`), so two admins adding at once
/// both end up in.
struct GroupRoster: Codable, Equatable {
    struct Entry: Codable, Equatable {
        var card: MemberCard
        var added: Date
    }
    struct Gone: Codable, Equatable {
        var key: Data
        var at: Date
    }
    struct Body: Codable, Equatable {
        var entries: [Entry]
        var removed: [Gone]

        /// Each follower's card carries an ML-KEM key, so a roster this long still fits one envelope once padded.
        static let maxEntries = 500
        static let maxRemoved = 500

        /// The people in it now: added, and not taken out since.
        var live: [MemberCard] {
            entries.filter { entry in !removed.contains { $0.key == entry.card.signingKey && $0.at >= entry.added } }.map(\.card)
        }

        /// This and `other`, together: the newest entry for each person, and every removal; removals older than the entry
        /// they name are let go, and so are the oldest when there are too many.
        func merged(with other: Body, group: UUID) -> Body {
            // Nothing is dated further on than a few minutes from now, so no one can make an entry or a removal that nothing
            // later could ever beat.
            let latest = Date().addingTimeInterval(300)
            var byKey: [Data: Entry] = [:]
            for var entry in entries + other.entries where entry.card.verified(group: group) {
                entry.added = min(entry.added, latest)
                if let held = byKey[entry.card.signingKey], held.added >= entry.added { continue }
                byKey[entry.card.signingKey] = entry
            }
            var gone: [Data: Gone] = [:]
            for var g in removed + other.removed {
                g.at = min(g.at, latest)
                if let held = gone[g.key], held.at >= g.at { continue }
                gone[g.key] = g
            }
            // Someone taken out stays out (their removal is kept against older copies) but isn't kept as an entry, so the
            // cap counts only people who are in; the oldest stay if there are too many.
            let live = byKey.values.filter { entry in !(gone[entry.card.signingKey].map { $0.at >= entry.added } ?? false) }
            let keptGone = gone.values.sorted { ($0.at, $0.key.hex) > ($1.at, $1.key.hex) }
            let ordered = live.sorted { ($0.added, $0.card.signingKey.hex) < ($1.added, $1.card.signingKey.hex) }
            return Body(entries: Array(ordered.prefix(Self.maxEntries)), removed: Array(keptGone.prefix(Self.maxRemoved)))
        }
    }

    var group: UUID
    var epoch: Int
    /// The one-off public key the roster key was sealed with.
    var ephemeral: Data
    /// The roster key, sealed to each staff member under their tag, padded.
    var keys: [String: Data]
    /// The body, sealed under the roster key.
    var box: Data
    var signer: Data
    var signature: Data

    private func signable() -> Data {
        var d = Data("pulshade.group.roster.v1".utf8) + bytes(group) + be32(UInt32(truncatingIfNeeded: epoch)) + ephemeral
        for name in keys.keys.sorted() { d += Data(name.utf8) + Data(SHA256.hash(data: keys[name] ?? Data())) }
        return d + Data(SHA256.hash(data: box))
    }

    var signatureIsValid: Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: signer) else { return false }
        return key.isValidSignature(signature, for: signable())
    }

    /// The biggest sealed body a roster may have, in bytes (about 5,000 entries).
    static let maxBox = 2_000_000

    var isReasonable: Bool { keys.count <= 4_096 && box.count <= Self.maxBox }

    /// A roster for `staff` to read, signed by `keys`.
    static func make(_ body: Body, group: UUID, epoch: Int, staff: [MemberCard], keys: GroupMemberKeys) -> GroupRoster? {
        guard let plain = try? JSONEncoder.pulshade.encode(body) else { return nil }
        let rosterKey = SymmetricKey(size: .bits256)
        let eph = Curve25519.KeyAgreement.PrivateKey()
        var sealedKeys: [String: Data] = [:]
        let secretBytes = rosterKey.withUnsafeBytes { Data($0) }
        for member in staff {
            guard let (shared, box) = GroupPQ.seal(secretBytes, ephemeral: eph, to: member, context: Self.context(group)) else { continue }
            sealedKeys[Self.tag(shared, group: group).hex] = box
        }
        var size = 4
        while size < sealedKeys.count { size *= 2 }
        while sealedKeys.count < size { sealedKeys[Data.random(8).hex] = Data.random(32 + GroupPQ.overhead) }
        // The body is padded to a power of two before sealing. The floor is large enough that every roster a small
        // group makes (a few member cards, each carrying an ML-KEM key) lands in the same bucket: otherwise the
        // relay could tell a one-member follower list from a three-member one by its size.
        var padded = plain
        var target = 8_192
        while target < padded.count + 4 { target *= 2 }
        padded = be32(UInt32(plain.count)) + plain + Data(count: target - plain.count - 4)
        guard let box = try? ChaChaPoly.seal(padded, using: rosterKey).combined else { return nil }
        var roster = GroupRoster(group: group, epoch: epoch, ephemeral: eph.publicKey.rawRepresentation, keys: sealedKeys, box: box,
                                 signer: keys.publicKey, signature: Data())
        roster.signature = (try? keys.signing.signature(for: roster.signable())) ?? Data()
        return roster
    }

    /// The list, if this staff member has a copy of the key.
    func open(with keys: GroupMemberKeys) -> Body? {
        guard isReasonable, let secret = GroupPQ.shared(ephemeral: ephemeral, keys: keys),
              let copy = self.keys[Self.tag(secret, group: group).hex],
              let rosterKey = GroupPQ.open(copy, ephemeral: ephemeral, shared: secret, keys: keys, kem: keys.kem, context: Self.context(group)),
              rosterKey.count == 32, let sealedBox = try? ChaChaPoly.SealedBox(combined: box),
              let padded = try? ChaChaPoly.open(sealedBox, using: SymmetricKey(data: rosterKey)), padded.count >= 4 else { return nil }
        let n = padded.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        guard n <= padded.count - 4, let body = try? JSONDecoder.pulshade.decode(Body.self, from: padded.dropFirst(4).prefix(n)),
              body.entries.count <= Body.maxEntries, body.removed.count <= Body.maxRemoved else { return nil }
        return body
    }

    private static func context(_ group: UUID) -> Data { Data("pulshade.group.roster.wrap.v2".utf8) + bytes(group) }

    private static func tag(_ shared: Data, group: UUID) -> Data {
        Data(derive(shared, "pulshade.group.roster.tag.v1", salt: bytes(group)).prefix(8))
    }
}

/// A group envelope as posted to the mailbox, and opened from it.
///
/// Inside the epoch's outer layer: the sender's member key, device tag, message number and signature, then the message
/// sealed with that number's key from the sender device's chain. A reader learns where a chain starts only over its
/// pairwise session with the sender device (`GroupPeer`), never from the post.
///
/// A *direct* post (number `directIndex`) carries no chain message: its body is a `Payload.groupDirect`, items each meant
/// for one member device and sealed by the session with it, so anyone holding the epoch key can open the outer layer and
/// find their own items, before they follow the sender's chain.
enum GroupSeal {
    enum Failure: Error { case malformed, badSignature }

    /// The outside of an envelope, once the epoch's outer key has opened it: who says they sent it, which message of
    /// theirs it is, and the rest still sealed with that message's key.
    struct Outer {
        var sender: Data
        /// Which of the sender's devices (8 bytes): each has its own chain.
        var device: Data
        var index: UInt32
        var inner: Data
        var signature: Data

        /// A direct post: its inner part is not sealed with a chain key (see `GroupSeal`).
        var isDirect: Bool { index == GroupSeal.directIndex }
    }

    static let deviceLength = 8
    /// The message number direct posts carry; no chain gets that far.
    static let directIndex = UInt32.max
    private static let head = 32 + deviceLength + 4 + 64

    /// The largest padded body a group envelope may have: the relay takes up to 2 MiB plus a little for the seal.
    static let maxPadded = 2_097_152

    /// Whether a payload this many bytes long fits one group envelope once sealed, signed and padded.
    static func fits(payload: Int) -> Bool {
        let body = head + payload + 28
        let padded = EnvelopeCore.paddedSize(of: body)
        return padded > 0 && padded <= maxPadded
    }

    /// The tag a device signs its group messages with: the first bytes of its id, or zeros for an empty id.
    static func deviceTag(_ id: Data) -> Data {
        Data(id.prefix(deviceLength)) + Data(count: max(0, deviceLength - id.count))
    }

    private static func signed(group: UUID, epoch: Int, device: Data, index: UInt32, inner: Data) -> Data {
        Data("pulshade.group.msg.v3".utf8) + bytes(group) + be32(UInt32(truncatingIfNeeded: epoch)) + device + be32(index) + Data(SHA256.hash(data: inner))
    }

    private static func wrap(_ inner: Data, index: UInt32, group: UUID, epoch: GroupEpoch, keys: GroupMemberKeys,
                             device: Data) throws -> (blob: Data, signature: Data) {
        let signature = try keys.signing.signature(for: signed(group: group, epoch: epoch.number, device: device, index: index, inner: inner))
        let body = keys.publicKey + device + be32(index) + signature + inner
        return (try ChaChaPoly.seal(EnvelopeCore.padded(body), using: epoch.outerKey).combined, signature)
    }

    /// Seals `payload` as message `chain.index` of `keys`' chain, and moves the chain on.
    static func seal(_ payload: Data, group: UUID, epoch: GroupEpoch, keys: GroupMemberKeys, device: Data,
                     chain: inout SenderChain) throws -> Data {
        try sealSigned(payload, group: group, epoch: epoch, keys: keys, device: device, chain: &chain).blob
    }

    /// `seal`, also giving back the post as it was signed (`SignedGroupPost`), to keep for handing to a newcomer.
    static func sealSigned(_ payload: Data, group: UUID, epoch: GroupEpoch, keys: GroupMemberKeys, device: Data,
                           chain: inout SenderChain) throws -> (blob: Data, post: SignedGroupPost) {
        guard chain.index < directIndex else { throw Failure.malformed }
        let device = deviceTag(device)
        let (messageKey, next) = chain.step()
        let inner = try ChaChaPoly.seal(payload, using: SymmetricKey(data: messageKey)).combined
        let (blob, signature) = try wrap(inner, index: chain.index, group: group, epoch: epoch, keys: keys, device: device)
        let post = SignedGroupPost(epoch: epoch.number, sender: keys.publicKey, device: device, index: chain.index,
                                   signature: signature, inner: inner, messageKey: messageKey)
        chain = next
        return (blob, post)
    }

    /// A chain post read from the mailbox, as its sender signed it, with the key that opened it.
    static func signedPost(_ outer: Outer, epoch: Int, messageKey: Data) -> SignedGroupPost? {
        guard !outer.isDirect else { return nil }
        return SignedGroupPost(epoch: epoch, sender: outer.sender, device: outer.device, index: outer.index,
                               signature: outer.signature, inner: outer.inner, messageKey: messageKey)
    }

    /// Checks a post handed on by someone else against the key it names as its sender, for this group, and opens it.
    /// Nil if anything about it doesn't hold: the sender's signature covers the group, the epoch, the device, the
    /// message number and the sealed post, and the sealed post opens only with the key it was sealed with.
    static func open(_ post: SignedGroupPost, group: UUID) -> Data? {
        guard groupNumberRange.contains(post.epoch), post.sender.count == 32, post.device.count == deviceLength,
              post.index != directIndex, post.signature.count == 64, post.messageKey.count == 32,
              post.inner.count <= SignedGroupPost.maxInner,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: post.sender),
              key.isValidSignature(post.signature, for: signed(group: group, epoch: post.epoch, device: post.device, index: post.index,
                                                               inner: post.inner)),
              let box = try? ChaChaPoly.SealedBox(combined: post.inner) else { return nil }
        return try? ChaChaPoly.open(box, using: SymmetricKey(data: post.messageKey))
    }

    /// Seals a direct post (`Payload.groupDirect`, whose items are already sealed one by one): signed, under the outer
    /// layer only.
    static func sealDirect(_ payload: Data, group: UUID, epoch: GroupEpoch, keys: GroupMemberKeys, device: Data) throws -> Data {
        try wrap(payload, index: directIndex, group: group, epoch: epoch, keys: keys, device: deviceTag(device)).blob
    }

    /// Opens the outer layer and checks the sender's signature. Whether the sender is a member, and opening the inner
    /// layer, is up to the caller, who holds the chains.
    static func outer(_ blob: Data, group: UUID, epoch: GroupEpoch) throws -> Outer {
        guard let box = try? ChaChaPoly.SealedBox(combined: blob), let padded = try? ChaChaPoly.open(box, using: epoch.outerKey),
              let body = EnvelopeCore.unpadded(padded), body.count > head else { throw Failure.malformed }
        let b = Data(body)
        let sender = Data(b.prefix(32))
        let device = Data(b.dropFirst(32).prefix(deviceLength))
        let index = b.dropFirst(32 + deviceLength).prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let signature = Data(b.dropFirst(36 + deviceLength).prefix(64))
        let inner = Data(b.dropFirst(head))
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: sender),
              key.isValidSignature(signature, for: signed(group: group, epoch: epoch.number, device: device, index: index, inner: inner)) else {
            throw Failure.badSignature
        }
        return Outer(sender: sender, device: device, index: index, inner: inner, signature: signature)
    }

    static func inner(_ outer: Outer, messageKey: Data) -> Data? {
        guard let box = try? ChaChaPoly.SealedBox(combined: outer.inner) else { return nil }
        return try? ChaChaPoly.open(box, using: SymmetricKey(data: messageKey))
    }
}

/// The exchange that opens a `GroupPeer` session: `Handshake`'s, between two members' keys in one group and two devices,
/// all of which go into the root and the session's bound data.
enum GroupHandshake {
    private static let info = Data("pulshade.group.handshake.v1".utf8)

    static func start() throws -> (PendingHandshake, SessionInit) { try Handshake.start() }

    /// The answering side: it can write at once.
    static func accept(_ request: SessionInit, group: UUID, me: GroupMemberKeys, myDevice: Data, them: MemberCard,
                       theirDevice: Data) throws -> (Ratchet, SessionAccept) {
        let theirEphemeral = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: request.ephemeral)
        let theirIdentity = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: them.agreementKey)
        let encapsulation = try MLKEM768.PublicKey(rawRepresentation: request.kem).encapsulate()
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let ikm = try raw(me.agreement.sharedSecretFromKeyAgreement(with: theirEphemeral))
            + raw(ephemeral.sharedSecretFromKeyAgreement(with: theirIdentity))
            + raw(ephemeral.sharedSecretFromKeyAgreement(with: theirEphemeral))
            + encapsulation.sharedSecret.withUnsafeBytes { Data($0) }
        let parties = binding(group: group, initiator: them.signingKey, initiatorDevice: theirDevice, responder: me.publicKey, responderDevice: myDevice)
        let root = root(ikm, request.ephemeral + ephemeral.publicKey.rawRepresentation + request.kem + encapsulation.encapsulated, parties)
        let ratchet = try Ratchet.sender(root: root, theirRatchet: request.ephemeral, ad: info + parties)
        return (ratchet, SessionAccept(replyTo: request.ephemeral, ephemeral: ephemeral.publicKey.rawRepresentation,
                                       kemCiphertext: encapsulation.encapsulated))
    }

    /// The asking side, once the answer comes.
    static func complete(_ pending: PendingHandshake, _ answer: SessionAccept, group: UUID, me: GroupMemberKeys, myDevice: Data,
                         them: MemberCard, theirDevice: Data) throws -> Ratchet {
        let ephemeral = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: pending.ephemeral)
        let kem = try MLKEM768.PrivateKey(seedRepresentation: pending.kemSeed, publicKey: nil)
        let theirEphemeral = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: answer.ephemeral)
        let theirIdentity = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: them.agreementKey)
        let pq = try kem.decapsulate(answer.kemCiphertext)
        let ikm = try raw(ephemeral.sharedSecretFromKeyAgreement(with: theirIdentity))
            + raw(me.agreement.sharedSecretFromKeyAgreement(with: theirEphemeral))
            + raw(ephemeral.sharedSecretFromKeyAgreement(with: theirEphemeral))
            + pq.withUnsafeBytes { Data($0) }
        let parties = binding(group: group, initiator: me.publicKey, initiatorDevice: myDevice, responder: them.signingKey, responderDevice: theirDevice)
        let root = root(ikm, ephemeral.publicKey.rawRepresentation + answer.ephemeral + kem.publicKey.rawRepresentation + answer.kemCiphertext, parties)
        return Ratchet.receiver(root: root, ourRatchet: ephemeral, ad: info + parties)
    }

    private static func binding(group: UUID, initiator: Data, initiatorDevice: Data, responder: Data, responderDevice: Data) -> Data {
        bytes(group) + initiator + GroupSeal.deviceTag(initiatorDevice) + responder + GroupSeal.deviceTag(responderDevice)
    }

    private static func root(_ ikm: Data, _ transcript: Data, _ parties: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: ikm), salt: Data(SHA256.hash(data: transcript + parties)),
                               info: info, outputByteCount: 32)
    }

    private static func raw(_ secret: SharedSecret) -> Data { secret.withUnsafeBytes { Data($0) } }
}

/// A staff member's signature, with their group key in the channel, over the channel and the signing key of the account
/// sending an invite: that account is the staff member. Someone who forwards an invite they were sent can't make one that
/// names their own account, and one naming the staff member's account doesn't match who sent it.
struct StaffVouch: Codable, Equatable {
    var key: Data
    var signature: Data

    private static func message(group: UUID, account: Data) -> Data {
        Data("pulshade.channel.vouch.v1".utf8) + bytes(group) + account
    }

    static func make(_ keys: GroupMemberKeys, group: UUID, account: Data) -> StaffVouch? {
        guard let signature = try? keys.signing.signature(for: message(group: group, account: account)) else { return nil }
        return StaffVouch(key: keys.publicKey, signature: signature)
    }

    /// Made by someone the settings name as staff, for this channel and this account.
    func checks(_ settings: GroupSettings, account: Data) -> Bool {
        guard settings.isAdmin(key), let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: key) else { return false }
        return pub.isValidSignature(signature, for: Self.message(group: settings.group, account: account))
    }
}
