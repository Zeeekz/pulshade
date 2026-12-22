import Testing
import Foundation
import CryptoKit
@testable import Pulshade

/// Groups after time away, and two devices getting out of step: what a phone does before it has read the group, whom it
/// asks, and that it stops asking. Without a relay.
@MainActor
@Suite(.serialized) struct GroupComingBackTests {
    private struct Crew {
        let id: UUID
        let me: GroupMemberKeys
        let others: [GroupMemberKeys]
        let first: GroupEpoch
        let base: GroupSettings
    }

    private func makeModel() async throws -> AppModel {
        let model = testModel("pulshade-coming-back")
        try await model.create(identity: .generate(), profile: Profile(name: "Me"), passcode: "test-passcode")
        // A group secret now, so upkeep doesn't make one and move this account to new keys in the middle of a test.
        if model.data.groupSecret == nil { model.data.groupSecret = .random(32) }
        return model
    }

    /// A group of three in epoch 1: an owner, this device (an admin), and an ordinary member.
    private func crew(_ model: AppModel, tag: Data = .random(GroupSeal.deviceLength)) throws -> Crew {
        let id = UUID()
        let owner = GroupMemberKeys(seed: .random(32), group: id), plain = GroupMemberKeys(seed: .random(32), group: id)
        let me = try #require(model.memberKeys(nil, group: id))
        let first = GroupEpoch.fresh(number: 1)
        let cards = [owner, me, plain].map { MemberCard.make($0, group: id, name: "m", avatar: nil, color: nil).withoutAvatar }
        var settings = GroupSettings(group: id, kind: .group, version: 1, epoch: 1, title: "Crew", owner: owner.publicKey,
                                     admins: [me.publicKey], members: cards, epochCheck: first.check)
        settings.sign(with: owner)
        var convo = Conversation(id: id, kind: .group, title: "Crew", members: [owner.fingerprint, plain.fingerprint])
        convo.owner = owner.fingerprint
        convo.shared = SharedGroup(settings: settings, epochs: [first])
        convo.shared?.myTag = tag
        model.data.conversations.insert(convo, at: 0)
        return Crew(id: id, me: me, others: [owner, plain], first: first, base: settings)
    }

    // MARK: Before the group has been read

