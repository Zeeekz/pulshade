import Testing
import Foundation
import CryptoKit
@testable import Pulshade

/// A request to join through a link is sealed to two keys, X25519 and ML-KEM-768, so one recorded today doesn't open for
/// someone who later breaks elliptic curves alone (build 28). Without a relay.
struct HybridJoinRequestTests {
    private func request(_ link: JoinLink, group: UUID, from joiner: GroupMemberKeys) -> JoinRequest {
        JoinRequest(group: group, link: link.id, card: MemberCard.make(joiner, group: group, name: "Dana", avatar: nil, color: nil),
                    reply: .random(32), note: "hi", at: wholeSecond(Date()))
    }

    private func preview(_ link: JoinLink, _ secrets: LinkSecrets?, group: UUID, by keys: GroupMemberKeys, made: Date = Date(),
                         tagged: Bool = true) -> GroupPreview {
        var p = GroupPreview(group: group, link: link.id, title: "T", about: nil, avatar: nil, members: 3, approval: false, expires: nil,
                             requestKey: link.requestPublic, mailbox: link.mailboxSendID, owner: keys.publicKey, admins: [],
                             made: wholeSecond(made))
        if tagged { p.slot = JoinSlot.tag(link.secret) }
        p.requestKem = secrets?.kemPublicKey
        p.pqMailbox = secrets?.pqMailboxSendID
        p.sign(with: keys)
        return p
    }

