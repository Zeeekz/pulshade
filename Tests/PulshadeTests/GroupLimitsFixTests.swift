import Testing
import Foundation
import CryptoKit
@testable import Pulshade

/// Fixes to the known limits of groups that share one mailbox (build 24), without a relay.
@MainActor
@Suite(.serialized) struct GroupLimitsFixTests {
    private func makeModel() async throws -> AppModel {
        let model = testModel("pulshade-group-limits")
        try await model.create(identity: .generate(), profile: Profile(name: "Me"), passcode: "test-passcode")
        return model
    }

    private func friend(_ model: AppModel, name: String = "Them") -> Contact {
        let them = Identity.generate()
        let contact = Contact(fingerprint: them.fingerprint, name: name, signingKey: them.card.signing,
                              agreementKey: them.card.agreement, sendID: Mailbox.make().sendID, device: Data([7, 7]))
        model.data.contacts.append(contact)
        return contact
    }

    /// A new group from someone, signed by their group key, as their invite brings it.
    private func invite(kind: ConversationKind = .group, group: UUID = UUID(), version: Int = 1) -> GroupInvite {
        let owner = GroupMemberKeys(seed: .random(32), group: group)
        let epoch = GroupEpoch.fresh(number: 1)
        var settings = GroupSettings(group: group, kind: kind, version: version, epoch: 1, title: "Crew", owner: owner.publicKey,
                                     members: [MemberCard.make(owner, group: group, name: "Them", avatar: nil, color: nil)],
                                     epochCheck: epoch.check)
        settings.sign(with: owner)
        return GroupInvite(settings: settings, epoch: epoch)
    }

