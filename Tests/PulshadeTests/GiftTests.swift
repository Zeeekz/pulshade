import Testing
import Foundation
import CryptoKit
import PulshadeShared
@testable import Pulshade

/// Dated copies: the relay signs each copy again for the current week, and someone else's copy counts only while that
/// date is recent, so one let go, given away or taken back stops showing.
struct DatedCopyTests {
    private let issuer = Curve25519.Signing.PrivateKey()
    private var issuerKey: Data { issuer.publicKey.rawRepresentation }
    /// A moment well before the day undated copies stop counting, and one after it.
    private let now = Date(timeIntervalSince1970: 1_795_000_000)
    private let later = Collectible.undatedUntil.addingTimeInterval(86_400)

    private func copy(owner: Data, week: UInt32?, signedFor: Data? = nil, signedWeek: UInt32? = nil) throws -> Collectible {
        let sig = try issuer.signature(for: Collectible.signedPart(item: "dice", serial: 4, owner: owner))
        guard let week else { return Collectible(item: "dice", serial: 4, owner: owner, sig: sig) }
        let fresh = try issuer.signature(for: Collectible.freshPart(item: "dice", serial: 4, owner: signedFor ?? owner,
                                                                    stamp: signedWeek ?? week))
        return Collectible(item: "dice", serial: 4, owner: owner, sig: sig, stamp: week, fresh: fresh)
    }

    @Test func theWeekIsWholeWeeksSince1970() {
        #expect(Collectible.week(of: Date(timeIntervalSince1970: 604_799)) == 0)
        #expect(Collectible.week(of: Date(timeIntervalSince1970: 604_800)) == 1)
        #expect(Collectible.undatedUntil == Date(timeIntervalSince1970: 1_798_761_600), "2027-01-01 00:00 UTC")
    }

    @Test func aCopyDatedThisWeekOrNextToItCounts() throws {
        let owner = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let week = Collectible.week(of: now)
        for w in [week - 1, week, week + 1] {
            #expect(try copy(owner: owner, week: w).isFresh(issuer: issuerKey, now: now), "week \(Int(w) - Int(week))")
        }
        #expect(try copy(owner: owner, week: week).isFresh(issuer: issuerKey, now: later) == false, "long ago by then")
    }

    @Test func aWrongWeekIsRefused() throws {
        let owner = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let week = Collectible.week(of: now)
        #expect(try !copy(owner: owner, week: week - 2).isFresh(issuer: issuerKey, now: now), "two weeks old")
        #expect(try !copy(owner: owner, week: week + 2).isFresh(issuer: issuerKey, now: now), "from the future")
        // An old signature relabelled with this week's number.
        #expect(try !copy(owner: owner, week: week, signedWeek: week - 5).isFresh(issuer: issuerKey, now: now))
    }

    @Test func aDateSignedForAnotherOwnerOrByAnotherKeyIsRefused() throws {
        let owner = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let other = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let week = Collectible.week(of: now)
        #expect(try !copy(owner: owner, week: week, signedFor: other).isFresh(issuer: issuerKey, now: now))
        #expect(try !copy(owner: owner, week: week).isFresh(issuer: other, now: now), "only the issuer dates copies")
        #expect(try !copy(owner: owner, week: week).isFresh(issuer: nil, now: now))
    }

    @Test func anUndatedCopyCountsOnlyUntilTheChangeoverDay() throws {
        let owner = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let plain = try copy(owner: owner, week: nil)
        #expect(plain.isFresh(issuer: issuerKey, now: now))
        #expect(plain.isFresh(issuer: issuerKey, now: Collectible.undatedUntil.addingTimeInterval(-1)))
        #expect(!plain.isFresh(issuer: issuerKey, now: Collectible.undatedUntil))
        #expect(!plain.isFresh(issuer: issuerKey, now: later))
        // Half of the pair never counts, before or after.
        var half = try copy(owner: owner, week: Collectible.week(of: now))
        half.fresh = nil
        #expect(!half.isFresh(issuer: issuerKey, now: now))
        half = try copy(owner: owner, week: Collectible.week(of: now))
        half.stamp = nil
        #expect(!half.isFresh(issuer: issuerKey, now: now))
    }

