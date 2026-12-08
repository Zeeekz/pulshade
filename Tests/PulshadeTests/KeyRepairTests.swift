import Testing
import Foundation
@testable import Pulshade

/// Two phones whose keys fall out of step mend on their own, and nothing written meanwhile is lost: the phone that
/// can't open a message asks for new keys, and the sender sends again, on the new keys, everything not yet confirmed.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PULSHADE_RELAY_TEST"] == "1"), .serialized)
struct KeyRepairTests {
    private func makeUser(_ name: String) async throws -> AppModel {
        let model = testModel("pulshade-test")
        try await model.create(identity: .generate(), profile: Profile(name: name), passcode: "test-passcode")
        // No sealed backups: the relay takes only so many an hour from one address, and the backup tests need them.
        model.data.security.keepBackup = false
        return model
    }

    private func until(_ models: [AppModel], seconds: Double = 30, _ done: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end {
            for m in models { await m.syncOnceFully() }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private func received(_ m: AppModel) -> [String] {
        // Not the announcements chat: another suite's test announcements reach every account on the shared test relay.
        m.data.conversations.filter { $0.id != Conversation.announcementsID }.flatMap(\.messages)
            .filter { !$0.isMine && $0.sender != "system" }.map(\.text)
    }

    @Test func keysOutOfStepMendAndNothingIsLost() async throws {
        // The timed resend is pushed far off, so only the mending can bring the lost messages back.
        let savedGaps = AppModel.resendGaps
        AppModel.resendGaps = [3600]
        defer { AppModel.resendGaps = savedGaps }
        // A first ask for new keys lost under a busy test relay is asked again in seconds, not the app's two minutes,
        // which is longer than this test waits.
        AppModel.mendWait = 3
        defer { AppModel.mendWait = 120 }
        let alice = try await makeUser("Alice")
        let bob = try await makeUser("Bob")
        defer { for m in [alice, bob] { m.lock() } }
        _ = try #require(bob.addContact(code: alice.makeInviteCode(), nickname: ""))
        await until([alice, bob]) { alice.contact(bob.fingerprint)?.devices.first?.session != nil }
        let a = alice.startConversation(kind: .direct, title: "", members: [bob.fingerprint])
        let b = bob.startConversation(kind: .direct, title: "", members: [alice.fingerprint])
        alice.send("hello", in: a.id)
        await until([alice, bob]) { received(bob).contains("hello") }
        bob.send("hi", in: b.id)
        await until([alice, bob]) { received(alice).contains("hi") }

        // Bob's phone keeps a copy of its keys, then both talk on (the keys move on), then the old copy comes back.
        let ci = try #require(bob.data.contacts.firstIndex { $0.fingerprint == alice.fingerprint })
        let behind = try #require(bob.data.contacts[ci].devices.first?.session)
        alice.send("one", in: a.id)
        await until([alice, bob]) { received(bob).contains("one") }
        bob.send("two", in: b.id)
        await until([alice, bob]) { received(alice).contains("two") }
        alice.send("three", in: a.id)
        await until([alice, bob]) { received(bob).contains("three") }
        bob.data.contacts[ci].devices[0].session = behind

        // What Alice writes now can't be opened on Bob's side at first.
        alice.send("after 1", in: a.id)
        alice.send("after 2", in: a.id)
        await until([alice, bob], seconds: 60) {
            received(bob).contains("after 1") && received(bob).contains("after 2")
        }
        #expect(received(bob).filter { $0 == "after 1" }.count == 1)
        #expect(received(bob).filter { $0 == "after 2" }.count == 1)
        bob.send("back to normal", in: b.id)
        await until([alice, bob]) { received(alice).contains("back to normal") }
        #expect(received(alice).contains("back to normal"))
        await until([alice, bob]) {
            alice.conversation(a.id)?.messages.filter { $0.isMine }.allSatisfy { $0.status == .delivered || $0.status == .read } == true
        }
        #expect(alice.conversation(a.id)?.messages.filter { $0.isMine }.allSatisfy { $0.status == .delivered || $0.status == .read } == true,
                "every message ticked")
    }

    /// Delivery receipts can't be turned off any more: a phone whose saved settings say "off" (from an older build)
    /// still sends the tick, so the sender stops sending the message again.
    @Test func anOldDeliveryReceiptsOffIsIgnored() async throws {
        let alice = try await makeUser("Alice")
        let bob = try await makeUser("Bob")
        defer { for m in [alice, bob] { m.lock() } }
        var saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(bob.data.security)) as! [String: Any]
        saved["deliveryReceipts"] = false
        saved["readReceipts"] = false
        bob.data.security = try JSONDecoder().decode(SecuritySettings.self, from: JSONSerialization.data(withJSONObject: saved))
        #expect(bob.data.security.readReceipts == false, "read receipts are still a choice")
        _ = try #require(bob.addContact(code: alice.makeInviteCode(), nickname: ""))
        await until([alice, bob]) { alice.contact(bob.fingerprint)?.devices.first?.session != nil }
        let a = alice.startConversation(kind: .direct, title: "", members: [bob.fingerprint])
        alice.send("tick please", in: a.id)
        await until([alice, bob]) { alice.conversation(a.id)?.messages.first { $0.isMine }?.status == .delivered }
        #expect(alice.conversation(a.id)?.messages.first { $0.isMine }?.status == .delivered)
        #expect(received(bob) == ["tick please"])
    }

