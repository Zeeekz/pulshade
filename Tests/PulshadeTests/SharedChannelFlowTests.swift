import Testing
import Foundation
@testable import Pulshade

/// Channels that share one mailbox, end to end through a real relay (see scripts/test.sh): followers hold the channel's key
/// but are in nobody's list, and the staff keep a hidden roster to rekey from.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PULSHADE_RELAY_TEST"] == "1"), .serialized)
struct SharedChannelFlowTests {
    private func makeUser(_ name: String) async throws -> AppModel {
        let model = testModel("pulshade-channel")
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

    /// Alice knows Bob and Cara and their apps are known to take part; Bob and Cara don't know each other.
    private func trio() async throws -> (AppModel, AppModel, AppModel, String, String) {
        let alice = try await makeUser("Alice"), bob = try await makeUser("Bob"), cara = try await makeUser("Cara")
        _ = try #require(bob.addContact(code: alice.makeInviteCode(), nickname: ""))
        _ = try #require(cara.addContact(code: alice.makeInviteCode(), nickname: ""))
        await settle(alice, bob, cara)
        let bobFP = try #require(alice.visibleContacts.first { $0.name == "Bob" }).fingerprint
        let caraFP = try #require(alice.visibleContacts.first { $0.name == "Cara" }).fingerprint
        for fp in [bobFP, caraFP] {
            let chat = alice.startConversation(kind: .direct, title: "", members: [fp])
            alice.send("hi", in: chat.id)
        }
        await settle(alice, bob, cara)
        for m in [bob, cara] {
            if let chat = m.data.conversations.first(where: { $0.kind == .direct }) { m.send("hey", in: chat.id) }
        }
        await settle(alice, bob, cara)
        return (alice, bob, cara, bobFP, caraFP)
    }

    private func joined(_ id: UUID, _ models: AppModel...) -> Bool {
        models.allSatisfy { $0.conversation(id)?.shared != nil }
    }

    @Test func followersReadOneMailboxAndNeverSeeEachOther() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let channel = alice.startConversation(kind: .channel, title: "Drops", members: [bobFP, caraFP])
        #expect(channel.shared?.settings.kind == .channel && channel.shared?.settings.postPolicy == .admins)
        await until([alice, bob, cara]) { joined(channel.id, bob, cara) && alice.conversation(channel.id)?.shared?.roster?.live.count == 2 }
        #expect(alice.conversation(channel.id)?.shared?.roster?.live.count == 2, "both are in the staff's roster")
        #expect(alice.conversation(channel.id)?.shared?.settings.members.count == 1, "and not in the settings")

        alice.send("first drop", in: channel.id)
        await until([alice, bob, cara]) {
            bob.conversation(channel.id)?.messages.last?.text == "first drop" && cara.conversation(channel.id)?.messages.last?.text == "first drop"
        }
        #expect(bob.conversation(channel.id)?.messages.last?.text == "first drop")
        #expect(cara.conversation(channel.id)?.messages.last?.text == "first drop")

        // Bob holds nothing about Cara: not in the settings he holds, not among his contacts, not in the roster.
        let bobs = try #require(bob.conversation(channel.id))
        #expect(bobs.shared?.settings.members.count == 1 && bobs.shared?.roster == nil)
        #expect(bobs.members.count == 1, "only the owner")
        #expect(!bob.data.contacts.contains { $0.name == "Cara" })
        #expect(!bob.canPost(in: bobs))

        // A follower's attempt to post goes nowhere.
        bob.send("sneaky", in: channel.id)
        await settle(alice, bob, cara)
        #expect(alice.conversation(channel.id)?.messages.contains { $0.text == "sneaky" } == false)
        #expect(cara.conversation(channel.id)?.messages.contains { $0.text == "sneaky" } == false)

        // The roster lives in a mailbox only staff have the key to: a follower has no such key, and so no way to read or
        // even find it, and sees nothing of followers joining.
        #expect(alice.conversation(channel.id)?.shared?.staffEpoch != nil)
        #expect(bob.conversation(channel.id)?.shared?.staffKey == nil && bob.conversation(channel.id)?.shared?.staffEpoch == nil)
        #expect(bob.conversation(channel.id)?.shared?.heldMail?.isEmpty ?? true)

        // The owner sees the followers she invited, by the accounts she knows them as.
        #expect(Set(alice.conversation(channel.id)?.members ?? []) == [bobFP, caraFP])
    }

