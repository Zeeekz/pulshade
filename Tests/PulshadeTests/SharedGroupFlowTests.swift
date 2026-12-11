import Testing
import Foundation
import CryptoKit
@testable import Pulshade

/// Groups that share one mailbox, end to end through a real relay (see scripts/test.sh): making one, joining,
/// talking, and a removal that starts a new epoch.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PULSHADE_RELAY_TEST"] == "1"), .serialized)
struct SharedGroupFlowTests {
    private func makeUser(_ name: String) async throws -> AppModel {
        let model = testModel("pulshade-shared")
        try await model.create(identity: .generate(), profile: Profile(name: name), passcode: "test-passcode")
        return model
    }

    private func settle(_ models: AppModel..., rounds: Int = 6) async {
        for _ in 0..<rounds { for m in models { await m.syncOnceFully() } }
    }

    private func until(_ models: [AppModel], seconds: Double = 15, _ done: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end {
            for m in models { await m.syncOnceFully() }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Alice knows Bob and Cara; they don't know each other.
    private func trio() async throws -> (AppModel, AppModel, AppModel, String, String) {
        let alice = try await makeUser("Alice"), bob = try await makeUser("Bob"), cara = try await makeUser("Cara")
        // The next in line answers an ask for missed settings in seconds, not minutes, when the first is off.
        for m in [alice, bob, cara] { m.settingsAnswerStepIn = 2 }
        _ = try #require(bob.addContact(code: alice.makeInviteCode(), nickname: ""))
        _ = try #require(cara.addContact(code: alice.makeInviteCode(), nickname: ""))
        await settle(alice, bob, cara)
        // A fixed few syncs were sometimes too few with the whole suite running: until Alice has both.
        await until([alice, bob, cara]) {
            alice.visibleContacts.contains { $0.name == "Bob" } && alice.visibleContacts.contains { $0.name == "Cara" }
        }
        // Everyone has heard from everyone's app (and so knows it takes part) once a message has gone each way.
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

    @Test func aSharedGroupIsMadeJoinedAndTalkedIn() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        #expect(alice.membersNeedingUpdate([bobFP, caraFP], persona: nil, kind: .group).isEmpty)

        let group = alice.startConversation(kind: .group, title: "Night owls", members: [bobFP, caraFP])
        #expect(group.shared != nil, "everyone's app can, so it shares one mailbox")
        await until([alice, bob, cara]) {
            alice.conversation(group.id)?.members.count == 2
                && bob.conversation(group.id)?.members.count == 2 && cara.conversation(group.id)?.members.count == 2
                && bob.conversation(group.id)?.shared?.joining == false && cara.conversation(group.id)?.shared?.joining == false
        }
        let bobGroup = try #require(bob.conversation(group.id))
        #expect(bobGroup.title == "Night owls" && bobGroup.members.count == 2 && bobGroup.owner != "me")
        // Bob and Cara never became contacts of each other with anywhere to write: only names.
        let caraForBob = try #require(bob.data.contacts.first { $0.name == "Cara" })
        #expect(caraForBob.hidden && caraForBob.devices.isEmpty)
        #expect(caraForBob.signingKey != cara.identity?.signingKey.publicKey.rawRepresentation, "a key made for this group alone")

        bob.send("hi all", in: group.id)
        await until([alice, bob, cara]) { cara.conversation(group.id)?.messages.contains { $0.text == "hi all" } == true }
        #expect(cara.conversation(group.id)?.messages.filter { !$0.isSystem }.map(\.text) == ["hi all"])
        #expect(bob.conversation(group.id)?.messages.first { !$0.isSystem }?.status == .sent)
        cara.send("hey bob", in: group.id)
        await until([alice, bob, cara]) { bob.conversation(group.id)?.messages.filter { !$0.isSystem }.count == 2 && alice.conversation(group.id)?.messages.filter { !$0.isSystem }.count == 2 }
        #expect(bob.conversation(group.id)?.messages.filter { !$0.isSystem }.map(\.text) == ["hi all", "hey bob"])
        #expect(alice.conversation(group.id)?.messages.filter { !$0.isSystem }.map(\.text) == ["hi all", "hey bob"])
        // Who said it shows by name.
        let fromCara = try #require(bob.conversation(group.id)?.messages.last)
        #expect(bob.displayName(fromCara.sender) == "Cara")

        // Reactions and unsends go through the mailbox too.
        let first = try #require(cara.conversation(group.id)?.messages.first { !$0.isSystem })
        cara.react("🔥", to: first.id, in: group.id)
        await until([alice, bob, cara]) { bob.conversation(group.id)?.messages.first { !$0.isSystem }?.reactions.values.contains("🔥") == true }
        #expect(bob.conversation(group.id)?.messages.first { !$0.isSystem }?.reactions.values.contains("🔥") == true)
        let mine = try #require(cara.conversation(group.id)?.messages.last)
        cara.unsend(mine.id, in: group.id)
        await until([alice, bob, cara]) { alice.conversation(group.id)?.messages.count == 1 }
        #expect(alice.conversation(group.id)?.messages.filter { !$0.isSystem }.map(\.text) == ["hi all"])

        // Details changed by the owner reach everyone; a plain member can't change them.
        alice.updateDetails(group.id, title: "Early birds", about: "", avatar: nil)
        await until([alice, bob, cara]) { bob.conversation(group.id)?.title == "Early birds" }
        #expect(cara.conversation(group.id)?.title == "Early birds")
        bob.updateDetails(group.id, title: "Mine now", about: "", avatar: nil)
        await settle(alice, bob, cara)
        #expect(alice.conversation(group.id)?.title == "Early birds")
    }

    /// The phone makes a group with the laptop and a friend who don't know each other. The friend joins at once and
    /// chats with the phone; the laptop's app is closed and catches up later. The laptop and the friend must still read
    /// each other, whichever order things happen in.
    @Test(arguments: [false, true])
    func aMemberWhoJoinsLateStillReadsAndIsRead(_ laptopWritesFirst: Bool) async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let group = alice.startConversation(kind: .group, title: "Late", members: [bobFP, caraFP])
        #expect(group.shared != nil)
        // Only the phone and the friend are open.
        await until([alice, cara]) { cara.conversation(group.id)?.shared?.joining == false }
        alice.send("phone 1", in: group.id)
        cara.send("friend 1", in: group.id)
        await until([alice, cara]) { alice.conversation(group.id)?.messages.contains { $0.text == "friend 1" } == true }
        // The laptop opens Pulshade.
        await until([alice, bob, cara]) {
            bob.conversation(group.id)?.shared?.joining == false
                && cara.conversation(group.id)?.members.count == 2 && alice.conversation(group.id)?.members.count == 2
        }
        #expect(bob.conversation(group.id)?.shared?.joining == false, "the laptop got in")
        if laptopWritesFirst {
            bob.send("laptop 1", in: group.id)
            await until([alice, bob, cara]) { cara.conversation(group.id)?.messages.contains { $0.text == "laptop 1" } == true }
            cara.send("friend 2", in: group.id)
        } else {
            cara.send("friend 2", in: group.id)
            await until([alice, bob, cara]) { bob.conversation(group.id)?.messages.contains { $0.text == "friend 2" } == true }
            bob.send("laptop 1", in: group.id)
        }
        await until([alice, bob, cara]) {
            cara.conversation(group.id)?.messages.contains { $0.text == "laptop 1" } == true
                && bob.conversation(group.id)?.messages.contains { $0.text == "friend 2" } == true
                && alice.conversation(group.id)?.messages.contains { $0.text == "laptop 1" } == true
        }
        let epochs = [alice, bob, cara].map { $0.conversation(group.id)?.shared?.current?.number ?? -1 }
        #expect(cara.conversation(group.id)?.messages.contains { $0.text == "laptop 1" } == true, "the friend reads the laptop (epochs \(epochs))")
        #expect(bob.conversation(group.id)?.messages.contains { $0.text == "friend 2" } == true, "the laptop reads the friend (epochs \(epochs))")
        #expect(alice.conversation(group.id)?.messages.contains { $0.text == "laptop 1" } == true)
    }

    /// An epoch's key opens everything said in it, so an admin's phone starts a new one, with everyone still in, once the
    /// current one is long (or old) and something was said; a quiet group keeps its epoch. A member who was taken out
    /// afterwards reads nothing in the new ones.
    @Test func anEpochRotatesByCountAndAgeAndATakenOutMemberStaysOut() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let savedChats = AppModel.epochMaxChats, savedRetry = AppModel.rotationRetry
        defer { AppModel.epochMaxChats = savedChats; AppModel.rotationRetry = savedRetry }
        let group = alice.startConversation(kind: .group, title: "Rotate", members: [bobFP, caraFP])
        await until([alice, bob, cara]) { cara.conversation(group.id)?.shared?.joining == false && bob.conversation(group.id)?.shared?.joining == false }
        let first = try #require(alice.conversation(group.id)?.shared?.current?.number)

        // Quiet: nothing said, so even an old epoch is left alone.
        let ai = try #require(alice.data.conversations.firstIndex { $0.id == group.id })
        func setStarted(_ date: Date) {
            var shared = alice.data.conversations[ai].shared!
            shared.epochs[shared.epochs.count - 1].started = date
            alice.data.conversations[ai].shared = shared
        }
        setStarted(Date().addingTimeInterval(-30 * 86_400))
        alice.data.conversations[ai].shared?.chatInEpoch = false
        alice.tendGroups()
        #expect(alice.conversation(group.id)?.shared?.current?.number == first)

        // Said enough: a new epoch by count.
        AppModel.epochMaxChats = 3
        AppModel.rotationRetry = 0
        for text in ["one", "two", "three"] { bob.send(text, in: group.id) }
        await until([alice, bob, cara]) { alice.conversation(group.id)?.messages.contains { $0.text == "three" } == true
            && cara.conversation(group.id)?.messages.contains { $0.text == "three" } == true }
        setStarted(Date())
        alice.tendGroups()
        await until([alice, bob, cara]) { [alice, bob, cara].allSatisfy { $0.conversation(group.id)?.shared?.current?.number == first + 1 } }
        for m in [alice, bob, cara] { #expect(m.conversation(group.id)?.shared?.current?.number == first + 1) }
        #expect(alice.conversation(group.id)?.shared?.chatsInEpoch == nil, "The count starts again")

        // Everyone reads in the new epoch, and mail still on its way from the old one opens too.
        cara.send("after", in: group.id)
        await until([alice, bob, cara]) { bob.conversation(group.id)?.messages.contains { $0.text == "after" } == true }
        #expect(bob.conversation(group.id)?.messages.contains { $0.text == "after" } == true)

        // Cara is taken out: a newer epoch, which she doesn't get.
        AppModel.epochMaxChats = 1_000
        let removed = try #require(alice.conversation(group.id)?.members.first { alice.displayName($0) == "Cara" })
        alice.removeGroupMember(removed, at: ai)
        await until([alice, bob]) { bob.conversation(group.id)?.shared?.current?.number == first + 2 }
        bob.send("secret after removal", in: group.id)
        await until([alice, bob, cara], seconds: 6) { cara.conversation(group.id)?.messages.contains { $0.text == "secret after removal" } == true }
        #expect(cara.conversation(group.id)?.messages.contains { $0.text == "secret after removal" } != true)
        #expect(alice.conversation(group.id)?.messages.contains { $0.text == "secret after removal" } == true)
        // Cara's device, told she's out, keeps none of the group's keys.
        await until([alice, bob, cara], seconds: 6) { cara.conversation(group.id)?.shared?.gone == true }
        #expect(cara.conversation(group.id)?.shared?.gone == true)
        #expect(cara.conversation(group.id)?.shared?.epochs.isEmpty == true)
        #expect(cara.conversation(group.id)?.shared?.chains.isEmpty == true)

        // A week after the next epoch began, an old epoch's key (and this device's chain in it) is erased, not kept.
        let bi = try #require(bob.data.conversations.firstIndex { $0.id == group.id })
        var shared = try #require(bob.data.conversations[bi].shared)
        #expect(shared.epochs.contains { $0.number == first })
        for k in shared.epochs.indices.dropLast() { shared.epochs[k].started = Date().addingTimeInterval(-40 * 86_400) }
        shared.epochs[shared.epochs.count - 1].started = Date().addingTimeInterval(-20 * 86_400)
        bob.data.conversations[bi].shared = shared
        bob.tendGroups()
        let kept = try #require(bob.conversation(group.id)?.shared)
        #expect(kept.epochs.map(\.number) == [first + 2], "only the current epoch's key is left")
        #expect(!kept.chains.keys.contains(String(first)), "and no chain in an erased one")
    }

    /// A member's phone never got a new epoch's key (it was away, or the hand-out went astray). It asks again on its own
    /// and an admin's phone sends it; nobody has to add anyone again.
    @Test func aMemberWhoMissedAKeyGetsItBackOnTheirOwn() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let group = alice.startConversation(kind: .group, title: "Keys", members: [bobFP, caraFP])
        await until([alice, bob, cara]) { cara.conversation(group.id)?.shared?.joining == false && bob.conversation(group.id)?.shared?.joining == false }
        bob.send("chat", in: group.id)
        await until([alice, bob, cara]) { cara.conversation(group.id)?.messages.contains { $0.text == "chat" } == true }
        let before = try #require(cara.conversation(group.id)?.shared?.current?.number)

        // A new epoch starts (as when someone is added after a chat); Cara reads the settings but loses the key.
        alice.startNewEpoch(group.id)
        await until([alice, bob]) { bob.conversation(group.id)?.shared?.current?.number == before + 1 }
        let ci = try #require(cara.data.conversations.firstIndex { $0.id == group.id })
        await until([cara]) { cara.data.conversations[ci].shared?.candidates.contains { $0.number == before + 1 } == true
            || cara.data.conversations[ci].shared?.current?.number == before + 1 }
        // Undo what the key did on Cara's phone: back to the old epoch, the new settings waiting for a key.
        var held = try #require(cara.data.conversations[ci].shared)
        if let newer = held.current, newer.number == before + 1 {
            let settings = held.settings
            held.epochs.removeAll { $0.number == before + 1 }
            held.candidates.removeAll()
            held.settings = try #require(held.previous)
            held.pendingSettings = settings
            held.missedKey = true
            cara.data.conversations[ci].shared = held
        } else {
            held.candidates.removeAll()
            cara.data.conversations[ci].shared = held
        }
        #expect(cara.conversation(group.id)?.shared?.current?.number == before)

        bob.send("in the new epoch", in: group.id)
        // Cara's phone asks, Alice's phone answers.
        cara.tendGroups()
        await until([alice, bob, cara], seconds: 25) {
            cara.conversation(group.id)?.messages.contains { $0.text == "in the new epoch" } == true
        }
        #expect(cara.conversation(group.id)?.shared?.current?.number == before + 1, "Cara has the new key")
        #expect(cara.conversation(group.id)?.messages.contains { $0.text == "in the new epoch" } == true)
    }

