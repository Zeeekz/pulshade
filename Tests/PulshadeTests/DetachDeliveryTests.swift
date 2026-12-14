import Testing
import Foundation
@testable import Pulshade

/// Mail on its way to a phone while it is wiped (Detach) and recovered: none of it may go missing.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PULSHADE_RELAY_TEST"] == "1"), .serialized)
struct DetachDeliveryTests {
    private func makeUser(_ name: String) async throws -> AppModel {
        let model = testModel("pulshade-detach-mail")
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

    /// A real Detach, then the account recovered from its backup on what is, to everyone else, a new phone.
    private func wipeAndRecover(_ model: AppModel, whileGone: () async throws -> Void = {}) async throws -> AppModel {
        let seed = try #require(model.identity?.seed)
        try await model.detach(recoveryCode: model.recoveryCode)
        try await whileGone()
        let fresh = testModel("pulshade-detach-mail")
        guard case let .found(backup) = await fresh.backup(of: try Identity(seed: seed)) else { throw CocoaError(.fileNoSuchFile) }
        try await Task.sleep(for: .seconds(1.1))
        try await fresh.restore(seed: seed, passcode: "new-device", from: backup)
        return fresh
    }

    private func texts(_ model: AppModel, _ id: UUID? = nil) -> [String] {
        model.data.conversations.filter { id == nil ? $0.kind == .direct : $0.id == id }.flatMap(\.messages).map(\.text)
    }

    /// Sent while the phone was gone, and sent again by the timer moments before it came back: new keys alone didn't send it
    /// once more (it had only just gone), and then the chat, with it inside, was cleared for the recovered account.
    @Test func aMessageSentAgainJustBeforeTheyCameBackStillArrives() async throws {
        let zee = try await makeUser("Zee"), bob = try await makeUser("Bob")
        defer { for m in [zee, bob] { m.lock() } }
        _ = try #require(bob.addContact(code: zee.makeInviteCode(), nickname: ""))
        await settle(zee, bob)
        let chat = bob.startConversation(kind: .direct, title: "", members: [try #require(zee.identity?.fingerprint)])
        bob.send("before", in: chat.id)
        await settle(zee, bob)
        let back = try await wipeAndRecover(zee) {
            bob.send("while you were gone", in: chat.id)
            await settle(bob)
            let gaps = AppModel.resendGaps
            AppModel.resendGaps = [0]
            bob.resendUnconfirmedMessages(dueOnly: true)
            AppModel.resendGaps = gaps
            await settle(bob)
        }
        defer { back.lock() }
        await until([back, bob], seconds: 15) { texts(back).contains("while you were gone") }
        #expect(texts(back).filter { $0 == "while you were gone" }.count == 1)
    }

    /// Posts in a group from before, during and after the time a member's phone was gone.
    @Test func groupPostsAroundADetachAllArrive() async throws {
        let alice = try await makeUser("Alice"), bob = try await makeUser("Bob"), cara = try await makeUser("Cara")
        defer { for m in [alice, bob, cara] { m.lock() } }
        for m in [bob, cara] { _ = try #require(m.addContact(code: alice.makeInviteCode(), nickname: "")) }
        await settle(alice, bob, cara)
        let members = alice.visibleContacts.map(\.fingerprint)
        for fp in members { alice.send("hi", in: alice.startConversation(kind: .direct, title: "", members: [fp]).id) }
        await settle(alice, bob, cara)
        for m in [bob, cara] { if let c = m.data.conversations.first(where: { $0.kind == .direct }) { m.send("hey", in: c.id) } }
        await settle(alice, bob, cara)
        let id = alice.startConversation(kind: .group, title: "Night owls", members: members).id
        await until([alice, bob, cara]) {
            bob.conversation(id)?.shared?.joining == false && cara.conversation(id)?.shared?.joining == false && alice.conversation(id)?.members.count == 2
        }
        bob.send("read before", in: id)
        await until([alice, bob, cara]) { texts(cara, id).contains("read before") }

        // Cara's phone is asleep for these, then wiped.
        bob.send("bob asleep", in: id); alice.send("alice asleep", in: id)
        await settle(alice, bob)
        let back = try await wipeAndRecover(cara) {
            bob.send("bob gone", in: id); alice.send("alice gone", in: id)
            await settle(alice, bob)
        }
        defer { back.lock() }
        bob.send("bob after", in: id); alice.send("alice after", in: id)
        let wanted = ["bob asleep", "alice asleep", "bob gone", "alice gone", "bob after", "alice after"]
        await until([back, alice, bob], seconds: 30) { wanted.allSatisfy { texts(back, id).contains($0) } }
        let got = texts(back, id)
        for text in wanted { #expect(got.filter { $0 == text }.count == 1, "\(text)") }
        await until([back, alice, bob], seconds: 10) { back.conversation(id)?.shared?.heldMail?.isEmpty != false }
        #expect(back.conversation(id)?.shared?.heldMail?.isEmpty != false, "and nothing is left waiting, to be asked for again")
    }

    /// Their phone is wiped with your message still on its way: the chat is cleared on yours, but not that message.
    @Test func clearingTheChatLeavesWhatHasNotArrived() async throws {
        let zee = try await makeUser("Zee"), bob = try await makeUser("Bob")
        defer { for m in [zee, bob] { m.lock() } }
        _ = try #require(bob.addContact(code: zee.makeInviteCode(), nickname: ""))
        await settle(zee, bob)
        let chat = bob.startConversation(kind: .direct, title: "", members: [try #require(zee.identity?.fingerprint)])
        bob.send("arrived", in: chat.id)
        await until([zee, bob]) { texts(zee) == ["arrived"] && bob.conversation(chat.id)?.messages.first?.status == .delivered }
        bob.send("on its way", in: chat.id)
        await settle(bob, rounds: 2)
        await zee.detachNow()
        await settle(bob)
        #expect(texts(bob) == ["on its way"])
    }

    /// A copy of an old message goes after what was written since, so it must never be left behind by what removes the
    /// message: it would get there after the unsend, or bring back a chat that was deleted.
    @Test(arguments: [false, true]) func whatIsRemovedTakesItsWaitingCopyAlong(wholeChat: Bool) async throws {
        let zee = try await makeUser("Zee"), bob = try await makeUser("Bob")
        defer { for m in [zee, bob] { m.lock() } }
        _ = try #require(bob.addContact(code: zee.makeInviteCode(), nickname: ""))
        await settle(zee, bob)
        let chat = bob.startConversation(kind: .direct, title: "", members: [try #require(zee.identity?.fingerprint)])
        bob.send("stays", in: chat.id)
        await settle(zee, bob)
        bob.send("taken back", in: chat.id)
        await settle(bob, rounds: 2)
        let gaps = AppModel.resendGaps
        AppModel.resendGaps = [0]
        bob.resendUnconfirmedMessages(dueOnly: true)
        AppModel.resendGaps = gaps
        let id = try #require(bob.conversation(chat.id)?.messages.last?.id)
        #expect(bob.data.outbox.contains { $0.resendOf == id }, "a copy is waiting to go")
        if wholeChat { bob.delete(chat.id) } else { bob.unsend(id, in: chat.id) }
        #expect(!bob.data.outbox.contains { $0.resendOf == id })
        await settle(bob, zee)
        #expect(texts(zee) == (wholeChat ? [] : ["stays"]))
    }

    /// Deleting a chat straight after reading it: their copy goes too, and their message doesn't come back.
    @Test func deletingAChatTellsThemWhatArrivedFirst() async throws {
        let zee = try await makeUser("Zee"), bob = try await makeUser("Bob")
        defer { for m in [zee, bob] { m.lock() } }
        _ = try #require(bob.addContact(code: zee.makeInviteCode(), nickname: ""))
        await settle(zee, bob)
        let chat = bob.startConversation(kind: .direct, title: "", members: [try #require(zee.identity?.fingerprint)])
        bob.send("read and gone", in: chat.id)
        await settle(bob, rounds: 2)
        await zee.syncOnceFully()
        let theirs = try #require(zee.data.conversations.first { $0.kind == .direct })
        #expect(theirs.messages.map(\.text) == ["read and gone"])
        zee.delete(theirs.id)
        await settle(zee, bob)
        #expect(texts(bob).isEmpty && texts(zee).isEmpty)
    }

    /// A reply still on its way stays when they clear the chat, but not its copy of the words it quoted.
    @Test func aReplyThatStaysKeepsNothingOfWhatWasCleared() async throws {
        let zee = try await makeUser("Zee"), bob = try await makeUser("Bob")
        defer { for m in [zee, bob] { m.lock() } }
        _ = try #require(bob.addContact(code: zee.makeInviteCode(), nickname: ""))
        await settle(zee, bob)
        let chat = zee.startConversation(kind: .direct, title: "", members: [try #require(bob.identity?.fingerprint)])
        zee.send("a secret", in: chat.id)
        await settle(zee, bob)
        let b = try #require(bob.data.conversations.firstIndex { $0.kind == .direct })
        let quoted = try #require(bob.data.conversations[b].messages.first)
        bob.send("what?", in: bob.data.conversations[b].id)
        await settle(bob, rounds: 1)
        let m = try #require(bob.data.conversations[b].messages.indices.last)
        bob.data.conversations[b].messages[m].reply = ReplyRef(id: quoted.id, author: quoted.sender, snippet: "a secret", picture: nil)
        zee.delete(chat.id)
        await settle(zee, bob, rounds: 2)
        for message in bob.data.conversations.filter({ $0.kind == .direct }).flatMap(\.messages) {
            #expect(message.reply?.snippet != "a secret")
        }
    }
}
