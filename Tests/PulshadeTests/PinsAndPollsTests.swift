import Testing
import Foundation
@testable import Pulshade

/// Pinned messages and polls: the rules that decide what a chat shows, checked without a relay or a vault.
struct PinsAndPollsTests {
    private func chat(_ count: Int) -> Conversation {
        Conversation(kind: .direct, title: "Kai", members: ["kai"],
                     messages: (0..<count).map { Message(sender: $0 % 2 == 0 ? "me" : "kai", text: "message \($0)") })
    }

    // MARK: Pins

    @Test func theHigherStampWinsWhateverOrderChangesArriveIn() {
        var one = chat(3), two = one
        let id = one.messages[1].id
        // Pinned at 10, unpinned at 20, pinned again at 30: read in order, and backwards.
        let changes: [(Bool, UInt64)] = [(true, 10), (false, 20), (true, 30)]
        for (on, stamp) in changes { one.applyPin(id, on: on, stamp: stamp, by: "kai") }
        for (on, stamp) in changes.reversed() { two.applyPin(id, on: on, stamp: stamp, by: "kai") }
        #expect(one.isPinned(id) && two.isPinned(id))
        #expect(one.pins == two.pins)
        // An older unpin read late changes nothing; a newer one takes the pin away.
        do { let took = one.applyPin(id, on: false, stamp: 25, by: "me"); #expect(!took) }
        #expect(one.isPinned(id))
        do { let took = one.applyPin(id, on: false, stamp: 31, by: "me"); #expect(took) }
        #expect(!one.isPinned(id))
        // And the pin it replaced doesn't come back when it is read again.
        do { let took = one.applyPin(id, on: true, stamp: 30, by: "kai"); #expect(!took) }
        #expect(!one.isPinned(id))
    }

    @Test func atTheSameStampAMessageStaysUnpinned() {
        var one = chat(2), two = one
        let id = one.messages[0].id
        one.applyPin(id, on: true, stamp: 7, by: "me")
        one.applyPin(id, on: false, stamp: 7, by: "kai")
        two.applyPin(id, on: false, stamp: 7, by: "kai")
        two.applyPin(id, on: true, stamp: 7, by: "me")
        #expect(!one.isPinned(id) && !two.isPinned(id))
    }

    @Test func aPinForAMessageThatIsntInTheChatIsIgnored() {
        var convo = chat(2)
        do { let took = convo.applyPin(UUID(), on: true, stamp: 5, by: "kai"); #expect(!took) }
        #expect(convo.pins == nil)
        // Nor one of the app's own notes.
        convo.messages.append(Message(sender: "system", text: "Disappearing messages off"))
        do { let took = convo.applyPin(convo.messages[2].id, on: true, stamp: 5, by: "kai"); #expect(!took) }
        #expect(convo.pinnedMessages.isEmpty)
    }

    @Test func theTwentyFirstPinLetsTheOldestGo() {
        var convo = chat(25)
        for n in 0..<21 { convo.applyPin(convo.messages[n].id, on: true, stamp: UInt64(100 + n), by: "me") }
        #expect(convo.pinnedMessages.count == Conversation.maxPins)
        #expect(!convo.isPinned(convo.messages[0].id), "the oldest pin went")
        #expect(convo.pinnedMessages.first?.id == convo.messages[20].id, "newest first")
        #expect(convo.pinnedMessages.last?.id == convo.messages[1].id)
        // The pin that went doesn't come back when it is read again, on this phone or any other.
        do { let took = convo.applyPin(convo.messages[0].id, on: true, stamp: 100, by: "me"); #expect(!took) }
        #expect(!convo.isPinned(convo.messages[0].id))
        // The same pins in another order end with the same twenty.
        var other = chat(0)
        other.messages = convo.messages
        for n in (0..<21).reversed() { other.applyPin(other.messages[n].id, on: true, stamp: UInt64(100 + n), by: "me") }
        #expect(other.pinnedMessages.map(\.id) == convo.pinnedMessages.map(\.id))
    }

    @Test func marksForPinsTakenAwayAreBounded() {
        var convo = chat(200)
        for n in 0..<200 {
            convo.applyPin(convo.messages[n].id, on: true, stamp: UInt64(2 * n + 1), by: "kai")
            convo.applyPin(convo.messages[n].id, on: false, stamp: UInt64(2 * n + 2), by: "kai")
        }
        #expect((convo.pins?.count ?? 0) <= Conversation.maxPinMarks)
        #expect(convo.pinnedMessages.isEmpty)
    }

    @Test func aPinGoesWithItsMessage() {
        var convo = chat(4)
        let (first, second) = (convo.messages[0].id, convo.messages[1].id)
        convo.applyPin(first, on: true, stamp: 1, by: "me")
        convo.applyPin(second, on: true, stamp: 2, by: "kai")
        convo.messages.removeAll { $0.id == first }
        convo.dropPinsOfMissingMessages()
        #expect(convo.pinnedMessages.map(\.id) == [second])
        convo.messages.removeAll()
        convo.dropPinsOfMissingMessages()
        #expect(convo.pins == nil)
    }

    @Test func whoMayPinFollowsTheKindOfChat() {
        var direct = chat(1)
        #expect(direct.rolePins)
        direct.isRequest = true
        #expect(!direct.rolePins, "not in a message request")
        var group = Conversation(kind: .group, title: "Owls", members: ["a", "b"])
        #expect(group.rolePins, "yours: you own it")
        group.owner = "a"
        #expect(!group.rolePins, "a plain member")
        group.admins = ["me"]
        #expect(group.rolePins)
        var channel = Conversation(kind: .channel, title: "Drops", members: ["a"])
        channel.owner = "a"
        #expect(!channel.rolePins, "a follower")
        channel.admins = ["me"]
        #expect(channel.rolePins, "staff who can post")
        channel.postPolicy = .owner
        #expect(!channel.rolePins, "staff who can't post")
        #expect(!Conversation(kind: .broadcast, title: "List", members: ["a"]).rolePins)
        #expect(!Conversation.announcements().rolePins)
    }

    // MARK: Polls

    @Test func aPollKeepsToItsLimits() {
        let good = PollCard.make(question: "  Where to?\n", options: ["Sea ", "", "Hills", "  "], multiple: false)
        #expect(good == PollCard(question: "Where to?", options: ["Sea", "Hills"], multiple: false), "trimmed, empty rows left out")
        #expect(PollCard.make(question: "", options: ["a", "b"], multiple: false) == nil, "no question")
        #expect(PollCard.make(question: "q", options: ["a"], multiple: false) == nil, "one answer")
        #expect(PollCard.make(question: "q", options: ["a", "A "], multiple: false) == nil, "the same answer twice")
        #expect(PollCard.make(question: "q", options: (1...10).map { "\($0)" }, multiple: true) != nil)
        #expect(PollCard.make(question: "q", options: (1...11).map { "\($0)" }, multiple: true) == nil, "eleven answers")
        #expect(PollCard.make(question: String(repeating: "q", count: 255), options: ["a", "b"], multiple: false) != nil)
        #expect(PollCard.make(question: String(repeating: "q", count: 256), options: ["a", "b"], multiple: false) == nil)
        #expect(PollCard.make(question: "q", options: [String(repeating: "a", count: 100), "b"], multiple: false) != nil)
        #expect(PollCard.make(question: "q", options: [String(repeating: "a", count: 101), "b"], multiple: false) == nil)
    }

    @Test func aCardFromSomeoneElseIsCheckedTheSameWay() {
        // What arrives is never trusted: an empty answer, too many, or one character made of endless marks.
        #expect(PollCard(question: "q", options: ["a", ""], multiple: false).cleaned == nil)
        #expect(PollCard(question: "q", options: Array(repeating: "a", count: 2), multiple: false).cleaned == nil)
        #expect(PollCard(question: "q", options: (0..<50).map { "\($0)" }, multiple: false).cleaned == nil)
        #expect(PollCard(question: "q" + String(repeating: "\u{0301}", count: 2_000), options: ["a", "b"], multiple: false).cleaned
                == PollCard(question: "q\u{0301}\u{0301}", options: ["a", "b"], multiple: false), "stacked marks are cut to two")
        #expect(PollCard(question: " q ", options: ["a\nb", "c"], multiple: true).cleaned
                == PollCard(question: "q", options: ["a b", "c"], multiple: true))
    }

    @Test func hiddenCharactersAreTakenOutOfAPoll() {
        // A direction override, a zero-width space and a control character say nothing and are dropped.
        let card = PollCard(question: "Pay\u{202E} now?", options: ["Y\u{200B}es", "No\u{0007}"], multiple: false).cleaned
        #expect(card == PollCard(question: "Pay now?", options: ["Yes", "No"], multiple: false))
        #expect(PollCard.make(question: "\u{200B}\u{202E}", options: ["a", "b"], multiple: false) == nil, "nothing left to ask")
        // Two answers that only differ by something unseen, or by width, are the same answer.
        #expect(PollCard.make(question: "q", options: ["yes", "y\u{200D}es"], multiple: false) == nil)
        #expect(PollCard.make(question: "q", options: ["yes", "ｙｅｓ"], multiple: false) == nil, "full-width letters")
        #expect(PollCard.make(question: "q", options: ["yes", "no"], multiple: false) != nil)
    }

    @Test func aVoteNamesTheCardItAnswers() {
        let card = PollCard(question: "Where to?", options: ["Sea", "Hills"], multiple: false)
        #expect(card.digest.count == 8)
        #expect(card.digest == PollCard(question: "Where to?", options: ["Sea", "Hills"], multiple: false).digest)
        // Any change to what was asked makes it another poll.
        #expect(card.digest != PollCard(question: "Where to?", options: ["Hills", "Sea"], multiple: false).digest, "the order")
        #expect(card.digest != PollCard(question: "Where to?", options: ["Sea", "Hills"], multiple: true).digest)
        #expect(card.digest != PollCard(question: "Where to", options: ["Sea", "Hills"], multiple: false).digest)
        #expect(card.digest != PollCard(question: "Where to?", options: ["Sea", "Hills", "Town"], multiple: false).digest)
        // Where one part ends and the next begins is part of it.
        #expect(PollCard(question: "ab", options: ["c", "d"], multiple: false).digest
                != PollCard(question: "a", options: ["bc", "d"], multiple: false).digest)
    }

    @Test func inAGroupOnlyPeopleStillInItAreCounted() {
        var poll = Poll(card: PollCard(question: "q", options: ["a", "b"], multiple: false))
        poll.apply([0], stamp: 1, by: "kai")
        poll.apply([1], stamp: 1, by: "noor")
        poll.apply([1], stamp: 1, by: "me")
        var group = Conversation(kind: .group, title: "g", members: ["kai", "noor"])
        #expect(group.counted(poll).tally == [1, 2] && group.counted(poll).voters == 3)
        // Noor was removed (or left): her answer no longer counts. Yours always does.
        group.members = ["kai"]
        #expect(group.counted(poll).tally == [1, 1] && group.counted(poll).voters == 2)
        #expect(group.counted(poll).mine == [1])
        // Back in the group, it counts again: nothing was thrown away.
        group.members = ["kai", "noor"]
        #expect(group.counted(poll).tally == [1, 2])
        // A direct chat counts what it holds.
        let direct = Conversation(kind: .direct, title: "", members: ["kai"])
        #expect(direct.counted(poll).tally == [1, 2])
    }

    @Test func aDeviceSavedBeforeStillOpensAndRemembersBeingTold() throws {
        var link = DeviceLink(sendID: Data([1, 2, 3]))
        let old = try JSONEncoder.pulshade.encode(link)
        #expect(String(decoding: old, as: UTF8.self).contains("toldPinsAndVotes") == false, "nothing is written until it is so")
        #expect(try JSONDecoder.pulshade.decode(DeviceLink.self, from: old).toldPinsAndVotes == nil)
        link.toldPinsAndVotes = true
        #expect(try JSONDecoder.pulshade.decode(DeviceLink.self, from: JSONEncoder.pulshade.encode(link)).toldPinsAndVotes == true)
    }

    @Test func thePlainWordsSayTheQuestionThenEachAnswer() {
        let card = PollCard(question: "Where to?", options: ["Sea", "Hills"], multiple: false)
        #expect(card.fallbackText == "Where to?\n• Sea\n• Hills")
        #expect(card.summary == "Poll: Where to?")
    }

    @Test func onlyAnswersThePollAllowsAreTaken() {
        var single = Poll(card: PollCard(question: "q", options: ["a", "b", "c"], multiple: false))
        do { let took = single.apply([3], stamp: 1, by: "kai"); #expect(!took, "out of range") }
        do { let took = single.apply([-1], stamp: 1, by: "kai"); #expect(!took) }
        do { let took = single.apply([0, 1], stamp: 1, by: "kai"); #expect(!took, "one answer only") }
        #expect(single.votes.isEmpty)
        do { let took = single.apply([1], stamp: 1, by: "kai"); #expect(took) }
        #expect(single.tally == [0, 1, 0] && single.voters == 1)
        var several = Poll(card: PollCard(question: "q", options: ["a", "b", "c"], multiple: true))
        do { let took = several.apply([1, 1], stamp: 1, by: "kai"); #expect(!took, "the same answer twice") }
        do { let took = several.apply([2, 0], stamp: 1, by: "kai"); #expect(took) }
        #expect(several.votes["kai"]?.choices == [0, 2])
        #expect(several.tally == [1, 0, 1] && several.voters == 1)
    }

    @Test func eachVotersNewestAnswerCounts() {
        var poll = Poll(card: PollCard(question: "q", options: ["a", "b"], multiple: false))
        do { let took = poll.apply([0], stamp: 10, by: "kai"); #expect(took) }
        do { let took = poll.apply([1], stamp: 9, by: "kai"); #expect(!took, "an older answer read late") }
        do { let took = poll.apply([1], stamp: 10, by: "kai"); #expect(!took, "the same stamp changes nothing") }
        #expect(poll.tally == [1, 0])
        do { let took = poll.apply([1], stamp: 11, by: "kai"); #expect(took) }
        #expect(poll.tally == [0, 1])
        // Taken back: no longer counted, and the answer before it doesn't return.
        do { let took = poll.apply([], stamp: 12, by: "kai"); #expect(took) }
        #expect(poll.tally == [0, 0] && poll.voters == 0)
        do { let took = poll.apply([1], stamp: 11, by: "kai"); #expect(!took) }
        #expect(poll.voters == 0)
        // Yours is kept under "me".
        do { let took = poll.apply([0], stamp: 1, by: "me"); #expect(took) }
        #expect(poll.mine == [0] && poll.voters == 1)
    }

    @Test func noMoreVotersAreKeptThanAGroupHolds() {
        var poll = Poll(card: PollCard(question: "q", options: ["a", "b"], multiple: false))
        for n in 0..<5 { do { let took = poll.apply([0], stamp: 1, by: "voter \(n)", limit: 5); #expect(took) } }
        do { let took = poll.apply([1], stamp: 1, by: "one more", limit: 5); #expect(!took) }
        do { let took = poll.apply([1], stamp: 2, by: "voter 0", limit: 5); #expect(took, "someone already counted can still change") }
        do { let took = poll.apply([1], stamp: 1, by: "me", limit: 5); #expect(took, "and you can always answer") }
        #expect(poll.tally == [4, 2])
        #expect(Poll.maxVoters == GroupSettings.maxMembers)
    }

    @Test func percentagesAreSharesOfThePeopleWhoAnswered() {
        #expect(PollBody.percent(0, of: 0) == 0)
        #expect(PollBody.percent(1, of: 3) == 33)
        #expect(PollBody.percent(2, of: 3) == 67)
        #expect(PollBody.percent(3, of: 3) == 100)
        #expect(PollBody.votesLine(0) == "No votes yet")
        #expect(PollBody.votesLine(1) == "1 vote")
        #expect(PollBody.votesLine(3) == "3 votes")
    }

    // MARK: Words, saved data and the wire

    @MainActor @Test func aPollIsNamedInPreviewsAndFoundBySearch() {
        let card = PollCard(question: "Where to?", options: ["Sea", "Hills"], multiple: false)
        var message = Message(sender: "kai", text: card.fallbackText)
        message.poll = Poll(card: card)
        #expect(AppModel.snippet(of: message) == "Poll: Where to?")
        #expect(ChatPeek.summary(of: message).text == "Poll: Where to?")
        let convo = Conversation(kind: .direct, title: "Kai", members: ["kai"], messages: [message])
        #expect(Notifier.content(for: message, in: convo, sender: "Kai", style: .full).body == "Poll: Where to?")
        #expect(Notifier.content(for: message, in: convo, sender: "Kai", style: .hidden).body == "New message")
        #expect(ChatFind.hits("where", in: [message]) == [message.id], "the question")
        #expect(ChatFind.hits("hills", in: [message]) == [message.id], "an answer")
        #expect(ChatFind.hits("lake", in: [message]).isEmpty)
    }

    @Test func savedChatsFromBeforeStillOpenAndTheNewFieldsComeBack() throws {
        var convo = chat(2)
        let old = try JSONEncoder.pulshade.encode(convo)
        #expect(String(decoding: old, as: UTF8.self).contains("\"pins\"") == false, "nothing is written until something is pinned")
        #expect(String(decoding: old, as: UTF8.self).contains("\"poll\"") == false)
        let opened = try JSONDecoder.pulshade.decode(Conversation.self, from: old)
        #expect(opened.pins == nil && opened.messages.allSatisfy { $0.poll == nil })

        convo.applyPin(convo.messages[0].id, on: true, stamp: 5, by: "me")
        convo.messages[1].poll = Poll(card: PollCard(question: "q", options: ["a", "b"], multiple: true),
                                      votes: ["me": PollVote(choices: [0, 1], stamp: 3)])
        let again = try JSONDecoder.pulshade.decode(Conversation.self, from: JSONEncoder.pulshade.encode(convo))
        #expect(again.pins == convo.pins && again.messages[1].poll == convo.messages[1].poll)
    }

    @Test func theNewPayloadsTravelAndStayOutOfTheWayOfOthers() throws {
        let id = UUID()
        for payload in [Payload.pin(message: id, on: true, stamp: 42), .pollVote(message: id, choices: [0, 2], card: Data([1, 2, 3, 4, 5, 6, 7, 8]), stamp: 43)] {
            #expect(try Payload.fromWire(payload.wire(framed: false)) == payload)
            #expect(payload.staysOutOfBackup, "a signal about one message is chat")
            #expect(!payload.wakes, "nobody's phone is woken for it")
            #expect(payload.isChat, "posted again for a member who was away")
            #expect(!payload.goesWithoutChain && !payload.isEphemeral && !payload.isPassing && !payload.isSetup)
        }
        // A message's poll rides beside its words, and a message without one says nothing about polls.
        let card = PollCard(question: "q", options: ["a", "b"], multiple: false)
        var wire = WireMessage(id: id, conversation: nil, kind: .direct, text: card.fallbackText, date: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(String(decoding: try JSONEncoder.pulshade.encode(wire), as: UTF8.self).contains("poll") == false)
        wire.poll = card
        #expect(try JSONDecoder.pulshade.decode(WireMessage.self, from: JSONEncoder.pulshade.encode(wire)).poll == card)
        // What an app that doesn't know a payload does with it: it can't be read, and the caller drops it.
        #expect(throws: (any Error).self) { try Payload.fromWire(Data(#"{"somethingNewer":{"message":"x"}}"#.utf8)) }
    }

    @Test func theAppSaysItReadsPinsAndVotes() throws {
        #expect(Envelope.readsMore & 4 == 4)
        var opened = Envelope.Opened(payload: .burn, signer: Data(), agreement: Data(), device: Data(), sentAt: Date())
        #expect(!opened.readsPinsAndPolls, "a build from before says nothing")
        opened.more = 3
        #expect(!opened.readsPinsAndPolls && opened.readsGifts && opened.readsSignedHistory)
        opened.more = Envelope.readsMore
        #expect(opened.readsPinsAndPolls)
    }
}

/// Pins and polls between real accounts through a real relay (see scripts/test.sh).
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PULSHADE_RELAY_TEST"] == "1"), .serialized)
struct PinsAndPollsFlowTests {
    private func makeUser(_ name: String) async throws -> AppModel {
        let model = testModel("pulshade-pins")
        try await model.create(identity: .generate(), profile: Profile(name: name), passcode: "test-passcode")
        return model
    }

    private func until(_ models: [AppModel], seconds: Double = 15, _ done: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end {
            for m in models { await m.syncOnceFully() }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private func settle(_ models: [AppModel], rounds: Int = 4) async {
        for _ in 0..<rounds { for m in models { await m.syncOnceFully() } }
    }

    /// Two friends with a chat each has written in, so each knows what the other's app reads.
    private func pair() async throws -> (AppModel, AppModel, UUID, UUID) {
        let alice = try await makeUser("Alice"), bob = try await makeUser("Bob")
        _ = try #require(bob.addContact(code: alice.makeInviteCode(), nickname: ""))
        await until([alice, bob]) { alice.visibleContacts.contains { $0.name == "Bob" } }
        let bobFP = try #require(alice.visibleContacts.first { $0.name == "Bob" }).fingerprint
        let chat = alice.startConversation(kind: .direct, title: "", members: [bobFP])
        alice.send("hello", in: chat.id)
        await until([alice, bob]) { bob.data.conversations.contains { $0.kind == .direct && $0.messages.contains { $0.text == "hello" } } }
        let bobChat = try #require(bob.data.conversations.first { $0.kind == .direct })
        bob.send("hi", in: bobChat.id)
        await until([alice, bob]) { alice.conversation(chat.id)?.messages.contains { $0.text == "hi" } == true }
        let bobInAlice = try #require(alice.contact(bobFP, in: nil))
        let aliceInBob = try #require(bob.contact(bobChat.members[0], in: nil))
        #expect(alice.readsPinsAndPolls(bobInAlice) && bob.readsPinsAndPolls(aliceInBob), "each has heard the other's app say so")
        return (alice, bob, chat.id, bobChat.id)
    }

    private func poll(_ model: AppModel, _ chat: UUID) -> Poll? {
        model.conversation(chat)?.messages.last { $0.poll != nil }?.poll
    }

    @Test func eitherPersonInADirectChatPinsAndUnpinsForBoth() async throws {
        let (alice, bob, aChat, bChat) = try await pair()
        defer { for m in [alice, bob] { m.lock() } }
        let hello = try #require(alice.conversation(aChat)?.messages.first { $0.text == "hello" }).id
        #expect(alice.canPin(in: try #require(alice.conversation(aChat))))

        alice.setPinned(true, message: hello, in: aChat)
        #expect(alice.conversation(aChat)?.isPinned(hello) == true)
        await until([alice, bob]) { bob.conversation(bChat)?.isPinned(hello) == true }
        #expect(bob.conversation(bChat)?.pinnedMessages.map(\.id) == [hello], "Bob sees Alice's pin")
        #expect(bob.conversation(bChat)?.pinnedMessages.first?.by != "me")

        bob.setPinned(false, message: hello, in: bChat)
        await until([alice, bob]) { alice.conversation(aChat)?.isPinned(hello) == false }
        #expect(alice.conversation(aChat)?.pinnedMessages.isEmpty == true, "and Alice sees Bob's unpin")

        // A pin goes with its message when it is unsent, on both phones.
        alice.setPinned(true, message: hello, in: aChat)
        await until([alice, bob]) { bob.conversation(bChat)?.isPinned(hello) == true }
        #expect(bob.conversation(bChat)?.isPinned(hello) == true)
        alice.unsend(hello, in: aChat)
        #expect(alice.conversation(aChat)?.pins == nil)
        await until([alice, bob]) { bob.conversation(bChat)?.messages.contains { $0.id == hello } == false }
        #expect(bob.conversation(bChat)?.pins == nil, "gone with the message")

        // A pin for a message that isn't in the chat with whoever sent it changes nothing anywhere.
        let stray = UUID()
        let bobFP = try #require(alice.conversation(aChat)).members[0]
        alice.sendDirect(.pin(message: stray, on: true, stamp: 5), to: try #require(alice.contact(bobFP, in: nil)))
        // Nor does one stamped more than a day ahead, even for a message that is there.
        let hi = try #require(alice.conversation(aChat)?.messages.first { $0.text == "hi" }).id
        let ahead = UInt64(Date().timeIntervalSince1970 * 1000) + 2 * 86_400_000
        alice.sendDirect(.pin(message: hi, on: true, stamp: ahead), to: try #require(alice.contact(bobFP, in: nil)))
        await settle([alice, bob])
        #expect(bob.data.conversations.allSatisfy { $0.pinnedMessages.isEmpty })
        #expect(bob.conversation(bChat)?.pins == nil, "dropped, not kept at a lower stamp")
        // The same change stamped now is taken.
        alice.sendDirect(.pin(message: hi, on: true, stamp: ahead - 2 * 86_400_000), to: try #require(alice.contact(bobFP, in: nil)))
        await until([alice, bob]) { bob.conversation(bChat)?.isPinned(hi) == true }
        #expect(bob.conversation(bChat)?.isPinned(hi) == true)
    }

    @Test func aPollIsAnsweredChangedAndTakenBackInADirectChat() async throws {
        let (alice, bob, aChat, bChat) = try await pair()
        defer { for m in [alice, bob] { m.lock() } }
        #expect(alice.sendPoll(question: "Where to?", options: ["Sea", "Hills", "Town"], multiple: false, in: aChat))
        #expect(!alice.sendPoll(question: "Where to?", options: ["Sea", "sea"], multiple: false, in: aChat), "not a poll")
        await until([alice, bob]) { poll(bob, bChat) != nil }
        let message = try #require(bob.conversation(bChat)?.messages.last)
        #expect(message.poll?.card == PollCard(question: "Where to?", options: ["Sea", "Hills", "Town"], multiple: false))
        #expect(message.text == "Where to?\n• Sea\n• Hills\n• Town", "its words say the same")
        #expect(message.id == alice.conversation(aChat)?.messages.last?.id)

        bob.vote([1], on: message.id, in: bChat)
        #expect(poll(bob, bChat)?.mine == [1])
        await until([alice, bob]) { poll(alice, aChat)?.voters == 1 }
        #expect(poll(alice, aChat)?.tally == [0, 1, 0] && poll(bob, bChat)?.tally == [0, 1, 0], "both count the same")
        #expect(poll(alice, aChat)?.mine.isEmpty == true, "it is Bob's answer, not Alice's")

        alice.vote([1], on: message.id, in: aChat)
        await until([alice, bob]) { poll(bob, bChat)?.voters == 2 }
        #expect(poll(alice, aChat)?.tally == [0, 2, 0] && poll(bob, bChat)?.tally == [0, 2, 0])

        // Bob changes his answer, then takes it back.
        bob.vote([2], on: message.id, in: bChat)
        await until([alice, bob]) { poll(alice, aChat)?.tally == [0, 1, 1] }
        #expect(poll(alice, aChat)?.tally == [0, 1, 1] && poll(bob, bChat)?.tally == [0, 1, 1])
        bob.vote([], on: message.id, in: bChat)
        await until([alice, bob]) { poll(alice, aChat)?.voters == 1 }
        #expect(poll(alice, aChat)?.tally == [0, 1, 0] && poll(bob, bChat)?.tally == [0, 1, 0])
        #expect(poll(bob, bChat)?.mine.isEmpty == true)

        // An answer the poll doesn't allow is refused here and, sent anyway, by the other phone.
        bob.vote([0, 1], on: message.id, in: bChat)
        #expect(poll(bob, bChat)?.mine.isEmpty == true)
        let aliceFP = try #require(bob.conversation(bChat)).members[0]
        let aliceInBob = try #require(bob.contact(aliceFP, in: nil))
        let card = try #require(poll(bob, bChat)).card.digest
        let now = UInt64(Date().timeIntervalSince1970 * 1000) + 10
        bob.sendDirect(.pollVote(message: message.id, choices: [0, 1], card: card, stamp: now), to: aliceInBob)
        bob.sendDirect(.pollVote(message: message.id, choices: [7], card: card, stamp: now), to: aliceInBob)
        // Nor is an answer that names another card, or one stamped more than a day ahead.
        let other = PollCard(question: "Something else?", options: ["Sea", "Hills", "Town"], multiple: false).digest
        bob.sendDirect(.pollVote(message: message.id, choices: [0], card: other, stamp: now), to: aliceInBob)
        bob.sendDirect(.pollVote(message: message.id, choices: [0], card: Data(), stamp: now), to: aliceInBob)
        bob.sendDirect(.pollVote(message: message.id, choices: [0], card: card, stamp: now + 2 * 86_400_000), to: aliceInBob)
        await settle([alice, bob])
        #expect(poll(alice, aChat)?.tally == [0, 1, 0])
        // The same answer, naming this card and stamped now, is taken.
        bob.sendDirect(.pollVote(message: message.id, choices: [0], card: card, stamp: now + 1), to: aliceInBob)
        await until([alice, bob]) { poll(alice, aChat)?.tally == [1, 1, 0] }
        #expect(poll(alice, aChat)?.tally == [1, 1, 0])
        bob.sendDirect(.pollVote(message: message.id, choices: [], card: card, stamp: now + 2), to: aliceInBob)
        await until([alice, bob]) { poll(alice, aChat)?.tally == [0, 1, 0] }

        // Forwarding a poll sends its words as an ordinary message; a reply quotes it as a poll.
        let mine = try #require(alice.conversation(aChat)?.messages.last { $0.poll != nil })
        alice.forward(mine, from: aChat, to: aChat)
        #expect(alice.conversation(aChat)?.messages.last?.poll == nil)
        #expect(alice.conversation(aChat)?.messages.last?.text == mine.text)
        bob.send("the sea", replyTo: message, in: bChat)
        await until([alice, bob]) { alice.conversation(aChat)?.messages.last?.text == "the sea" }
        #expect(alice.conversation(aChat)?.messages.last?.reply?.snippet == "Poll: Where to?")

        // A poll can be pinned, and unsending it removes it, and its pin, for both.
        alice.setPinned(true, message: mine.id, in: aChat)
        await until([alice, bob]) { bob.conversation(bChat)?.isPinned(mine.id) == true }
        #expect(bob.conversation(bChat)?.isPinned(mine.id) == true)
        alice.unsend(mine.id, in: aChat)
        await until([alice, bob]) { bob.conversation(bChat)?.messages.contains { $0.id == mine.id } == false }
        #expect(bob.conversation(bChat)?.messages.contains { $0.id == mine.id } == false)
        #expect(bob.conversation(bChat)?.pins == nil)
    }

    @Test func aPollThatBreaksTheLimitsArrivesAsItsWords() async throws {
        let (alice, bob, aChat, bChat) = try await pair()
        defer { for m in [alice, bob] { m.lock() } }
        let bobFP = try #require(alice.conversation(aChat)).members[0]
        let bobInAlice = try #require(alice.contact(bobFP, in: nil))
        var wire = WireMessage(id: UUID(), conversation: nil, kind: .direct, text: "Pick one\n• a", date: Date())
        wire.poll = PollCard(question: "Pick one", options: ["a"], multiple: false)
        alice.sendDirect(.message(wire), to: bobInAlice)
        await until([alice, bob]) { bob.conversation(bChat)?.messages.contains { $0.id == wire.id } == true }
        let got = try #require(bob.conversation(bChat)?.messages.first { $0.id == wire.id })
        #expect(got.poll == nil && got.text == "Pick one\n• a")
        // And a good card's words are the card's, whatever text came with it.
        var odd = WireMessage(id: UUID(), conversation: nil, kind: .direct, text: "something else entirely", date: Date())
        odd.poll = PollCard(question: "Tea?", options: ["Yes", "No"], multiple: false)
        alice.sendDirect(.message(odd), to: bobInAlice)
        await until([alice, bob]) { bob.conversation(bChat)?.messages.contains { $0.id == odd.id } == true }
        #expect(bob.conversation(bChat)?.messages.first { $0.id == odd.id }?.text == "Tea?\n• Yes\n• No")
    }

    @Test func aFriendWhoseAppIsFromBeforeIsSentNeitherUntilItUpdates() async throws {
        let (alice, bob, aChat, bChat) = try await pair()
        defer { for m in [alice, bob] { m.lock() } }
        #expect(alice.sendPoll(question: "Tea?", options: ["Yes", "No"], multiple: false, in: aChat))
        await until([alice, bob]) { poll(bob, bChat) != nil }
        let hello = try #require(alice.conversation(aChat)?.messages.first { $0.text == "hello" }).id
        let asked = try #require(alice.conversation(aChat)?.messages.last { $0.poll != nil }).id
        await settle([alice, bob])

        // As if Bob's app were from before pins and polls: his device no longer says it reads them.
        let fp = try #require(alice.conversation(aChat)).members[0]
        let c = try #require(alice.data.contacts.firstIndex { $0.fingerprint == fp })
        #expect(alice.data.contacts[c].devices.allSatisfy { $0.toldPinsAndVotes == true }, "noted when his app first said so")
        for d in alice.data.contacts[c].devices.indices {
            alice.data.contacts[c].devices[d].readsPinsAndPolls = nil
            alice.data.contacts[c].devices[d].toldPinsAndVotes = nil
        }
        #expect(alice.peerNeedingUpdateToVote(in: try #require(alice.conversation(aChat))) == "Bob")

        alice.setPinned(true, message: hello, in: aChat)
        alice.vote([0], on: asked, in: aChat)
        #expect(alice.conversation(aChat)?.isPinned(hello) == true, "kept on this phone")
        #expect(poll(alice, aChat)?.mine == [0])
        func waitingForBob() -> [Payload] {
            alice.data.contacts[c].devices.flatMap { $0.pending.map(\.payload) }
        }
        func isPinOrVote(_ payload: Payload) -> Bool {
            switch payload {
            case .pin, .pollVote: true
            default: false
            }
        }
        #expect(!waitingForBob().contains(where: isPinOrVote), "nothing is queued for him")
        #expect(!alice.data.outbox.contains { $0.message == hello || $0.message == asked })
        // Alice alone talks to the relay, so nothing from Bob tells her his app is newer than she thinks.
        for _ in 0..<3 { await alice.syncOnceFully() }
        #expect(!waitingForBob().contains(where: isPinOrVote))

        // Bob's app writes again, saying what it reads: what Alice pinned and answered meanwhile reaches him now.
        bob.send("back", in: bChat)
        await until([alice, bob]) { bob.conversation(bChat)?.isPinned(hello) == true && poll(bob, bChat)?.voters == 1 }
        #expect(bob.conversation(bChat)?.isPinned(hello) == true)
        #expect(poll(bob, bChat)?.tally == [1, 0])
        #expect(alice.peerNeedingUpdateToVote(in: try #require(alice.conversation(aChat))) == nil)
        #expect(alice.data.contacts[c].devices.allSatisfy { $0.toldPinsAndVotes == true })

        // Something of Bob's that says nothing about pins (an old envelope, say) doesn't take that away again.
        let device = alice.data.contacts[c].devices[0].id
        let old = Envelope.Opened(payload: .burn, signer: Data(), agreement: Data(), device: device, sentAt: Date())
        alice.notePinsRead(old, from: fp, persona: nil, device: device)
        #expect(alice.readsPinsAndPolls(alice.data.contacts[c]))

        // And he is told once. Were it lost here all the same and said again, nothing is sent a second time: a change
        // made on this phone alone since (which a second telling would carry) never reaches him.
        let m = try #require(alice.index(of: aChat))
        let p = try #require(alice.data.conversations[m].pins?.firstIndex { $0.id == hello })
        alice.data.conversations[m].pins?[p].on = false
        alice.data.conversations[m].pins?[p].stamp += 1
        for d in alice.data.contacts[c].devices.indices { alice.data.contacts[c].devices[d].readsPinsAndPolls = nil }
        bob.send("again", in: bChat)
        await until([alice, bob]) { alice.conversation(aChat)?.messages.contains { $0.text == "again" } == true }
        #expect(alice.readsPinsAndPolls(alice.data.contacts[c]), "said again by what he sent")
        await settle([alice, bob])
        #expect(bob.conversation(bChat)?.isPinned(hello) == true, "nothing was sent again")
    }

    @Test func inAGroupOnlyTheOwnerAndAdminsPinAndEveryoneVotes() async throws {
        let alice = try await makeUser("Alice"), bob = try await makeUser("Bob"), cara = try await makeUser("Cara")
        defer { for m in [alice, bob, cara] { m.lock() } }
        let all = [alice, bob, cara]
        _ = try #require(bob.addContact(code: alice.makeInviteCode(), nickname: ""))
        _ = try #require(cara.addContact(code: alice.makeInviteCode(), nickname: ""))
        await until(all) { alice.visibleContacts.contains { $0.name == "Bob" } && alice.visibleContacts.contains { $0.name == "Cara" } }
        let bobFP = try #require(alice.visibleContacts.first { $0.name == "Bob" }).fingerprint
        let caraFP = try #require(alice.visibleContacts.first { $0.name == "Cara" }).fingerprint
        for fp in [bobFP, caraFP] { alice.send("hi", in: alice.startConversation(kind: .direct, title: "", members: [fp]).id) }
        await settle(all, rounds: 6)
        for m in [bob, cara] { if let chat = m.data.conversations.first(where: { $0.kind == .direct }) { m.send("hey", in: chat.id) } }
        await settle(all, rounds: 6)

        let group = alice.startConversation(kind: .group, title: "Night owls", members: [bobFP, caraFP])
        #expect(group.shared != nil)
        await until(all) {
            alice.conversation(group.id)?.members.count == 2
                && bob.conversation(group.id)?.shared?.joining == false && cara.conversation(group.id)?.shared?.joining == false
                && bob.conversation(group.id)?.members.count == 2 && cara.conversation(group.id)?.members.count == 2
        }
        // Bob is made an admin; Cara stays a plain member.
        let bobInGroup = try #require(alice.conversation(group.id)?.members.first { alice.displayName($0) == "Bob" })
        alice.setAdmin(group.id, bobInGroup, true)
        await until(all) { bob.conversation(group.id)?.amAdmin == true && cara.conversation(group.id)?.admins.count == 1 }
        #expect(bob.conversation(group.id)?.amAdmin == true && cara.conversation(group.id)?.amAdmin == false)

        alice.send("rules: be kind", in: group.id)
        cara.send("hello all", in: group.id)
        await until(all) { all.allSatisfy { $0.conversation(group.id)?.messages.filter { !$0.isSystem }.count == 2 } }
        let rules = try #require(alice.conversation(group.id)?.messages.first { $0.text == "rules: be kind" }).id
        let hello = try #require(cara.conversation(group.id)?.messages.first { $0.text == "hello all" }).id

        // A plain member isn't offered Pin, and a pin her phone posts anyway is ignored by everyone else.
        #expect(!cara.canPin(in: try #require(cara.conversation(group.id))))
        cara.setPinned(true, message: hello, in: group.id)
        #expect(cara.conversation(group.id)?.pins == nil)
        cara.post(.pin(message: hello, on: true, stamp: UInt64(Date().timeIntervalSince1970 * 1000)), at: try #require(cara.index(of: group.id)))
        // Something she may say, posted after it: once that has arrived, her pin has been read too.
        cara.send("after the pin", in: group.id)
        await until(all) { alice.conversation(group.id)?.messages.contains { $0.text == "after the pin" } == true
            && bob.conversation(group.id)?.messages.contains { $0.text == "after the pin" } == true }
        #expect(alice.conversation(group.id)?.pinnedMessages.isEmpty == true, "the owner's phone doesn't take it")
        #expect(bob.conversation(group.id)?.pinnedMessages.isEmpty == true, "nor the admin's")

        // The admin's pin is taken by everyone, and so is the owner's unpin of it.
        #expect(bob.canPin(in: try #require(bob.conversation(group.id))))
        bob.setPinned(true, message: rules, in: group.id)
        await until(all) { alice.conversation(group.id)?.isPinned(rules) == true && cara.conversation(group.id)?.isPinned(rules) == true }
        #expect(alice.conversation(group.id)?.pinnedMessages.map(\.id) == [rules])
        #expect(cara.conversation(group.id)?.pinnedMessages.map(\.id) == [rules])
        alice.setPinned(false, message: rules, in: group.id)
        await until(all) { bob.conversation(group.id)?.isPinned(rules) == false && cara.conversation(group.id)?.isPinned(rules) == false }
        #expect(bob.conversation(group.id)?.pinnedMessages.isEmpty == true && cara.conversation(group.id)?.pinnedMessages.isEmpty == true)

        // A poll with several answers: all three vote, and every phone counts the same.
        #expect(cara.sendPoll(question: "Which days?", options: ["Fri", "Sat", "Sun"], multiple: true, in: group.id))
        await until(all) { all.allSatisfy { self.poll($0, group.id) != nil } }
        let asked = try #require(cara.conversation(group.id)?.messages.last { $0.poll != nil }).id
        alice.vote([0, 1], on: asked, in: group.id)
        bob.vote([1], on: asked, in: group.id)
        cara.vote([1, 2], on: asked, in: group.id)
        await until(all) { all.allSatisfy { self.poll($0, group.id)?.voters == 3 } }
        for m in all {
            #expect(poll(m, group.id)?.tally == [1, 3, 1])
            #expect(poll(m, group.id)?.voters == 3)
        }
        #expect(poll(alice, group.id)?.mine == [0, 1] && poll(bob, group.id)?.mine == [1] && poll(cara, group.id)?.mine == [1, 2])
        // Bob changes his answer and Cara takes hers back.
        bob.vote([2], on: asked, in: group.id)
        cara.vote([], on: asked, in: group.id)
        await until(all) { all.allSatisfy { self.poll($0, group.id)?.tally == [1, 1, 1] } }
        for m in all {
            #expect(poll(m, group.id)?.tally == [1, 1, 1])
            #expect(poll(m, group.id)?.voters == 2)
        }
    }

    @Test func aChannelHasNoPollsAndItsFollowersDontPin() async throws {
        let alice = try await makeUser("Alice"), bob = try await makeUser("Bob")
        defer { for m in [alice, bob] { m.lock() } }
        _ = try #require(bob.addContact(code: alice.makeInviteCode(), nickname: ""))
        await until([alice, bob]) { alice.visibleContacts.contains { $0.name == "Bob" } }
        let bobFP = try #require(alice.visibleContacts.first { $0.name == "Bob" }).fingerprint
        alice.send("hi", in: alice.startConversation(kind: .direct, title: "", members: [bobFP]).id)
        await settle([alice, bob], rounds: 6)
        if let chat = bob.data.conversations.first(where: { $0.kind == .direct }) { bob.send("hey", in: chat.id) }
        await settle([alice, bob], rounds: 6)

        let channel = alice.startConversation(kind: .channel, title: "Drops", members: [bobFP])
        await until([alice, bob]) { bob.conversation(channel.id)?.shared?.joining == false }
        alice.send("first drop", in: channel.id)
        await until([alice, bob]) { bob.conversation(channel.id)?.messages.contains { $0.text == "first drop" } == true }
        let drop = try #require(alice.conversation(channel.id)?.messages.first { $0.text == "first drop" }).id

        #expect(!alice.canPoll(in: try #require(alice.conversation(channel.id))), "no polls in a channel")
        #expect(!alice.sendPoll(question: "q", options: ["a", "b"], multiple: false, in: channel.id))
        #expect(!bob.canPin(in: try #require(bob.conversation(channel.id))), "a follower doesn't pin")
        #expect(alice.canPin(in: try #require(alice.conversation(channel.id))))
        alice.setPinned(true, message: drop, in: channel.id)
        await until([alice, bob]) { bob.conversation(channel.id)?.isPinned(drop) == true }
        #expect(bob.conversation(channel.id)?.pinnedMessages.map(\.id) == [drop], "followers see what staff pinned")
    }
}
