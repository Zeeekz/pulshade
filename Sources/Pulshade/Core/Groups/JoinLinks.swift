import Foundation
import CryptoKit

// Join links for groups that share one mailbox (stage C of docs/groups-design.md).
//
// A link holds one secret and a 16-byte check of the member key of the admin who made it. The secret names a slot in
// the relay's sealed-backup store (the same store spare keys use, so the relay needed no change) and opens what is in
// it: the group's preview, signed by that admin's group key, naming the group's owner and admins. The preview says where
// to send a request to join (an ordinary mailbox) and the keys to seal it to. The request carries the newcomer's card for
// this group alone and a fresh mailbox for the answer. An admin's phone that reads it adds them (an open link) or shows it
// to the admins (a link that needs approval), and answers with what the newcomer needs to read the group. Request and
// answer both travel in the post-quantum envelope 1:1 chats use (X25519 and ML-KEM-768): the request to the link's two
// request keys, the answer to the newcomer's group keys. The newcomer takes an answer only from the owner or an admin
// the preview named. Nobody involved learns anyone's account.
//
// Up to build 27 a request was sealed to the link's X25519 key alone. An owner's app from then still writes previews
// with that one key, and a request through such a preview is sealed the old way until `GroupPreview.classicalUntil`.
//
// The links themselves (and the group's bans) are a document of their own, signed by an admin and posted into the
// group's mailbox like the settings. Members see each link's public parts; the keys that read and open requests are
// sealed to each admin alone. They are kept out of `GroupSettings` so apps from before links, which sign and check the
// settings as they know them, keep accepting new versions.

private func derive(_ key: Data, _ label: String, count: Int = 32) -> Data {
    HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: key), salt: Data("pulshade.join.v1".utf8),
                           info: Data(label.utf8), outputByteCount: count).withUnsafeBytes { Data($0) }
}

private func canonical<T: Encodable>(_ value: T, _ label: String) -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    encoder.dataEncodingStrategy = .base64
    encoder.dateEncodingStrategy = .secondsSince1970
    return Data(label.utf8) + ((try? encoder.encode(value)) ?? Data())
}

/// A date to the whole second. Dates in signed documents are kept to whole seconds, so they come back from JSON exactly
/// and the signature still checks.
func wholeSecond(_ date: Date) -> Date { Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down)) }

/// The first 16 bytes of a member key's hash: what a link says about the group's owner, who signs its preview.
func joinCheck(_ memberKey: Data) -> Data { Data(SHA256.hash(data: memberKey).prefix(16)) }

/// The keys behind one link that only admins hold: the private half of the key requests are sealed to, and the receive
/// key of the mailbox they go to.
struct LinkSecrets: Codable, Equatable {
    var requestKey: Data
    var mailbox: Data
    /// A second secret (32 bytes), from build 28. Two things come from it: the ML-KEM-768 key requests are sealed
    /// to as well as `requestKey` (`kem`), and the mailbox such requests go to (`pqMailbox`).
    ///
    /// It is a secret of its own and not made from the two above, on purpose. `requestKey`'s public half is in every
    /// preview, so whoever breaks elliptic curves has `requestKey`; `mailbox` is shown to the relay at every fetch. A
    /// key made from either would fall with them, and the ML-KEM half would add nothing.
    ///
    /// The app makes it on the owner's phone, from the owner's keys in the group and these keys
    /// (`GroupMemberKeys.linkSecond`), so it stays the same for as long as the link keeps its keys: a second secret that
    /// changed would leave requests waiting in a mailbox nobody reads. The price: whoever later gets the owner's account
    /// seed and the group's secret can make the second secret of every link the group ever had, a reset one included,
    /// where a random one would have been gone with the reset. Nil on a link an admin who isn't the owner just made or reset, and on one whose keys were
    /// last sealed by an app from before build 28 (which drops what it doesn't know): the owner's phone gives such a link
    /// its second secret (`AppModel.tendJoinLinks`), and writes no preview for it before.
    var pq: Data?

    /// What makes the second secret from a link's two public parts (the request key's public half and the mailbox's send
    /// id): the owner's (`GroupMemberKeys.linkSecond`), or nothing for an admin who isn't the owner.
    typealias Second = (_ requestPublic: Data, _ mailboxSendID: Data) -> Data?

    /// New keys. Without `second`, the second secret is random (for tests; the app always says how it is made).
    static func fresh(second: Second = { _, _ in .random(32) }) -> LinkSecrets {
        var secrets = LinkSecrets(requestKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation, mailbox: .random(32), pq: nil)
        if let requestPublic = secrets.requestPublicKey { secrets.pq = second(requestPublic, secrets.mailboxSendID) }
        return secrets
    }