    /// Two people who only share a group become friends from it: one taps the other's name and asks, the other accepts,
    /// and each then has the other as a friend, with nobody else in the group able to read the invite.
    @Test func groupMembersBecomeFriendsFromTheGroup() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let group = alice.startConversation(kind: .group, title: "Meet", members: [bobFP, caraFP])
        await until([alice, bob, cara]) {
            bob.conversation(group.id)?.members.count == 2 && cara.conversation(group.id)?.members.count == 2
                && bob.conversation(group.id)?.shared?.joining == false && cara.conversation(group.id)?.shared?.joining == false
        }
        let bobGroup = try #require(bob.conversation(group.id))
        let caraInBob = try #require(bobGroup.members.first { bob.displayName($0) == "Cara" })
        #expect(bob.friendState(of: caraInBob, in: bobGroup) == .canAsk)
        bob.addFriend(caraInBob, in: group.id, note: "hi from the group")
        #expect(bob.friendState(of: caraInBob, in: bobGroup) == .asked)
        await until([alice, bob, cara]) { cara.groupFriendInvites.count == 1 }
        let invite = try #require(cara.groupFriendInvites.first)
        #expect(invite.name == "Bob" && invite.note == "hi from the group" && invite.groupTitle == "Meet")
        #expect(alice.groupFriendInvites.isEmpty, "only Cara could open it")