    private func link(_ m: AppModel, to other: AppModel) -> DeviceLink? { m.contact(other.fingerprint)?.devices.first }

    /// Leaves `m` with no keys for `other`, as a phone whose keys went out of step finds itself: its next sync repairs.
    private func loseKeys(_ m: AppModel, for other: AppModel) throws {
        let i = try #require(m.data.contacts.firstIndex { $0.fingerprint == other.fingerprint })
        m.data.contacts[i].devices[0].session = nil
        m.data.contacts[i].devices[0].needsKeys = true
    }

    /// Both phones repair their keys at the same moment, one on the spare the other left and the other by asking (it
    /// found no spare): the answer to the spare and the ask cross on the way. Both must end on the same keys, with no
    /// second repair, whichever of the two answers is read first.
    @Test(arguments: [false, true])
    func aRepairOnASpareThatCrossesTheFriendsOwnAskEndsOnTheSameKeys(spareAnswerLast: Bool) async throws {
        let alice = try await makeUser("Alice")
        let bob = try await makeUser("Bob")
        defer { for m in [alice, bob] { m.lock() } }
        _ = try #require(bob.addContact(code: alice.makeInviteCode(), nickname: ""))
        await until([alice, bob]) { link(alice, to: bob)?.session != nil && link(bob, to: alice)?.session?.canSend == true }
        let a = alice.startConversation(kind: .direct, title: "", members: [bob.fingerprint])
        let b = bob.startConversation(kind: .direct, title: "", members: [alice.fingerprint])
        alice.send("hello", in: a.id)
        await until([alice, bob]) { received(bob).contains("hello") }
        bob.send("hi", in: b.id)
        await until([alice, bob]) { received(alice).contains("hi") }
        // Bob leaves Alice a spare. Alice leaves him none.
        bob.tendSparesNow()
        await until([bob], seconds: 10) { bob.contact(alice.fingerprint)?.spare?.publishedAt != nil }
        #expect(bob.contact(alice.fingerprint)?.spare?.publishedAt != nil, "Bob left a spare for Alice")
        // Receipts for the two messages go a few seconds after they arrive: nothing else of Alice's is on its way.
        await until([alice, bob], seconds: 7) { false }

        // From here nothing of Alice's reaches Bob: it is still on its way. What comes first is her answer to his spare.
        let fromAlice = try #require(bob.contact(alice.fingerprint)?.receiveKey)
        var onTheWay: [Data] = []
        bob.holdMail = { envelope in
            if envelope.receiveKey == fromAlice, !onTheWay.contains(envelope.blob) { onTheWay.append(envelope.blob) }
            return true
        }
        // Alice repairs on Bob's spare.
        try loseKeys(alice, for: bob)
        await until([alice], seconds: 15) { link(alice, to: bob)?.spareTakenAt != nil }
        #expect(link(alice, to: bob)?.session?.canSend == true, "Alice is on the keys his spare opens")
        try #require(link(alice, to: bob)?.spareTakenAt != nil)
        await until([alice, bob], seconds: 2) { false }
        let spareAnswer = try #require(onTheWay.first, "her answer is waiting for Bob")
        // A moment later Bob repairs too, before her answer has reached him. He finds no spare, so he asks.
        try loseKeys(bob, for: alice)
        await until([bob], seconds: 15) { link(bob, to: alice)?.handshake != nil }
        let ask = try #require(link(bob, to: alice)?.handshake?.publicEphemeral)
        // His ask was sent after she answered his spare, so she takes it and moves to the keys it opens.
        await until([alice, bob], seconds: 15) { link(alice, to: bob)?.acceptedHello == ask }
        try #require(link(alice, to: bob)?.acceptedHello == ask, "Alice took Bob's ask")

        // Now both of her answers reach Bob, in one order or the other.
        if spareAnswerLast {
            bob.holdMail = { $0.blob == spareAnswer }
            await until([alice, bob], seconds: 3) { false }
        }
        bob.holdMail = nil
        alice.send("from alice", in: a.id)
        bob.send("from bob", in: b.id)
        await until([alice, bob]) { received(bob).contains("from alice") && received(alice).contains("from bob") }
        #expect(received(bob).contains("from alice"))
        #expect(received(alice).contains("from bob"))
        // Once everything on its way has arrived, they still read each other.
        await until([alice, bob], seconds: 3) { false }
        alice.send("alice again", in: a.id)
        bob.send("bob again", in: b.id)
        await until([alice, bob]) { received(bob).contains("alice again") && received(alice).contains("bob again") }
        #expect(received(bob).contains("alice again"))
        #expect(received(alice).contains("bob again"))
        await until([alice, bob], seconds: 3) { false }
        // And on the keys Bob's ask opened, without either of them having had to repair again.
        #expect(link(alice, to: bob)?.acceptedHello == ask, "Alice is still on the keys Bob's ask opened")
        #expect(link(bob, to: alice)?.acceptedHello == nil, "Alice never had to ask Bob")
        #expect(link(bob, to: alice)?.handshake == nil && link(alice, to: bob)?.handshake == nil, "nothing is still being asked")
        #expect(alice.unreadable.isEmpty && bob.unreadable.isEmpty)
    }