    var requestPublicKey: Data? { (try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: requestKey))?.publicKey.rawRepresentation }
    var mailboxSendID: Data { Mailbox.sendID(for: mailbox) }
    var wellFormed: Bool { requestKey.count == 32 && mailbox.count == 32 && (pq.map { $0.count == 32 } ?? true) }

    /// The ML-KEM-768 key requests are sealed to as well, made from `pq`.
    var kem: MLKEM768.PrivateKey? {
        guard let pq, pq.count == 32 else { return nil }
        return try? MLKEM768.PrivateKey(seedRepresentation: derive(pq, "request.kem", count: 64), publicKey: nil)
    }
    var kemPublicKey: Data? { kem?.publicKey.rawRepresentation }

    /// The receive key of the mailbox requests sealed to both keys go to, made from `pq`. A mailbox of their own, since
    /// an admin's app from before build 28 takes off the link's first mailbox whatever it can't open: a request it
    /// couldn't read would be lost for everyone. Such an app never looks here.
    var pqMailbox: Data? {
        guard let pq, pq.count == 32 else { return nil }
        return derive(pq, "request.pq.box")
    }
    var pqMailboxSendID: Data? { pqMailbox.map { Mailbox.sendID(for: $0) } }
}

/// One way into a group, as every member sees it. Only admins hold its `LinkSecrets`.
struct JoinLink: Codable, Equatable, Identifiable {
    var id: UUID
    var label: String
    var made: Date
    /// After this, requests through it are turned down.
    var expires: Date?
    /// How many people may join through it.
    var limit: Int?
    var used: Int = 0
    /// Requests wait for an admin to say yes, instead of being let in by an admin's phone that reads them.
    var approval: Bool
    /// In the link: names the preview's slot and opens it.
    var secret: Data
    /// The member key of the admin who made it, which signs its preview and lets people in first.
    var creator: Data
    /// The public half of the key requests are sealed to, and the send id of the mailbox they go to.
    var requestPublic: Data
    var mailboxSendID: Data

    static func make(label: String, approval: Bool, expires: Date?, limit: Int?, creator: Data,
                     second: LinkSecrets.Second = { _, _ in .random(32) }) -> (JoinLink, LinkSecrets)? {
        let secrets = LinkSecrets.fresh(second: second)
        guard let requestPublic = secrets.requestPublicKey else { return nil }
        let link = JoinLink(id: UUID(), label: String(label.prefix(40)), made: wholeSecond(Date()), expires: expires.map(wholeSecond),
                            limit: limit.map { max(1, $0) }, approval: approval, secret: .random(32), creator: creator,
                            requestPublic: requestPublic, mailboxSendID: secrets.mailboxSendID)
        return (link, secrets)
    }

    /// The same link with new secrets: every copy of the old one stops working, and so do the old request keys.
    func reset(second: LinkSecrets.Second = { _, _ in .random(32) }) -> (JoinLink, LinkSecrets)? {
        let secrets = LinkSecrets.fresh(second: second)
        guard let requestPublic = secrets.requestPublicKey else { return nil }
        var next = self
        next.secret = .random(32)
        next.requestPublic = requestPublic
        next.mailboxSendID = secrets.mailboxSendID
        return (next, secrets)
    }

    /// The link as people share it. It names the group's owner, whose phone signs the preview.
    func code(owner: Data) -> GroupLinkCode { GroupLinkCode(secret: secret, check: joinCheck(owner)) }

    func isOpen(at now: Date = Date()) -> Bool {
        (expires.map { $0 > now } ?? true) && (limit.map { used < $0 } ?? true)
    }

    /// Whether these are the secrets that go with this link.
    func matches(_ secrets: LinkSecrets) -> Bool {
        secrets.wellFormed && secrets.requestPublicKey == requestPublic && secrets.mailboxSendID == mailboxSendID
    }

    var wellFormed: Bool {
        secret.count == 32 && creator.count == 32 && requestPublic.count == 32 && mailboxSendID.count == 32 && label.count <= 40
            && (limit.map { (1...100_000).contains($0) } ?? true) && (0...1_000_000).contains(used)
    }
}

/// What the link holds, as text: `pulshade://group/<secret and check, base64url>`.
struct GroupLinkCode: Equatable {
    var secret: Data
    var check: Data

    var text: String { (secret + check).base64URL }
    var link: String { "pulshade://group/" + text }

    init(secret: Data, check: Data) {
        self.secret = secret
        self.check = check
    }

    /// From a link (`pulshade://group/…` or `group/…`).
    init?(_ string: String) {
        let text = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.lowercased().hasPrefix("pulshade://group/") || text.lowercased().hasPrefix("group/"),
              let range = text.range(of: "group/", options: [.caseInsensitive]),
              let raw = Data(base64URL: String(text[range.upperBound...])), raw.count == 48 else { return nil }
        secret = Data(raw.prefix(32))
        check = Data(raw.suffix(16))
    }
}

/// A join link opened from outside the app or scanned, waiting to be shown.
struct OpenedGroupLink: Identifiable, Equatable {
    let id = UUID()
    var code: GroupLinkCode
}