    /// A follower deleting a channel only removes it from their own device (staff take them out of the roster); the owner
    /// deleting it removes it for the followers.
    /// Someone put into a channel sees what was posted before: the staff member who let them in hands over the newest
    /// posts, photos too, in their place before anything said after, with nothing counted as unread.
    @Test func aNewFollowerSeesEarlierPosts() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let channel = alice.startConversation(kind: .channel, title: "Drops", members: [bobFP])
        await until([alice, bob]) { joined(channel.id, bob) && alice.conversation(channel.id)?.shared?.roster?.live.count == 1 }
        alice.send("first drop", in: channel.id)
        let photo = RelayFlowTests.bigPhoto()
        #expect(photo.count > AppModel.mediaInline)
        alice.send("sunset", image: photo, in: channel.id)
        alice.send("second drop", in: channel.id)
        await until([alice, bob], seconds: 30) { bob.conversation(channel.id)?.messages.last?.text == "second drop" }

        let groupCopy = alice.conversation(channel.id)?.messages.first { $0.text == "sunset" }?.attachment?.id
        #expect(groupCopy != nil)
        #expect(alice.addMembers(channel.id, [caraFP]).isEmpty)
        await until([alice, cara], seconds: 30) {
            let posts = cara.conversation(channel.id)?.messages.filter { !$0.isSystem } ?? []
            return posts.count == 3 && posts.allSatisfy { !AppModel.isPending($0) }
        }
        let posts = try #require(cara.conversation(channel.id)).messages.filter { !$0.isSystem }
        #expect(posts.map(\.text) == ["first drop", "sunset", "second drop"], "all three, in order")
        #expect(cara.imageData(for: posts[1]) == photo, "the photo came too")
        #expect(cara.conversation(channel.id)?.unread == 0, "nothing counted as unread")

        // Each came as Alice signed it in the mailbox, and Cara keeps it that way too.
        #expect(posts.allSatisfy { $0.signedPost != nil })
        #expect(posts[1].signedMedia != nil, "with the signed pointer the photo was checked against")
        // Sending the photo again to Cara left the group's own copy, which Bob reads, where it was.
        #expect(alice.conversation(channel.id)?.messages.first { $0.text == "sunset" }?.attachment?.id == groupCopy)
        #expect(!alice.data.blobWipes.contains { $0.id == groupCopy })

        // Posts on the staff member's word alone, the way older apps handed them over, aren't taken, even dated before.
        let caraOnAlice = try #require(alice.contact(caraFP, in: nil))
        let me = try #require(alice.memberKeys(nil, group: channel.id)).publicKey
        let early = WireMessage(id: UUID(), conversation: channel.id, kind: .channel, text: "planted", image: nil, voice: nil,
                                date: RelayClock.relay(Date().addingTimeInterval(-600)), expiresIn: nil, reply: nil, preview: nil)
        alice.sendForTests(.channelHistory(group: channel.id, posts: [ChannelHistoryPost(author: me, wire: early)]), to: caraOnAlice)
        await settle(alice, cara)
        #expect(cara.conversation(channel.id)?.messages.contains { $0.text == "planted" } == false, "nothing unsigned")

