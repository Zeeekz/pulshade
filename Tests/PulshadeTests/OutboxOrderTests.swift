import Testing
import Foundation
import CryptoKit
@testable import Pulshade

/// What may leave and when, and what is kept or let go of on the way: nothing sealed leaves before the keys behind it are on
/// the disk, a lock loses nothing, and what was set to go later isn't lost with a chat the other person cleared.
@MainActor
@Suite(.serialized) struct OutboxOrderTests {
    private func makeModel() async throws -> AppModel {
        let model = testModel("pulshade-outbox-order")
        try await model.create(identity: .generate(), profile: Profile(name: "Me"), passcode: "test-passcode")
        model.data.relay = "http://127.0.0.1:9"  // nothing listens here
        return model
    }

    private func makeContact(_ name: String = "Them", persona: UUID? = nil, takesSpares: Bool = false, identity: Identity = .generate()) -> Contact {
        var contact = Contact(fingerprint: identity.fingerprint, name: name, signingKey: identity.card.signing,
                              agreementKey: identity.card.agreement, sendID: Mailbox.make().sendID, receiveKey: Mailbox.make().receiveKey,
                              device: Data([1, 2, 3]))
        contact.pq = identity.pq.pin
        contact.persona = persona
        contact.devices[0].takesSpares = takesSpares ? true : nil
        return contact
    }

    // MARK: Nothing leaves before it is on the disk

    /// Something sealed with no save of its own (a receipt, say) is written before it may go, and what is sealed while that
    /// write is under way waits for a pass of its own.
    @Test func whatIsSealedIsOnTheDiskBeforeItMayLeave() async throws {
        let model = try await makeModel()
        defer { model.saveDelayForTesting = 0; model.lock() }
        let first = makeContact("First"), second = makeContact("Second")
        model.data.contacts = [first, second]
        model.save()
        model.settleSaves()
        model.saveDelayForTesting = 0.5

        let before = model.sealsMade
        model.sendDirect(.receipt(ids: [UUID()]), to: first)
        #expect(model.sealsMade > before)
        let early = Set(model.data.outbox.map(\.id))
        #expect(!early.isEmpty)
        let begun = model.saveWritesBegun
        async let answer = model.stateIsOnDiskBeforeSending()
        // While that write is held: more is sealed, which it can't have in it.
        try await Task.sleep(for: .milliseconds(100))
        model.sendDirect(.receipt(ids: [UUID()]), to: second)
        let late = Set(model.data.outbox.map(\.id)).subtracting(early)
        #expect(!late.isEmpty)
        // Looked at here, before anything else runs: the upkeep may be sending it itself a moment later.
        #expect(model.sealedSince(early), "and waiting for the next pass")
        let ready = try #require(await answer)
        #expect(model.saveWritesBegun > begun, "a write was started for it")
        #expect(early.isSubset(of: ready))
        #expect(ready.isDisjoint(with: late), "sealed after the state was taken")
    }

    @Test func nothingSealedMayLeaveWhenItCantBeWritten() async throws {
        let model = try await makeModel()
        defer { model.failSavesForTesting = false; model.lock() }
        let them = makeContact()
        model.data.contacts = [them]
        model.save()
        model.settleSaves()
        model.failSavesForTesting = true
        model.sendDirect(.receipt(ids: [UUID()]), to: them)
        #expect(await model.stateIsOnDiskBeforeSending() == nil)
        model.failSavesForTesting = false
        #expect(await model.stateIsOnDiskBeforeSending()?.isEmpty == false)
    }

    // MARK: Mail waiting for keys