/// A group's links and bans, as one signed document. Only an admin's version is taken.
struct GroupLinks: Codable, Equatable {
    var group: UUID
    var version: Int
    var links: [JoinLink] = []
    /// Member keys whose requests are turned down.
    var bans: [Data] = []
    /// Keys unbanned lately, so a version made without knowing of the unban doesn't bring the ban back.
    var unbans: [Data] = []
    /// Every link's `LinkSecrets`, sealed to each admin's group keys (X25519 and ML-KEM-768), by admin key (hex). Members
    /// can't open them.
    var sealed: [String: Data] = [:]
    /// The one-off public key `sealed` was made with.
    var ephemeral = Data()
    var signer = Data()
    var signature = Data()

    static let maxLinks = 20
    static let maxBans = 2_000
    static let maxUnbans = 200

    func signable() -> Data {
        var copy = self
        copy.signature = Data()
        return canonical(copy, "pulshade.group.links.v2")
    }

    mutating func sign(with keys: GroupMemberKeys) {
        signer = keys.publicKey
        signature = (try? keys.signing.signature(for: signable())) ?? Data()
    }

    var signatureIsValid: Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: signer) else { return false }
        return key.isValidSignature(signature, for: signable())
    }

    var wellFormed: Bool {
        groupNumberRange.contains(version) && version <= Self.maxVersion && links.count <= Self.maxLinks && bans.count <= Self.maxBans && unbans.count <= Self.maxUnbans
            && links.allSatisfy(\.wellFormed) && Set(links.map(\.id)).count == links.count && bans.allSatisfy { $0.count == 32 }
            && sealed.count <= 256 && sealed.values.allSatisfy { $0.count <= 12 * 1024 } && (sealed.isEmpty || ephemeral.count == 32)
    }

    var tieBreak: Data { Data(SHA256.hash(data: signable())) }

    /// Which of two versions with the same number everyone keeps: the one whose signer stands higher in the group's
    /// settings (`GroupSettings.seniority`: the owner, then the admins in the owner's order), so an admin can't undo the
    /// owner's reset, or another admin's change, by signing again until a hash comes out lower. Between two versions one
    /// key signed (two of one account's devices), the lower hash.
    func winsOver(_ other: GroupLinks, settings: GroupSettings) -> Bool {
        if signer != other.signer { return settings.seniority(of: signer) < settings.seniority(of: other.signer) }
        return tieBreak.lexicographicallyPrecedes(other.tieBreak)
    }

    /// Versions stop well short of the end of the range, so nobody can push the number so high no later one fits.
    static let maxVersion = Int(Int32.max) - 1_000_000

    func link(_ id: UUID) -> JoinLink? { links.first { $0.id == id } }

    /// The admins (by member key) the secrets are sealed to.
    var sealedTo: Set<Data> { Set(sealed.keys.compactMap { Data(hexString: $0) }) }

    private var context: Data {
        var d = Data("pulshade.group.link-secrets.v2".utf8)
        withUnsafeBytes(of: group.uuid) { d.append(contentsOf: $0) }
        return d
    }

    /// Seals the secrets of every link to each admin's card (group agreement key and ML-KEM key), replacing what was
    /// sealed before.
    mutating func seal(_ secrets: [UUID: LinkSecrets], to admins: [MemberCard]) {
        let plain = (try? JSONEncoder.pulshade.encode(Dictionary(uniqueKeysWithValues: secrets.map { ($0.key.uuidString, $0.value) }))) ?? Data()
        let eph = Curve25519.KeyAgreement.PrivateKey()
        var out: [String: Data] = [:]
        for admin in admins {
            guard let (_, box) = GroupPQ.seal(plain, ephemeral: eph, to: admin, context: context) else { continue }
            out[admin.signingKey.hex] = box
        }
        sealed = out
        ephemeral = eph.publicKey.rawRepresentation
    }

    /// The secrets sealed to this admin, keyed by link id. Nil if there's no copy for them or it doesn't open.
    func open(with keys: GroupMemberKeys) -> [UUID: LinkSecrets]? {
        guard let box = sealed[keys.publicKey.hex], let shared = GroupPQ.shared(ephemeral: ephemeral, keys: keys),
              let plain = GroupPQ.open(box, ephemeral: ephemeral, shared: shared, keys: keys, kem: keys.kem, context: context),
              let byID = try? JSONDecoder.pulshade.decode([String: LinkSecrets].self, from: plain) else { return nil }
        var out: [UUID: LinkSecrets] = [:]
        for (id, secrets) in byID {
            guard let uuid = UUID(uuidString: id), let link = link(uuid), link.matches(secrets) else { continue }
            out[uuid] = secrets
        }
        return out
    }
}