    /// One friend puts you in three groups a day without asking; the fourth and fifth wait for a yes. The same invite again
    /// for a group you're already in isn't counted, another friend has three of their own, and a day later it's three again.
    @Test func aFriendPutsYouInThreeGroupsADayAndTheRestWait() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let alice = friend(model, name: "Alice"), bob = friend(model, name: "Bob")
        let first = invite()
        model.acceptGroupInvite(first, from: alice)
        model.acceptGroupInvite(first, from: alice)
        model.acceptGroupInvite(first, from: alice)
        #expect(model.conversation(first.settings.group)?.shared != nil, "in at once")
        let more = [invite(), invite(kind: .group)]
        for each in more { model.acceptGroupInvite(each, from: alice) }
        #expect(more.allSatisfy { model.conversation($0.settings.group)?.shared != nil }, "the same group again didn't use any up")
        let fourth = invite(), fifth = invite()
        model.acceptGroupInvite(fourth, from: alice)
        model.acceptGroupInvite(fifth, from: alice)
        #expect(model.conversation(fourth.settings.group) == nil && model.conversation(fifth.settings.group) == nil, "not joined")
        #expect(Set(model.data.groupOffers.map(\.invite.settings.group)) == [fourth.settings.group, fifth.settings.group], "they wait for a yes")
        // Another friend has their own three.
        let fromBob = invite()
        model.acceptGroupInvite(fromBob, from: bob)
        #expect(model.conversation(fromBob.settings.group)?.shared != nil)
        // Saying yes to a waiting one is the user's choice, not counted.
        let offer = try #require(model.data.groupOffers.first { $0.invite.settings.group == fourth.settings.group })
        model.acceptGroupInvite(offer.invite, from: alice, consented: true)
        #expect(model.conversation(fourth.settings.group)?.shared != nil)
        // What's kept is only the last day, in the account's encrypted data.
        let key = "main|\(alice.fingerprint)"
        #expect(model.data.autoJoins[key]?.count == 3)
        model.data.autoJoins[key] = (model.data.autoJoins[key] ?? []).map { $0.addingTimeInterval(-86_401) }
        let nextDay = invite()
        model.acceptGroupInvite(nextDay, from: alice)
        #expect(model.conversation(nextDay.settings.group)?.shared != nil, "a day later it's three again")
        #expect(model.data.autoJoins[key]?.count == 1, "older ones went")
    }

    /// The cap is three, counted under the identity the friend is a friend of and their account.
    @Test func theCapIsThreeAndKeyedByIdentityAndFriend() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let alice = friend(model, name: "Alice")
        for _ in 0..<AppModel.autoJoinsPerDay { model.acceptGroupInvite(invite(), from: alice) }
        let waiting = invite()
        model.acceptGroupInvite(waiting, from: alice)
        #expect(model.conversation(waiting.settings.group) == nil)
        #expect(AppModel.autoJoinsPerDay == 3)
        #expect(model.data.autoJoins.keys.allSatisfy { $0.hasPrefix("main|") })
    }

    // MARK: A group this device is in, with other members' keys to post as

    private struct Crew {
        let id: UUID
        let owner: GroupMemberKeys
        let admin: GroupMemberKeys
        let plain: GroupMemberKeys
        let me: GroupMemberKeys
        let first: GroupEpoch
        let base: GroupSettings
    }

    /// A group of four: an owner, an admin listed first, this device (an admin listed second, or an ordinary member) and an
    /// ordinary member, in epoch 1.
    private func crew(_ model: AppModel, meAdmin: Bool = true) throws -> Crew {
        // A group secret now, so upkeep doesn't make one and move this account to new keys in the middle of a test.
        if model.data.groupSecret == nil { model.data.groupSecret = .random(32) }
        let id = UUID()
        let owner = GroupMemberKeys(seed: .random(32), group: id), admin = GroupMemberKeys(seed: .random(32), group: id)
        let plain = GroupMemberKeys(seed: .random(32), group: id)
        let me = try #require(model.memberKeys(nil, group: id))
        let first = GroupEpoch.fresh(number: 1)
        let cards = [owner, admin, me, plain].map { MemberCard.make($0, group: id, name: "m", avatar: nil, color: nil).withoutAvatar }
        var settings = GroupSettings(group: id, kind: .group, version: 1, epoch: 1, title: "Crew", owner: owner.publicKey,
                                     admins: meAdmin ? [admin.publicKey, me.publicKey] : [admin.publicKey],
                                     members: cards, epochCheck: first.check)
        settings.sign(with: owner)
        var convo = Conversation(id: id, kind: .group, title: "Crew", members: [])
        convo.shared = SharedGroup(settings: settings, epochs: [first])
        model.data.conversations.insert(convo, at: 0)
        return Crew(id: id, owner: owner, admin: admin, plain: plain, me: me, first: first, base: settings)
    }

    /// Envelope numbers only go up, as the relay's do (one at or below a mailbox's cursor isn't read).
    private static var lastSeq: UInt64 = 0
    private var seq: UInt64 {
        Self.lastSeq += 1
        return Self.lastSeq
    }

    /// `payload` posted by `who` into `epoch`'s mailbox without a chain, as settings, new keys and leaving are, and read here.
    private func deliverDirect(_ payload: Payload, by who: GroupMemberKeys, in epoch: GroupEpoch, to model: AppModel, group: UUID) throws {
        let plain = try payload.wire(framed: false)
        let blob = try GroupSeal.sealDirect(plain, group: group, epoch: epoch, keys: who, device: .random(GroupSeal.deviceLength))
        model.receiveGroupMail(RelayClient.GroupMail(receiveKey: Data(), seq: seq, blob: blob, deposited: Date()), convo: group, epoch: epoch.number)
    }

    /// A new epoch from `signer`, made from `base`: its key sealed to everyone, then the settings naming it.
    private func newEpoch(from base: GroupSettings, by signer: GroupMemberKeys, in epoch: GroupEpoch, to model: AppModel,
                          change: (inout GroupSettings) -> Void = { _ in }) throws -> (GroupEpoch, GroupSettings) {
        let next = GroupEpoch.fresh(number: base.epoch + 1)
        var settings = base
        change(&settings)
        settings.epoch = next.number
        settings.epochCheck = next.check
        settings.version = base.version + 1
        settings.sign(with: signer)
        try deliverDirect(.groupRekey(GroupRekey.make(next, group: base.group, for: base.members)), by: signer, in: epoch, to: model, group: base.group)
        try deliverDirect(.groupSettings(settings), by: signer, in: epoch, to: model, group: base.group)
        return (next, settings)
    }

    private func say(_ text: String, in id: UUID, model: AppModel) -> UUID {
        let mid = UUID()
        if let i = model.data.conversations.firstIndex(where: { $0.id == id }) {
            model.data.conversations[i].messages.append(Message(id: mid, sender: "me", text: text, date: Date()))
        }
        _ = model.postIfShared(.message(WireMessage(id: mid, conversation: id, kind: .group, text: text, date: Date())), in: id, message: mid)
        return mid
    }

    /// What this device has waiting to go into a mailbox, opened with its own chain there: the messages' ids.
    private func outgoingMessages(_ model: AppModel, _ c: Crew, to epoch: GroupEpoch) throws -> [UUID] {
        let shared = try #require(model.conversation(c.id)?.shared)
        let start = try #require(shared.chainStarts?[String(epoch.number)])
        return shared.outbox.filter { $0.sendID == epoch.sendID }.compactMap { post in
            guard let outer = try? GroupSeal.outer(post.blob, group: c.id, epoch: epoch), !outer.isDirect, outer.index >= start.index else { return nil }
            var chain = start
            while chain.index < outer.index { chain = chain.step().next }
            guard let plain = GroupSeal.inner(outer, messageKey: chain.step().messageKey),
                  case let .message(wire)? = try? Payload.fromWire(plain) else { return nil }
            return wire.id
        }
    }

    // MARK: Competing key changes

    /// Two admins start a new epoch at the same moment; this device took the junior admin's first and posted in it. When
    /// the owner's change wins, what it said in the losing epoch goes again in the winning one (same message ids, so
    /// anyone who did read it keeps one copy), and nothing said waits to go into the mailbox nobody reads any more.
    @Test func postsInAnEpochThatLostGoAgainInTheOneThatWon() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let c = try crew(model, meAdmin: false)
        let (losing, _) = try newEpoch(from: c.base, by: c.admin, in: c.first, to: model) { $0.title = "By admin" }
        #expect(model.conversation(c.id)?.shared?.current?.key == losing.key)
        let lost1 = say("one", in: c.id, model: model), lost2 = say("two", in: c.id, model: model)
        // A housekeeping post in the same epoch doesn't go again.
        _ = model.postIfShared(.groupChainWanted(group: c.id, wants: []), in: c.id)
        #expect(try outgoingMessages(model, c, to: losing) == [lost1, lost2])
        let (winning, won) = try newEpoch(from: c.base, by: c.owner, in: c.first, to: model) { $0.title = "By owner" }
        let shared = try #require(model.conversation(c.id)?.shared)
        #expect(shared.settings == won && shared.current?.key == winning.key, "the owner's change won")
        #expect(try outgoingMessages(model, c, to: winning) == [lost1, lost2], "posted again where everyone reads, in order")
        #expect(!shared.outbox.contains { $0.sendID == losing.sendID && $0.catchUp == true }, "nothing said waits for the dead mailbox")
    }

    /// When the winning change lists someone the losing one didn't (a newcomer), what was said isn't posted to them: the
    /// chat says so instead, to send again by hand. A message deleted here meanwhile isn't posted again either.
    @Test func lostPostsDontGoToSomeoneTheyWerentWrittenFor() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let c = try crew(model, meAdmin: false)
        let (losing, _) = try newEpoch(from: c.base, by: c.admin, in: c.first, to: model) { $0.title = "By admin" }
        let said = say("before they came", in: c.id, model: model)
        let gone = say("deleted since", in: c.id, model: model)
        let i = try #require(model.data.conversations.firstIndex { $0.id == c.id })
        model.data.conversations[i].messages.removeAll { $0.id == gone }
        #expect(try outgoingMessages(model, c, to: losing) == [said, gone])
        let newcomer = GroupMemberKeys(seed: .random(32), group: c.id)
        let (winning, won) = try newEpoch(from: c.base, by: c.owner, in: c.first, to: model) {
            $0.members.append(MemberCard.make(newcomer, group: c.id, name: "new", avatar: nil, color: nil).withoutAvatar)
        }
        let shared = try #require(model.conversation(c.id)?.shared)
        #expect(shared.settings == won && shared.current?.key == winning.key)
        let sent = shared.chainStarts?[String(winning.number)] == nil ? [] : try outgoingMessages(model, c, to: winning)
        #expect(sent.isEmpty, "nothing said before goes to the newcomer")
        #expect(model.data.conversations[i].messages.last?.text.hasPrefix("A message you sent as the group changed") == true)
    }

    /// The same for posts already in the mailbox and kept until read back: they come out of what's kept and go again.
    @Test func keptPostsFromALosingEpochGoAgain() throws {
        let group = UUID()
        let me = GroupMemberKeys(seed: .random(32), group: group)
        let lost = GroupEpoch.fresh(number: 2), other = GroupEpoch.fresh(number: 2)
        var shared = SharedGroup(settings: GroupSettings(group: group, kind: .group, version: 2, epoch: 2, title: "T", owner: me.publicKey,
                                                         members: [MemberCard.make(me, group: group, name: "", avatar: nil, color: nil).withoutAvatar],
                                                         epochCheck: lost.check), epochs: [lost])
        let start = SenderChain.fresh()
        shared.chainStarts = ["2": start]
        var chain = start
        let device = Data.random(GroupSeal.deviceLength)
        func sealed(_ p: Payload) throws -> Data {
            try GroupSeal.seal(try p.wire(framed: false), group: group, epoch: lost, keys: me, device: device, chain: &chain)
        }
        let said = UUID()
        let message = try sealed(.message(WireMessage(id: said, conversation: group, kind: .group, text: "kept", date: Date())))
        let reaction = try sealed(.reaction(message: said, emoji: "x"))
        let ask = try sealed(.groupChainWanted(group: group, wants: []))
        shared.kept = [KeptPost(epoch: 2, index: 0, sendID: lost.sendID, days: lost.days, blob: message, about: said, chat: true),
                       KeptPost(epoch: 2, index: 1, sendID: lost.sendID, days: lost.days, blob: reaction, about: nil, chat: true),
                       KeptPost(epoch: 2, index: 2, sendID: lost.sendID, days: lost.days, blob: ask, about: nil, chat: false),
                       // The same number under the other key (the one that won): not this epoch's.
                       KeptPost(epoch: 2, index: 0, sendID: other.sendID, days: other.days, blob: message, about: said, chat: true)]
        let back = AppModel.takeLostPosts(from: lost, group: group, in: &shared)
        #expect(back.count == 2)
        if case let .message(wire)? = back.first?.payload { #expect(wire.id == said && back.first?.message == said) } else { Issue.record("the message first") }
        if case .reaction? = back.last?.payload { #expect(back.last?.message == nil) } else { Issue.record("then the reaction") }
        #expect(shared.kept?.count == 2, "the housekeeping one and the other key's stay")
        // Nothing comes back from an epoch whose chain start this device doesn't hold (it never posted there).
        var none = shared
        none.chainStarts = nil
        #expect(AppModel.takeLostPosts(from: lost, group: group, in: &none).isEmpty)
    }

    // MARK: Three days of a device's own chain

    /// The start this device keeps of its own chain moves on to where it was three days ago, so a taken phone opens none of
    /// what it posted before then.
    @Test func aDevicesOwnChainStartMovesOnAfterThreeDays() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let c = try crew(model)
        for n in 0..<5 { _ = say("post \(n)", in: c.id, model: model) }
        let i = try #require(model.data.conversations.firstIndex { $0.id == c.id })
        let before = try #require(model.data.conversations[i].shared)
        let start = try #require(before.chainStarts?["1"])
        let now = try #require(before.chains["1"])
        #expect(start.index == 0 && now.index == 5)
        #expect(before.chainMarks?["1"]?.count == 1, "one mark an hour, not one a post")
        #expect(SharedGroup.ownChainKeptFor == 3 * 86_400)
        // Posts 0 and 1 are four days old, 2 and 3 just over three, 4 an hour.
        let clock = Date()
        model.data.conversations[i].shared?.chainMarks = ["1": [ChainMark(index: 0, at: clock.addingTimeInterval(-4 * 86_400)),
                                                               ChainMark(index: 2, at: clock.addingTimeInterval(-3 * 86_400 - 60)),
                                                               ChainMark(index: 4, at: clock.addingTimeInterval(-3_600))]]
        model.trimChainStarts(at: i, now: clock)
        var expected = start
        while expected.index < 2 { expected = expected.step().next }
        let moved = try #require(model.data.conversations[i].shared)
        #expect(moved.chainStarts?["1"] == expected, "from the newest position at least three days old")
        #expect(moved.chainMarks?["1"] == [ChainMark(index: 2, at: clock.addingTimeInterval(-3 * 86_400 - 60)),
                                           ChainMark(index: 4, at: clock.addingTimeInterval(-3_600))])
        // Nothing posted since in the last three days and an hour: kept from where the chain is now.
        model.trimChainStarts(at: i, now: clock.addingTimeInterval(3 * 86_400))
        #expect(model.data.conversations[i].shared?.chainStarts?["1"] == now)
        // Never back.
        model.trimChainStarts(at: i, now: clock.addingTimeInterval(4 * 86_400))
        #expect(model.data.conversations[i].shared?.chainStarts?["1"] == now)
    }

    /// The last mark used isn't let go too soon: posts made in the hour after it stop opening an hour later, not three days
    /// after a mark made afresh.
    @Test func theLastPostsOfAnEpochStopOpeningAboutThreeDaysOn() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let c = try crew(model)
        for n in 0..<3 { _ = say("post \(n)", in: c.id, model: model) }
        let i = try #require(model.data.conversations.firstIndex { $0.id == c.id })
        let now = try #require(model.data.conversations[i].shared?.chains["1"])
        let clock = Date()
        model.data.conversations[i].shared?.chainMarks = ["1": [ChainMark(index: 0, at: clock)]]
        model.trimChainStarts(at: i, now: clock.addingTimeInterval(3 * 86_400 + 1_800))
        #expect(model.data.conversations[i].shared?.chainStarts?["1"]?.index == 0, "inside the hour after the mark")
        model.trimChainStarts(at: i, now: clock.addingTimeInterval(3 * 86_400 + 2_000))
        model.trimChainStarts(at: i, now: clock.addingTimeInterval(3 * 86_400 + ChainMark.every + 1))
        #expect(model.data.conversations[i].shared?.chainStarts?["1"] == now, "all gone three days and an hour on")
    }

    @Test func postsWaitingForAChainAreHeldNoLongerThanTheSenderKeepsIt() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let c = try crew(model)
        let i = try #require(model.data.conversations.firstIndex { $0.id == c.id })
        // The sender's app is from build 24 on: it keeps its chain starts three days, and says it reads signed history.
        var sender = friend(model, name: "Plain")
        sender.fingerprint = Identity.fingerprint(of: c.plain.publicKey)
        sender.devices[0].readsSignedHistory = true
        model.data.contacts[model.data.contacts.count - 1] = sender
        let old = Date().addingTimeInterval(-HeldGroupMail.chainWait - 60)
        model.data.conversations[i].shared?.heldMail = [
            HeldGroupMail(epoch: 1, seq: 1, blob: Data([1]), at: old, from: c.plain.publicKey, device: Data([1]), chain: true),
            HeldGroupMail(epoch: 1, seq: 2, blob: Data([2]), at: old, from: c.plain.publicKey, device: Data([1]), chain: nil),
            HeldGroupMail(epoch: 1, seq: 3, blob: Data([3]), at: Date(), from: c.plain.publicKey, device: Data([1]), chain: true)]
        model.tendSharedGroups()
        let held = model.data.conversations[i].shared?.heldMail ?? []
        #expect(held.map(\.seq).sorted() == [2, 3], "the chain one past three days went, the one waiting for settings stays")
        #expect(HeldGroupMail.chainWait <= SharedGroup.ownChainKeptFor && HeldGroupMail.settingsWait == 8 * 86_400)
        #expect(model.data.conversations[i].messages.contains { $0.text.hasPrefix("Some posts couldn't be opened") })
    }

    /// A sender on 1.0.6 or older (or one this device knows nothing of) keeps its chain starts about ten days, so a post
    /// waiting for its chain is held eight days, as before build 24, not three.
    @Test func postsFromAnOlderAppWaitEightDaysForTheirChain() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let c = try crew(model)
        let i = try #require(model.data.conversations.firstIndex { $0.id == c.id })
        var sender = friend(model, name: "Plain")
        sender.fingerprint = Identity.fingerprint(of: c.plain.publicKey)
        sender.devices[0].readsSignedHistory = nil
        model.data.contacts[model.data.contacts.count - 1] = sender
        let stranger = GroupMemberKeys(seed: .random(32), group: c.id)
        let fourDays = Date().addingTimeInterval(-4 * 86_400)
        let nineDays = Date().addingTimeInterval(-HeldGroupMail.settingsWait - 60)
        model.data.conversations[i].shared?.heldMail = [
            HeldGroupMail(epoch: 1, seq: 1, blob: Data([1]), at: fourDays, from: c.plain.publicKey, device: Data([1]), chain: true),
            HeldGroupMail(epoch: 1, seq: 2, blob: Data([2]), at: fourDays, from: stranger.publicKey, device: Data([2]), chain: true),
            HeldGroupMail(epoch: 1, seq: 3, blob: Data([3]), at: nineDays, from: c.plain.publicKey, device: Data([1]), chain: true)]
        model.tendSharedGroups()
        let held = model.data.conversations[i].shared?.heldMail ?? []
        #expect(held.map(\.seq).sorted() == [1, 2], "four days on, posts from an older app or an unknown sender still wait; past eight they go")
        // Once the sender's device says it is from build 24 on, three days is all it waits.
        model.data.contacts[model.data.contacts.count - 1].devices[0].readsSignedHistory = true
        model.tendSharedGroups()
        #expect((model.data.conversations[i].shared?.heldMail ?? []).map(\.seq) == [2])
    }

    // MARK: Leaving while the owner is away

    /// An ordinary member posts that they're leaving while the owner's phone is off: an admin's device takes them out
    /// once its turn comes, with a new epoch, in settings the version before accepts (an admin may take out an ordinary
    /// member). An admin saying so is left for the owner.
    @Test func anAdminsDeviceTakesOutSomeoneWhoLeftWhenTheOwnerIsAway() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let c = try crew(model)
        try deliverDirect(.left(conversation: c.id), by: c.plain, in: c.first, to: model, group: c.id)
        try deliverDirect(.left(conversation: c.id), by: c.admin, in: c.first, to: model, group: c.id)
        let i = try #require(model.data.conversations.firstIndex { $0.id == c.id })
        let noted = try #require(model.conversation(c.id)?.shared)
        #expect(noted.leaving?.keys.sorted() == [c.plain.publicKey.hex], "only the ordinary member is noted")
        #expect(noted.settings == c.base, "nothing at once: the owner's phone may still do it")
        model.tendSharedGroups()
        #expect(model.conversation(c.id)?.shared?.settings == c.base, "not before this admin's turn")
        // This device is the second admin listed: its turn comes after two steps. (It acts only once it has read the
        // group to the end, which this test's device, with no relay, says it has.)
        model.data.conversations[i].shared?.leaving = [c.plain.publicKey.hex: Date().addingTimeInterval(-2 * AppModel.leaveStepIn - 1)]
        model.groupFetchedAt["\(c.id)|\(c.base.epoch)"] = Date()
        model.tendSharedGroups()
        let after = try #require(model.conversation(c.id)?.shared)
        #expect(!after.settings.isMember(c.plain.publicKey) && after.settings.signer == c.me.publicKey)
        #expect(after.settings.epoch == c.base.epoch + 1, "with a new epoch they don't get")
        #expect(c.base.accepts(after.settings), "the change an admin may make")
        #expect(after.leaving == nil)
        // Someone else's post saying the admin left changes nothing either: only the member's own key says it.
        #expect(after.settings.isAdmin(c.admin.publicKey))
    }

    /// A leave read from an older epoch's mailbox (posted again by the relay, or by a member who kept it) isn't acted on
    /// by an admin's device, and a version that adds someone back forgets an earlier leave of theirs.
    @Test func anOldLeaveIsNotActedOnByAnAdminsDevice() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let c = try crew(model)
        let (_, rotated) = try newEpoch(from: c.base, by: c.owner, in: c.first, to: model)
        #expect(model.conversation(c.id)?.shared?.settings == rotated)
        try deliverDirect(.left(conversation: c.id), by: c.plain, in: c.first, to: model, group: c.id)
        #expect(model.conversation(c.id)?.shared?.leaving == nil, "from the epoch before: not noted")
        // Noted, then taken out by the owner and added back: the old leave goes.
        let i = try #require(model.data.conversations.firstIndex { $0.id == c.id })
        model.data.conversations[i].shared?.leaving = [c.plain.publicKey.hex: Date().addingTimeInterval(-86_400)]
        let current = try #require(model.conversation(c.id)?.shared?.current)
        let (out, without) = try newEpoch(from: rotated, by: c.owner, in: current, to: model) {
            $0.members.removeAll { $0.signingKey == c.plain.publicKey }
        }
        var back = without
        back.members.append(MemberCard.make(c.plain, group: c.id, name: "m", avatar: nil, color: nil).withoutAvatar)
        back.version += 1
        back.sign(with: c.owner)
        try deliverDirect(.groupSettings(back), by: c.owner, in: out, to: model, group: c.id)
        let after = try #require(model.conversation(c.id)?.shared)
        #expect(after.settings == back && after.leaving == nil)
        model.tendSharedGroups()
        #expect(model.conversation(c.id)?.shared?.settings.isMember(c.plain.publicKey) == true, "not taken out again")
    }

    @Test func anOrdinaryMembersDeviceDoesNothingWhenSomeoneLeaves() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let c = try crew(model, meAdmin: false)
        try deliverDirect(.left(conversation: c.id), by: c.plain, in: c.first, to: model, group: c.id)
        #expect(model.conversation(c.id)?.shared?.leaving == nil)
        model.tendSharedGroups()
        #expect(model.conversation(c.id)?.shared?.settings == c.base)
    }
}