    /// Both phones repair at the same moment, each on the spare the other left: the two answers cross. Both end on
    /// the same keys and can read each other.
    @Test func repairsOnEachOthersSparesAtTheSameMomentEndOnTheSameKeys() async throws {
        let alice = try await makeUser("Alice")
        let bob = try await makeUser("Bob")
        defer { for m in [alice, bob] { m.lock() } }
        _ = try #require(bob.addContact(code: alice.makeInviteCode(), nickname: ""))
        await until([alice, bob]) { link(alice, to: bob)?.session != nil && link(bob, to: alice)?.session?.canSend == true }
        let a = alice.startConversation(kind: .direct, title: "", members: [bob.fingerprint])
        let b = bob.startConversation(kind: .direct, title: "", members: [alice.fingerprint])
        alice.send("hello", in: a.id)
        await until([alice, bob]) { received(bob).contains("hello") }
        bob.send("hi", in: b.id)
        await until([alice, bob]) { received(alice).contains("hi") }
        alice.tendSparesNow()
        bob.tendSparesNow()
        await until([alice, bob], seconds: 10) {
            bob.contact(alice.fingerprint)?.spare?.publishedAt != nil && alice.contact(bob.fingerprint)?.spare?.publishedAt != nil
        }
        try #require(bob.contact(alice.fingerprint)?.spare?.publishedAt != nil && alice.contact(bob.fingerprint)?.spare?.publishedAt != nil)
        await until([alice, bob], seconds: 3) { false }

        // Neither hears from the other while both repair.
        alice.holdMail = { _ in true }
        bob.holdMail = { _ in true }
        try loseKeys(alice, for: bob)
        try loseKeys(bob, for: alice)
        await until([alice, bob], seconds: 15) { link(alice, to: bob)?.spareTakenAt != nil && link(bob, to: alice)?.spareTakenAt != nil }
        try #require(link(alice, to: bob)?.spareTakenAt != nil && link(bob, to: alice)?.spareTakenAt != nil, "each took the other's spare")
        await until([alice, bob], seconds: 2) { false }
        alice.holdMail = nil
        bob.holdMail = nil
        alice.send("from alice", in: a.id)
        bob.send("from bob", in: b.id)
        var outOfStep = false
        await until([alice, bob]) {
            outOfStep = outOfStep || !alice.unreadable.isEmpty || !bob.unreadable.isEmpty
            return received(bob).contains("from alice") && received(alice).contains("from bob")
        }
        #expect(received(bob).contains("from alice"))
        #expect(received(alice).contains("from bob"))
        #expect(!outOfStep, "nothing either wrote was unreadable to the other")
        #expect(link(bob, to: alice)?.handshake == nil && link(alice, to: bob)?.handshake == nil, "nothing had to be asked")
    }

