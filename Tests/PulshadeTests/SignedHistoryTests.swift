import Testing
import Foundation
import CryptoKit
@testable import Pulshade

/// A newcomer's earlier posts carry each post as its author signed it in the mailbox (`SignedGroupPost`), so whoever hands
/// them over can leave posts out but not change them or make one up; and only admins turn the hand-over off.
struct SignedHistoryTests {
    let group = UUID()
    let dev = Data.random(16)

    private func keys() -> GroupMemberKeys { GroupMemberKeys(seed: .random(32), group: group) }

    private func signedPost(_ payload: Payload, by keys: GroupMemberKeys, epoch: GroupEpoch = .fresh(number: 1),
                            chain: inout SenderChain) throws -> (blob: Data, post: SignedGroupPost) {
        try GroupSeal.sealSigned(try payload.wire(framed: false), group: group, epoch: epoch, keys: keys, device: dev, chain: &chain)
    }

    private func message(_ text: String) -> WireMessage {
        WireMessage(id: UUID(), conversation: group, kind: .group, text: text, image: nil, voice: nil,
                    date: Date(), expiresIn: nil, reply: nil, preview: nil)
    }

    @Test func aPostKeptAsSignedOpensForAnyoneWithTheGroupAndNothingElse() throws {
        let bob = keys()
        let epoch = GroupEpoch.fresh(number: 3)
        var chain = SenderChain.fresh()
        let wire = message("before you came")
        let (blob, post) = try signedPost(.message(wire), by: bob, epoch: epoch, chain: &chain)
        // The same post as read from the mailbox.
        let outer = try GroupSeal.outer(blob, group: group, epoch: epoch)
        let read = try #require(GroupSeal.signedPost(outer, epoch: epoch.number, messageKey: post.messageKey))
        #expect(read == post)
        let plain = try #require(GroupSeal.open(read, group: group))
        guard case let .message(opened) = try Payload.fromWire(plain) else { Issue.record("not a message"); return }
        #expect(opened.id == wire.id && opened.text == wire.text && opened.conversation == group)
        // Another group, or another epoch number, doesn't check.
        #expect(GroupSeal.open(read, group: UUID()) == nil)
        var otherEpoch = read
        otherEpoch.epoch = 4
        #expect(GroupSeal.open(otherEpoch, group: group) == nil)
        // The key handed over is the one post's: the next post on the chain doesn't open with it.
        let (_, next) = try signedPost(.message(message("later")), by: bob, epoch: epoch, chain: &chain)
        var mixed = next
        mixed.messageKey = post.messageKey
        #expect(GroupSeal.open(mixed, group: group) == nil)
    }

    @Test func whoeverHandsItOnCanNotChangeOrMakeUpAPost() throws {
        let alice = keys(), bob = keys()
        var bobs = SenderChain.fresh(), alices = SenderChain.fresh()
        let real = try signedPost(.message(message("I said this")), by: bob, chain: &bobs).post

        // Other words sealed under the same post key: the signature covers the sealed post.
        var reworded = real
        reworded.inner = try ChaChaPoly.seal(try Payload.message(message("I never said this")).wire(framed: false),
                                             using: SymmetricKey(data: real.messageKey)).combined
        #expect(GroupSeal.open(reworded, group: group) == nil)

        // Alice's own post with Bob's key on it.
        var claimed = try signedPost(.message(message("Bob says hi")), by: alice, chain: &alices).post
        claimed.sender = bob.publicKey
        #expect(GroupSeal.open(claimed, group: group) == nil)

        // Another post key that opens nothing (a key of her own making for the same sealed post).
        var rekeyed = real
        rekeyed.messageKey = .random(32)
        #expect(GroupSeal.open(rekeyed, group: group) == nil)

        // Anything odd in shape, or too big to be kept, isn't looked at.
        var long = real
        long.inner = Data(count: SignedGroupPost.maxInner + 1)
        #expect(GroupSeal.open(long, group: group) == nil)
        var direct = real
        direct.index = GroupSeal.directIndex
        #expect(GroupSeal.open(direct, group: group) == nil)
    }

    @Test func mediaIsBoundByTheAuthorsSignedPointer() throws {
        let bob = keys()
        var chain = SenderChain.fresh()
        let photo = Data.random(4_000)
        let wire = message("sunset")
        let attachment = Attachment(id: String(repeating: "a", count: 32), key: .random(32), size: photo.count, kind: .photo,
                                    sha256: Data(SHA256.hash(data: photo)), secret: .random(32), expires: Date().addingTimeInterval(3600))
        _ = try signedPost(.message(wire), by: bob, chain: &chain)
        let pointer = try signedPost(.clipBlob(id: wire.id, clip: attachment), by: bob, chain: &chain).post
        let opened = try #require(GroupSeal.open(pointer, group: group))
        guard case let .clipBlob(id, a) = try Payload.fromWire(opened) else { Issue.record("not a pointer"); return }
        #expect(id == wire.id && a.sha256 == Data(SHA256.hash(data: photo)))
        // A pointer someone changed to name other media doesn't check.
        var swapped = pointer
        var other = attachment
        other.sha256 = Data(SHA256.hash(data: Data.random(4_000)))
        swapped.inner = try ChaChaPoly.seal(try Payload.clipBlob(id: wire.id, clip: other).wire(framed: false),
                                            using: SymmetricKey(data: pointer.messageKey)).combined
        #expect(GroupSeal.open(swapped, group: group) == nil)
    }