    /// Bounded by bytes, not only by how many, and one person's can't push out another's.
    @Test func mailWaitingForKeysIsBoundedByBytes() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let flood = Data(repeating: 1, count: 32), friend = Data(repeating: 2, count: 32)
        model.holdForKeys(RelayEnvelope(receiveKey: friend, id: 1, blob: Data(repeating: 9, count: 1_000)))
        for n in 0..<20 { model.holdForKeys(RelayEnvelope(receiveKey: flood, id: UInt64(n), blob: Data(repeating: UInt8(n + 10), count: 1_048_576))) }
        let held = model.data.awaitingKeys ?? []
        #expect(held.reduce(0) { $0 + $1.blob.count } <= AppModel.maxHeldMailBytes)
        #expect(held.contains { $0.receiveKey == friend })
        #expect(held.last?.blob.first == 29, "the newest stays")
        #expect(!held.contains { $0.blob.first == 10 }, "the oldest went")
    }

    // MARK: Locking

    /// A lock while a friend's spare key is being fetched: after the next unlock their device is asked for keys again.
    @Test func aLockWhileKeysAreFetchedDoesntStopThemBeingSetUp() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let them = makeContact(takesSpares: true)
        model.data.contacts = [them]
        model.sendDirect(.reaction(message: UUID(), emoji: "👍"), to: them)
        #expect(!model.sparesFetching.isEmpty)
        model.lock()
        #expect(model.sparesFetching.isEmpty)
        // Whatever the fetch comes back with, it leaves no mark behind.
        try await Task.sleep(for: .seconds(1))
        #expect(model.sparesFetching.isEmpty)
        #expect(await model.unlock(passcode: "test-passcode"))
        for _ in 0..<150 where model.data.contacts.first?.devices.first?.handshake == nil { try await Task.sleep(for: .milliseconds(100)) }
        #expect(model.data.contacts.first?.devices.first?.handshake != nil)
    }

    /// A message read just before the lock: the friend is still told, once Pulshade is open again.
    @Test func aLockKeepsReceiptsThatWereWaiting() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let them = makeContact()
        model.data.contacts = [them]
        let id = UUID()
        model.queueReceipt(id, to: them, read: true)
        model.lock()
        #expect(await model.unlock(passcode: "test-passcode"))
        let waiting = model.data.contacts.first?.devices.first?.pending.map(\.payload) ?? []
        #expect(waiting.contains(.receipt(ids: [id], read: true)))
    }

    // MARK: Messages set to go later

    @Test func aChatTheyClearKeepsWhatIsSetToGoLater() throws {
        let model = AppModel.demo()
        let c = try #require(model.data.conversations.first { $0.kind == .direct && model.canPost(in: $0) })
        let them = try #require(c.members.first)
        let now = Date()
        #expect(model.schedule("happy birthday", at: now.addingTimeInterval(600), in: c.id, now: now))
        model.handle(.chatDeleted(conversation: nil), from: them, persona: c.persona, device: Data())
        #expect(model.conversation(c.id) != nil)
        #expect(model.scheduled(in: c.id).map(\.text) == ["happy birthday"])
        model.scheduledTick(now: now.addingTimeInterval(601))
        #expect(model.conversation(c.id)?.messages.last?.text == "happy birthday")
    }

    @Test func aChatYouDeleteTakesWhatWasSetToGoLaterAlong() throws {
        let model = AppModel.demo()
        let c = try #require(model.data.conversations.first { $0.kind == .direct && model.canPost(in: $0) })
        let now = Date()
        #expect(model.schedule("never mind", at: now.addingTimeInterval(600), in: c.id, now: now))
        model.delete(c.id)
        #expect(model.conversation(c.id) == nil && model.data.scheduled == nil)
    }

    // MARK: Two personas, one person

    @Test func aNicknameAndACheckBelongToOnePersona() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let persona = try #require(model.createPersona(name: "Other")).id
        let who = Identity.generate(), fp = who.fingerprint
        var known = makeContact("Sam", identity: who)
        known.nickname = "Sammy"
        model.data.contacts = [known, makeContact("Sam", persona: persona, identity: who)]
        model.rename(fp, to: "Work Sam", persona: persona)
        model.setVerified(fp, true, persona: persona)
        #expect(model.contact(fp, in: nil)?.nickname == "Sammy" && model.contact(fp, in: nil)?.verified == false)
        #expect(model.contact(fp, in: persona)?.nickname == "Work Sam" && model.contact(fp, in: persona)?.verified == true)
    }

    // MARK: Late arrivals and wrong clocks

    @Test func anOldMessageArrivingLateDoesntSinkTheChat() {
        let now = Date()
        var chat = Conversation(kind: .direct, title: "Kai", members: ["kai"])
        chat.messages = [Message(sender: "kai", text: "today", date: now),
                         Message(sender: "kai", text: "nine days old", date: now.addingTimeInterval(-9 * 86_400))]
        #expect(chat.lastActivity == now)
        chat.messages = []
        #expect(chat.lastActivity == chat.createdAt)
    }

    /// A profile stamped far ahead (their clock was wrong) holds back the ones after it for a day at most.
    @Test func aProfileFromAClockSetAheadDoesntBlockLaterOnes() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let them = makeContact()
        model.data.contacts = [them]
        func profile(_ bio: String, inDays days: Double) -> Payload {
            .profile(name: "Them", avatar: nil, color: nil, bio: bio, stamp: UInt64(Date().addingTimeInterval(days * 86_400).timeIntervalSince1970 * 1000))
        }
        model.handle(profile("from next year", inDays: 365), from: them.fingerprint, persona: nil, device: Data([1, 2, 3]))
        #expect(model.contact(them.fingerprint, in: nil)?.bio == "from next year")
        // As if two days had gone by.
        model.handle(profile("the clock is right again", inDays: 2), from: them.fingerprint, persona: nil, device: Data([1, 2, 3]))
        #expect(model.contact(them.fingerprint, in: nil)?.bio == "the clock is right again")
    }
}

/// Photos and videos of groups on their way up, through a real relay (see scripts/test.sh).
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PULSHADE_RELAY_TEST"] == "1"), .serialized)
struct GroupUploadTests {
    private func makeUser(_ name: String) async throws -> AppModel {
        let model = testModel("pulshade-group-upload")
        try await model.create(identity: .generate(), profile: Profile(name: name), passcode: "test-passcode")
        return model
    }