    /// Two friends with a chat that works both ways, each with the other's chat open.
    private func friends() async throws -> (alice: AppModel, bob: AppModel, a: UUID, b: UUID) {
        let alice = try await makeUser("Alice")
        let bob = try await makeUser("Bob")
        _ = try #require(bob.addContact(code: alice.makeInviteCode(), nickname: ""))
        await until([alice, bob]) { link(alice, to: bob)?.session != nil && link(bob, to: alice)?.session?.canSend == true }
        let a = alice.startConversation(kind: .direct, title: "", members: [bob.fingerprint])
        let b = bob.startConversation(kind: .direct, title: "", members: [alice.fingerprint])
        alice.send("hello", in: a.id)
        await until([alice, bob]) { received(bob).contains("hello") }
        bob.send("hi", in: b.id)
        await until([alice, bob]) { received(alice).contains("hi") }
        return (alice, bob, a.id, b.id)
    }

    /// Closes and opens the app: keys kept in memory to read what was still on its way (the ones a repair replaced)
    /// are gone, so only the keys each chat is really on are left.
    private func reopen(_ m: AppModel) async throws {
        m.lock()
        try #require(await m.unlock(passcode: "test-passcode"))
    }

    /// Each writes to the other, and both arrive. Whether anything was unreadable on the way: keys out of step, which
    /// a repair then had to mend.
    private func talk(_ alice: AppModel, _ bob: AppModel, _ a: UUID, _ b: UUID, _ text: String) async -> Bool {
        alice.send("alice \(text)", in: a)
        bob.send("bob \(text)", in: b)
        var outOfStep = false
        await until([alice, bob]) {
            outOfStep = outOfStep || !alice.unreadable.isEmpty || !bob.unreadable.isEmpty
            return received(bob).contains("alice \(text)") && received(alice).contains("bob \(text)")
        }
        #expect(received(bob).contains("alice \(text)"))
        #expect(received(alice).contains("bob \(text)"))
        // Everything on its way (receipts, a repair's own mail) has arrived.
        await until([alice, bob], seconds: 3) {
            outOfStep = outOfStep || !alice.unreadable.isEmpty || !bob.unreadable.isEmpty
            return false
        }
        return outOfStep
    }

    /// The crossing above (Alice repairs on Bob's spare, Bob asks), with both of Alice's answers stamped in the same
    /// second (the stamps are whole seconds) and reaching Bob the wrong way round: the answer to his ask first, the
    /// answer to his spare last. Neither stamp is older than the other, so the times can't say which keys she is on.
    /// She answered the spare first (she takes a spare only with no keys at all, and had keys once she'd answered his
    /// ask), so Bob must stay on the keys his ask opened, as she is. Either with only her answer to the spare late, so
    /// that what she wrote on the spare's keys gets to him before he has any keys for it, or with that late as well.
    @Test(arguments: [false, true])
    func answersStampedInTheSameSecondThatArriveTheWrongWayRoundEndOnTheSameKeys(onlyTheAnswerIsLate: Bool) async throws {
        // Three things have to fall in one second (her answer to the spare, his ask, her answer to it), which a busy
        // machine doesn't always manage: a round where they didn't is run again with two new accounts.
        for round in 1...6 {
            if try await sameSecondAnswersTheWrongWayRound(onlyTheAnswerIsLate: onlyTheAnswerIsLate) { return }
            print("answersStampedInTheSameSecond: round \(round) was not in one second, again")
        }
        Issue.record("in six rounds the two answers were never stamped in the same second")
    }