    /// An invite nobody answered runs out while this admin's phone is off. Taking it back starts a new epoch, which waits
    /// until the phone has read what the others did meanwhile, and then happens.
    @Test func anInviteThatRanOutIsTakenBackOnlyOnceTheGroupIsRead() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let c = try crew(model)
        let i = try #require(model.index(of: c.id))
        model.data.conversations[i].shared?.invited = ["someone": Date().addingTimeInterval(-AppModel.inviteLife - 60)]
        model.data.conversations[i].shared?.invitedEpoch = ["someone": 1]
        model.groupFetchedAt = [:]
        model.tendGroups()
        #expect(model.conversation(c.id)?.shared?.settings == c.base, "nothing signed on settings that may be days behind")
        #expect(model.conversation(c.id)?.shared?.invited.count == 1, "and the invite is still noted, to be taken back later")
        model.groupFetchedAt["\(c.id)|1"] = Date()
        model.tendGroups()
        #expect(model.conversation(c.id)?.shared?.invited.isEmpty == true)
        #expect(model.conversation(c.id)?.shared?.settings.epoch == 2, "a new key, as before")
    }

    /// An account recovered on a new phone long after the epoch it holds began: whoever invited it is asked for a newer key,
    /// once. With nobody to ask, the chat says what to do, once.
    @Test(arguments: [true, false]) func anAccountBackAfterLongerThanMailIsKeptAsksOnce(_ hasInviter: Bool) async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let c = try crew(model)
        let i = try #require(model.index(of: c.id))
        if hasInviter {
            let them = Identity.generate()
            model.data.contacts.append(Contact(fingerprint: them.fingerprint, name: "Alice", signingKey: them.card.signing,
                                               agreementKey: them.card.agreement, sendID: Mailbox.make().sendID, device: Data([7, 7])))
            model.data.conversations[i].shared?.ownerAccount = them.fingerprint
        }
        model.data.conversations[i].shared?.epochs[0].started = Date().addingTimeInterval(-9 * 86_400)
        let cursors = [(key: c.first.receiveKey, after: UInt64(0), convo: c.id, epoch: 1)]
        model.noteGroupsFetched(cursors, at: Date())
        let asked = model.conversation(c.id)?.shared?.inviterAskedAt
        #expect((asked != nil) == hasInviter)
        model.data.conversations[i].shared?.inviterAskedAt = nil
        for minutes in [1.0, 20, 40] { model.noteGroupsFetched(cursors, at: Date().addingTimeInterval(minutes * 60)) }
        #expect(model.conversation(c.id)?.shared?.inviterAskedAt == nil, "not again while it goes on reading")
        let notes = model.conversation(c.id)?.messages.filter { $0.isSystem && $0.text.hasPrefix("You were away for a while") } ?? []
        #expect(notes.count == (hasInviter ? 0 : 1))
    }

    @Test func aGroupJustJoinedAsksNobody() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let c = try crew(model)
        model.noteGroupsFetched([(key: c.first.receiveKey, after: 0, convo: c.id, epoch: 1)], at: Date())
        #expect(model.conversation(c.id)?.messages.isEmpty == true)
        #expect(model.conversation(c.id)?.shared?.lastFetch != nil)
    }

    // MARK: Two devices out of step

    /// A post held here is from before the place its sender's device hands its chain from (this account was recovered on a
    /// new phone). The device is asked, says the same twice, and is then left alone: it used to be asked again at once,
    /// every time it answered.
    @Test func aDeviceThatWontHandItsChainFromFurtherBackIsNotAskedOverAndOver() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let tag = Data.random(GroupSeal.deviceLength), device = Data.random(GroupSeal.deviceLength)
        let c = try crew(model, tag: tag)
        let i = try #require(model.index(of: c.id))
        let sender = c.others[1]
        var chain = SenderChain.fresh()
        while chain.index < 5 { chain = chain.step().next }
        let blob = try GroupSeal.seal(try Payload.typing(conversation: c.id).wire(framed: false), group: c.id, epoch: c.first, keys: sender,
                                      device: device, chain: &chain)
        model.receiveGroupMail(RelayClient.GroupMail(receiveKey: Data(), seq: 1, blob: blob, deposited: Date()), convo: c.id, epoch: 1)
        #expect(model.conversation(c.id)?.shared?.heldMail?.count == 1)
        model.askDueChains()

        // Their device answers the ask for a session with its chain from message 10 on.
        while chain.index < 10 { chain = chain.step().next }
        let peerID = GroupPeer.id(member: sender.publicKey, device: device)
        let pending = try #require(model.conversation(c.id)?.shared?.peers?[peerID]?.pending)
        let hello = SessionInit(ephemeral: try #require(pending.publicEphemeral), kem: try #require(pending.publicKem))
        var (session, accept) = try GroupHandshake.accept(hello, group: c.id, me: sender, myDevice: device,
                                                          them: try #require(c.base.card(c.me.publicKey)), theirDevice: tag)
        let body = try JSONEncoder.pulshade.encode(GroupDirectBody(keys: [
            GroupChainKey(epoch: 1, sender: sender.publicKey, device: device, index: chain.index, key: chain.key)]))
        model.receiveDirect([GroupDirect(to: c.me.publicKey, device: tag, accept: accept, message: try session.encrypt(body))],
                            from: sender.publicKey, device: device, deposited: Date(), epoch: 1, at: i)
        #expect(model.conversation(c.id)?.shared?.heldMail?.count == 1, "the post stays held: it is from before message 10")
        model.askForHeldChains(at: i)
        model.receiveDirect([GroupDirect(to: c.me.publicKey, device: tag, message: try session.encrypt(body))],
                            from: sender.publicKey, device: device, deposited: Date(), epoch: 1, at: i)

        let chainID = GroupReader.id(epoch: 1, sender: sender.publicKey, device: device)
        let next = try #require(model.conversation(c.id)?.shared?.chainAsked?[chainID])
        #expect(next > Date().addingTimeInterval(3600), "asked again hours on, not at the next pass")
        for _ in 0..<5 { model.askForHeldChains(at: i) }
        #expect(model.conversation(c.id)?.shared?.chainAsked?[chainID] == next)
    }

    /// Both devices asked each other for a session, and this one's ask never arrived. The other's first ask still gives way
    /// (its phone may not have read what waits for it yet); its second, ten minutes on, is answered.
    @Test func anAskThatNeverArrivedDoesntShutTheOtherDeviceOut() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        // This device's key has to sort first, for its ask to be the one that stands.
        let tag = Data.random(GroupSeal.deviceLength), device = Data.random(GroupSeal.deviceLength)
        var found: (Crew, GroupMemberKeys)?
        for _ in 0..<60 where found == nil {
            let c = try crew(model, tag: tag)
            if let them = c.others.first(where: { $0.publicKey.hex > c.me.publicKey.hex }) { found = (c, them) } else { model.data.conversations.removeFirst() }
        }
        let (c, them) = try #require(found)
        let i = try #require(model.index(of: c.id))
        let id = GroupPeer.id(member: them.publicKey, device: device)
        func peer() -> GroupPeer? { model.conversation(c.id)?.shared?.peers?[id] }
        func theyAsk(at time: Date) throws {
            let (_, hello) = try GroupHandshake.start()
            model.receiveDirect([GroupDirect(to: c.me.publicKey, device: tag, hello: hello)], from: them.publicKey, device: device,
                                deposited: time, epoch: 1, at: i)
        }
        let now = Date()
        var (pending, _) = try GroupHandshake.start()
        pending.startedAt = now
        model.data.conversations[i].shared?.peers = [id: GroupPeer(member: them.publicKey, device: device, pending: pending)]
        try theyAsk(at: now.addingTimeInterval(60))
        try theyAsk(at: now.addingTimeInterval(500))
        #expect(peer()?.session == nil && peer()?.pending != nil, "just asked: ours stands")
        try theyAsk(at: now.addingTimeInterval(3_600))
        #expect(peer()?.session == nil && peer()?.pending != nil, "long unanswered, but their first ask since")
        try theyAsk(at: now.addingTimeInterval(4_210))
        #expect(peer()?.session != nil && peer()?.pending == nil, "their second is answered")
    }
}