    @Test func onlyAdminsTurnEarlierMessagesOff() {
        let owner = keys(), admin = keys(), member = keys(), mod = keys()
        var base = GroupSettings(group: group, kind: .group, version: 1, epoch: 1, title: "Crew", owner: owner.publicKey,
                                 admins: [admin.publicKey], mods: [mod.publicKey],
                                 members: [owner, admin, member, mod].map { MemberCard.make($0, group: group, name: "m", avatar: nil, color: nil) },
                                 epochCheck: GroupEpoch.fresh(number: 1).check)
        base.sign(with: owner)
        #expect(base.showsHistory, "on unless an admin turns it off")
        let signedBefore = base.signable()
        func off(by signer: GroupMemberKeys) -> GroupSettings {
            var next = base
            next.history = false
            next.version = 2
            next.sign(with: signer)
            return next
        }
        #expect(base.accepts(off(by: owner)))
        #expect(base.accepts(off(by: admin)))
        #expect(!base.accepts(off(by: member)))
        #expect(!base.accepts(off(by: mod)))
        #expect(!off(by: owner).showsHistory)
        // Settings that leave it on sign the same bytes as before the field existed.
        #expect(!String(decoding: signedBefore, as: UTF8.self).contains("history"))
    }

    /// Settings may name the version they were made from. A version that does is the next step only from that one; one
    /// that doesn't is judged as before, and its signed bytes are what they were before the field existed. Nothing
    /// writes the field yet: a version made here never carries it, even when the one it was made from does.
    @Test func aVersionThatNamesTheOneBeforeItIsTakenOnlyFromThatOne() {
        let owner = keys(), admin = keys(), member = keys(), mod = keys()
        var base = GroupSettings(group: group, kind: .group, version: 1, epoch: 1, title: "Crew", owner: owner.publicKey,
                                 admins: [admin.publicKey], mods: [mod.publicKey],
                                 members: [owner, admin, member, mod].map { MemberCard.make($0, group: group, name: "m", avatar: nil, color: nil) },
                                 epochCheck: GroupEpoch.fresh(number: 1).check)
        base.sign(with: owner)
        #expect(!String(decoding: base.signable(), as: UTF8.self).contains("previous"))
        var other = base
        other.title = "Other crew"
        other.sign(with: owner)

        func renamed(from made: GroupSettings?, by signer: GroupMemberKeys) -> GroupSettings {
            var next = base
            next.title = "Crew two"
            next.version = 2
            next.previous = made?.tieBreak
            next.sign(with: signer)
            return next
        }
        // Until the day every app in use knows the field, a version that carries it is refused, as older apps refuse it.
        let before = GroupSettings.tieTakenFrom.addingTimeInterval(-1), after = GroupSettings.tieTakenFrom
        #expect(base.accepts(renamed(from: nil, by: admin), now: before), "as before")
        #expect(!base.accepts(renamed(from: base, by: admin), now: before))
        #expect(!base.accepts(renamed(from: base, by: owner), now: before))
        #expect(base.accepts(renamed(from: nil, by: admin), now: after), "as before")
        #expect(base.accepts(renamed(from: base, by: admin), now: after))
        #expect(base.accepts(renamed(from: base, by: owner), now: after))
        #expect(!base.accepts(renamed(from: other, by: admin), now: after), "made from a version this device doesn't hold")
        #expect(!base.accepts(renamed(from: other, by: owner), now: after))
        // Signed again, the version before is still the same version.
        var again = base
        again.sign(with: owner)
        #expect(again.accepts(renamed(from: base, by: admin), now: after))
        // The tie is signed: changed or dropped on the way, the signature no longer fits.
        var cut = renamed(from: base, by: admin)
        cut.previous = nil
        #expect(!cut.signatureIsValid && !base.accepts(cut, now: after))
        var bent = renamed(from: base, by: admin)
        bent.previous = other.tieBreak
        #expect(!bent.signatureIsValid)
        var short = base
        short.version = 2
        short.previous = Data(count: 8)
        short.sign(with: owner)
        #expect(!base.accepts(short, now: after), "not a hash")

        // The other changes are judged with the tie set aside: a mod's removal, a member's own card.
        var removal = base
        removal.members.removeAll { $0.signingKey == member.publicKey }
        removal.epoch = 2
        removal.epochCheck = GroupEpoch.fresh(number: 2).check
        removal.version = 2
        removal.previous = base.tieBreak
        removal.sign(with: mod)
        #expect(base.accepts(removal, now: after) && !base.accepts(removal, now: before))
        var card = base
        card.members[2] = MemberCard.make(member, group: group, name: "new name", avatar: nil, color: nil)
        card.version = 2
        card.previous = base.tieBreak
        card.sign(with: member)
        #expect(base.accepts(card, now: after) && !base.accepts(card, now: before))

        // The owner's jump past versions someone missed names a version they don't hold, and is still where the group is.
        var jump = renamed(from: other, by: owner)
        jump.version = 5
        jump.sign(with: owner)
        #expect(base.acceptsJump(jump, now: after) && !base.acceptsJump(jump, now: before))

        // A version made from one that carries a tie doesn't take that tie along.
        let held = renamed(from: base, by: admin)
        var next = held
        next.title = "Crew three"
        next.sign(after: held, with: owner)
        #expect(next.version == 3 && next.previous == nil && held.accepts(next, now: before) && held.accepts(next, now: after))
    }