        cara.acceptFriendInvite(invite.id)
        let bobAccount = try #require(bob.me(nil)?.fingerprint)
        let caraAccount = try #require(cara.me(nil)?.fingerprint)
        await until([alice, bob, cara]) {
            bob.data.contacts.contains { $0.fingerprint == caraAccount && !$0.hidden }
                && cara.data.contacts.contains { $0.fingerprint == bobAccount && !$0.hidden && !$0.awaitingAcceptance }
        }
        #expect(bob.data.contacts.contains { $0.fingerprint == caraAccount && !$0.hidden }, "Bob has Cara as a friend")
        #expect(cara.data.contacts.contains { $0.fingerprint == bobAccount && !$0.hidden }, "Cara has Bob as a friend")
        #expect(cara.groupFriendInvites.isEmpty)
    }

    /// Adding someone shows at once, to everyone, as in other apps: before their app has answered, the group says who was
    /// added and the admin sees them as invited; the invite asks to wake their phone; and they're in once it runs.
    @Test func addingSomeoneShowsAtOnceAndWakesTheirPhone() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let group = alice.startConversation(kind: .group, title: "Now", members: [bobFP])
        await until([alice, bob]) { bob.conversation(group.id)?.shared?.joining == false && alice.conversation(group.id)?.members.count == 1 }
        alice.addMembers(group.id, [caraFP])
        let aliceGroup = try #require(alice.conversation(group.id))
        #expect(alice.contactsInvited(to: aliceGroup) == [caraFP], "shown as invited straight away")
        #expect(aliceGroup.messages.contains { $0.isSystem && $0.text == "You added Cara" })
        #expect(alice.data.outbox.contains { $0.wakes == true }, "the invite asks the relay to wake her phone")
        // Bob hears about it before Cara's app has done anything.
        await until([alice, bob]) { bob.conversation(group.id)?.messages.contains { $0.isSystem && $0.text == "Alice added Cara" } == true }
        #expect(bob.conversation(group.id)?.messages.contains { $0.isSystem && $0.text == "Alice added Cara" } == true)
        // Cara's app runs: she's in, and no longer listed as invited.
        await until([alice, bob, cara]) { cara.conversation(group.id)?.shared?.joining == false && alice.conversation(group.id)?.members.count == 2 }
        #expect(cara.conversation(group.id)?.shared?.joining == false)
        #expect(alice.conversation(group.id).map { alice.contactsInvited(to: $0) }?.isEmpty == true)
    }

    /// A new group is always the new format. Someone whose app can't take part is refused with their name, and nothing is kept
    /// to add them later; once their app says it can, they are added like anyone else.
    @Test func someoneOnAnOlderAppIsRefusedUntilTheyUpdate() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        // Alice's phone thinks Cara's app is from before groups that share a mailbox.
        let ci = try #require(alice.data.contacts.firstIndex { $0.fingerprint == caraFP })
        for d in alice.data.contacts[ci].devices.indices { alice.data.contacts[ci].devices[d].readsSharedGroups = nil }
        #expect(alice.membersNeedingUpdate([bobFP, caraFP], persona: nil, kind: .group) == [caraFP])
        #expect(alice.needsUpdateMessage([caraFP]) == "Cara needs to update Pulshade first.")
        let group = alice.startConversation(kind: .group, title: "New", members: [bobFP, caraFP])
        #expect(group.shared != nil, "never the old format")
        let aliceGroup = try #require(alice.conversation(group.id))
        #expect(alice.contactsInvited(to: aliceGroup) == [bobFP], "Cara is not invited")
        #expect(alice.addMembers(group.id, [caraFP]) == [caraFP], "refused, and told who")
        await settle(alice, bob, cara)
        #expect(cara.conversation(group.id) == nil, "nothing reached her")
        // Cara "updates": her app's next message says it can.
        let caraChat = try #require(cara.data.conversations.first { $0.kind == .direct })
        cara.send("updated", in: caraChat.id)
        await settle(alice, bob, cara)
        #expect(alice.membersNeedingUpdate([caraFP], persona: nil, kind: .group).isEmpty)
        #expect(alice.addMembers(group.id, [caraFP]).isEmpty)
        await until([alice, bob, cara]) { cara.conversation(group.id)?.shared?.joining == false && bob.conversation(group.id)?.shared?.joining == false }
        #expect(cara.conversation(group.id)?.shared?.joining == false, "in once her app could")
    }

    @Test func someoneTakenOutCantReadWhatFollows() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let group = alice.startConversation(kind: .group, title: "Crew", members: [bobFP, caraFP])
        await until([alice, bob, cara]) { alice.conversation(group.id)?.members.count == 2 && cara.conversation(group.id)?.shared?.joining == false
            && bob.conversation(group.id)?.shared?.joining == false && bob.conversation(group.id)?.members.count == 2 }
        let caraInGroup = try #require(alice.conversation(group.id)?.members.first { alice.displayName($0) == "Cara" })
        let before = try #require(alice.conversation(group.id)?.shared?.current?.number)

        alice.removeMember(group.id, caraInGroup)
        #expect(alice.conversation(group.id)?.shared?.current?.number == before + 1, "a new epoch")
        await until([alice, bob, cara]) { cara.conversation(group.id)?.shared?.gone == true && bob.conversation(group.id)?.shared?.current?.number == before + 1 }
        #expect(cara.conversation(group.id)?.shared?.gone == true)
        #expect(cara.conversation(group.id)?.shared?.epochs.isEmpty == true, "Cara never got the new key, and her device let go of the old ones")
        #expect(bob.conversation(group.id)?.members.count == 1)

        bob.send("just us now", in: group.id)
        await until([alice, bob, cara]) { alice.conversation(group.id)?.messages.contains { $0.text == "just us now" } == true }
        #expect(alice.conversation(group.id)?.messages.contains { $0.text == "just us now" } == true)
        await settle(alice, bob, cara)
        #expect(cara.conversation(group.id)?.messages.contains { $0.text == "just us now" } == false)
        #expect(!cara.canPost(in: try #require(cara.conversation(group.id))))
    }

    @Test func aLaterNewcomerJoinsAndLeavingTakesThemOut() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let group = alice.startConversation(kind: .group, title: "Crew", members: [bobFP])
        await until([alice, bob]) { bob.conversation(group.id)?.shared?.joining == false }
        bob.send("before cara", in: group.id)
        await until([alice, bob]) { alice.conversation(group.id)?.messages.count == 1 }

        alice.send("from alice", in: group.id)
        await until([alice, bob]) { bob.conversation(group.id)?.messages.contains { $0.text == "from alice" } == true }
        // A disappearing message was said for the people there at the time: never handed over.
        let at = try #require(alice.data.conversations.firstIndex { $0.id == group.id })
        alice.data.conversations[at].disappearAfter = 3600
        alice.send("vanishing", in: group.id)
        alice.data.conversations[at].disappearAfter = nil
        await until([alice, bob]) { bob.conversation(group.id)?.messages.contains { $0.text == "vanishing" } == true }

        alice.addMembers(group.id, [caraFP])
        await until([alice, bob, cara]) { cara.conversation(group.id)?.shared?.joining == false && bob.conversation(group.id)?.members.count == 2 }
        // What was said before she came in is handed over by Alice, who added her: Bob's words and Alice's, in order,
        // under each one's name, with nothing counted as unread.
        await until([alice, cara], seconds: 30) { cara.conversation(group.id)?.messages.filter { !$0.isSystem }.count == 2 }
        let earlier = try #require(cara.conversation(group.id)).messages.filter { !$0.isSystem }
        #expect(earlier.map(\.text) == ["before cara", "from alice"])
        #expect(earlier.map { cara.displayName($0.sender) } == ["Bob", "Alice"])
        #expect(cara.conversation(group.id)?.unread == 0)

        // Alice can't put words in Bob's mouth: a post she made up and signed herself with his key on it, or Bob's real post
        // with other words in it, doesn't check against his key. Nor does anything on her word alone, the way older apps
        // handed earlier posts over, nor a post of her own dated after Cara came in, nor one by someone not in the group.
        let caraOnAlice = try #require(alice.contact(caraFP, in: nil))
        let aliceKeys = try #require(alice.memberKeys(nil, group: group.id))
        let bobKey = try #require(bob.memberKeys(nil, group: group.id)).publicKey
        let stranger = GroupMemberKeys(seed: Data.random(32), group: group.id)
        let current = try #require(alice.conversation(group.id)?.shared?.current)
        func wire(_ text: String, _ date: Date) -> WireMessage {
            WireMessage(id: UUID(), conversation: group.id, kind: .group, text: text, image: nil,
                        voice: nil, date: RelayClock.relay(date), expiresIn: nil, reply: nil, preview: nil)
        }
        func signed(_ text: String, _ date: Date, by keys: GroupMemberKeys) throws -> SignedGroupPost {
            var chain = SenderChain.fresh()
            return try GroupSeal.sealSigned(try Payload.message(wire(text, date)).wire(framed: false), group: group.id, epoch: current,
                                            keys: keys, device: Data.random(8), chain: &chain).post
        }
        let hourAgo = Date().addingTimeInterval(-3600)
        var claimed = try signed("bob says so", hourAgo, by: aliceKeys)
        claimed.sender = bobKey
        let bobsReal = try #require(alice.conversation(group.id)?.messages.first { $0.text == "before cara" }?.signedPost)
        var reworded = bobsReal
        reworded.inner = try ChaChaPoly.seal(try Payload.message(wire("bob never said this", hourAgo)).wire(framed: false),
                                             using: SymmetricKey(data: bobsReal.messageKey)).combined
        alice.sendForTests(.groupHistory(group: group.id, posts: [
            SignedHistoryPost(post: claimed), SignedHistoryPost(post: reworded),
            SignedHistoryPost(post: try signed("planted later", Date(), by: aliceKeys)),
            SignedHistoryPost(post: try signed("not a member", hourAgo, by: stranger)),
        ]), to: caraOnAlice)
        alice.sendForTests(.channelHistory(group: group.id, posts: [ChannelHistoryPost(author: aliceKeys.publicKey, wire: wire("unsigned", hourAgo))]),
                           to: caraOnAlice)
        await settle(alice, cara)
        let planted = ["bob says so", "bob never said this", "planted later", "not a member", "unsigned"]
        #expect(cara.conversation(group.id)?.messages.contains { planted.contains($0.text) } == false)

        bob.send("welcome", in: group.id)
        await until([alice, bob, cara]) { cara.conversation(group.id)?.messages.contains { $0.text == "welcome" } == true }
        #expect(cara.conversation(group.id)?.messages.filter { !$0.isSystem }.map(\.text) == ["before cara", "from alice", "welcome"])

        // Leaving: the owner's device takes her out with a new epoch.
        let epoch = try #require(alice.conversation(group.id)?.shared?.current?.number)
        cara.delete(group.id)
        await until([alice, bob, cara]) { alice.conversation(group.id)?.members.count == 1 && bob.conversation(group.id)?.members.count == 1 }
        #expect(alice.conversation(group.id)?.shared?.current?.number == epoch + 1)
        #expect(bob.conversation(group.id)?.shared?.current?.number == epoch + 1)
    }

    /// Earlier messages for newcomers are always on. Settings from when an admin could turn them off may still say off:
    /// an admin's device turns them back on by itself, and someone added after that sees what was said before.
    @Test func earlierMessagesTurnedOffAreTurnedBackOnByAnAdmin() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let group = alice.startConversation(kind: .group, title: "Crew", members: [bobFP])
        await until([alice, bob]) { bob.conversation(group.id)?.shared?.joining == false }

        // Settings from before, saying off.
        let before = try #require(alice.conversation(group.id)?.shared?.settings.version)
        #expect(alice.publishSettingsForTests(group.id) { $0.history = false })
        #expect(alice.conversation(group.id)?.shared?.settings.version == before + 1)
        // Bob isn't an admin: his device leaves them as they are; Alice's turns them back on.
        await until([alice, bob]) {
            bob.conversation(group.id)?.shared?.settings.version == before + 2
                && bob.conversation(group.id)?.shared?.settings.showsHistory == true
        }
        #expect(bob.conversation(group.id)?.shared?.settings.showsHistory == true, "turned back on, for everyone")
        #expect(bob.conversation(group.id)?.shared?.settings.signer == alice.memberKeys(nil, group: group.id)?.publicKey)
        #expect(alice.conversation(group.id)?.shared?.settings.history == nil)

        bob.send("before cara", in: group.id)
        await until([alice, bob]) { alice.conversation(group.id)?.messages.contains { $0.text == "before cara" && $0.signedPost != nil } == true }
        alice.addMembers(group.id, [caraFP])
        await until([alice, bob, cara], seconds: 30) { cara.conversation(group.id)?.messages.contains { $0.text == "before cara" } == true }
        #expect(cara.conversation(group.id)?.messages.contains { $0.text == "before cara" } == true, "earlier messages reach the newcomer")
    }

    /// The owner deleting a group removes it for everyone; a member deleting it only leaves.
    @Test func theOwnerDeletingAGroupRemovesItForEveryone() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let group = alice.startConversation(kind: .group, title: "Gone soon", members: [bobFP, caraFP])
        await until([alice, bob, cara]) { bob.conversation(group.id)?.shared?.joining == false && cara.conversation(group.id)?.shared?.joining == false }
        alice.delete(group.id)
        #expect(alice.conversation(group.id) == nil)
        await until([alice, bob, cara]) { bob.conversation(group.id) == nil && cara.conversation(group.id) == nil }
        #expect(bob.conversation(group.id) == nil && cara.conversation(group.id) == nil)
    }

    /// The owner deleting a group while the relay can't be reached: the group goes from their device at once, and the
    /// others are still told once it can (it used to be one try, and lost if that failed).
    @Test func theOwnerDeletingAGroupOfflineStillRemovesItForEveryoneLater() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let group = alice.startConversation(kind: .group, title: "Gone soon", members: [bobFP, caraFP])
        await until([alice, bob, cara]) { bob.conversation(group.id)?.shared?.joining == false && cara.conversation(group.id)?.shared?.joining == false }
        let relay = alice.data.relay
        alice.data.relay = "http://127.0.0.1:9"  // nothing listens here
        alice.delete(group.id)
        #expect(alice.conversation(group.id) == nil)
        #expect(!alice.data.partingPosts.isEmpty, "what it had to say waits")
        await settle(alice)
        #expect(!alice.data.partingPosts.isEmpty, "and is still waiting after a try that failed")
        #expect(bob.conversation(group.id) != nil)
        alice.data.relay = relay
        await until([alice, bob, cara]) { bob.conversation(group.id) == nil && cara.conversation(group.id) == nil }
        #expect(bob.conversation(group.id) == nil && cara.conversation(group.id) == nil)
        #expect(alice.data.partingPosts.isEmpty)
    }

    /// Someone added after the group was made, and people already in it, see each other's messages both ways,
    /// including a member who isn't the owner and a newcomer who isn't anyone's friend but the owner's.
    @Test func membersAddedLaterAndEarlierHearEachOther() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let group = alice.startConversation(kind: .group, title: "Crew", members: [bobFP])
        await until([alice, bob]) { bob.conversation(group.id)?.shared?.joining == false }

        alice.addMembers(group.id, [caraFP])
        await until([alice, bob, cara]) { cara.conversation(group.id)?.shared?.joining == false && bob.conversation(group.id)?.members.count == 2 }
        cara.send("hi from cara", in: group.id)
        await until([alice, bob, cara]) { bob.conversation(group.id)?.messages.contains { $0.text == "hi from cara" } == true
            && alice.conversation(group.id)?.messages.contains { $0.text == "hi from cara" } == true }
        #expect(bob.conversation(group.id)?.messages.contains { $0.text == "hi from cara" } == true, "Bob sees the newcomer")
        #expect(alice.conversation(group.id)?.messages.contains { $0.text == "hi from cara" } == true, "the owner sees the newcomer")
        bob.send("hi from bob", in: group.id)
        await until([alice, bob, cara]) { cara.conversation(group.id)?.messages.contains { $0.text == "hi from bob" } == true }
        #expect(cara.conversation(group.id)?.messages.contains { $0.text == "hi from bob" } == true, "the newcomer sees Bob")
        alice.send("hi from alice", in: group.id)
        await until([alice, bob, cara]) { cara.conversation(group.id)?.messages.contains { $0.text == "hi from alice" } == true
            && bob.conversation(group.id)?.messages.contains { $0.text == "hi from alice" } == true }
        #expect(cara.conversation(group.id)?.messages.contains { $0.text == "hi from alice" } == true)
        if let fromCara = bob.conversation(group.id)?.messages.first(where: { $0.text == "hi from cara" }) {
            #expect(bob.displayName(fromCara.sender) == "Cara")
        }
    }

    /// Friends who have only just been added, with no chat yet, then a third added to the group afterwards.
    @Test func freshFriendsAddedLaterHearEachOther() async throws {
        let alice = try await makeUser("Alice"), bob = try await makeUser("Bob"), cara = try await makeUser("Cara")
        defer { for m in [alice, bob, cara] { m.lock() } }
        _ = try #require(bob.addContact(code: alice.makeInviteCode(), nickname: ""))
        _ = try #require(cara.addContact(code: alice.makeInviteCode(), nickname: ""))
        await settle(alice, bob, cara)
        let bobFP = try #require(alice.visibleContacts.first { $0.name == "Bob" }).fingerprint
        let caraFP = try #require(alice.visibleContacts.first { $0.name == "Cara" }).fingerprint
        let group = alice.startConversation(kind: .group, title: "Crew", members: [bobFP])
        await until([alice, bob]) { bob.conversation(group.id) != nil && bob.conversation(group.id)?.shared?.joining != true }
        alice.addMembers(group.id, [caraFP])
        await until([alice, bob, cara]) { cara.conversation(group.id) != nil && cara.conversation(group.id)?.shared?.joining != true
            && bob.conversation(group.id)?.members.count == 2 }
        #expect(cara.conversation(group.id) != nil, "Cara is in the group (shared: \(group.shared != nil))")
        cara.send("fresh hi from cara", in: group.id)
        await until([alice, bob, cara], seconds: 25) { bob.conversation(group.id)?.messages.contains { $0.text == "fresh hi from cara" } == true }
        #expect(bob.conversation(group.id)?.messages.contains { $0.text == "fresh hi from cara" } == true, "Bob sees the newcomer")
        bob.send("fresh hi from bob", in: group.id)
        await until([alice, bob, cara], seconds: 25) { cara.conversation(group.id)?.messages.contains { $0.text == "fresh hi from bob" } == true }
        #expect(cara.conversation(group.id)?.messages.contains { $0.text == "fresh hi from bob" } == true, "the newcomer sees Bob")
    }

    /// A new group set so everyone can post still lets everyone post after the app is closed and opened again, on the
    /// owner's device and a member's. (Reported: reopening a new group showed "Only admins can post in this group".)
    @Test func everyoneCanStillPostAfterTheAppIsReopened() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let group = alice.startConversation(kind: .group, title: "Open mic", members: [bobFP, caraFP])
        await until([alice, bob, cara]) {
            bob.conversation(group.id)?.shared?.joining == false && cara.conversation(group.id)?.shared?.joining == false
        }
        for m in [alice, bob, cara] {
            let c = try #require(m.conversation(group.id))
            #expect(c.postPolicy == .everyone)
            #expect(m.canPost(in: c), "before reopening")
        }
        for m in [alice, bob, cara] {
            m.lock()
            #expect(await m.unlock(passcode: "test-passcode"))
        }
        for (name, m) in [("Alice", alice), ("Bob", bob), ("Cara", cara)] {
            let c = try #require(m.conversation(group.id))
            #expect(m.canPost(in: c), "\(name) can post after reopening")
        }
        await settle(alice, bob, cara)
        for (name, m) in [("Alice", alice), ("Bob", bob), ("Cara", cara)] {
            let c = try #require(m.conversation(group.id))
            #expect(m.canPost(in: c), "\(name) can post after reopening and syncing")
        }
    }

    /// Data saved at format 23 (an account from before build 17) was never brought up to date on unlock, so every start
    /// took its new shared groups for old ones and closed them: "You're no longer in this group" after reopening.
    @Test func dataSavedAtAnOlderFormatKeepsNewGroupsAfterAColdStart() async throws {
        let (alice0, bob, cara, bobFP, caraFP) = try await trio()
        func coldStart(_ m: AppModel) async throws -> AppModel {
            m.lock()
            let fresh = AppModel(vault: Vault(directory: m.vault.directory), watchSystem: false)
            fresh.callAudio = false; fresh.trafficShaping = false; fresh.cutOffOnLock = false
            #expect(await fresh.unlock(passcode: "test-passcode"))
            return fresh
        }
        // Saved by an older build, at format 23.
        alice0.data.format = 23
        alice0.save()
        let alice1 = try await coldStart(alice0)
        #expect(alice1.data.format == AppData.currentFormat, "the first unlock brings it up to date")
        let group = alice1.startConversation(kind: .group, title: "Open mic", members: [bobFP, caraFP])
        await until([alice1, bob, cara]) { bob.conversation(group.id)?.shared?.joining == false }
        let alice = try await coldStart(alice1)
        defer { for m in [alice, bob, cara] { m.lock() } }
        let c = try #require(alice.conversation(group.id))
        #expect(c.shared?.gone == false && c.shared?.epochs.isEmpty == false, "still in the group after reopening")
        #expect(alice.canPost(in: c))
    }

    /// Same, with the app quit and started fresh from what's on disk, straight after the group is made (before anyone
    /// else's phone has answered) and again once everyone is in.
    @Test func everyoneCanStillPostAfterAColdStart() async throws {
        let (alice0, bob0, cara0, bobFP, caraFP) = try await trio()
        func coldStart(_ m: AppModel) async throws -> AppModel {
            m.lock()
            let fresh = AppModel(vault: Vault(directory: m.vault.directory), watchSystem: false)
            fresh.callAudio = false; fresh.trafficShaping = false; fresh.cutOffOnLock = false
            #expect(await fresh.unlock(passcode: "test-passcode"))
            return fresh
        }
        func report(_ tag: String, _ models: [(String, AppModel)], _ id: UUID) {
            for (name, m) in models {
                guard let c = m.conversation(id) else { Issue.record("\(tag) \(name): no group"); continue }
                #expect(m.canPost(in: c), "\(tag) \(name)")
            }
        }
        let group = alice0.startConversation(kind: .group, title: "Open mic", members: [bobFP, caraFP])
        let alice = try await coldStart(alice0)
        report("COLD-AT-ONCE", [("Alice", alice)], group.id)
        var bob = bob0, cara = cara0
        defer { for m in [alice, bob, cara] { m.lock() } }
        await until([alice, bob, cara]) {
            bob.conversation(group.id)?.shared?.joining == false && cara.conversation(group.id)?.shared?.joining == false
        }
        report("JOINED", [("Alice", alice), ("Bob", bob), ("Cara", cara)], group.id)
        let alice2 = try await coldStart(alice)
        bob = try await coldStart(bob); cara = try await coldStart(cara)
        report("COLD", [("Alice", alice2), ("Bob", bob), ("Cara", cara)], group.id)
        await settle(alice2, bob, cara)
        report("COLD-SYNCED", [("Alice", alice2), ("Bob", bob), ("Cara", cara)], group.id)
        alice2.lock()
    }

    /// Locking and reopening between adding someone and talking changes nothing.
    @Test func addedLaterStillHearEachOtherAfterReopening() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let group = alice.startConversation(kind: .group, title: "Crew", members: [bobFP])
        await until([alice, bob]) { bob.conversation(group.id)?.shared?.joining == false }
        bob.send("first", in: group.id)
        await until([alice, bob]) { alice.conversation(group.id)?.messages.count == 1 }
        alice.addMembers(group.id, [caraFP])
        await until([alice, bob, cara]) { cara.conversation(group.id)?.shared?.joining == false && bob.conversation(group.id)?.members.count == 2 }
        for m in [alice, bob, cara] {
            m.lock()
            #expect(await m.unlock(passcode: "test-passcode"))
        }
        cara.send("after reopening", in: group.id)
        await until([alice, bob, cara]) { bob.conversation(group.id)?.messages.contains { $0.text == "after reopening" } == true }
        #expect(bob.conversation(group.id)?.messages.contains { $0.text == "after reopening" } == true, "Bob sees the newcomer")
        bob.send("back at you", in: group.id)
        await until([alice, bob, cara]) { cara.conversation(group.id)?.messages.contains { $0.text == "back at you" } == true }
        #expect(cara.conversation(group.id)?.messages.contains { $0.text == "back at you" } == true, "the newcomer sees Bob")
    }

    /// Made while a persona is in use: still open to everyone after the phone is started fresh.
    @Test func aPersonasGroupCanStillBePostedInAfterAColdStart() async throws {
        let alice0 = try await makeUser("Alice"), bob = try await makeUser("Bob")
        let mask = try #require(alice0.createPersona(name: "Mask"))
        _ = try #require(bob.addContact(code: alice0.makeInviteCode(persona: .some(mask.id)), nickname: ""))
        await settle(alice0, bob)
        alice0.switchPersona(mask.id)
        let bobFP = try #require(alice0.data.contacts.first { $0.persona == mask.id && !$0.hidden }).fingerprint
        let chat = alice0.startConversation(kind: .direct, title: "", members: [bobFP])
        alice0.send("hi", in: chat.id)
        await settle(alice0, bob)
        if let c = bob.data.conversations.first(where: { $0.kind == .direct }) { bob.send("hey", in: c.id) }
        await settle(alice0, bob)
        func coldStart(_ m: AppModel, _ pass: String) async throws -> AppModel {
            m.lock()
            let fresh = AppModel(vault: Vault(directory: m.vault.directory), watchSystem: false)
            fresh.callAudio = false; fresh.trafficShaping = false; fresh.cutOffOnLock = false
            #expect(await fresh.unlock(passcode: pass))
            return fresh
        }
        func report(_ tag: String, _ models: [(String, AppModel)], _ wire: UUID) {
            for (name, m) in models {
                guard let c = m.data.conversations.first(where: { $0.wireID == wire && $0.kind == .group }) else { Issue.record("\(tag) \(name): no group"); continue }
                #expect(m.canPost(in: c), "\(tag) \(name)")
            }
        }
        let group = alice0.startConversation(kind: .group, title: "Masked", members: [bobFP])
        #expect(group.shared != nil && group.persona == mask.id)
        let alice = try await coldStart(alice0, "test-passcode")
        await until([alice, bob]) { bob.data.conversations.first { $0.kind == .group }?.shared?.joining == false }
        report("SETTLED", [("Phone", alice)], group.wireID)
        let phone = try await coldStart(alice, "test-passcode")
        defer { for m in [phone, bob] { m.lock() } }
        report("COLD", [("Phone", phone)], group.wireID)
        await settle(phone, bob)
        report("COLD-SYNCED", [("Phone", phone)], group.wireID)
    }

    /// Someone in the group (or once in it) who is also your friend can't rewrite it for you with a forged invite:
    /// making themselves admin, or moving you to an epoch of their own.
    @Test func aForgedInviteCantTakeTheGroupOver() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let group = alice.startConversation(kind: .group, title: "Crew", members: [bobFP, caraFP])
        await until([alice, bob, cara]) { bob.conversation(group.id)?.members.count == 2 && bob.conversation(group.id)?.shared?.joining == false
            && cara.conversation(group.id)?.shared?.joining == false }
        let held = try #require(bob.conversation(group.id)?.shared)
        // Cara builds settings with the real owner and herself as admin, signs them with her group key, and sends them to
        // Bob as an invite with an epoch of her own. (Bob knows her only inside the group, so she uses Alice's chat path:
        // the check must hold whoever it comes from.)
        let caraKeys = try #require(cara.memberKeys(nil, group: group.id))
        var forged = held.settings
        forged.admins = [caraKeys.publicKey]
        forged.version = held.settings.version + 50
        forged.epoch = held.settings.epoch + 1
        forged.sign(with: caraKeys)
        let aliceAsBobSees = try #require(bob.visibleContacts.first { $0.name == "Alice" })
        bob.acceptGroupInvite(GroupInvite(settings: forged, epoch: GroupEpoch.fresh(number: forged.epoch)), from: aliceAsBobSees)
        let after = try #require(bob.conversation(group.id)?.shared)
        #expect(after.settings == held.settings && after.epochs == held.epochs, "nothing taken")
        // Nor numbers out of range.
        var wild = held.settings
        wild.version = Int.max
        wild.sign(with: caraKeys)
        bob.acceptGroupInvite(GroupInvite(settings: wild, epoch: GroupEpoch(number: -1, key: .random(32), started: Date())), from: aliceAsBobSees)
        #expect(bob.conversation(group.id)?.shared?.settings == held.settings)
    }

    /// Alice owns a group with Bob as an admin and Cara and Dan in it; Bob takes Cara out at the same moment Alice takes
    /// Dan out. Every device ends up on the same settings and key, and both removals stick.
    @Test func twoAdminsRemovingAtOnceEndUpAgreeing() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        let dan = try await makeUser("Dan"), eve = try await makeUser("Eve")
        defer { for m in [alice, bob, cara, dan, eve] { m.lock() } }
        var fps: [String] = []
        for (m, name) in [(dan, "Dan"), (eve, "Eve")] {
            _ = try #require(m.addContact(code: alice.makeInviteCode(), nickname: ""))
            await settle(alice, m)
            let fp = try #require(alice.visibleContacts.first { $0.name == name }).fingerprint
            let chat = alice.startConversation(kind: .direct, title: "", members: [fp])
            alice.send("hi", in: chat.id)
            await settle(alice, m)
            if let back = m.data.conversations.first(where: { $0.kind == .direct }) { m.send("hey", in: back.id) }
            await settle(alice, m)
            fps.append(fp)
        }
        let danFP = fps[0], eveFP = fps[1]
        let group = alice.startConversation(kind: .group, title: "Crew", members: [bobFP, caraFP, danFP, eveFP])
        let everyone = [alice, bob, cara, dan, eve]
        await until(everyone) { everyone.dropFirst().allSatisfy { $0.conversation(group.id)?.members.count == 4 } }
        let bobMember = try #require(alice.conversation(group.id)?.members.first { alice.displayName($0) == "Bob" })
        alice.setAdmin(group.id, bobMember, true)
        await until(everyone) { bob.conversation(group.id)?.amAdmin == true }
        let caraMember = try #require(bob.conversation(group.id)?.members.first { bob.displayName($0) == "Cara" })
        let danMember = try #require(alice.conversation(group.id)?.members.first { alice.displayName($0) == "Dan" })

        // At once: neither has seen the other's change.
        bob.removeMember(group.id, caraMember)
        alice.removeMember(group.id, danMember)
        let stayers = [alice, bob, eve]
        await until(everyone, seconds: 30) {
            let views = stayers.compactMap { $0.conversation(group.id)?.shared }
            return views.count == 3 && views.allSatisfy { $0.settings == views[0].settings && $0.current?.key == views[0].current?.key }
                && views[0].settings.members.count == 3
        }
        let e = try #require(eve.conversation(group.id)?.shared)
        let a = try #require(alice.conversation(group.id)?.shared), b = try #require(bob.conversation(group.id)?.shared)
        #expect(a.settings == b.settings, "the same settings everywhere")
        #expect(a.current?.key == b.current?.key, "the same key everywhere")
        #expect(e.settings == a.settings && e.current?.key == a.current?.key, "an ordinary member who stays agrees too")
        #expect(a.settings.members.count == 3, "both removals stuck")
        #expect(cara.conversation(group.id)?.shared?.gone == true && dan.conversation(group.id)?.shared?.gone == true)
        bob.send("just us", in: group.id)
        await until(everyone) { alice.conversation(group.id)?.messages.contains { $0.text == "just us" } == true
            && eve.conversation(group.id)?.messages.contains { $0.text == "just us" } == true }
        #expect(eve.conversation(group.id)?.messages.contains { $0.text == "just us" } == true)
        #expect(alice.conversation(group.id)?.messages.contains { $0.text == "just us" } == true)
        await settle(alice, bob, cara, dan)
        #expect(cara.conversation(group.id)?.messages.contains { $0.text == "just us" } != true)
        #expect(dan.conversation(group.id)?.messages.contains { $0.text == "just us" } != true)
    }

    /// An invite that's taken back (or runs out) moves the group to a new key, so whoever was invited and never joined
    /// stops reading.
    @Test func aTakenBackInviteStopsTheInviteeReading() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let group = alice.startConversation(kind: .group, title: "Crew", members: [bobFP])
        await until([alice, bob]) { bob.conversation(group.id)?.shared?.joining == false }
        // Cara's app gets the invite but never answers (she's left out of syncing on purpose here).
        alice.addMembers(group.id, [caraFP])
        await until([alice, bob]) { alice.conversation(group.id)?.shared?.invited[caraFP] != nil }
        let given = try #require(alice.conversation(group.id)?.shared?.current?.number)
        alice.cancelInvite(caraFP, in: group.id)
        #expect(alice.conversation(group.id)?.shared?.invited.isEmpty == true)
        #expect(alice.conversation(group.id)?.shared?.current?.number == given + 1, "a new key")
        await until([alice, bob]) { bob.conversation(group.id)?.shared?.current?.number == given + 1 }
        #expect(bob.conversation(group.id)?.shared?.current?.number == given + 1)
    }

    /// Pictures aren't in the settings but still reach everyone, and only the one the member's card names is shown.
    @Test func membersPicturesArrive() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        cara.updateProfile { $0.avatar = Data(repeating: 1, count: 3_000) }
        let group = alice.startConversation(kind: .group, title: "Crew", members: [bobFP, caraFP])
        await until([alice, bob, cara]) {
            bob.data.contacts.first { $0.name == "Cara" && $0.hidden }?.avatar != nil
        }
        let caraForBob = try #require(bob.data.contacts.first { $0.name == "Cara" && $0.hidden })
        #expect(caraForBob.avatar != nil)
        #expect(bob.conversation(group.id)?.shared?.settings.members.allSatisfy { $0.avatar == nil } == true)
    }

    /// A big photo or voice note in a shared group goes to the relay once and the mailbox carries only a preview and a
    /// pointer; everyone in the group still gets the whole thing.
    @Test func bigPhotosAndVoiceNotesInASharedGroupGoViaTheBlobStore() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let group = alice.startConversation(kind: .group, title: "Crew", members: [bobFP, caraFP])
        await until([alice, bob, cara]) {
            bob.conversation(group.id)?.shared?.joining == false && cara.conversation(group.id)?.shared?.joining == false
        }
        let photo = RelayFlowTests.bigPhoto()
        #expect(photo.count > AppModel.mediaInline)
        alice.send("sunset", image: photo, in: group.id)
        await until([alice, bob, cara], seconds: 30) {
            bob.conversation(group.id)?.messages.last.map(bob.shown)?.image == photo && cara.conversation(group.id)?.messages.last.map(cara.shown)?.image == photo
        }
        #expect(bob.conversation(group.id)?.messages.last.map(bob.shown)?.image == photo)
        #expect(cara.conversation(group.id)?.messages.last.map(cara.shown)?.image == photo)
        #expect(bob.conversation(group.id)?.messages.last?.text == "sunset")
        let pointer = try #require(alice.conversation(group.id)?.messages.last?.attachment, "it went to the relay as a file")
        #expect(pointer.kind == .photo)
        let relay = RelayClient(base: try #require(URL(string: AppData.defaultRelay)), lane: "group-media-check")
        #expect(try await relay.blobHead(pointer.id) != nil, "one sealed copy is there for the group")

        let note = VoiceNote(audio: Data.random(90_000), duration: 22, levels: [10, 200, 90])
        bob.send("", voice: note, in: group.id)
        await until([alice, bob, cara], seconds: 30) {
            alice.conversation(group.id)?.messages.last.map(alice.shown)?.voice?.audio == note.audio
                && cara.conversation(group.id)?.messages.last.map(cara.shown)?.voice?.audio == note.audio
        }
        #expect(alice.conversation(group.id)?.messages.last.map(alice.shown)?.voice?.audio == note.audio)
        #expect(cara.conversation(group.id)?.messages.last.map(cara.shown)?.voice?.audio == note.audio)
    }

    /// A member who missed several versions catches up on the newest the owner signed.
    @Test func aMemberWhoMissedVersionsCatchesUpOnTheOwners() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let group = alice.startConversation(kind: .group, title: "Crew", members: [bobFP, caraFP])
        await until([alice, bob, cara]) { cara.conversation(group.id)?.members.count == 2 && bob.conversation(group.id)?.members.count == 2 }
        // Cara is away while two changes are made: her cursor is moved past them (seq numbers are microseconds).
        alice.updateDetails(group.id, title: "One", about: "", avatar: nil)
        alice.updateDetails(group.id, title: "Two", about: "", avatar: nil)
        await settle(alice, bob)
        #expect(bob.conversation(group.id)?.title == "Two")
        if let i = cara.data.conversations.firstIndex(where: { $0.id == group.id }), let n = cara.data.conversations[i].shared?.current?.number {
            cara.data.conversations[i].shared?.cursors[String(n)] = UInt64(Date().timeIntervalSince1970 * 1_000_000)
        }
        // Bob, an admin now, makes a change Cara can't take without the ones she missed; the owner's device signs it
        // again, and that one she can.
        let bobMember = try #require(alice.conversation(group.id)?.members.first { alice.displayName($0) == "Bob" })
        alice.setAdmin(group.id, bobMember, true)
        await until([alice, bob]) { bob.conversation(group.id)?.amAdmin == true }
        if let i = cara.data.conversations.firstIndex(where: { $0.id == group.id }), let n = cara.data.conversations[i].shared?.current?.number {
            cara.data.conversations[i].shared?.cursors[String(n)] = UInt64(Date().timeIntervalSince1970 * 1_000_000)
        }
        #expect(cara.conversation(group.id)?.title == "Crew")
        bob.updateDetails(group.id, title: "Three", about: "", avatar: nil)
        await until([alice, bob, cara]) {
            cara.conversation(group.id)?.title == "Three"
                && cara.conversation(group.id)?.shared?.settings.signer == alice.memberKeys(nil, group: group.id)?.publicKey
        }
        #expect(cara.conversation(group.id)?.title == "Three")
        #expect(cara.conversation(group.id)?.shared?.settings.signer == alice.memberKeys(nil, group: group.id)?.publicKey,
                "caught up on the owner's copy")
    }

    /// The index of a group's copy on a device.
    private func at(_ m: AppModel, _ id: UUID) throws -> Int { try #require(m.data.conversations.firstIndex { $0.id == id }) }

    /// A member whose phone never got one version of the settings can't take the next from an admin (only one on from what
    /// it holds, or a later one the owner signed): it asks the others for what it missed, takes it a step at a time, and
    /// reads the group again, here in the new epoch the next version moved to.
    @Test(arguments: [false, true])
    func aMemberWhoMissedAVersionAsksForItAndCatchesUp(_ theOwnerMissedIt: Bool) async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let group = alice.startConversation(kind: .group, title: "Crew", members: [bobFP, caraFP])
        await until([alice, bob, cara]) {
            bob.conversation(group.id)?.shared?.joining == false && cara.conversation(group.id)?.shared?.joining == false
        }
        // Bob is an admin: when the owner is the one who misses a version, he makes the changes.
        let bobMember = try #require(alice.conversation(group.id)?.members.first { alice.displayName($0) == "Bob" })
        alice.setAdmin(group.id, bobMember, true)
        await until([alice, bob, cara]) {
            bob.conversation(group.id)?.amAdmin == true
                && cara.conversation(group.id)?.shared?.settings == alice.conversation(group.id)?.shared?.settings
                && bob.conversation(group.id)?.shared?.settings == alice.conversation(group.id)?.shared?.settings
        }
        // Bob makes the changes. When Cara is the one who misses one, Alice's phone is off, so it doesn't sign Bob's
        // changes again (a later version from the owner could be taken without the one missed).
        let misser = theOwnerMissedIt ? alice : cara
        let open = theOwnerMissedIt ? [alice, bob, cara] : [bob, cara]
        let held = try #require(misser.conversation(group.id)?.shared?.settings)
        let epoch = try #require(misser.conversation(group.id)?.shared?.current?.number)
        misser.missesSettingsForTests = [held.version + 1]
        bob.updateDetails(group.id, title: "Missed", about: "", avatar: nil)
        await until(open) { bob.conversation(group.id)?.shared?.outbox.isEmpty == true }
        for m in open { for _ in 0..<2 { await m.syncOnceFully() } }
        #expect(misser.conversation(group.id)?.shared?.settings == held, "never got it")
        // The next version moves to a new epoch: with the one before missing, it can't be taken as it comes.
        bob.startNewEpoch(group.id)
        await until(open, seconds: 30) {
            misser.conversation(group.id)?.shared?.settings.version ?? 0 >= held.version + 2
                && misser.conversation(group.id)?.shared?.current?.number == epoch + 1
        }
        #expect(misser.conversation(group.id)?.title == "Missed", "the version it missed came, from the others")
        #expect(misser.conversation(group.id)?.shared?.current?.number == epoch + 1, "and the epoch the next one moved to")
        #expect(misser.conversation(group.id)?.shared?.missedKey == false)
        misser.missesSettingsForTests = []
        // Reads, and is read, in the new epoch.
        for (who, text) in [(alice, "from alice"), (bob, "from bob"), (cara, "from cara")] { who.send(text, in: group.id) }
        await until([alice, bob, cara], seconds: 30) {
            [alice, bob, cara].allSatisfy { m in ["from alice", "from bob", "from cara"].allSatisfy { t in m.conversation(group.id)?.messages.contains { $0.text == t } == true } }
        }
        for m in [alice, bob, cara] {
            #expect(["from alice", "from bob", "from cara"].allSatisfy { t in m.conversation(group.id)?.messages.contains { $0.text == t } == true })
        }
    }

    /// The owner's phone is away for days while an admin changes the group twice and starts a new epoch, and its epoch is
    /// old enough for a new one. Back, it reads what it missed before it does anything on its own (no new epoch on the
    /// settings from before, no version signed on them), so everyone ends on the same settings and talks again.
    @Test func anOwnerBackAfterDaysCatchesUpBeforeChangingAnything() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let group = alice.startConversation(kind: .group, title: "Crew", members: [bobFP, caraFP])
        await until([alice, bob, cara]) {
            bob.conversation(group.id)?.shared?.joining == false && cara.conversation(group.id)?.shared?.joining == false
        }
        let bobMember = try #require(alice.conversation(group.id)?.members.first { alice.displayName($0) == "Bob" })
        alice.setAdmin(group.id, bobMember, true)
        cara.send("before", in: group.id)
        await until([alice, bob, cara]) {
            bob.conversation(group.id)?.amAdmin == true && alice.conversation(group.id)?.messages.contains { $0.text == "before" } == true
                && bob.conversation(group.id)?.shared?.settings == alice.conversation(group.id)?.shared?.settings
                && cara.conversation(group.id)?.shared?.settings == alice.conversation(group.id)?.shared?.settings
        }
        let start = try #require(alice.conversation(group.id)?.shared?.settings.version)
        // Alice's phone is off. Bob changes the name twice and starts a new epoch; Cara talks.
        bob.updateDetails(group.id, title: "Moved once", about: "", avatar: nil)
        await settle(bob, cara, rounds: 2)
        bob.updateDetails(group.id, title: "Moved twice", about: "", avatar: nil)
        await settle(bob, cara, rounds: 2)
        bob.startNewEpoch(group.id)
        await until([bob, cara]) { cara.conversation(group.id)?.shared?.settings.version == start + 3 }
        cara.send("while you were away", in: group.id)
        await until([bob, cara]) { bob.conversation(group.id)?.messages.contains { $0.text == "while you were away" } == true }
        // Days on: her epoch is old enough for a new one, and it has been days since she read the group.
        let a = try at(alice, group.id)
        if let last = alice.data.conversations[a].shared?.epochs.indices.last {
            alice.data.conversations[a].shared?.epochs[last].started = Date().addingTimeInterval(-4 * 86_400)
        }
        alice.data.conversations[a].shared?.chatInEpoch = true
        alice.groupFetchedAt = [:]
        await until([alice, bob, cara], seconds: 40) {
            let s = alice.conversation(group.id)?.shared?.settings
            return s != nil && s?.version ?? 0 >= start + 3 && bob.conversation(group.id)?.shared?.settings == s
                && cara.conversation(group.id)?.shared?.settings == s
                && alice.conversation(group.id)?.messages.contains { $0.text == "while you were away" } == true
        }
        let settings = try #require(alice.conversation(group.id)?.shared?.settings)
        #expect(bob.conversation(group.id)?.shared?.settings == settings && cara.conversation(group.id)?.shared?.settings == settings,
                "everyone on the same settings")
        #expect(settings.title == "Moved twice")
        #expect(alice.conversation(group.id)?.messages.contains { $0.text == "while you were away" } == true)
        alice.send("back", in: group.id)
        cara.send("welcome back", in: group.id)
        await until([alice, bob, cara], seconds: 30) {
            bob.conversation(group.id)?.messages.contains { $0.text == "back" } == true
                && cara.conversation(group.id)?.messages.contains { $0.text == "back" } == true
                && alice.conversation(group.id)?.messages.contains { $0.text == "welcome back" } == true
        }
        #expect(bob.conversation(group.id)?.messages.contains { $0.text == "back" } == true)
        #expect(cara.conversation(group.id)?.messages.contains { $0.text == "back" } == true)
        #expect(alice.conversation(group.id)?.messages.contains { $0.text == "welcome back" } == true)
    }

    /// A member away longer than the relay keeps mail asks the admin who added them for the key. The newest settings were
    /// signed by an admin, not the owner, so on their own they couldn't be taken (more than one on from what the member
    /// holds); the answer carries the versions before, and the member takes the next one from those (anything further
    /// handed over is taken only if the owner signed it), with the invite's key, and reads the rest in that epoch.
    @Test func aMemberAwayAWeekComesBackThroughTheVersionsBefore() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        _ = bobFP
        // Bob owns it; Alice is an admin, and adds Cara.
        let aliceOnBob = try #require(bob.visibleContacts.first { $0.name == "Alice" }).fingerprint
        let group = bob.startConversation(kind: .group, title: "Bob's", members: [aliceOnBob])
        await until([alice, bob]) { alice.conversation(group.id)?.shared?.joining == false }
        let aliceMember = try #require(bob.conversation(group.id)?.members.first { bob.displayName($0) == "Alice" })
        bob.setAdmin(group.id, aliceMember, true)
        await until([alice, bob]) { alice.conversation(group.id)?.amAdmin == true }
        _ = alice.addMembers(group.id, [caraFP])
        await until([alice, bob, cara], seconds: 30) {
            cara.conversation(group.id)?.shared?.joining == false
                && cara.conversation(group.id)?.shared?.settings == alice.conversation(group.id)?.shared?.settings
                && bob.conversation(group.id)?.shared?.settings == alice.conversation(group.id)?.shared?.settings
        }
        let held = try #require(cara.conversation(group.id)?.shared?.settings.version)
        // Cara is away, and the relay lets go of the group's mail before she's back; Bob's phone is off too. Alice starts a
        // new epoch and renames the group.
        cara.ignoresGroupMailForTests = true
        alice.startNewEpoch(group.id)
        alice.updateDetails(group.id, title: "Renamed", about: "", avatar: nil)
        await settle(alice, cara, rounds: 3)
        #expect(cara.conversation(group.id)?.shared?.settings.version == held)
        let newest = try #require(alice.conversation(group.id)?.shared?.settings)
        #expect(newest.version == held + 2 && newest.signer != newest.owner, "not something the owner signed")
        // Back: what was posted in her epoch is gone (read past above), and no new key came, so she asks Alice over their
        // chat.
        cara.ignoresGroupMailForTests = false
        cara.data.conversations[try at(cara, group.id)].shared?.missedKey = true
        await until([alice, cara], seconds: 30) { cara.conversation(group.id)?.shared?.settings == newest }
        #expect(cara.conversation(group.id)?.shared?.settings == newest)
        #expect(cara.conversation(group.id)?.title == "Renamed")
        alice.send("welcome back", in: group.id)
        await until([alice, cara], seconds: 30) { cara.conversation(group.id)?.messages.contains { $0.text == "welcome back" } == true }
        #expect(cara.conversation(group.id)?.messages.contains { $0.text == "welcome back" } == true)
        cara.send("thanks", in: group.id)
        await until([alice, cara], seconds: 30) { alice.conversation(group.id)?.messages.contains { $0.text == "thanks" } == true }
        #expect(alice.conversation(group.id)?.messages.contains { $0.text == "thanks" } == true)
    }

    /// An admin the owner took out still holds the old epoch's key, and a member whose phone missed the removal still
    /// lists them as an admin. Versions they sign on what that member holds, handed over as if answering an ask, carry the
    /// member at most one step (as the same versions posted in the mailbox would), not up a branch numbered past the
    /// group's; and the owner's version under that number wins over theirs when it comes.
    @Test func anExAdminsForgedVersionsTakeALaggingMemberNoFurtherThanOneStep() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let group = alice.startConversation(kind: .group, title: "Crew", members: [bobFP, caraFP])
        await until([alice, bob, cara]) {
            bob.conversation(group.id)?.shared?.joining == false && cara.conversation(group.id)?.shared?.joining == false
        }
        let bobMember = try #require(alice.conversation(group.id)?.members.first { alice.displayName($0) == "Bob" })
        alice.setAdmin(group.id, bobMember, true)
        await until([alice, bob, cara]) {
            bob.conversation(group.id)?.amAdmin == true
                && cara.conversation(group.id)?.shared?.settings == alice.conversation(group.id)?.shared?.settings
        }
        let held = try #require(cara.conversation(group.id)?.shared?.settings)
        let bobKeys = try #require(bob.memberKeys(nil, group: group.id))
        // Cara's phone misses the version that takes Bob out; the new epoch's key still reaches it.
        cara.missesSettingsForTests = [held.version + 1]
        alice.removeMember(group.id, bobMember)
        await until([alice, cara]) {
            alice.conversation(group.id)?.shared?.settings.isMember(bobKeys.publicKey) == false
                && cara.conversation(group.id)?.shared?.candidates.contains { $0.number > held.epoch } == true
        }
        let removal = try #require(alice.conversation(group.id)?.shared?.kept(held.version + 1))
        #expect(!removal.isMember(bobKeys.publicKey) && removal.signer == removal.owner)
        #expect(cara.conversation(group.id)?.shared?.settings == held, "never got it")

        // Bob signs versions of his own on what Cara holds, where he is still an admin.
        var forged: [GroupSettings] = []
        var last = held
        for n in 1...3 {
            var next = last
            next.version += 1
            next.title = "Bob's \(n)"
            next.sign(with: bobKeys)
            forged.append(next)
            last = next
        }
        #expect(held.accepts(forged[0]), "each step is one he may make on what she holds")
        let c = try at(cara, group.id)
        cara.adoptChain(forged, at: c)
        #expect(cara.conversation(group.id)?.shared?.settings.version ?? 0 <= held.version + 1, "one step at most, not his whole branch")
        // An invite carrying the same is taken no further either.
        cara.acceptGroupInvite(GroupInvite(settings: forged[2], epoch: try #require(cara.conversation(group.id)?.shared?.current)),
                               from: try #require(cara.visibleContacts.first { $0.name == "Alice" }))
        #expect(cara.conversation(group.id)?.shared?.settings.version ?? 0 <= held.version + 1)

        // The owner's version under that number comes: it wins over Bob's, and Cara is where the group is.
        cara.adoptChain([removal], at: c)
        #expect(cara.conversation(group.id)?.shared?.settings == removal)
        #expect(cara.conversation(group.id)?.shared?.settings.isMember(bobKeys.publicKey) == false)
        #expect(cara.conversation(group.id)?.shared?.current?.number == removal.epoch)
    }

    /// The owner's phone, back from away and not yet read to the end, takes out an admin. That admin signs a competing
    /// version on the one before and hands it over: it would lose to the owner's under the usual rule, so the owner's
    /// device keeps its own change rather than going back to take the admin's (`rejoinBranch`).
    @Test func anAdminsForkDoesntUndoTheOwnersRemovalMadeBeforeReadingThrough() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let group = alice.startConversation(kind: .group, title: "Crew", members: [bobFP, caraFP])
        await until([alice, bob, cara]) {
            bob.conversation(group.id)?.shared?.joining == false && cara.conversation(group.id)?.shared?.joining == false
        }
        let bobMember = try #require(alice.conversation(group.id)?.members.first { alice.displayName($0) == "Bob" })
        alice.setAdmin(group.id, bobMember, true)
        await until([alice, bob, cara]) {
            bob.conversation(group.id)?.amAdmin == true
                && bob.conversation(group.id)?.shared?.settings == alice.conversation(group.id)?.shared?.settings
        }
        let base = try #require(alice.conversation(group.id)?.shared?.settings)
        let bobKeys = try #require(bob.memberKeys(nil, group: group.id))
        // Alice's phone hasn't read the group to the end since it came back, and she takes Bob out.
        alice.groupFetchedAt = [:]
        alice.removeMember(group.id, bobMember)
        let mine = try #require(alice.conversation(group.id)?.shared?.settings)
        #expect(mine.version == base.version + 1 && !mine.isMember(bobKeys.publicKey))
        #expect(alice.signedUnread[group.id]?.contains(mine.version) == true)
        // Bob signs another version under that number, on the one before, and one after it.
        var fork = base
        fork.version += 1
        fork.title = "Bob's"
        fork.sign(with: bobKeys)
        var after = fork
        after.version += 1
        after.about = "still here"
        after.sign(with: bobKeys)
        #expect(base.accepts(fork) && fork.accepts(after))
        alice.adoptChain([fork, after], at: try at(alice, group.id))
        #expect(alice.conversation(group.id)?.shared?.settings == mine, "her removal stands")
        #expect(alice.conversation(group.id)?.shared?.settings.isMember(bobKeys.publicKey) == false)
        // Once read to the end, nothing she signed before is given up for a branch handed over later.
        await until([alice, cara]) { alice.signedUnread[group.id] == nil }
        #expect(alice.signedUnread[group.id] == nil)
        #expect(alice.conversation(group.id)?.shared?.settings.isMember(bobKeys.publicKey) == false)
    }

    /// An ask for missed settings is answered by one device, picked from the ask the same way on every device; the next in
    /// line answers only if nobody has after a while (here the first doesn't read the mailbox), and a member's answers
    /// come out of a budget of their own.
    @Test func anAskForMissedSettingsIsAnsweredByOneDevice() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        for m in [alice, bob, cara] { m.settingsAnswerStepIn = 6 }
        let group = alice.startConversation(kind: .group, title: "Crew", members: [bobFP, caraFP])
        await until([alice, bob, cara]) {
            bob.conversation(group.id)?.shared?.joining == false && cara.conversation(group.id)?.shared?.joining == false
        }
        let bobMember = try #require(alice.conversation(group.id)?.members.first { alice.displayName($0) == "Bob" })
        alice.setAdmin(group.id, bobMember, true)
        alice.updateDetails(group.id, title: "Renamed", about: "", avatar: nil)
        await until([alice, bob, cara]) {
            bob.conversation(group.id)?.amAdmin == true && cara.conversation(group.id)?.title == "Renamed"
                && bob.conversation(group.id)?.shared?.settings == alice.conversation(group.id)?.shared?.settings
        }
        let s = try #require(alice.conversation(group.id)?.shared?.settings)
        let caraKey = try #require(cara.memberKeys(nil, group: group.id)).publicKey
        let key = group.id.uuidString + caraKey.hex
        func turn(_ m: AppModel, since: Int) -> Int? {
            m.settingsAnswerTurn(caraKey, since: since, in: s, me: m.memberKeys(nil, group: group.id)?.publicKey ?? Data())
        }
        // Asks after versions that list Cara (nothing before her first is sent to her, which changes the line).
        let one = s.version - 2, two = s.version - 1
        #expect(Set([turn(alice, since: one), turn(bob, since: one)]) == [0, 1], "one first, one next")
        #expect(cara.settingsAnswerTurn(caraKey, since: one, in: s, me: caraKey) == nil, "nobody answers themselves")
        let c = try at(cara, group.id)

        // Both read the mailbox: one answers, and the other, seeing the answer, doesn't.
        cara.data.conversations[c].shared?.settingsAskedAt = nil
        cara.askForSettings(since: one, at: c)
        await until([alice, bob, cara], seconds: 14) { false }
        #expect((alice.settingsAnswered[key]?.count ?? 0) + (bob.settingsAnswered[key]?.count ?? 0) == 1, "one answer")
        let first = turn(alice, since: one) == 0 ? alice : bob
        #expect(first.settingsAnswered[key]?.count == 1, "the first in line")

        // The first in line for the next ask doesn't read the mailbox: the next one answers once its turn comes.
        let firstNext = turn(alice, since: two) == 0 ? alice : bob
        let other = firstNext === alice ? bob : alice
        firstNext.ignoresGroupMailForTests = true
        other.settingsAnswerStepIn = 3
        other.settingsChainsSeen = [:]
        other.settingsAnswered = [:]
        let before = firstNext.settingsAnswered[key]?.count ?? 0
        cara.data.conversations[c].shared?.settingsAskedAt = nil
        cara.askForSettings(since: two, at: c)
        await until([alice, bob, cara], seconds: 20) { other.settingsAnswered[key]?.isEmpty == false }
        #expect(other.settingsAnswered[key]?.count == 1, "the next in line stepped in")
        #expect((firstNext.settingsAnswered[key]?.count ?? 0) == before)
        firstNext.ignoresGroupMailForTests = false

        // Asking again at once gets nothing more from the one who answered: each member has their own budget.
        cara.data.conversations[c].shared?.settingsAskedAt = nil
        other.settingsChainsSeen = [:]
        cara.askForSettings(since: two, at: c)
        await until([alice, bob, cara], seconds: 6) { false }
        #expect(other.settingsAnswered[key]?.count == 1)
    }

    /// Removals this device can't make (or that a more senior member undid) don't wait forever: they would hold up every
    /// new epoch.
    @Test func removalsThisDeviceCantMakeAreLetGo() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        let group = alice.startConversation(kind: .group, title: "Crew", members: [bobFP])
        await until([alice, bob]) { bob.conversation(group.id)?.shared?.joining == false }
        let bobMember = try #require(alice.conversation(group.id)?.members.first { alice.displayName($0) == "Bob" })
        alice.setAdmin(group.id, bobMember, true)
        await until([alice, bob]) { bob.conversation(group.id)?.amAdmin == true }
        // Bob's phone is still watching a removal of Cara it made (she had been in the group), when Alice, the owner, adds
        // her: it leaves her be, rather than take her out again over the owner's choice.
        let caraKey = try #require(cara.memberKeys(nil, group: group.id)).publicKey
        bob.data.conversations[try at(bob, group.id)].shared?.wantRemoved[caraKey.hex] = Date()
        _ = alice.addMembers(group.id, [caraFP])
        await until([alice, bob, cara], seconds: 30) {
            bob.conversation(group.id)?.shared?.settings.isMember(caraKey) == true && cara.conversation(group.id)?.shared?.joining == false
        }
        #expect(bob.conversation(group.id)?.shared?.wantRemoved.isEmpty == true, "let go once the owner added her")
        await settle(alice, bob, cara)
        #expect(alice.conversation(group.id)?.shared?.settings.isMember(caraKey) == true, "Cara is still in")

        // A removal left over from before Cara was made an admin, which Bob may not do: let go too.
        let caraMember = try #require(alice.conversation(group.id)?.members.first { alice.displayName($0) == "Cara" })
        alice.setAdmin(group.id, caraMember, true)
        await until([alice, bob]) { bob.conversation(group.id)?.shared?.settings.admins.contains(caraKey) == true }
        bob.data.conversations[try at(bob, group.id)].shared?.wantRemoved[caraKey.hex] = Date()
        await settle(bob, rounds: 2)
        #expect(bob.conversation(group.id)?.shared?.wantRemoved.isEmpty == true)
        #expect(alice.conversation(group.id)?.shared?.settings.isMember(caraKey) == true)
    }
}