    @Test func aShowcaseShowsOnlyCopiesStillDatedAsTheirs() throws {
        let signing = Curve25519.Signing.PrivateKey(), collector = Curve25519.Signing.PrivateKey()
        let key = collector.publicKey.rawRepresentation
        let week = Collectible.week(of: now)
        let dated = try copy(owner: key, week: week)
        let showcase = try #require(Showcase.received(try Showcase.make(signing: signing, collector: collector, copies: [dated], nameBadge: dated)))
        let me = signing.publicKey.rawRepresentation
        #expect(showcase.shown(for: me, issuer: issuerKey, now: now) == [dated])
        #expect(showcase.badge(for: me, issuer: issuerKey, now: now) == dated)
        // Three weeks on, with nothing newer sent (given away, say): gone from the profile and from beside the name.
        let after = now.addingTimeInterval(3 * 604_800)
        #expect(showcase.shown(for: me, issuer: issuerKey, now: after).isEmpty)
        #expect(showcase.badge(for: me, issuer: issuerKey, now: after) == nil)
        // A date of the wrong size is dropped on arrival.
        var odd = dated
        odd.fresh = Data([1, 2, 3])
        #expect(Showcase.received(Showcase(collector: key, cert: showcase.cert, bind: showcase.bind, copies: [odd])) == nil)
    }

    @Test func anUndatedCopyBesideADatedOneIsLeftOut() throws {
        let signing = Curve25519.Signing.PrivateKey(), collector = Curve25519.Signing.PrivateKey()
        let key = collector.publicKey.rawRepresentation, me = signing.publicKey.rawRepresentation
        let dated = try copy(owner: key, week: Collectible.week(of: now))
        let old = Collectible(item: "cactus", serial: 2, owner: key,
                              sig: try issuer.signature(for: Collectible.signedPart(item: "cactus", serial: 2, owner: key)))
        #expect(!old.isDated && dated.isDated)
        // From an older app, which dates nothing: still shown until the changeover day.
        let older = try #require(Showcase.received(try Showcase.make(signing: signing, collector: collector, copies: [old], nameBadge: nil)))
        #expect(older.shown(for: me, issuer: issuerKey, now: now) == [old])
        #expect(older.shown(for: me, issuer: issuerKey, now: later).isEmpty)
        // From an app that dates copies: an undated one is an old copy, maybe let go of since.
        let mixed = try #require(Showcase.received(try Showcase.make(signing: signing, collector: collector, copies: [old, dated], nameBadge: old)))
        #expect(mixed.shown(for: me, issuer: issuerKey, now: now) == [dated])
        #expect(mixed.badge(for: me, issuer: issuerKey, now: now) == nil)
    }

    /// The date travels as two extra keys: a build before 24 skips them, and a copy from one opens here without them.
    @Test func datedCopiesTravelAsOptionalFields() throws {
        let owner = Data(repeating: 7, count: 32)
        let dated = try copy(owner: owner, week: 2968)
        let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(dated)) as? [String: Any])
        #expect(Set(json.keys) == ["item", "serial", "owner", "sig", "stamp", "fresh"])
        let old = try JSONEncoder().encode(try copy(owner: owner, week: nil))
        let keys = try #require(try JSONSerialization.jsonObject(with: old) as? [String: Any]).keys
        #expect(Set(keys) == ["item", "serial", "owner", "sig"], "nothing new when there's no date")
        #expect(try JSONDecoder().decode(Collectible.self, from: old).stamp == nil)
    }

    @Test func friendsAreSentTheShowcaseAgainWhenItsDatesMove() throws {
        let owner = Data(repeating: 7, count: 32)
        let old = try copy(owner: owner, week: 100), new = try copy(owner: owner, week: 101)
        #expect(AppModel.datesMoved(from: [old], to: [new], shown: [old.id]))
        #expect(!AppModel.datesMoved(from: [old], to: [old], shown: [old.id]), "the same week")
        #expect(!AppModel.datesMoved(from: [old], to: [new], shown: []), "not shown to anyone")
        #expect(!AppModel.datesMoved(from: [], to: [new], shown: [new.id]), "new copies go out when they're picked")
        #expect(AppModel.datesMoved(from: [try copy(owner: owner, week: nil)], to: [new], shown: [new.id]), "dated for the first time")
    }

    @Test func aDropAsksForAsMuchWorkAsTheRelaySays() {
        #expect(Work.dropBits(said: nil) == nil, "no drop waiting")
        #expect(Work.dropBits(said: "22") == 22)
        #expect(Work.dropBits(said: "24") == 24)
        #expect(Work.dropBits(said: "26") == 26)
        #expect(Work.dropBits(said: "40") == 26, "never more than the app's own ceiling")
        #expect(Work.dropBits(said: "") == 22 && Work.dropBits(said: "x") == 22, "waiting, with no number")
    }
}

/// Gifts as they travel and as the app handles them, with the relay's two calls stood in for.
@MainActor
@Suite(.serialized) struct GiftTests {
    private let admin = Curve25519.Signing.PrivateKey()
    private let issuer = Curve25519.Signing.PrivateKey()