    /// One round of the test above. False when the two answers weren't stamped in the same second, so nothing was shown.
    private func sameSecondAnswersTheWrongWayRound(onlyTheAnswerIsLate: Bool) async throws -> Bool {
        let (alice, bob, a, b) = try await friends()
        defer { for m in [alice, bob] { m.lock() } }
        // Bob leaves Alice a spare. Alice leaves him none.
        bob.tendSparesNow()
        await until([bob], seconds: 10) { bob.contact(alice.fingerprint)?.spare?.publishedAt != nil }
        try #require(bob.contact(alice.fingerprint)?.spare?.publishedAt != nil, "Bob left a spare for Alice")
        // Receipts for the two messages go a few seconds after they arrive: nothing else is on its way.
        await until([alice, bob], seconds: 7) { false }

        // From here neither hears from the other until the test says so.
        let fromAlice = try #require(bob.contact(alice.fingerprint)?.receiveKey)
        let fromBob = try #require(alice.contact(bob.fingerprint)?.receiveKey)
        var toBob: [Data] = []
        var toAlice: [RelayEnvelope] = []
        bob.holdMail = { envelope in
            if envelope.receiveKey == fromAlice, !toBob.contains(envelope.blob) { toBob.append(envelope.blob) }
            return true
        }
        alice.holdMail = { envelope in
            if envelope.receiveKey == fromBob, !toAlice.contains(where: { $0.blob == envelope.blob }) { toAlice.append(envelope) }
            return true
        }
        // At the start of a second, both repair: Alice on Bob's spare, Bob (who finds no spare) by asking.
        func second(_ date: Date) -> Int { Int(date.timeIntervalSince1970.rounded(.down)) }
        let into = RelayClock.now.timeIntervalSince1970.truncatingRemainder(dividingBy: 1)
        try await Task.sleep(for: .milliseconds(Int((1.02 - into) * 1000)))
        let started = second(RelayClock.now)
        try loseKeys(bob, for: alice)
        try loseKeys(alice, for: bob)
        while second(RelayClock.now) == started,
              link(alice, to: bob)?.spareTakenAt == nil || link(bob, to: alice)?.handshake == nil || toAlice.isEmpty {
            await bob.syncOnceFully()
            await alice.syncOnceFully()
        }
        guard let taken = link(alice, to: bob)?.spareTakenAt, let ask = link(bob, to: alice)?.handshake?.publicEphemeral,
              let hello = toAlice.first else { return false }
        // His ask reaches her in the second she answered his spare in, and she answers it in that second too.
        let sealedBefore = Set(alice.data.outbox.map(\.blob))
        let holding = alice.holdMail
        alice.holdMail = nil
        alice.receive(hello)
        alice.holdMail = holding
        let sealedNow = alice.data.outbox.map(\.blob).filter { !sealedBefore.contains($0) }
        guard second(RelayClock.now) == started, second(taken) == started else { return false }
        guard link(alice, to: bob)?.acceptedHello == ask else { return false }
        let askAnswer = try #require(sealedNow.first, "her answer to his ask is on its way")

        // Both of her answers are on their way to Bob. The one to his spare was sent first, and then what she had to
        // say on the keys it opens.
        await until([alice, bob], seconds: 3) { false }
        let spareAnswer = try #require(toBob.first, "her answer to his spare is waiting for Bob")
        let afterSpare = try #require(toBob.firstIndex(of: askAnswer), "her answer to his ask is waiting for Bob")
        try #require(afterSpare > 0)
        // Her answer to his ask gets to him first.
        let late = onlyTheAnswerIsLate ? [spareAnswer] : Array(toBob[..<afterSpare])
        bob.holdMail = { late.contains($0.blob) }
        await until([alice, bob], seconds: 15) { link(bob, to: alice)?.handshake == nil && link(bob, to: alice)?.session != nil }
        try #require(link(bob, to: alice)?.sessionAskAt != nil, "Bob is on the keys his ask opened")
        // Stamped in the second she answered his spare in: otherwise this round showed nothing.
        guard let answered = link(bob, to: alice)?.answeredAt, second(answered) == started else { return false }
        var outOfStep = false
        await until([alice, bob], seconds: 2) {
            outOfStep = outOfStep || !bob.unreadable.isEmpty
            return false
        }
        // Then her answer to his spare, the older of the two, with the same stamp.
        bob.holdMail = nil
        alice.holdMail = nil
        await until([alice, bob], seconds: 3) {
            outOfStep = outOfStep || !alice.unreadable.isEmpty || !bob.unreadable.isEmpty
            return false
        }

        outOfStep = await talk(alice, bob, a, b, "one") || outOfStep
        #expect(link(bob, to: alice)?.sessionAskAt != nil, "Bob is still on the keys his ask opened")
        #expect(link(alice, to: bob)?.acceptedHello == ask, "Alice is still on the keys Bob's ask opened")
        // Without the keys each kept in memory from before, they still read each other.
        try await reopen(alice)
        try await reopen(bob)
        outOfStep = await talk(alice, bob, a, b, "two") || outOfStep
        #expect(!outOfStep, "nothing either wrote was unreadable to the other")
        #expect(link(bob, to: alice)?.sessionAskAt != nil, "Bob is still on the keys his ask opened")
        #expect(link(alice, to: bob)?.acceptedHello == ask, "Alice is still on the keys Bob's ask opened")
        #expect(link(bob, to: alice)?.acceptedHello == nil, "Alice never had to ask Bob")
        #expect(link(bob, to: alice)?.handshake == nil && link(alice, to: bob)?.handshake == nil, "nothing is still being asked")
        return true
    }