    @Test func aRequestOpensOnlyWithBothOfTheLinksKeys() throws {
        let group = UUID()
        let joiner = GroupMemberKeys(seed: .random(32), group: group)
        let (link, secrets) = try #require(JoinLink.make(label: "", approval: true, expires: nil, limit: nil, creator: Data.random(32)))
        let kem = try #require(secrets.kemPublicKey)
        let asked = request(link, group: group, from: joiner)
        let blob = try #require(JoinSeal.seal(.request(asked), from: joiner, to: link.requestPublic, kem: kem))
        #expect(blob.first == EnvelopeCore.versionPQ, "the envelope with ML-KEM in it, as an answer travels")

        let opened = try #require(JoinSeal.open(blob, with: secrets))
        guard case let .request(got) = opened.mail else { Issue.record("not a request"); return }
        #expect(got == asked && opened.signer == joiner.publicKey && opened.agreement == asked.card.agreementKey)

        // The X25519 key alone doesn't open it, whoever holds it.
        let requestKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: secrets.requestKey)
        #expect(JoinSeal.open(blob, with: requestKey) == nil)
        var first = secrets
        first.pq = nil
        #expect(JoinSeal.open(blob, with: first) == nil)
        // Nor does the ML-KEM key alone, nor either with the other link's half.
        let (_, other) = try #require(JoinLink.make(label: "", approval: true, expires: nil, limit: nil, creator: Data.random(32)))
        #expect(JoinSeal.open(blob, with: Curve25519.KeyAgreement.PrivateKey(), kem: secrets.kem) == nil)
        #expect(JoinSeal.open(blob, with: requestKey, kem: other.kem) == nil)
        var mixed = secrets
        mixed.pq = other.pq
        #expect(JoinSeal.open(blob, with: mixed) == nil)
        var tampered = blob
        tampered[40] ^= 1
        #expect(JoinSeal.open(tampered, with: secrets) == nil, "the ML-KEM ciphertext is part of what is checked")
        #expect(JoinSeal.seal(.request(asked), from: joiner, to: link.requestPublic, kem: Data(repeating: 1, count: 40)) == nil)
    }

    /// The second secret is one of its own. Made from the X25519 key (whose public half is in every preview) or from the
    /// mailbox key (which the relay is shown at every fetch), the ML-KEM key would fall with them.
    @Test func theSecondSecretStandsOnItsOwn() throws {
        let one = LinkSecrets.fresh()
        var two = one
        two.pq = .random(32)
        #expect(one.wellFormed && two.wellFormed && one.pq?.count == 32)
        #expect(one.requestKey == two.requestKey && one.mailbox == two.mailbox)
        #expect(one.kemPublicKey != nil && one.kemPublicKey != two.kemPublicKey, "the same first keys, another ML-KEM key")
        #expect(one.pqMailbox != nil && one.pqMailbox != two.pqMailbox)
        #expect(one.kemPublicKey == one.kemPublicKey && one.pqMailbox == one.pqMailbox, "the same every time for one secret")
        // What the relay is shown (the second mailbox's key) is neither the secret nor the first mailbox's key.
        #expect(one.pqMailbox != one.pq && one.pqMailbox != one.mailbox && one.pqMailboxSendID != one.mailboxSendID)
        var none = one
        none.pq = nil
        #expect(none.wellFormed && none.kem == nil && none.pqMailbox == nil && none.pqMailboxSendID == nil)
        var short = one
        short.pq = Data(repeating: 1, count: 16)
        #expect(!short.wellFormed && short.kem == nil && short.pqMailbox == nil)
        // An app from before build 28 reads the keys without it, and seals them again without it.
        struct Before: Codable { var requestKey: Data; var mailbox: Data }
        let old = try JSONDecoder.pulshade.decode(Before.self, from: JSONEncoder.pulshade.encode(one))
        let back = try JSONDecoder.pulshade.decode(LinkSecrets.self, from: JSONEncoder.pulshade.encode(old))
        #expect(back.requestKey == one.requestKey && back.mailbox == one.mailbox && back.pq == nil)
    }

    /// Requests from apps up to build 27, sealed to the X25519 key alone, still open.
    @Test func aRequestFromAnOlderAppStillOpens() throws {
        let group = UUID()
        let joiner = GroupMemberKeys(seed: .random(32), group: group)
        let (link, secrets) = try #require(JoinLink.make(label: "", approval: true, expires: nil, limit: nil, creator: Data.random(32)))
        let asked = request(link, group: group, from: joiner)
        let blob = try #require(JoinSeal.sealClassical(.request(asked), from: joiner, to: link.requestPublic))
        #expect(blob.first != EnvelopeCore.versionPQ)
        guard case let .request(got)? = JoinSeal.open(blob, with: secrets)?.mail else { Issue.record("not opened"); return }
        #expect(got == asked)
        var first = secrets
        first.pq = nil
        #expect(JoinSeal.open(blob, with: first) != nil, "with or without the second secret at hand")
    }

    /// A preview as builds 21 to 27 read it: with the tag, without the ML-KEM key, checking the two signatures they know
    /// over what they know.
    private struct Build27Preview: Codable {
        var group: UUID
        var link: UUID
        var title: String
        var about: String?
        var avatar: Data?
        var members: Int
        var approval: Bool
        var expires: Date?
        var requestKey: Data
        var mailbox: Data
        var owner: Data
        var admins: [Data]
        var made: Date
        var slot: Data?
        var signer = Data()
        var signature = Data()
        var slotSignature: Data?

        private func canonical(_ copy: Build27Preview, _ label: String) -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dataEncodingStrategy = .base64
            encoder.dateEncodingStrategy = .secondsSince1970
            return Data(label.utf8) + ((try? encoder.encode(copy)) ?? Data())
        }

        var bothSignaturesAreValid: Bool {
            guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: signer), let slotSignature else { return false }
            var first = self
            first.signature = Data()
            first.slot = nil
            first.slotSignature = nil
            var second = self
            second.signature = Data()
            second.slotSignature = nil
            return key.isValidSignature(signature, for: canonical(first, "pulshade.group.preview.v2"))
                && key.isValidSignature(slotSignature, for: canonical(second, "pulshade.group.preview.slot.v1"))
        }
    }

    /// The preview names the link's ML-KEM key and the mailbox for requests sealed to it, under a third signature. Apps
    /// from before still take the preview (their two signatures leave the new parts out); on this build nothing about the
    /// new parts can be swapped, and a preview carrying only some of them doesn't pass.
    @Test func thePreviewsSecondKeyIsSignedAndOlderAppsStillTakeIt() throws {
        let group = UUID()
        let owner = GroupMemberKeys(seed: .random(32), group: group)
        let (link, secrets) = try #require(JoinLink.make(label: "", approval: false, expires: nil, limit: nil, creator: owner.publicKey))
        let code = link.code(owner: owner.publicKey)
        let fresh = preview(link, secrets, group: group, by: owner)
        #expect(fresh.verified(by: code) && fresh.pqSignature != nil)
        #expect(fresh.hybrid?.kem == secrets.kemPublicKey && fresh.hybrid?.mailbox == secrets.pqMailboxSendID)
        let old = try JSONDecoder.pulshade.decode(Build27Preview.self, from: JSONEncoder.pulshade.encode(fresh))
        #expect(old.bothSignaturesAreValid, "an app from before checks it as it always has")
        #expect(try JSONDecoder.pulshade.decode(GroupPreview.self, from: JSONEncoder.pulshade.encode(fresh)).verified(by: code))

        let other = LinkSecrets.fresh()
        var swappedKey = fresh
        swappedKey.requestKem = other.kemPublicKey
        #expect(!swappedKey.verified(by: code), "another ML-KEM key put in")
        var swappedBox = fresh
        swappedBox.pqMailbox = other.pqMailboxSendID
        #expect(!swappedBox.verified(by: code), "requests pointed at another mailbox")
        var unsigned = fresh
        unsigned.pqSignature = nil
        #expect(!unsigned.verified(by: code))
        var half = fresh
        half.pqMailbox = nil
        #expect(!half.verified(by: code) && half.hybrid == nil)
        var otherHalf = fresh
        otherHalf.requestKem = nil
        #expect(!otherHalf.verified(by: code) && otherHalf.hybrid == nil)
        var retitled = fresh
        retitled.title = "Something else"
        #expect(!retitled.verified(by: code))

        // Signed by the owner all the same, these don't pass: a key that isn't an ML-KEM-768 key, the first mailbox given
        // as the second (an older admin's app would take a request it can't open off it), and no tag for the link secret.
        var badKey = fresh
        badKey.requestKem = Data(repeating: 1, count: 40)
        badKey.sign(with: owner)
        #expect(!badKey.verified(by: code))
        var sameBox = fresh
        sameBox.pqMailbox = sameBox.mailbox
        sameBox.sign(with: owner)
        #expect(!sameBox.verified(by: code))
        #expect(!preview(link, secrets, group: group, by: owner, tagged: false).verified(by: code))
    }

    /// The older signatures don't cover the ML-KEM key, so anyone who can write the slot can take it off a preview. That
    /// passes, as an older owner's preview does, only until `GroupPreview.classicalUntil`; after it a preview without the
    /// key doesn't open, and one with it goes on working.
    @Test func aPreviewWithoutTheSecondKeyStopsBeingTaken() throws {
        let group = UUID()
        let owner = GroupMemberKeys(seed: .random(32), group: group)
        let (link, secrets) = try #require(JoinLink.make(label: "", approval: false, expires: nil, limit: nil, creator: owner.publicKey))
        let code = link.code(owner: owner.publicKey)
        let before = GroupPreview.classicalUntil.addingTimeInterval(-86_400), after = GroupPreview.classicalUntil.addingTimeInterval(3600)

        var stripped = preview(link, secrets, group: group, by: owner, made: before)
        stripped.requestKem = nil
        stripped.pqMailbox = nil
        stripped.pqSignature = nil
        #expect(stripped.hybrid == nil)
        #expect(stripped.verified(by: code, now: before.addingTimeInterval(60)), "while owners on older apps are around")
        #expect(!stripped.verified(by: code, now: after), "not once they're gone")
        let older = preview(link, nil, group: group, by: owner, made: after)
        #expect(older.pqSignature == nil && !older.verified(by: code, now: after.addingTimeInterval(60)), "nor one an older app wrote then")
        #expect(preview(link, secrets, group: group, by: owner, made: after).verified(by: code, now: after.addingTimeInterval(60)))

        let parts = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC")!, from: GroupPreview.classicalUntil)
        #expect(parts.year == 2027 && parts.month == 3 && parts.day == 1 && parts.hour == 0)
        #expect(GroupPreview.classicalUntil > GroupPreview.untaggedUntil)
    }

    /// The preview is written again when the ML-KEM key appears or changes, and its slot still holds it at one size.
    @Test func thePreviewIsWrittenAgainForItsSecondKey() throws {
        let group = UUID()
        let owner = GroupMemberKeys(seed: .random(32), group: group)
        let (link, secrets) = try #require(JoinLink.make(label: "", approval: false, expires: nil, limit: nil, creator: owner.publicKey))
        let made = Date()
        let with = preview(link, secrets, group: group, by: owner, made: made)
        #expect(with.contentHash != preview(link, nil, group: group, by: owner, made: made).contentHash)
        var renewed = secrets
        renewed.pq = .random(32)
        #expect(with.contentHash != preview(link, renewed, group: group, by: owner, made: made).contentHash)
        #expect(with.contentHash == preview(link, secrets, group: group, by: owner, made: made.addingTimeInterval(5)).contentHash)
        let slot = try #require(JoinSlot.keys(link.secret))
        let sealed = try #require(JoinSlot.seal(with, with: slot))
        #expect(sealed.count > 32 * 1024 && sealed.count < 33 * 1024, "still one size")
        #expect(JoinSlot.open(sealed, with: slot) == with)
    }

    /// A link's second secret is the one the owner's keys give for the link's keys, so it stays the same for as long as
    /// those do: the owner's phone makes it again after a reinstall, and requests waiting in the mailbox that comes from
    /// it aren't left where nobody reads.
    @Test func theOwnersSecondSecretIsTheSameEveryTimeForTheSameLinkKeys() throws {
        let group = UUID(), seed = Data.random(32)
        let owner = GroupMemberKeys(seed: seed, group: group)
        let second: LinkSecrets.Second = { owner.linkSecond(requestPublic: $0, mailboxSendID: $1) }
        let (link, secrets) = try #require(JoinLink.make(label: "", approval: false, expires: nil, limit: nil, creator: owner.publicKey, second: second))
        let pq = try #require(secrets.pq)
        #expect(pq.count == 32 && link.matches(secrets) && secrets.kem != nil)
        // The same keys again (the same account in the same group, set up afresh) give the same secret.
        let again = GroupMemberKeys(seed: seed, group: group)
        #expect(again.linkSecond(requestPublic: link.requestPublic, mailboxSendID: link.mailboxSendID) == pq)
        // A link given new keys gets another; so does another link, the same account in another group, and anyone else.
        let (renewed, fresh) = try #require(link.reset(second: second))
        #expect(fresh.pq != nil && fresh.pq != pq && renewed.matches(fresh))
        let (other, others) = try #require(JoinLink.make(label: "", approval: false, expires: nil, limit: nil, creator: owner.publicKey, second: second))
        #expect(others.pq != pq && other.requestPublic != link.requestPublic)
        #expect(GroupMemberKeys(seed: seed, group: UUID()).linkSecond(requestPublic: link.requestPublic, mailboxSendID: link.mailboxSendID) != pq)
        #expect(GroupMemberKeys(seed: .random(32), group: group).linkSecond(requestPublic: link.requestPublic, mailboxSendID: link.mailboxSendID) != pq)
        // It isn't any of the account's keys in the group, public or private.
        #expect(![owner.publicKey, owner.signing.rawRepresentation, owner.agreement.rawRepresentation,
                  owner.agreement.publicKey.rawRepresentation].contains(pq))
        // An admin who isn't the owner leaves it out: the owner's phone adds it.
        let (bare, none) = try #require(JoinLink.make(label: "", approval: false, expires: nil, limit: nil, creator: Data.random(32),
                                                      second: { _, _ in nil }))
        #expect(none.pq == nil && none.kem == nil && none.pqMailbox == nil && bare.matches(none))
    }

    /// Requests sealed to both keys that have to wait move to a held box of their own, keyed from the link's second
    /// secret. The relay sees the first mailbox's receive key at every fetch; that, with the X25519 key, takes nothing
    /// off what is in this box.
    @Test func theSecondHeldBoxIsKeyedFromTheSecondSecret() throws {
        let secrets = LinkSecrets.fresh()
        let request = Data.random(900)
        let box = try #require(JoinHeldBox.receiveKey(secrets, second: true))
        #expect(box.count == 32 && box != JoinHeldBox.receiveKey(secrets) && box != secrets.pqMailbox && box != secrets.pq)
        #expect(JoinHeldBox.receiveKey(secrets, second: false) == JoinHeldBox.receiveKey(secrets))
        #expect(JoinHeldBox.sendID(secrets, second: true) == Mailbox.sendID(for: box))
        let copy = try #require(JoinHeldBox.sealRequest(request, secrets, second: true))
        #expect(copy.range(of: request) == nil && JoinHeldBox.openRequest(copy, secrets, second: true) == request)
        // Everything about the link but its second secret: the copy doesn't open, and the box isn't found.
        var seen = secrets
        seen.pq = .random(32)
        #expect(JoinHeldBox.openRequest(copy, seen, second: true) == nil && JoinHeldBox.receiveKey(seen, second: true) != box)
        #expect(JoinHeldBox.openRequest(copy, secrets) == nil, "the first box's key doesn't open it")
        let digest = Data.random(16)
        let note = try #require(JoinHeldBox.decided([digest], secrets, second: true))
        #expect(JoinHeldBox.openDecided(note, secrets, second: true) == [digest])
        #expect(JoinHeldBox.openDecided(note, secrets) == nil && JoinHeldBox.openDecided(note, seen, second: true) == nil)
        #expect(JoinHeldBox.openRequest(note, secrets, second: true) == nil && JoinHeldBox.openDecided(copy, secrets, second: true) == nil)
        // A link without a second secret has no second box.
        var first = secrets
        first.pq = nil
        #expect(JoinHeldBox.receiveKey(first, second: true) == nil && JoinHeldBox.sealRequest(request, first, second: true) == nil
            && JoinHeldBox.decided([digest], first, second: true) == nil)
        // The first box is as apps from before make it: the second secret has no part in it.
        let older = try #require(JoinHeldBox.sealRequest(request, first))
        #expect(JoinHeldBox.openRequest(older, secrets) == request && JoinHeldBox.receiveKey(first) == JoinHeldBox.receiveKey(secrets))
    }

    /// With a second secret for every link, the most links sealed to the most admins still go as one post.
    @Test func everyLinksKeysSealedToEveryAdminStillFitOnePost() throws {
        let group = UUID()
        let admins = (0..<200).map { _ in GroupMemberKeys(seed: .random(32), group: group) }
        let cards = admins.map { MemberCard.make($0, group: group, name: "Admin", avatar: nil, color: nil) }
        var links = GroupLinks(group: group, version: 1)
        var secrets: [UUID: LinkSecrets] = [:]
        for _ in 0..<GroupLinks.maxLinks {
            let (link, made) = try #require(JoinLink.make(label: String(repeating: "x", count: 40), approval: true, expires: Date(), limit: 100_000,
                                                          creator: admins[0].publicKey))
            links.links.append(link)
            secrets[link.id] = made
        }
        links.bans = (0..<GroupLinks.maxBans).map { _ in Data.random(32) }
        links.unbans = (0..<GroupLinks.maxUnbans).map { _ in Data.random(32) }
        links.seal(secrets, to: cards)
        links.sign(with: admins[0])
        #expect(links.wellFormed && links.signatureIsValid && links.sealed.count == 200)
        #expect(links.sealed.values.map(\.count).max() ?? 0 <= 12 * 1024)
        let opened = try #require(links.open(with: admins[199]))
        #expect(opened.count == GroupLinks.maxLinks && opened.values.allSatisfy { $0.pq != nil })
        let plain = try Payload.groupLinks(links).wire(framed: false)
        #expect(GroupSeal.fits(payload: plain.count), "\(plain.count) bytes")
    }
}
