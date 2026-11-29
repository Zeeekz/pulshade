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
}