    private func until(_ models: [AppModel], seconds: Double = 30, _ done: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end {
            for m in models { await m.syncOnceFully() }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Alice with a group or channel that Bob is in.
    private func pair(_ kind: ConversationKind) async throws -> (AppModel, AppModel, UUID) {
        let alice = try await makeUser("Alice"), bob = try await makeUser("Bob")
        _ = try #require(bob.addContact(code: alice.makeInviteCode(), nickname: ""))
        await until([alice, bob]) { alice.visibleContacts.contains { $0.name == "Bob" } }
        let bobFP = try #require(alice.visibleContacts.first).fingerprint
        alice.send("hi", in: alice.startConversation(kind: .direct, title: "", members: [bobFP]).id)
        await until([alice, bob]) { bob.data.conversations.contains { $0.messages.contains { $0.text == "hi" } } }
        if let chat = bob.data.conversations.first(where: { $0.kind == .direct }) { bob.send("hey", in: chat.id) }
        await until([alice, bob]) { alice.data.conversations.contains { $0.messages.contains { $0.text == "hey" } } }
        let id = alice.startConversation(kind: kind, title: "Crew", members: [bobFP]).id
        await until([alice, bob]) {
            guard let there = bob.conversation(id)?.shared, let here = alice.conversation(id)?.shared else { return false }
            return kind == .channel ? here.roster?.live.count == 1 : !there.joining
        }
        alice.send("ready", in: id)
        await until([alice, bob]) { bob.conversation(id)?.messages.contains { $0.text == "ready" } == true }
        return (alice, bob, id)
    }

    /// Unsent while its photo was still going up: it isn't posted after the unsend, where it would have stayed for good.
    @Test func aPhotoUnsentWhileItGoesUpNeverArrives() async throws {
        let (alice, bob, id) = try await pair(.group)
        defer { for m in [alice, bob] { m.lock() } }
        alice.send("oops", image: RelayFlowTests.bigPhoto(), in: id)
        let photo = try #require(alice.conversation(id)?.messages.last?.id)
        #expect(alice.groupUploads[photo] != nil && alice.owesMail)
        alice.unsend(photo, in: id)
        #expect(alice.groupUploads[photo] == nil)
        alice.send("after", in: id)
        await until([alice, bob]) { bob.conversation(id)?.messages.last?.text == "after" }
        for _ in 0..<10 { await alice.syncOnceFully(); await bob.syncOnceFully(); try await Task.sleep(for: .milliseconds(200)) }
        #expect(bob.conversation(id)?.messages.contains { $0.id == photo || $0.text == "oops" } == false)
        #expect(bob.conversation(id)?.messages.last?.text == "after")
    }

    /// A post still waiting in the group's outbox when it is unsent is dropped, and what follows is still read.
    @Test func aPostUnsentBeforeItLeavesIsDropped() async throws {
        let (alice, bob, id) = try await pair(.group)
        defer { for m in [alice, bob] { m.lock() } }
        alice.send("typo", in: id)
        let typo = try #require(alice.conversation(id)?.messages.last?.id)
        alice.unsend(typo, in: id)
        #expect(alice.conversation(id)?.shared?.outbox.contains { $0.message == typo } == false)
        alice.send("fixed", in: id)
        await until([alice, bob]) { bob.conversation(id)?.messages.last?.text == "fixed" }
        #expect(bob.conversation(id)?.messages.last?.text == "fixed")
        #expect(bob.conversation(id)?.messages.contains { $0.id == typo } == false)
    }

    /// A video whose upload was cut off after its message went: the clip goes up again by itself.
    @Test func aVideoCutOffGoesUpAgain() async throws {
        let (alice, bob, id) = try await pair(.group)
        defer { for m in [alice, bob] { m.lock() } }
        alice.sendVideo(Data.random(120_000), poster: RelayFlowTests.bigPhoto(side: 60), seconds: 3, in: id)
        let video = try #require(alice.conversation(id)?.messages.last?.id)
        alice.groupUploads[video]?.cancel()
        alice.groupUploads[video] = nil
        await until([alice, bob]) { bob.conversation(id)?.messages.first { $0.id == video }.map(bob.hasVideo(for:)) == true }
        #expect(bob.conversation(id)?.messages.first { $0.id == video }.map(bob.hasVideo(for:)) == true)
    }

    /// A channel post whose photo was still going up when the app was closed: it goes when the app is next open.
    @Test func aChannelPostCutOffGoesAgain() async throws {
        let (alice, bob, id) = try await pair(.channel)
        defer { for m in [alice, bob] { m.lock() } }
        let photo = RelayFlowTests.bigPhoto()
        alice.send("sunset", image: photo, in: id)
        let post = try #require(alice.conversation(id)?.messages.last?.id)
        alice.groupUploads[post]?.cancel()
        alice.groupUploads[post] = nil
        await until([alice, bob]) { bob.conversation(id)?.messages.first { $0.id == post }.map(bob.shown)?.image == photo }
        #expect(bob.conversation(id)?.messages.first { $0.id == post }.map(bob.shown)?.image == photo)
    }
}