/// What someone with a link sees before joining. Signed by the admin who made the link; the link checks it's theirs.
struct GroupPreview: Codable, Equatable {
    var group: UUID
    var link: UUID
    var title: String
    var about: String?
    var avatar: Data?
    var members: Int
    var approval: Bool
    var expires: Date?
    /// The public key requests are sealed to, and the send id of the mailbox they go to.
    var requestKey: Data
    var mailbox: Data
    /// The group's owner and admins (member keys), as the settings say: only one of them can let someone in.
    var owner: Data
    var admins: [Data]
    var made: Date
    /// Which link secret this preview is for (`JoinSlot.tag`): a preview copied into another link's slot, or into the
    /// slot of the same link before its keys were renewed, doesn't pass. Previews from before have none.
    var slot: Data?
    var signer = Data()
    /// Over everything but `slot` and `slotSignature`, exactly as apps from before sign and check it: they drop the
    /// fields they don't know, so a signature over them as well would fail there and every link would look dead.
    var signature = Data()
    /// Over everything, `slot` included, so the tag can't be swapped for another; apps from before ignore it.
    var slotSignature: Data?
    /// The ML-KEM-768 key requests are sealed to as well as `requestKey`, and the send id of the mailbox such requests go
    /// to (`LinkSecrets.kem`, `LinkSecrets.pqMailbox`). From build 28; an owner's app from before writes neither.
    var requestKem: Data?
    var pqMailbox: Data?
    /// Over everything, those two included, so neither can be swapped. The two signatures above leave them out, for the
    /// same reason `signature` leaves `slot` out: apps from before check those as they know the preview.
    var pqSignature: Data?

    /// The longest a preview is taken after it was made. The owner's phone writes each one again every day, so an old
    /// copy put back by someone who held the link (an admin since taken out, say) stops working after this, and a phone
    /// away for a week or so doesn't leave its links dead.
    static let life: TimeInterval = 14 * 86_400
    /// A preview without the tag (from an owner whose app is from before it) is taken only while such apps may still be
    /// around, and only for a few days after it was made: those apps write it again every three days. Without these, the
    /// tag could simply be taken off a preview to get round it.
    static let untaggedLife: TimeInterval = 4 * 86_400
    /// Builds 19 and 20 write untagged previews. Build 21 (1.0.4), which tags them, went to App Store review on 23
    /// November 2026 and replaces 1.0.3 there once released; five weeks on leaves time for updates that arrive late. An
    /// owner still on build 19 or 20 after this (a TestFlight build runs until February) has links that don't open until
    /// they update.
    static let untaggedUntil = Date(timeIntervalSince1970: 1_798_761_600) // 2027-01-01
    /// A preview without the ML-KEM key (from an owner whose app is from before build 28) is taken only until this date.
    /// The two older signatures don't cover that key, so anyone who can write the slot (anyone holding the link) could
    /// take it off a preview and have requests sealed to the X25519 key alone; after this date a preview without it
    /// doesn't open at all. An owner still on 1.1 or before then has links that don't open, for people on 1.1.1 or
    /// later, until they update.
    static let classicalUntil = Date(timeIntervalSince1970: 1_803_859_200) // 2027-03-01

    func signable() -> Data {
        var copy = self
        copy.signature = Data()
        copy.slot = nil
        copy.slotSignature = nil
        copy.requestKem = nil
        copy.pqMailbox = nil
        copy.pqSignature = nil
        return canonical(copy, "pulshade.group.preview.v2")
    }

    func slotSignable() -> Data {
        var copy = self
        copy.signature = Data()
        copy.slotSignature = nil
        copy.requestKem = nil
        copy.pqMailbox = nil
        copy.pqSignature = nil
        return canonical(copy, "pulshade.group.preview.slot.v1")
    }

    func pqSignable() -> Data {
        var copy = self
        copy.signature = Data()
        copy.slotSignature = nil
        copy.pqSignature = nil
        return canonical(copy, "pulshade.group.preview.pq.v1")
    }

    mutating func sign(with keys: GroupMemberKeys) {
        signer = keys.publicKey
        signature = (try? keys.signing.signature(for: signable())) ?? Data()
        slotSignature = slot == nil ? nil : try? keys.signing.signature(for: slotSignable())
        pqSignature = requestKem == nil && pqMailbox == nil ? nil : try? keys.signing.signature(for: pqSignable())
    }

    /// The ML-KEM key a request is sealed to as well, and where such a request goes. Nil in a preview from an owner whose
    /// app is from before build 28: a request through it is sealed to `requestKey` alone and goes to `mailbox`.
    var hybrid: (kem: Data, mailbox: Data)? {
        guard let requestKem, let pqMailbox else { return nil }
        return (requestKem, pqMailbox)
    }

    /// Who can let someone in, by this preview: the owner and the admins.
    var staff: Set<Data> { Set(admins + [owner]) }