    /// A join request dealt with is remembered for as long as it could still be taken, however many others are dealt
    /// with meanwhile, and forgotten after; the ones an older build kept by count are carried over.
    @Test func handledJoinRequestsAreRememberedForARequestsWholeLife() {
        var shared = SharedGroup(settings: GroupSettings(group: group, kind: .group, version: 1, epoch: 1, title: "G", owner: Data.random(32), members: []),
                                 epochs: [.fresh(number: 1)])
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let old = Data.random(16), first = Data.random(16)
        shared.handledJoins = [old]
        shared.noteHandled(first, now: start)
        #expect(shared.handledJoins == nil && shared.hasHandled(old) && shared.hasHandled(first))
        // More than the old limit of a thousand, over the next days.
        for n in 0..<1_500 { shared.noteHandled(Data.random(16), now: start.addingTimeInterval(Double(n) * 200)) }
        #expect(shared.hasHandled(first) && shared.hasHandled(old), "still inside a request's life")
        #expect(shared.handledJoinsTimed?.count == 1_502)
        shared.noteHandled(first, now: start.addingTimeInterval(86_400))
        #expect(shared.handledJoinsTimed?.count == 1_502, "once each")
        // Just before a request sealed then (even dated a little ahead) could no longer be taken: still known. After: gone.
        let life = HeldJoin.maxAge + HeldJoin.clockSkew
        shared.noteHandled(Data.random(16), now: start.addingTimeInterval(life - 60))
        #expect(shared.hasHandled(first))
        let late = Data.random(16)
        shared.noteHandled(late, now: start.addingTimeInterval(life + 2 * 3600))
        #expect(!shared.hasHandled(first) && !shared.hasHandled(old) && shared.hasHandled(late))
        // Never more than the ceiling, the newest kept.
        for _ in 0..<60 { shared.noteHandled(Data.random(16), now: start.addingTimeInterval(life + 2 * 3600), ceiling: 50) }
        #expect(shared.handledJoinsTimed?.count == 50 && SharedGroup.handledCeiling >= 5_040 * 2, "room for links at full rate")
        // Requests turned away go first when the list is full: thousands of them can't push out one that was let in.
        var flooded = SharedGroup(settings: shared.settings, epochs: [.fresh(number: 1)])
        let letIn = Data.random(16)
        flooded.noteHandled(letIn, now: start, ceiling: 50)
        for _ in 0..<500 { flooded.noteHandled(Data.random(16), turnedAway: true, now: start, ceiling: 50) }
        #expect(flooded.hasHandled(letIn) && flooded.handledJoinsTimed?.count == 50)
        // A phone whose clock is set far ahead for a while forgets nothing the relay's clock says could still come back.
        var jumped = SharedGroup(settings: shared.settings, epochs: [.fresh(number: 1)])
        jumped.noteHandled(letIn, now: start, ahead: start)
        jumped.noteHandled(Data.random(16), now: start.addingTimeInterval(30 * 86_400), ahead: start.addingTimeInterval(3600))
        #expect(jumped.hasHandled(letIn))
        // A relay whose clock runs ahead takes requests dated by it, so the note lasts that much longer too.
        var fast = SharedGroup(settings: shared.settings, epochs: [.fresh(number: 1)])
        let early = Data.random(16)
        fast.noteHandled(early, now: start, ahead: start.addingTimeInterval(3 * 86_400))
        fast.noteHandled(Data.random(16), now: start.addingTimeInterval(life + 2 * 86_400))
        #expect(fast.hasHandled(early))
        fast.noteHandled(Data.random(16), now: start.addingTimeInterval(life + 3 * 86_400 + 2 * 3600))
        #expect(!fast.hasHandled(early))
        // Something that isn't a request's hash is not kept.
        shared.noteHandled(Data.random(8), now: start)
        #expect(!shared.hasHandled(Data.random(8)))
        // It survives being saved and read back.
        let back = try? JSONDecoder().decode(SharedGroup.self, from: (try? JSONEncoder().encode(shared)) ?? Data())
        #expect(back?.handledJoinsTimed == shared.handledJoinsTimed)
    }
}