/// The same, through a real relay (see scripts/test.sh).
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PULSHADE_RELAY_TEST"] == "1"), .serialized)
struct GroupComingBackRelayTests {
    private func makeUser(_ name: String) async throws -> AppModel {
        let model = testModel("pulshade-coming-back-relay")
        try await model.create(identity: .generate(), profile: Profile(name: name), passcode: "test-passcode")
        return model
    }

    private func settle(_ models: AppModel..., rounds: Int = 6) async {
        for _ in 0..<rounds { for m in models { await m.syncOnceFully() } }
    }

    private func until(_ models: [AppModel], seconds: Double = 20, _ done: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end {
            for m in models { await m.syncOnceFully() }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// What is posted again for a member back from away goes no further back than the sender's own chain is kept from, even
    /// where a signed copy is still there with the message: it also reaches members who wiped their phone meanwhile.
    @Test func postsFromBeforeTheChainIsKeptFromAreNotPostedAgain() async throws {
        let alice = try await makeUser("Alice"), bob = try await makeUser("Bob")
        defer { for m in [alice, bob] { m.lock() } }
        _ = try #require(bob.addContact(code: alice.makeInviteCode(), nickname: ""))
        await settle(alice, bob)
        let bobFP = try #require(alice.visibleContacts.first { $0.name == "Bob" }).fingerprint
        alice.send("hi", in: alice.startConversation(kind: .direct, title: "", members: [bobFP]).id)
        await settle(alice, bob)
        if let chat = bob.data.conversations.first(where: { $0.kind == .direct }) { bob.send("hey", in: chat.id) }
        await settle(alice, bob)
        let id = alice.startConversation(kind: .group, title: "Night owls", members: [bobFP]).id
        await until([alice, bob]) { bob.conversation(id)?.shared?.joining == false }

        // Bob is away. Alice says two things, and days go by: her chain is kept only from where it is now.
        bob.ignoresGroupMailForTests = true
        alice.send("older", in: id)
        await until([alice]) { alice.conversation(id)?.shared?.kept?.filter { $0.chat && $0.seen }.count == 1 }
        await settle(bob)
        let a = try #require(alice.index(of: id)), b = try #require(bob.index(of: id))
        #expect(alice.data.conversations[a].messages.first { $0.text == "older" }?.signedPost != nil)
        let chains = alice.data.conversations[a].shared?.chains
        alice.data.conversations[a].shared?.chainStarts = chains
        alice.data.conversations[a].shared?.chainMarks = nil
        alice.send("newer", in: id)
        await until([alice]) { alice.conversation(id)?.shared?.kept?.filter { $0.chat && $0.seen }.count == 2 }
        await settle(bob)
        bob.ignoresGroupMailForTests = false
        bob.data.conversations[b].shared?.lastFetch = Date().addingTimeInterval(-8 * 86_400)

        func texts() -> [String] { bob.conversation(id)?.messages.filter { !$0.isSystem }.map(\.text) ?? [] }
        #expect(texts().isEmpty)
        await until([alice, bob], seconds: 30) { texts().contains("newer") }
        await settle(alice, bob)
        #expect(texts() == ["newer"])
    }
}