    /// Genuine, signed by the group's owner (the key the link names), well-formed, and not past its date. Only the owner
    /// signs previews: an admin who's no longer one can't put out a preview of their own.
    func verified(by code: GroupLinkCode, now: Date = Date()) -> Bool {
        guard joinCheck(signer) == code.check, signer == owner, let key = try? Curve25519.Signing.PublicKey(rawRepresentation: signer),
              key.isValidSignature(signature, for: signable()) else { return false }
        return requestKey.count == 32 && mailbox.count == 32 && owner.count == 32 && admins.count <= 200 && admins.allSatisfy { $0.count == 32 }
            && title.count <= 100 && (about?.count ?? 0) <= 500
            && (avatar?.count ?? 0) <= 32 * 1024 && (0...GroupSettings.maxMembers).contains(members) && (expires.map { $0 > now } ?? true)
            && now.timeIntervalSince(made) < (slot == nil ? Self.untaggedLife : Self.life) && made.timeIntervalSince(now) < 86_400
            && (slot != nil || now < Self.untaggedUntil)
            && (slot.map { $0 == JoinSlot.tag(code.secret) && slotSignature.map { key.isValidSignature($0, for: slotSignable()) } == true } ?? true)
            && hybridPasses(key, now: now)
    }

    /// With the ML-KEM key: both parts are there and well-formed, the preview is tagged, and the owner signed the lot.
    /// With any of that missing or wrong it doesn't pass (it is never read as a preview without the key). Without the
    /// key altogether: only until `classicalUntil`.
    private func hybridPasses(_ key: Curve25519.Signing.PublicKey, now: Date) -> Bool {
        if requestKem == nil && pqMailbox == nil && pqSignature == nil { return now < Self.classicalUntil }
        guard slot != nil, let requestKem, requestKem.count == PQPin.kemSize, (try? MLKEM768.PublicKey(rawRepresentation: requestKem)) != nil,
              let pqMailbox, pqMailbox.count == 32, pqMailbox != mailbox, let pqSignature else { return false }
        return key.isValidSignature(pqSignature, for: pqSignable())
    }

    /// What changes the preview (everything but when it was made and the signature), to tell when it needs writing again.
    var contentHash: Data {
        var copy = self
        copy.made = Date(timeIntervalSince1970: 0)
        copy.signer = Data()
        copy.signature = Data()
        copy.slotSignature = nil
        copy.pqSignature = nil
        return Data(SHA256.hash(data: canonical(copy, "")))
    }
}

/// Asking to join: the newcomer's card for this group, where to answer, and an optional note for the admins.
struct JoinRequest: Codable, Equatable {
    var group: UUID
    var link: UUID
    var card: MemberCard
    /// Send id of the mailbox the answer goes to.
    var reply: Data
    var note: String?
    var at: Date

    var wellFormed: Bool {
        reply.count == 32 && (note?.utf8.count ?? 0) <= 800 && (card.avatar?.count ?? 0) <= 16 * 1024 && card.name.utf8.count <= 400
    }
}

/// What travels through join and answer mailboxes, both in the post-quantum envelope (`EnvelopeCore.sealPQ`): a request
/// sealed to the link's two request keys, an answer to the newcomer's group keys. (A request through a preview from
/// before build 28 is sealed with `EnvelopeCore.seal` to the link's X25519 key alone.)
enum JoinMail: Codable, Equatable {
    case request(JoinRequest)
    /// You're in: the settings that name you and the epoch they're in.
    case admitted(GroupInvite)
    /// The same, with settings too big to go inline on the blob store. Apps from before can't read it and keep waiting.
    case admittedRef(GroupInviteRef)
    case declined(group: UUID)
}

/// A request to join waiting for an admin's yes, as this device last read it from the link's mailbox.
struct HeldJoin: Codable, Equatable, Identifiable {
    var request: JoinRequest
    /// Where it waits on the relay, to let go of it once someone decides (its number in the link's mailbox; in the held
    /// box, `boxed`, its number there, which is never acknowledged).
    var envelope: UInt64
    var seen: Date
    /// The hash of the sealed request as it came (the same as `handledJoinsTimed` keeps), so the request is known again after a
    /// relaunch without being judged afresh by its age. Nil from before build 25.
    var digest: Data?
    /// When the sender sealed it: it is kept no longer than `JoinAsk.life` after. Nil from before build 25.
    var sent: Date?
    /// It waits in the link's held box (`JoinHeldBox`) rather than the link's own mailbox.
    var boxed: Bool?
    /// It came through the link's mailbox for requests sealed to both keys (`LinkSecrets.pqMailbox`), not the first one:
    /// it waits there, or (`boxed`) in the held box that goes with that mailbox (`JoinHeldBox`, the second one).
    var second: Bool?

    /// The same person can ask through two links: each request is kept on its own.
    var id: Data { withUnsafeBytes(of: request.link.uuid) { Data($0) } + request.card.signingKey }
    var key: Data { request.card.signingKey }