        alice.send("third drop", in: channel.id)
        await until([alice, cara], seconds: 30) { cara.conversation(channel.id)?.messages.last?.text == "third drop" }
        #expect(cara.conversation(channel.id)?.messages.filter { !$0.isSystem }.map(\.text)
                == ["first drop", "sunset", "second drop", "third drop"], "and what comes after, below it")
    }

    @Test func aFollowerDeletingKeepsItForOthersAndTheOwnerDeletingRemovesItForAll() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let channel = alice.startConversation(kind: .channel, title: "Drops", members: [bobFP, caraFP])
        await until([alice, bob, cara]) { joined(channel.id, bob, cara) && alice.conversation(channel.id)?.shared?.roster?.live.count == 2 }
        bob.delete(channel.id)
        await settle(alice, bob, cara)
        #expect(bob.conversation(channel.id) == nil)
        #expect(alice.conversation(channel.id) != nil && cara.conversation(channel.id) != nil, "the channel stays for the others")
        alice.delete(channel.id)
        await until([alice, bob, cara]) { cara.conversation(channel.id) == nil }
        #expect(cara.conversation(channel.id) == nil)
    }

    @Test func aFollowerTakenOutCantReadWhatFollows() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let channel = alice.startConversation(kind: .channel, title: "Drops", members: [bobFP, caraFP])
        await until([alice, bob, cara]) { joined(channel.id, bob, cara) && alice.conversation(channel.id)?.shared?.roster?.live.count == 2 }
        alice.send("before", in: channel.id)
        await until([alice, bob, cara]) { bob.conversation(channel.id)?.messages.count == 1 && cara.conversation(channel.id)?.messages.count == 1 }
        let epochBefore = try #require(alice.conversation(channel.id)?.shared?.settings.epoch)

        alice.removeMember(channel.id, bobFP)
        #expect(alice.conversation(channel.id)?.shared?.settings.epoch == epochBefore + 1, "a new key they don't get")
        #expect(alice.conversation(channel.id)?.shared?.roster?.live.count == 1)
        alice.send("after", in: channel.id)
        await until([alice, bob, cara]) { cara.conversation(channel.id)?.messages.last?.text == "after" }
        await settle(alice, bob, cara)
        #expect(cara.conversation(channel.id)?.messages.last?.text == "after", "the others carry on")
        #expect(cara.conversation(channel.id)?.shared?.settings.epoch == epochBefore + 1)
        #expect(bob.conversation(channel.id)?.messages.filter { !$0.isSystem }.map(\.text) == ["before"], "and he reads nothing more")
        #expect(bob.conversation(channel.id)?.shared?.epochs.map(\.number) == [epochBefore], "the new key never reached him")
    }

    @Test func aFollowerAlreadyInTheChannelCantBeAddedAgain() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let channel = alice.startConversation(kind: .channel, title: "Drops", members: [bobFP])
        await until([alice, bob]) { joined(channel.id, bob) && alice.conversation(channel.id)?.shared?.roster?.live.count == 1 }
        let c = try #require(alice.conversation(channel.id))
        #expect(c.shared?.invited[bobFP] == nil, "his invite is used up once he's in")
        #expect(alice.contactsIn(c).contains(bobFP), "so the Add followers list must still count him as here")
        #expect(!alice.contactsIn(c).contains(caraFP))
        alice.addMembers(channel.id, [bobFP])
        await settle(alice, bob)
        #expect(alice.conversation(channel.id)?.shared?.roster?.live.count == 1, "adding him again changes nothing")
        #expect(alice.conversation(channel.id)?.shared?.invited[bobFP] == nil)
    }

    @Test func aFollowerMadeAdminPostsAndTheStaffShareOneRoster() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let channel = alice.startConversation(kind: .channel, title: "Drops", members: [bobFP])
        await until([alice, bob]) { joined(channel.id, bob) && alice.conversation(channel.id)?.shared?.roster?.live.count == 1 }

        alice.setAdmin(channel.id, bobFP, true)
        await until([alice, bob, cara]) { bob.conversation(channel.id).map(bob.canPost(in:)) == true }
        #expect(bob.conversation(channel.id).map(bob.canPost(in:)) == true, "he answered with a card and is staff now")
        #expect(alice.conversation(channel.id)?.shared?.roster?.live.isEmpty == true, "and is no longer a follower")

        // Cara follows later; both staff end up with her in their roster, and she isn't in the settings.
        alice.addMembers(channel.id, [caraFP])
        await until([alice, bob, cara]) {
            bob.conversation(channel.id)?.shared?.roster?.live.count == 1 && joined(channel.id, cara)
        }
        let key = try #require(bob.conversation(channel.id)?.shared?.roster?.live.first?.signingKey)
        #expect(alice.conversation(channel.id)?.shared?.roster?.live.first?.signingKey == key)
        bob.send("admin post", in: channel.id)
        await until([alice, bob, cara]) { cara.conversation(channel.id)?.messages.last?.text == "admin post" }
        #expect(cara.conversation(channel.id)?.messages.last?.text == "admin post")
        #expect(cara.conversation(channel.id)?.shared?.settings.members.count == 2, "only the two staff are named")

        // Bob, who never met Cara as a contact, can still take her out: the new key goes to the rest of the roster.
        let epoch = try #require(bob.conversation(channel.id)?.shared?.settings.epoch)
        bob.removeFollower(key, in: channel.id)
        #expect(bob.conversation(channel.id)?.shared?.settings.epoch == epoch + 1)
        await until([alice, bob, cara]) { alice.conversation(channel.id)?.shared?.settings.epoch == epoch + 1 }
        #expect(alice.conversation(channel.id)?.shared?.settings.epoch == epoch + 1)
        bob.send("after", in: channel.id)
        await settle(alice, bob, cara)
        #expect(alice.conversation(channel.id)?.messages.last?.text == "after")
        #expect(cara.conversation(channel.id)?.messages.last?.text == "admin post")
    }

    @Test func anAdminLetGoLosesTheRosterMailbox() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let channel = alice.startConversation(kind: .channel, title: "Drops", members: [bobFP])
        await until([alice, bob]) { joined(channel.id, bob) && alice.conversation(channel.id)?.shared?.roster?.live.count == 1 }
        alice.setAdmin(channel.id, bobFP, true)
        await until([alice, bob]) { bob.conversation(channel.id)?.shared?.staffKey != nil && bob.conversation(channel.id).map(bob.canPost(in:)) == true }
        let before = try #require(alice.conversation(channel.id)?.shared?.staffKey)
        #expect(bob.conversation(channel.id)?.shared?.staffKey == before, "the owner gave him the key with the ask")

        // Once he's staff, Alice's list shows him by his card for the channel.
        let bobAsStaff = try #require(alice.conversation(channel.id)?.admins.first)
        alice.setAdmin(channel.id, bobAsStaff, false)
        let after = try #require(alice.conversation(channel.id)?.shared?.staffKey)
        #expect(after != before, "a new key, so the old one opens nothing")
        alice.addMembers(channel.id, [caraFP])
        await until([alice, bob, cara]) { joined(channel.id, cara) && alice.conversation(channel.id)?.shared?.roster?.live.count == 1 }
        await settle(alice, bob, cara)
        #expect(bob.conversation(channel.id)?.shared?.roster?.live.isEmpty ?? true, "he never hears of the follower who came after")
    }

    /// A roster the staff mailbox won't take (full for the day: rosters of a big channel are megabytes each) holds up
    /// nothing else: the channel's posts still go. Only the newest roster waits, however many changes came meanwhile.
    @Test func aRosterTheStaffMailboxRefusesDoesntHoldUpPosts() async throws {
        let (alice, bob, _, bobFP, _) = try await trio()
        defer { for m in [alice, bob] { m.lock() } }
        let channel = alice.startConversation(kind: .channel, title: "Drops", members: [bobFP])
        await until([alice, bob]) {
            joined(channel.id, bob) && alice.conversation(channel.id)?.shared?.roster?.live.count == 1
                && alice.conversation(channel.id)?.shared?.outbox.isEmpty == true
        }
        let staff = try #require(alice.conversation(channel.id)?.shared?.staffEpoch)
        // Someone fills the staff mailbox for today.
        let relay = RelayClient(base: try #require(URL(string: AppData.defaultRelay)), lane: "staff-filler")
        // Big envelopes, then smaller ones into what is left, until not even a small one fits.
        var full = false
        for size in [2 * 1024 * 1024, 128 * 1024, 4 * 1024, 64] {
            full = false
            for _ in 0..<40 where !full {
                do { try await relay.depositGroup(Data.random(size), to: staff.sendID, days: 1, wake: false) } catch is RelayMailboxFull { full = true }
            }
        }
        #expect(full)
        // Two changes to the roster: one post waits, the newest.
        let i = try #require(alice.data.conversations.firstIndex { $0.id == channel.id })
        alice.publishRoster(at: i)
        let older = try #require(alice.data.conversations[i].shared?.outbox.last { $0.roster == true })
        alice.publishRoster(at: i)
        let waiting = (alice.data.conversations[i].shared?.outbox ?? []).filter { $0.roster == true }
        #expect(waiting.count == 1 && waiting.first?.id != older.id, "only the newest roster waits")
        // A post queued after it still goes.
        alice.send("still goes", in: channel.id)
        await until([alice, bob]) { bob.conversation(channel.id)?.messages.last?.text == "still goes" }
        #expect(bob.conversation(channel.id)?.messages.last?.text == "still goes")
        #expect(alice.conversation(channel.id)?.shared?.outbox.contains { $0.roster == true } == true, "the roster waits for its mailbox")
        #expect(alice.groupBoxFull[staff.sendID] != nil, "and isn't tried again at every beat")
    }
}