    /// A relay that parks and hands over copies, signing them for whoever claims.
    final class FakeRelay: @unchecked Sendable {
        var parked: [Data: (item: String, serial: UInt32)] = [:]
        var parkAnswer: GiftParked = .parked
        var claimAnswer: GiftClaimed?
        var parks = 0, claims = 0
    }

    private func signed(_ item: String, _ serial: UInt32, for owner: Data) throws -> Collectible {
        let week = Collectible.week(of: RelayClock.now)
        return Collectible(item: item, serial: serial, owner: owner,
                           sig: try issuer.signature(for: Collectible.signedPart(item: item, serial: serial, owner: owner)),
                           stamp: week,
                           fresh: try issuer.signature(for: Collectible.freshPart(item: item, serial: serial, owner: owner, stamp: week)))
    }

    private func list() throws -> CollectibleList.Signed {
        func file(_ seed: UInt8) -> CollectibleList.File {
            let data = Data(repeating: seed, count: 100)
            return .init(sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), bytes: 100)
        }
        let items: [CollectibleList.Item] = [
            .init(id: "snowglobe", name: "Snow Globe", blurb: "", tier: .common, run: 500, giftable: true, video: file(1), still: file(2)),
            .init(id: "medal", name: "Medal", blurb: "", tier: .rare, run: 50, giftable: false, video: file(3), still: file(4)),
        ]
        return try .make(CollectibleList(version: AppModel.minimumListVersion, issuer: issuer.publicKey.rawRepresentation.base64EncodedString(),
                                         items: items), signedBy: admin)
    }

    /// A model that believes this suite's list, and a stand-in relay wired to it.
    private func withModel(_ body: (AppModel, FakeRelay) async throws -> Void) async throws {
        await AdminKeyGate.shared.acquire()
        let previous = AppModel.adminKey
        AppModel.adminKey = admin.publicKey.rawRepresentation
        defer { AppModel.adminKey = previous; Task { await AdminKeyGate.shared.release() } }
        let model = testModel("pulshade-gifts")
        try await model.create(identity: .generate(), profile: Profile(name: "Me"), passcode: "test-passcode")
        defer { model.lock() }
        model.data.collectibleList = try list()
        let relay = FakeRelay()
        let issuer = self.issuer
        let key = try #require(model.me(nil)).collectorKey.publicKey.rawRepresentation
        model.giftRelayForTests = GiftRelay(
            park: { copy, claim, _ in
                relay.parks += 1
                if relay.parkAnswer == .parked { relay.parked[claim] = (copy.item, copy.serial) }
                return relay.parkAnswer
            },
            claim: { token, _ in
                relay.claims += 1
                if let fixed = relay.claimAnswer { return fixed }
                guard let held = relay.parked.removeValue(forKey: Gift.claimID(of: token)) else { return .gone }
                let week = Collectible.week(of: RelayClock.now)
                guard let sig = try? issuer.signature(for: Collectible.signedPart(item: held.item, serial: held.serial, owner: key)),
                      let fresh = try? issuer.signature(for: Collectible.freshPart(item: held.item, serial: held.serial, owner: key, stamp: week))
                else { return .unknown }
                return .taken(Collectible(item: held.item, serial: held.serial, owner: key, sig: sig, stamp: week, fresh: fresh))
            })
        try await body(model, relay)
    }

    /// Someone the model knows, with one device that says it opens gifts (or doesn't).
    @discardableResult
    private func person(_ model: AppModel, friend: Bool = true, readsGifts: Bool = true) -> Contact {
        let them = Identity.generate()
        var contact = Contact(fingerprint: them.fingerprint, name: "Them", signingKey: them.card.signing,
                              agreementKey: them.card.agreement, sendID: Mailbox.make().sendID, hidden: !friend, device: Data([1, 2, 3]))
        contact.devices[0].readsGifts = readsGifts ? true : nil
        model.data.contacts.append(contact)
        if !friend {
            // Someone not in your contacts only writes into a chat already there: a message request.
            var chat = Conversation(kind: .direct, title: "Them", members: [them.fingerprint])
            chat.isRequest = true
            model.data.conversations.append(chat)
        }
        return contact
    }

    private func hold(_ model: AppModel, _ item: String = "snowglobe", _ serial: UInt32 = 7) throws -> Collectible {
        let key = try #require(model.me(nil)).collectorKey.publicKey.rawRepresentation
        let copy = try signed(item, serial, for: key)
        model.data.collectibles = (model.data.collectibles ?? []) + [copy]
        return copy
    }

    private func chat(_ model: AppModel, with contact: Contact) -> Conversation? {
        model.data.conversations.first { $0.kind == .direct && $0.members == [contact.fingerprint] }
    }

    private func arrive(_ model: AppModel, from contact: Contact, id: UUID = UUID(), item: String = "snowglobe", serial: UInt32 = 9,
                        token: Data = .random(32), note: String? = nil) -> UUID {
        model.receiveGift(id: id, item: item, serial: serial, token: token, note: note, from: contact, sentAt: RelayClock.now)
        return id
    }

    // MARK: On the wire

    @Test func giftPayloadsSurviveTheWire() throws {
        let id = UUID(), token = Data.random(32)
        let gift = Payload.gift(id: id, item: "snowglobe", serial: 7, token: token, note: "For you")
        #expect(try Payload.fromWire(gift.wire(framed: false)) == gift)
        #expect(try Payload.fromWire(gift.wire(framed: true)) == gift)
        let bare = Payload.gift(id: id, item: "snowglobe", serial: 7, token: token)
        #expect(try Payload.fromWire(bare.wire(framed: false)) == bare, "a note is optional")
        let opened = Payload.giftOpened(id: id)
        #expect(try Payload.fromWire(opened.wire(framed: false)) == opened)
        #expect(!gift.isSetup && !gift.isPassing && !gift.isEphemeral)
        // What a build that doesn't know a payload does with it: it fails to read, and the app leaves it.
        #expect(throws: (any Error).self) { try Payload.fromWire(Data(#"{"somethingNewer":{"id":"x"}}"#.utf8)) }
    }

    @Test func theClaimIdIsTheHashOfTheLabelAndToken() {
        let token = Data(repeating: 5, count: 32)
        #expect(Gift.claimID(of: token) == Data(SHA256.hash(data: Data("pulshade.collect.claim.v1".utf8) + token)))
        #expect(Gift.claimID(of: token).hex.count == 64)
        let about = Gift.parkAbout(item: "dice", serial: 258, claim: Gift.claimID(of: token))
        #expect(about == Data("dice".utf8) + Data([0, 0, 0, 1, 2]) + Gift.claimID(of: token))
        #expect(Gift.note("  hi\nthere ") == "hi there" && Gift.note("   ") == nil)
        #expect(Gift.note(String(repeating: "a", count: 300))?.count == GiftCard.maxNote)
    }

    /// Every envelope says the app opens gifts, in a second byte beside the eight used-up bits; one without it doesn't.
    @Test func anEnvelopeSaysItsSenderOpensGifts() throws {
        let alice = Identity.generate(), bob = Identity.generate()
        let blob = try Envelope.seal(.giftOpened(id: UUID()), from: alice, to: bob.recipient, introduce: true)
        let opened = try Envelope.openFull(blob, with: bob)
        #expect(opened.readsGifts && opened.readsChannels)
        let old = try EnvelopeCore.sealPQ(body: try Payload.giftOpened(id: UUID()).wire(framed: false), signing: alice.signingKey,
                                          agreement: alice.agreementKey, pq: alice.pq, sign: true, introduce: true, device: Data(),
                                          caps: Envelope.reads, ratchet: RatchetHeader.version, at: RelayClock.now, to: bob.recipient)
        #expect(try !Envelope.openFull(old, with: bob).readsGifts, "a build before gifts says nothing there")
    }

    // MARK: Giving

    @Test func onlyAHeldGiftableCopyGoesAndOnlyToAFriendWhoseAppOpensGifts() async throws {
        try await withModel { model, relay in
            let copy = try hold(model)
            let medal = try hold(model, "medal", 3)
            let friend = person(model)
            let old = person(model, readsGifts: false)
            let stranger = person(model, friend: false)
            #expect(model.canGift(copy) && !model.canGift(medal), "the list says which can be given")
            #expect(model.giftableContacts.map(\.fingerprint) == [friend.fingerprint])
            #expect(await model.give(medal, to: friend.fingerprint) != .sent)
            #expect(await model.give(copy, to: old.fingerprint) != .sent, "their app would drop it unread")
            #expect(await model.give(copy, to: stranger.fingerprint) != .sent)
            model.data.blocked = [friend.fingerprint]
            #expect(await model.give(copy, to: friend.fingerprint) != .sent)
            #expect(relay.parks == 0 && model.data.gifts == nil, "the relay was never asked")
            #expect(model.collection(for: nil).count == 2)
        }
    }

    @Test func theCopyLeavesOnlyOnceTheRelayHasIt() async throws {
        try await withModel { model, relay in
            let copy = try hold(model)
            let friend = person(model)
            model.updateProfile { $0.showcase = [copy.id]; $0.nameBadge = copy.id }

            relay.parkAnswer = .refused(403)
            #expect(await model.give(copy, to: friend.fingerprint) != .sent)
            #expect(model.collection(for: nil) == [copy] && model.data.gifts == nil && chat(model, with: friend) == nil)
            #expect(model.profile(for: nil).showcase == [copy.id] && model.profile(for: nil).nameBadge == copy.id)

            // No answer: the copy stays, and the token is kept to find out later.
            relay.parkAnswer = .unknown
            #expect(await model.give(copy, to: friend.fingerprint) != .sent)
            #expect(model.collection(for: nil) == [copy] && chat(model, with: friend) == nil)
            #expect(model.data.gifts?.count == 1 && model.data.gifts?[0].parked == nil && model.data.gifts?[0].isOpen == true)
            model.data.gifts = nil

            relay.parkAnswer = .parked
            #expect(await model.give(copy, to: friend.fingerprint, note: " Enjoy ") == .sent)
            #expect(model.collection(for: nil).isEmpty, "gone from the collection")
            #expect(model.profile(for: nil).showcase == nil && model.profile(for: nil).nameBadge == nil)
            let record = try #require(model.data.gifts?.first)
            #expect(record.mine && record.parked == true && record.token?.count == 32 && record.peer == friend.fingerprint)
            #expect(relay.parked[Gift.claimID(of: try #require(record.token))]?.serial == copy.serial)
            let message = try #require(chat(model, with: friend)?.messages.last)
            #expect(message.id == record.id && message.isMine && message.gift == GiftCard(item: "snowglobe", serial: 7, note: "Enjoy"))
            // And the gift is on its way to their device, tied to the message.
            let waiting = model.data.contacts.first { $0.fingerprint == friend.fingerprint }?.devices[0].pending ?? []
            #expect(waiting.contains { if case .gift = $0.payload { $0.message == record.id } else { false } })
        }
    }

    @Test func theMessageWaitsAfterTheParkingAndAFriendsGiftWaitsBeforeOpening() async throws {
        try await withModel { model, relay in
            model.trafficShaping = true
            defer { model.trafficShaping = false }
            let friend = person(model)
            let pending = { model.data.contacts.first { $0.fingerprint == friend.fingerprint }?.devices[0].pending ?? [] }
            let isGift = { (p: PendingPayload) in if case .gift = p.payload { true } else { false } }
            #expect(await model.give(try hold(model), to: friend.fingerprint) == .sent)
            let record = try #require(model.data.gifts?.first)
            let due = try #require(record.sendAt)
            let wait = due.timeIntervalSince(record.at)
            #expect(wait >= Gift.sendDelay.lowerBound - 2 && wait <= Gift.sendDelay.upperBound + 2)
            #expect(!pending().contains(where: isGift), "not straight after the parking")
            #expect(chat(model, with: friend)?.messages.last?.gift != nil, "but already shown in the chat")
            await model.settleGifts()
            #expect(!pending().contains(where: isGift) && relay.claims == 0, "not before its time, and not taken back")
            model.data.gifts?[0].sendAt = Date().addingTimeInterval(-1)
            await model.settleGifts()
            #expect(pending().contains(where: isGift) && model.data.gifts?[0].sendAt == nil && model.data.gifts?[0].isOpen == true)

            // Receiving: a friend's gift opens by itself only after a while.
            let token = Data.random(32)
            relay.parked[Gift.claimID(of: token)] = ("snowglobe", 9)
            let id = arrive(model, from: friend, token: token)
            let opens = try #require(model.gift(id)?.claimAt).timeIntervalSinceNow
            #expect(opens > Gift.autoOpenDelay.lowerBound - 5 && opens <= Gift.autoOpenDelay.upperBound)
            await model.settleGifts()
            #expect(relay.claims == 0, "not straight after it arrived")
            #expect(await model.openGift(id), "a tap opens it at once")
            let told = { pending().contains { $0.payload == .giftOpened(id: id) } }
            #expect(!told() && model.gift(id)?.notifyAt != nil, "the sender is told later, not straight after the opening")
            let r = try #require(model.data.gifts?.firstIndex { $0.id == id })
            model.data.gifts?[r].notifyAt = Date().addingTimeInterval(-1)
            await model.settleGifts()
            #expect(told() && model.gift(id)?.notifyAt == nil)
        }
    }

    @Test func inADisappearingChatTheClockStartsWhenTheGiftReallyGoes() async throws {
        try await withModel { model, relay in
            model.trafficShaping = true
            defer { model.trafficShaping = false }
            let friend = person(model)
            #expect(await model.give(try hold(model), to: friend.fingerprint) == .sent)
            let c = try #require(model.data.conversations.firstIndex { $0.kind == .direct && $0.members == [friend.fingerprint] })
            model.data.conversations[c].disappearAfter = 300
            #expect(model.data.conversations[c].messages.last?.expiresAt == nil, "nothing to run out while it waits")
            model.data.gifts?[0].sendAt = Date().addingTimeInterval(-1)
            await model.settleGifts()
            let expires = try #require(model.data.conversations[c].messages.last?.expiresAt)
            #expect(expires.timeIntervalSinceNow > 290 && model.data.gifts?[0].isOpen == true)
        }
    }

    @Test func takingAGiftBackBeforeItsMessageGoesMeansItNeverGoes() async throws {
        try await withModel { model, relay in
            model.trafficShaping = true
            defer { model.trafficShaping = false }
            let copy = try hold(model)
            let friend = person(model)
            #expect(await model.give(copy, to: friend.fingerprint) == .sent)
            let id = try #require(model.data.gifts?.first?.id)
            relay.claimAnswer = .unknown
            #expect(await !model.takeBackGift(id), "the relay couldn't be reached")
            #expect(model.gift(id)?.sendAt == nil && model.gift(id)?.isOpen == true)
            relay.claimAnswer = nil
            await model.settleGifts()
            #expect(model.collection(for: nil).map(\.id) == [copy.id], "tried again soon, not after 25 days")
            let pending = model.data.contacts.first { $0.fingerprint == friend.fingerprint }?.devices[0].pending ?? []
            #expect(!pending.contains { if case .gift = $0.payload { true } else { false } })
        }
    }

    @Test func aParkedGiftWhoseFriendCanNoLongerTakeItIsTakenBackInsteadOfSent() async throws {
        try await withModel { model, relay in
            model.trafficShaping = true
            defer { model.trafficShaping = false }
            let copy = try hold(model)
            let friend = person(model)
            #expect(await model.give(copy, to: friend.fingerprint) == .sent)
            if let i = model.data.contacts.firstIndex(where: { $0.fingerprint == friend.fingerprint }) { model.data.contacts[i].devices[0].readsGifts = nil }
            model.data.gifts?[0].sendAt = Date().addingTimeInterval(-1)
            await model.settleGifts()
            await model.settleGifts()
            #expect(model.collection(for: nil).map(\.id) == [copy.id] && relay.parked.isEmpty)
            let pending = model.data.contacts.first { $0.fingerprint == friend.fingerprint }?.devices[0].pending ?? []
            #expect(!pending.contains { if case .gift = $0.payload { true } else { false } })
        }
    }

    @Test func aGiftCanBeTakenBackUntilItIsOpened() async throws {
        try await withModel { model, relay in
            let copy = try hold(model)
            let friend = person(model)
            #expect(await model.give(copy, to: friend.fingerprint) == .sent)
            let id = try #require(model.data.gifts?.first?.id)
            #expect(await model.takeBackGift(id))
            #expect(model.collection(for: nil).map(\.id) == [copy.id], "back in the collection")
            #expect(model.gift(id)?.isOpen == false && chat(model, with: friend)?.messages.last?.gift?.state == .takenBack)
            #expect(relay.parked.isEmpty)
            // Their app saying "opened" afterwards changes nothing.
            model.giftWasOpened(id, by: friend)
            #expect(chat(model, with: friend)?.messages.last?.gift?.state == .takenBack)
        }
    }

    @Test func theirWordThatTheyOpenedItSettlesTheGift() async throws {
        try await withModel { model, relay in
            let friend = person(model), other = person(model)
            #expect(await model.give(try hold(model), to: friend.fingerprint) == .sent)
            let id = try #require(model.data.gifts?.first?.id)
            model.giftWasOpened(id, by: other)
            #expect(model.gift(id)?.isOpen == true, "only the one it was given to can say so")
            model.giftWasOpened(id, by: friend)
            #expect(model.gift(id)?.isOpen == false && chat(model, with: friend)?.messages.last?.gift?.state == .opened)
            #expect(await !model.takeBackGift(id) && relay.claims == 0, "nothing left to take back")
        }
    }

    @Test func anUnopenedGiftComesBackAfterTwentyFiveDaysAndAnUnconfirmedOneIsLookedInto() async throws {
        try await withModel { model, relay in
            let copy = try hold(model)
            let friend = person(model)
            #expect(await model.give(copy, to: friend.fingerprint) == .sent)
            await model.settleGifts()
            #expect(relay.claims == 0 && model.collection(for: nil).isEmpty, "not yet")
            model.data.gifts?[0].at = Date().addingTimeInterval(-Gift.takeBackAfter - 60)
            await model.settleGifts()
            #expect(model.collection(for: nil).map(\.id) == [copy.id])
            #expect(chat(model, with: friend)?.messages.last?.gift?.state == .takenBack)

            // The relay took a gift but the answer never came: its token brings the copy back, with no message ever sent.
            let second = try hold(model, "snowglobe", 8)
            let token = Data.random(32)
            relay.parked[Gift.claimID(of: token)] = ("snowglobe", 8)
            model.data.gifts?.append(GiftRecord(id: UUID(), peer: friend.fingerprint, persona: nil, mine: true, item: "snowglobe",
                                                serial: 8, token: token, at: Date().addingTimeInterval(-600)))
            await model.settleGifts()
            #expect(model.collection(for: nil).contains { $0.id == second.id } && relay.parked.isEmpty)
            #expect(model.data.gifts?.count == 1, "the unconfirmed one is forgotten")
        }
    }

    // MARK: Receiving

    @Test func aFriendsGiftOpensByItselfAndTheyAreTold() async throws {
        try await withModel { model, relay in
            let friend = person(model)
            let token = Data.random(32)
            relay.parked[Gift.claimID(of: token)] = ("snowglobe", 9)
            let id = arrive(model, from: friend, token: token, note: "Happy birthday")
            let card = try #require(chat(model, with: friend)?.messages.last?.gift)
            #expect(card == GiftCard(item: "snowglobe", serial: 9, note: "Happy birthday"))
            #expect(model.gift(id)?.auto == true && model.collection(for: nil).isEmpty)
            await model.settleGifts()
            #expect(model.collection(for: nil).map(\.id) == ["snowglobe#9"] && model.newCollectibles == 1)
            #expect(chat(model, with: friend)?.messages.last?.gift?.state == .opened && model.gift(id)?.isOpen == false)
            let waiting = model.data.contacts.first { $0.fingerprint == friend.fingerprint }?.devices[0].pending ?? []
            #expect(waiting.contains { $0.payload == .giftOpened(id: id) })
        }
    }

    @Test func aGiftFromSomeoneNotInYourContactsWaitsForATap() async throws {
        try await withModel { model, relay in
            let stranger = person(model, friend: false)
            let token = Data.random(32)
            relay.parked[Gift.claimID(of: token)] = ("snowglobe", 9)
            let id = arrive(model, from: stranger, token: token)
            #expect(chat(model, with: stranger)?.messages.last?.gift?.state == .waiting && model.gift(id)?.auto == nil)
            await model.settleGifts()
            await model.settleGifts()
            #expect(relay.claims == 0 && model.collection(for: nil).isEmpty, "nothing is asked of the relay by itself")
            #expect(await model.openGift(id))
            #expect(model.collection(for: nil).map(\.id) == ["snowglobe#9"])
            #expect(chat(model, with: stranger)?.messages.last?.gift?.state == .opened)
        }
    }

    @Test func aGiftFromSomeoneWithNoChatHereIsNotKept() async throws {
        try await withModel { model, _ in
            let stranger = person(model, friend: false)
            model.data.conversations.removeAll()
            _ = arrive(model, from: stranger)
            #expect(model.data.gifts == nil && model.data.conversations.isEmpty)
        }
    }

    @Test func aRepeatedIdIsIgnored() async throws {
        try await withModel { model, relay in
            let friend = person(model)
            let token = Data.random(32)
            relay.parked[Gift.claimID(of: token)] = ("snowglobe", 9)
            let id = arrive(model, from: friend, token: token)
            _ = arrive(model, from: friend, id: id, serial: 1)
            #expect(model.data.gifts?.count == 1 && chat(model, with: friend)?.messages.count == 1)
            #expect(chat(model, with: friend)?.messages.last?.gift?.serial == 9, "the first stands")
            // Still ignored once it has been opened, and with its message deleted.
            await model.settleGifts()
            if let c = model.data.conversations.firstIndex(where: { $0.members == [friend.fingerprint] }) { model.data.conversations[c].messages.removeAll() }
            _ = arrive(model, from: friend, id: id)
            #expect(model.data.gifts?.count == 1 && chat(model, with: friend)?.messages.isEmpty == true)
            // And an id can't be aimed at a message that's already in the chat.
            model.deliver(WireMessage(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, conversation: nil, kind: .direct,
                                      text: "hello", date: RelayClock.now), from: friend)
            _ = arrive(model, from: friend, id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            #expect(chat(model, with: friend)?.messages.last?.gift == nil && model.data.gifts?.count == 1)
        }
    }

    @Test func aBadGiftIsDropped() async throws {
        try await withModel { model, _ in
            let friend = person(model)
            _ = arrive(model, from: friend, token: .random(31))
            _ = arrive(model, from: friend, token: Data())
            _ = arrive(model, from: friend, item: "nosuchthing")
            _ = arrive(model, from: friend, item: "Snow Globe")
            _ = arrive(model, from: friend, serial: 0)
            _ = arrive(model, from: friend, serial: 501)
            #expect(model.data.gifts == nil && chat(model, with: friend) == nil)
            // With no list at all, nothing can be checked, so nothing is kept.
            model.data.collectibleList = nil
            _ = arrive(model, from: friend)
            #expect(model.data.gifts == nil)
        }
    }

    @Test func oneSenderCanLeaveOnlySoManyUnopenedGifts() async throws {
        try await withModel { model, relay in
            let stranger = person(model, friend: false), friend = person(model)
            for n in 1...(Gift.maxUnopenedPerSender + 5) { _ = arrive(model, from: stranger, serial: UInt32(n)) }
            #expect(model.data.gifts?.count == Gift.maxUnopenedPerSender)
            #expect(chat(model, with: stranger)?.messages.count == Gift.maxUnopenedPerSender)
            // Someone else's still arrive, and opening one makes room for another.
            _ = arrive(model, from: friend)
            #expect(model.data.gifts?.count == Gift.maxUnopenedPerSender + 1)
            relay.claimAnswer = .gone
            let first = try #require(model.data.gifts?.first?.id)
            #expect(await !model.openGift(first))
            #expect(chat(model, with: stranger)?.messages.first?.gift?.state == .gone, "no longer available")
            _ = arrive(model, from: stranger, serial: 400)
            #expect(model.data.gifts?.filter { $0.isOpen && $0.peer == stranger.fingerprint }.count == Gift.maxUnopenedPerSender)
        }
    }

    @Test func aBlockedSendersGiftIsNeverOpened() async throws {
        try await withModel { model, relay in
            let friend = person(model)
            let token = Data.random(32)
            relay.parked[Gift.claimID(of: token)] = ("snowglobe", 9)
            let id = arrive(model, from: friend, token: token)
            model.data.blocked = [friend.fingerprint]
            await model.settleGifts()
            #expect(await !model.openGift(id))
            #expect(relay.claims == 0 && model.collection(for: nil).isEmpty)
            _ = arrive(model, from: friend)
            #expect(model.data.gifts?.count == 1, "and nothing new is taken from them")
        }
    }

    @Test func aCopyTheRelayDidNotSignForYouIsNotShownAsYours() async throws {
        try await withModel { model, relay in
            let friend = person(model)
            let id = arrive(model, from: friend)
            let other = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
            relay.claimAnswer = .taken(try signed("snowglobe", 9, for: other))
            #expect(await !model.openGift(id))
            #expect(model.collection(for: nil).isEmpty && chat(model, with: friend)?.messages.last?.gift?.state == .gone)
            // No answer leaves it waiting, to be tried again.
            let again = arrive(model, from: friend, serial: 10)
            relay.claimAnswer = .unknown
            #expect(await !model.openGift(again))
            #expect(model.gift(again)?.isOpen == true && chat(model, with: friend)?.messages.last?.gift?.state == .waiting)
        }
    }

    @Test func giftsAreSavedWithEverythingElse() throws {
        var data = AppData()
        data.gifts = [GiftRecord(id: UUID(), peer: "f", persona: nil, mine: true, item: "snowglobe", serial: 7, token: .random(32),
                                 at: Date(timeIntervalSince1970: 1_700_000_000), parked: true)]
        var message = Message(sender: "me", text: "Gift: Snow Globe #7")
        message.gift = GiftCard(item: "snowglobe", serial: 7, note: "Hi", state: .opened)
        data.conversations = [Conversation(kind: .direct, title: "", members: ["f"], messages: [message])]
        let opened = try JSONDecoder.pulshade.decode(AppData.self, from: JSONEncoder.pulshade.encode(data))
        #expect(opened.gifts == data.gifts && opened.conversations[0].messages[0].gift == message.gift)
        // Data from before gifts has neither, and opens.
        let before = try JSONDecoder.pulshade.decode(AppData.self, from: JSONEncoder.pulshade.encode(AppData()))
        #expect(before.gifts == nil)
    }
}