    /// The most requests kept waiting per link: past it the oldest go, and admins are told there are too many.
    static let maxPerLink = 100
    /// A request sealed longer ago than this goes, read for the first time or held already (the asker's app gives up then).
    static let maxAge = JoinAsk.life
    /// One first read later than this after it was sealed is never let in without an admin's yes, even through an open link:
    /// an old one sent again (by the relay, say) must not put someone back on its own, should the note that it was dealt
    /// with be gone (`SharedGroup.handledJoinsTimed` keeps it for a request's whole life, up to a ceiling).
    static let freshFor: TimeInterval = 86_400
    /// How far ahead of this phone's clock a request may say it was sealed (the asker's clock may be a little fast).
    static let clockSkew: TimeInterval = 600
}

/// A link's held boxes: group mailboxes (kept by the relay for a week and read from any point, with no limit of 64 at a
/// time as a link's own mailboxes have) where an admin's phone moves requests waiting for a yes once one of the link's
/// mailboxes has more than one fetch shows. The requests go in sealed once more (`sealRequest`), other bytes than the
/// ones that waited in the link's mailbox; an admin who decides one there posts a note naming it (`decided`), so the other
/// admins' phones drop it too.
///
/// There are two, one for each of the link's mailboxes:
///
/// - The second (`second: true`) holds requests sealed to both of the link's keys. Its mailbox key and the two keys
///   that seal what goes in all come from the link's second secret (`LinkSecrets.pq`), which only admins hold and the
///   relay never sees. So the relay can't take the extra seal off, can't read which requests a note names, and can't
///   put a copy or a note of its own in. It still sees how much the box holds, when each thing arrived and how big it
///   is: from the order and the sizes it can tell a note from a copy and guess which request a copy is.
/// - The first holds requests from apps up to build 27, sealed to the link's X25519 key alone, and is the only one
///   admins on those apps read. Its keys come from the receive key of the link's first mailbox, as those apps make
///   them. The relay is shown that receive key at every fetch, so for this box the extra seal keeps nothing from the
///   relay: it can match each copy to the request it saw arrive, read which were decided, and put copies and notes of
///   its own in. What a request says stays sealed to the link's request key either way, and what is in one box
///   counts for nothing in the other (`AppModel.readJoinMailboxes`).
enum JoinHeldBox {
    /// The secret a box's three keys come from, and what sets its labels apart. Nil for the second box of a link that
    /// has no second secret yet.
    private static func root(_ secrets: LinkSecrets, _ second: Bool) -> (key: Data, label: String)? {
        guard second else { return (secrets.mailbox, "held.") }
        guard let pq = secrets.pq, pq.count == 32 else { return nil }
        return (pq, "held.pq.")
    }

    private static func key(_ secrets: LinkSecrets, _ second: Bool, _ part: String) -> Data? {
        root(secrets, second).map { derive($0.key, $0.label + part) }
    }

    static func receiveKey(_ secrets: LinkSecrets) -> Data { derive(secrets.mailbox, "held.box") }
    static func sendID(_ secrets: LinkSecrets) -> Data { Mailbox.sendID(for: receiveKey(secrets)) }
    /// The same for either box. Nil for the second box of a link without a second secret.
    static func receiveKey(_ secrets: LinkSecrets, second: Bool) -> Data? { key(secrets, second, "box") }
    static func sendID(_ secrets: LinkSecrets, second: Bool) -> Data? { receiveKey(secrets, second: second).map { Mailbox.sendID(for: $0) } }
    /// How long the relay keeps what is put in it, in days (as long as a request lives).
    static let days = 7
    /// The most requests one note names.
    static let maxPerNote = 200

    /// A request (as it came, sealed to the link's request keys) sealed again for a held box, padded to the next
    /// kilobyte: other bytes than the ones in the link's mailbox.
    static func sealRequest(_ request: Data, _ secrets: LinkSecrets, second: Bool = false) -> Data? {
        guard request.count <= JoinSeal.maxSize, let key = key(secrets, second, "request") else { return nil }
        var plain = Data("pulshade.held.request.v1".utf8)
        plain.append(request)
        let size = (plain.count / 1024 + 1) * 1024
        var padded = Data()
        withUnsafeBytes(of: UInt32(plain.count).bigEndian) { padded.append(contentsOf: $0) }
        padded.append(plain)
        padded.append(Data(count: size - plain.count))
        return try? ChaChaPoly.seal(padded, using: SymmetricKey(data: key)).combined
    }