    /// Bob repairs on the spare Alice left, and his answer is slow to reach her. Before it has, he repairs again, by
    /// asking this time (no spare is left), and his ask gets to her first: she takes it and both move to the keys it
    /// opens. Then his older answer to her spare arrives. It must not put her back on the spare's keys, which he has
    /// moved on from.
    @Test func anOldAnswerToASpareThatArrivesAfterTheirLaterAskWasTakenChangesNothing() async throws {
        let (alice, bob, a, b) = try await friends()
        defer { for m in [alice, bob] { m.lock() } }
        // Alice leaves Bob a spare, one. Bob leaves her none.
        alice.tendSparesNow()
        await until([alice], seconds: 10) { alice.contact(bob.fingerprint)?.spare?.publishedAt != nil }
        try #require(alice.contact(bob.fingerprint)?.spare?.publishedAt != nil, "Alice left a spare for Bob")
        // Receipts for the two messages go a few seconds after they arrive: nothing else of Bob's is on its way.
        await until([alice, bob], seconds: 7) { false }

        // From here nothing of Bob's reaches Alice: it is still on its way.
        let fromBob = try #require(alice.contact(bob.fingerprint)?.receiveKey)
        var onTheWay: [Data] = []
        alice.holdMail = { envelope in
            if envelope.receiveKey == fromBob, !onTheWay.contains(envelope.blob) { onTheWay.append(envelope.blob) }
            return true
        }
        // Bob repairs on Alice's spare.
        try loseKeys(bob, for: alice)
        await until([bob], seconds: 15) { link(bob, to: alice)?.spareTakenAt != nil }
        try #require(link(bob, to: alice)?.spareTakenAt != nil, "Bob took Alice's spare")
        // His answer, and what he wrote on the keys it opens, wait for Alice. More than a second passes.
        await until([alice, bob], seconds: 3) { false }
        let early = onTheWay
        try #require(!early.isEmpty, "his answer to her spare is waiting for Alice")
        // Bob repairs again. The spare is gone, so he asks.
        try loseKeys(bob, for: alice)
        await until([bob], seconds: 15) { link(bob, to: alice)?.handshake != nil }
        let ask = try #require(link(bob, to: alice)?.handshake?.publicEphemeral, "Bob asked for new keys")
        // His ask gets to her before the answer he sent earlier: she takes it, and he gets her answer.
        alice.holdMail = { early.contains($0.blob) }
        await until([alice, bob], seconds: 15) {
            link(alice, to: bob)?.acceptedHello == ask && link(bob, to: alice)?.handshake == nil && link(bob, to: alice)?.session != nil
        }
        try #require(link(alice, to: bob)?.acceptedHello == ask, "Alice took Bob's ask")
        try #require(link(bob, to: alice)?.sessionAskAt != nil, "Bob is on the keys his ask opened")
        #expect(alice.unreadable.isEmpty && link(alice, to: bob)?.handshake == nil, "Alice had nothing to repair")
        await until([alice, bob], seconds: 2) { false }

        // Now his old answer to her spare arrives, with what he wrote on its keys.
        alice.holdMail = nil
        await until([alice, bob], seconds: 3) { false }
        var outOfStep = await talk(alice, bob, a, b, "one")
        #expect(link(alice, to: bob)?.acceptedHello == ask, "Alice is still on the keys Bob's ask opened")
        // Without the keys each kept in memory from before, they still read each other.
        try await reopen(alice)
        try await reopen(bob)
        outOfStep = await talk(alice, bob, a, b, "two") || outOfStep
        #expect(!outOfStep, "nothing either wrote was unreadable to the other")
        #expect(link(alice, to: bob)?.acceptedHello == ask, "Alice is still on the keys Bob's ask opened")
        #expect(link(bob, to: alice)?.sessionAskAt != nil, "Bob is still on the keys his ask opened")
        #expect(link(alice, to: bob)?.sessionAskAt == nil, "Alice never had to ask Bob")
        #expect(link(bob, to: alice)?.handshake == nil && link(alice, to: bob)?.handshake == nil, "nothing is still being asked")
    }
}