    /// The request a held-box copy carries (as it came to the link's mailbox), or nil if it isn't one.
    static func openRequest(_ blob: Data, _ secrets: LinkSecrets, second: Bool = false) -> Data? {
        guard blob.count <= JoinSeal.maxSize + 2 * 1024, let key = key(secrets, second, "request"),
              let box = try? ChaChaPoly.SealedBox(combined: blob),
              let padded = try? ChaChaPoly.open(box, using: SymmetricKey(data: key)),
              padded.count >= 4 else { return nil }
        let length = Int(padded.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        let label = Data("pulshade.held.request.v1".utf8)
        guard length <= padded.count - 4 else { return nil }
        let plain = padded.dropFirst(4).prefix(length)
        guard plain.starts(with: label) else { return nil }
        return Data(plain.dropFirst(label.count))
    }

    /// A note that these requests (by `HeldJoin.digest`) were decided, padded to the next kilobyte.
    static func decided(_ digests: [Data], _ secrets: LinkSecrets, second: Bool = false) -> Data? {
        guard let key = key(secrets, second, "decided") else { return nil }
        var plain = Data("pulshade.held.decided.v1".utf8)
        for digest in digests.prefix(maxPerNote) where digest.count == 16 { plain.append(digest) }
        let size = (plain.count / 1024 + 1) * 1024
        var padded = Data()
        withUnsafeBytes(of: UInt32(plain.count).bigEndian) { padded.append(contentsOf: $0) }
        padded.append(plain)
        padded.append(Data(count: size - plain.count))
        return try? ChaChaPoly.seal(padded, using: SymmetricKey(data: key)).combined
    }

    /// The requests a note names, or nil if it isn't one (a request, say).
    static func openDecided(_ blob: Data, _ secrets: LinkSecrets, second: Bool = false) -> [Data]? {
        guard blob.count <= 8 * 1024, let key = key(secrets, second, "decided"), let box = try? ChaChaPoly.SealedBox(combined: blob),
              let padded = try? ChaChaPoly.open(box, using: SymmetricKey(data: key)),
              padded.count >= 4 else { return nil }
        let length = Int(padded.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        let label = Data("pulshade.held.decided.v1".utf8)
        guard length <= padded.count - 4 else { return nil }
        let plain = padded.dropFirst(4).prefix(length)
        guard plain.starts(with: label), (plain.count - label.count) % 16 == 0, (plain.count - label.count) / 16 <= maxPerNote else { return nil }
        let rest = Data(plain.dropFirst(label.count))
        return stride(from: 0, to: rest.count, by: 16).map { rest.subdata(in: $0..<($0 + 16)) }
    }
}

/// When this device last wrote a link's preview, and what it said.
struct PreviewMark: Codable, Equatable {
    var hash: Data
    var at: Date
}

/// A request of yours to join a group, until it's answered.
struct JoinAsk: Codable, Equatable, Identifiable {
    var id = UUID()
    var group: UUID
    var persona: UUID?
    var title: String
    var avatar: Data?
    var approval: Bool
    /// Where the answer comes: the receive key of a mailbox made for it.
    var reply: Data
    /// The sealed request and where it goes, kept until it has gone.
    var request: Data
    var mailbox: Data
    /// The owner and admins the preview named (member keys): only an answer from one of them, with settings one of them
    /// signed and that keep the same owner, is taken.
    var owner: Data
    var staff: [Data]
    var sent = false
    var asked = Date()
    var declined = false

    static let life: TimeInterval = 7 * 86_400
}

/// The slot a link's preview lives in: a slot in the relay's sealed-backup store whose keys come from the link's secret.
enum JoinSlot {
    /// The largest slot read: a preview is padded to 32 KB, so anything far past that is someone filling the slot.
    static let maxBlob = 256 * 1024

    /// Names a link secret inside its preview, without giving it away.
    static func tag(_ secret: Data) -> Data { Data(SHA256.hash(data: derive(secret, "slot.tag")).prefix(16)) }

    static func keys(_ secret: Data) -> SpareSlot.Keys? {
        guard secret.count == 32, let signer = try? Curve25519.Signing.PrivateKey(rawRepresentation: derive(secret, "slot.signing"))
        else { return nil }
        return SpareSlot.Keys(signer: signer, sealing: SymmetricKey(data: derive(secret, "slot.sealing")))
    }

    /// Padded to 32 KB (or the next power of two), so every preview is one size.
    static func seal(_ preview: GroupPreview, with keys: SpareSlot.Keys) -> Data? {
        guard let plain = try? JSONEncoder.pulshade.encode(preview) else { return nil }
        var size = 32 * 1024
        while size < plain.count + 5 { size *= 2 }
        var padded = Data([0x01])
        withUnsafeBytes(of: UInt32(plain.count).bigEndian) { padded.append(contentsOf: $0) }
        padded.append(plain)
        padded.append(Data(count: size - padded.count))
        return try? AES.GCM.seal(padded, using: keys.sealing, authenticating: keys.name).combined
    }

    static func open(_ blob: Data, with keys: SpareSlot.Keys) -> GroupPreview? {
        guard blob.count <= maxBlob, let box = try? AES.GCM.SealedBox(combined: blob),
              let plain = try? AES.GCM.open(box, using: keys.sealing, authenticating: keys.name),
              plain.first == 0x01, plain.count >= 5 else { return nil }
        let length = plain.dropFirst().prefix(4).reduce(0) { $0 << 8 | Int($1) }
        guard 5 + length <= plain.count else { return nil }
        return try? JSONDecoder.pulshade.decode(GroupPreview.self, from: plain.subdata(in: 5..<(5 + length)))
    }
}

enum JoinSeal {
    /// The largest join mail taken: an answer carries the group's whole settings, which for thousands of members runs to
    /// a couple of megabytes.
    static let maxSize = 4 * 1024 * 1024

    /// Seals a request to a link's two request keys (X25519 and ML-KEM-768): the version 3 envelope, as an answer is
    /// sealed. It carries the newcomer's card, where to answer and their note; a recording of it broken later by someone
    /// who can break elliptic curves alone doesn't open.
    static func seal(_ mail: JoinMail, from keys: GroupMemberKeys, to agreementKey: Data, kem: Data) -> Data? {
        guard kem.count == PQPin.kemSize, let body = try? JSONEncoder.pulshade.encode(mail) else { return nil }
        return try? EnvelopeCore.sealPQ(body: body, signing: keys.signing, agreement: keys.agreement, pq: keys.pq, sign: false,
                                        introduce: false, device: Data(), caps: 0, at: RelayClock.now,
                                        to: EnvelopeRecipient(agreement: agreementKey, pq: PQPin(kem: kem, dsa: Data())))
    }

    /// Seals a request to a link's X25519 request key alone, as every app did up to build 27: only for a link whose
    /// preview has no ML-KEM key (its owner's app is from before build 28), and only until `GroupPreview.classicalUntil`.
    /// Framed, like any join mail.
    static func sealClassical(_ mail: JoinMail, from keys: GroupMemberKeys, to agreementKey: Data) -> Data? {
        guard let body = try? JSONEncoder.pulshade.encode(mail) else { return nil }
        return try? EnvelopeCore.seal(body: body, framed: true, signing: keys.signing, agreement: keys.agreement, device: Data(),
                                      caps: 0, at: RelayClock.now, to: agreementKey)
    }

    /// Seals an answer (which carries the group's keys) to the newcomer's card: the version 3 envelope, with the ML-KEM
    /// secret mixed into both layers, so a recording broken later by a quantum computer doesn't open it.
    static func seal(_ mail: JoinMail, from keys: GroupMemberKeys, to card: MemberCard) -> Data? {
        guard let kem = card.kem, kem.count == PQPin.kemSize, let body = try? JSONEncoder.pulshade.encode(mail) else { return nil }
        // Only the ML-KEM half of the recipient's pin is used for sealing; nothing is signed with ML-DSA here (the binding
        // signature of the sender's group key says who it is from).
        return try? EnvelopeCore.sealPQ(body: body, signing: keys.signing, agreement: keys.agreement, pq: keys.pq, sign: false,
                                        introduce: false, device: Data(), caps: 0, at: RelayClock.now,
                                        to: EnvelopeRecipient(agreement: card.agreementKey, pq: PQPin(kem: kem, dsa: Data())))
    }

    /// Opens a request, saying which group key sealed it: one sealed to both request keys (which needs `kem`), or one
    /// from an app up to build 27, sealed to the X25519 key alone.
    static func open(_ blob: Data, with agreement: Curve25519.KeyAgreement.PrivateKey, kem: @autoclosure () -> MLKEM768.PrivateKey? = nil)
        -> (mail: JoinMail, signer: Data, agreement: Data, at: Date)? {
        guard blob.count <= maxSize else { return nil }
        let header: EnvelopeCore.Header
        if blob.first == EnvelopeCore.versionPQ {
            guard let kem = kem(), let opened = try? EnvelopeCore.openPQ(blob, agreement: agreement, kem: kem, known: { _ in nil })
            else { return nil }
            header = opened.header
        } else {
            guard let opened = try? EnvelopeCore.open(blob, agreement: agreement) else { return nil }
            header = opened
        }
        guard let mail = try? JSONDecoder.pulshade.decode(JoinMail.self, from: header.body) else { return nil }
        return (mail, header.signer, header.agreement, header.sentAt)
    }

    /// Opens a request with a link's keys.
    static func open(_ blob: Data, with secrets: LinkSecrets) -> (mail: JoinMail, signer: Data, agreement: Data, at: Date)? {
        guard let requestKey = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: secrets.requestKey) else { return nil }
        return open(blob, with: requestKey, kem: secrets.kem)
    }

    /// Opens an answer (post-quantum envelope only: an answer sealed with X25519 alone is not taken), saying which group
    /// key sealed it.
    static func openAnswer(_ blob: Data, with keys: GroupMemberKeys) -> (mail: JoinMail, signer: Data, agreement: Data, at: Date)? {
        guard blob.count <= maxSize, blob.first == EnvelopeCore.versionPQ,
              let opened = try? EnvelopeCore.openPQ(blob, agreement: keys.agreement, pq: keys.pq, known: { _ in nil }),
              let mail = try? JSONDecoder.pulshade.decode(JoinMail.self, from: opened.header.body) else { return nil }
        let h = opened.header
        return (mail, h.signer, h.agreement, h.sentAt)
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL text: String) {
        var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        self.init(base64Encoded: s)
    }
}
