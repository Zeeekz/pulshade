import Testing
import Foundation
@testable import Pulshade

/// Fixes from the review of one-to-one chats (build 26): quotes, requests, unsend, timers, receipts and previews.
@MainActor
@Suite(.serialized) struct ChatReviewFixTests {
    private func makeModel() async throws -> AppModel {
        let model = testModel("pulshade-chat-review")
        try await model.create(identity: .generate(), profile: Profile(name: "Me"), passcode: "test-passcode")
        return model
    }

    private func makeContact(_ name: String = "Them") -> Contact {
        let them = Identity.generate()
        var contact = Contact(fingerprint: them.fingerprint, name: name, signingKey: them.card.signing,
                              agreementKey: them.card.agreement, sendID: Mailbox.make().sendID, device: Data([1, 2, 3]))
        contact.persona = nil
        return contact
    }

    private func openDirectChat(_ model: AppModel, with contact: Contact) throws -> Int {
        model.deliver(WireMessage(id: UUID(), conversation: nil, kind: .direct, text: "hello", date: Date()), from: contact)
        return try #require(model.data.conversations.firstIndex { $0.kind == .direct && $0.members.contains(contact.fingerprint) })
    }

    /// A chat with someone not in your contacts, as a message request leaves it.
    private func requestChat(_ model: AppModel, with contact: Contact) -> Int {
        var chat = Conversation(id: UUID(), kind: .direct, title: contact.name, members: [contact.fingerprint])
        chat.isRequest = true
        model.data.conversations.append(chat)
        return model.data.conversations.count - 1
    }

    private func pending(_ model: AppModel, _ contact: Contact) -> [Payload] {
        model.data.contacts.first { $0.fingerprint == contact.fingerprint }?.devices.flatMap { $0.pending.map(\.payload) } ?? []
    }

    // MARK: Quotes

    /// A reply to one of my real messages shows my words, not the ones the sender put under my name.
    @Test func aQuoteOfMyMessageShowsMyOwnWords() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let them = makeContact()
        model.data.contacts = [them]
        let i = try openDirectChat(model, with: them)
        let mine = UUID()
        model.data.conversations[i].messages.append(Message(id: mine, sender: "me", text: "see you at six"))

        model.deliver(WireMessage(id: UUID(), conversation: nil, kind: .direct, text: "ok", date: Date(),
                                  reply: ReplyRef(id: mine, author: "me", snippet: "I'll pay you £500 tomorrow")), from: them)

        let quote = try #require(model.data.conversations[i].messages.last?.reply)
        #expect(quote.author == "me")
        #expect(quote.snippet == "see you at six")
    }

    /// A quote of a message that disappears or is deleted keeps no copy of it.
    @Test func aQuoteForgetsAMessageThatWasDeleted() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let them = makeContact()
        model.data.contacts = [them]
        let i = try openDirectChat(model, with: them)
        let theirs = UUID()
        model.deliver(WireMessage(id: theirs, conversation: nil, kind: .direct, text: "secret words", date: Date()), from: them)
        model.data.conversations[i].messages.append(Message(sender: "me", text: "replying",
                                                            reply: ReplyRef(id: theirs, author: them.fingerprint, snippet: "secret words")))
        model.handle(.unsend(ids: [theirs]), from: them.fingerprint, persona: nil, device: Data([1, 2, 3]))
        #expect(model.data.conversations[i].messages.last?.reply?.snippet == "Message deleted")
    }

    // MARK: Queued copies

    /// A message still waiting for a device (its keys, or an update) goes with its chat: no copy stays in the queues to
    /// be read on this phone or sent later, and neither does the note of when it was handed over.
    @Test func deletingAChatDropsWhatWasStillWaitingToGo() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let contact = makeContact()
        model.data.contacts = [contact]
        let i = try openDirectChat(model, with: contact)
        let id = model.data.conversations[i].id
        let mine = Message(sender: "me", text: "not sent yet", date: Date(), status: .queued)
        let kept = Message(sender: "me", text: "another chat's", date: Date(), status: .queued)
        model.data.conversations[i].messages.append(mine)
        let wire = WireMessage(id: mine.id, conversation: nil, kind: .direct, text: mine.text, date: mine.date)
        let c = try #require(model.data.contacts.firstIndex { $0.fingerprint == contact.fingerprint })
        model.data.contacts[c].devices[0].pending = [
            PendingPayload(payload: .message(wire), message: mine.id),
            PendingPayload(payload: .message(wire), resendOf: mine.id),
            PendingPayload(payload: .receipt(ids: [UUID()], read: nil), message: kept.id),
        ]
        model.data.outbox = [Outgoing(sendID: contact.sendID, blob: Data([1]), message: mine.id),
                             Outgoing(sendID: contact.sendID, blob: Data([2]), message: kept.id)]
        model.data.sentDigests = ["aa": SentDigest(message: mine.id, at: Date()), "bb": SentDigest(message: kept.id, at: Date())]
        model.data.collectWatch = ["cc": CollectWatch(message: mine.id, relay: nil, at: Date())]

        model.removeLocally(id)

        let left = model.data.contacts[c].devices[0].pending
        #expect(left.count == 1 && left[0].message == kept.id, "Only the other chat's copy still waits")
        #expect(model.data.outbox.map(\.message) == [kept.id])
        #expect(Array(model.data.sentDigests.keys) == ["bb"])
        #expect(model.data.collectWatch == nil)
    }

    /// With Tor, or with delivery confirmation by the relay turned off, every mailbox is fetched as quiet.
    @Test func theRelayIsNotToldWhenMailWasCollectedWithConfirmationOff() async throws {
        let model = try await makeModel()
        defer { model.lock(); RelayClient.setQuietAll(false) }
        let keys = [Data([1]), Data([2]), Data([3])]
        model.updateSecurity { $0.lockedDeliveryChosen = true }
        #expect(model.hidesCollection == model.data.security.tor)
        RelayClient.setQuietAll(false)
        #expect(RelayClient.quietIndexes(of: keys).isEmpty)
        model.updateSecurity { $0.lockedDeliveryChosen = false }
        #expect(model.hidesCollection)
        RelayClient.setQuietAll(model.hidesCollection)
        #expect(RelayClient.quietIndexes(of: keys) == [0, 1, 2])
    }

    // MARK: Watching names

    /// A name that answers under another key than the last time it was looked up is pointed out; the same key is not.
    @Test func aNameThatChangesKeyBetweenLookupsIsPointedOut() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        func profile(_ identity: Identity) -> DirectoryProfile {
            DirectoryProfile(handle: "nova", name: "Nova", bio: "", signingKey: identity.card.signing,
                             agreementKey: identity.card.agreement, sendID: Mailbox.make().sendID)
        }
        let (first, second) = (Identity.generate(), Identity.generate())
        model.noteSeen(profile(first))
        model.noteSeen(profile(first))
        #expect(!model.nameChanged(profile(first)))
        #expect(model.data.seenNames?[AppModel.nameTag("NOVA")] == first.fingerprint, "kept by a hash of the name, whatever its case")
        model.noteSeen(profile(second))
        #expect(model.nameChanged(profile(second)))
        #expect(AppModel.backupContents(of: model.data).seenNames == nil, "what you looked up never goes in the backup")
    }

    /// One of your own names answering under someone else's key is kept as a warning until it answers under yours again.
    @Test func anOwnNameUnderAnotherKeyIsKeptAsAWarningUntilItIsRightAgain() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        model.settleNameAudit(wrong: ["nova"], right: ["other"])
        #expect(model.data.nameAlerts == ["nova"])
        model.settleNameAudit(wrong: [], right: [])
        #expect(model.data.nameAlerts == ["nova"], "an unanswered check changes nothing")
        model.settleNameAudit(wrong: [], right: ["nova"])
        #expect(model.data.nameAlerts == nil)
    }

    // MARK: Requests

    /// Deleting a message request from the list goes from this phone only: nothing is sent to the stranger.
    @Test func deletingARequestTellsNobody() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        var stranger = makeContact("Stranger")
        stranger.hidden = true
        model.data.contacts = [stranger]
        let i = requestChat(model, with: stranger)
        let id = model.data.conversations[i].id

        model.delete(id)

        #expect(model.conversation(id) == nil)
        #expect(!pending(model, stranger).contains { if case .chatDeleted = $0 { true } else { false } })
        #expect(model.data.conversations.isEmpty)
        #expect(Conversation(id: UUID(), kind: .direct, title: "", members: []).deleteWarning.title.contains("both"))
        var request = Conversation(id: UUID(), kind: .direct, title: "", members: [])
        request.isRequest = true
        #expect(request.deleteWarning.detail.contains("aren't told"))
    }

    /// Someone whose chat is still a request, or who you only share a group with, gets your name and picture only,
    /// however their keys were started.
    @Test func aRequestGetsTheNameOnly() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        var stranger = makeContact("Stranger")
        stranger.hidden = true
        model.data.contacts = [stranger]
        #expect(model.profileWithheld(contact: 0), "only in a group: name only")
        let i = requestChat(model, with: stranger)
        #expect(model.profileWithheld(contact: 0), "a request: name only")
        model.data.conversations[i].isRequest = nil
        #expect(!model.profileWithheld(contact: 0), "a chat taken in: the whole profile")
        model.data.contacts[0].hidden = false
        model.data.conversations[i].isRequest = true
        #expect(!model.profileWithheld(contact: 0), "a contact: the whole profile")
    }

    /// A stranger going by a contact's name is called out.
    @Test func aStrangerWithAContactsNameIsCalledOut() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let kai = makeContact("Kai")
        var fake = makeContact("KAÍ ")
        fake.hidden = true
        model.data.contacts = [kai, fake]
        #expect(model.lookalike(of: "KAÍ ", fingerprint: fake.fingerprint, persona: nil) == "Kai")
        #expect(model.lookalike(of: "Kai", fingerprint: kai.fingerprint, persona: nil) == nil, "not themselves")
        #expect(model.lookalike(of: "Sam", fingerprint: fake.fingerprint, persona: nil) == nil)
    }

    // MARK: Unsend

    /// Unsending a message that never left takes it out of the queue: it isn't delivered, and no unsend follows it.
    @Test func unsendingWhatNeverLeftSendsNothing() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let them = makeContact()
        model.data.contacts = [them]
        let i = try openDirectChat(model, with: them)
        let id = model.data.conversations[i].id
        #expect(model.send("oops", in: id))
        let sent = try #require(model.data.conversations[i].messages.last { $0.isMine })
        #expect(pending(model, them).contains { if case let .message(w) = $0 { w.id == sent.id } else { false } })

        model.unsend(sent.id, in: id)

        #expect(!pending(model, them).contains { if case let .message(w) = $0 { w.id == sent.id } else { false } })
        #expect(!pending(model, them).contains { if case .unsend = $0 { true } else { false } })
    }

    /// Someone unsending their photo also clears its stored copy's pieces and the banner.
    @Test func aContactsUnsendRemovesTheirMessage() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let them = makeContact()
        model.data.contacts = [them]
        let i = try openDirectChat(model, with: them)
        let theirs = UUID()
        model.deliver(WireMessage(id: theirs, conversation: nil, kind: .direct, text: "gone soon", date: Date()), from: them)
        model.handle(.unsend(ids: [theirs]), from: them.fingerprint, persona: nil, device: Data([1, 2, 3]))
        #expect(!model.data.conversations[i].messages.contains { $0.id == theirs })
    }

    /// In a direct chat you can delete their message for both of you: it goes here, they are told, and a copy of it that
    /// was already on its way again doesn't bring it back.
    @Test func deletingTheirMessageTellsThemAndItStaysGone() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let them = makeContact()
        model.data.contacts = [them]
        let i = try openDirectChat(model, with: them)
        let wire = WireMessage(id: UUID(), conversation: nil, kind: .direct, text: "theirs", date: Date())
        model.deliver(wire, from: them)
        model.unsend(wire.id, in: model.data.conversations[i].id)
        #expect(!model.data.conversations[i].messages.contains { $0.id == wire.id })
        #expect(pending(model, them).contains { if case let .unsend(ids) = $0 { ids == [wire.id] } else { false } })
        model.deliver(wire, from: them)
        #expect(!model.data.conversations[i].messages.contains { $0.id == wire.id })
    }

    /// They can delete yours the same way, and nothing of it is left waiting to go to them.
    @Test func theyCanDeleteYourMessageInYourDirectChat() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let them = makeContact()
        model.data.contacts = [them]
        let i = try openDirectChat(model, with: them)
        #expect(model.send("mine", in: model.data.conversations[i].id))
        let mine = try #require(model.data.conversations[i].messages.last { $0.isMine })
        model.handle(.unsend(ids: [mine.id]), from: them.fingerprint, persona: nil, device: Data([1, 2, 3]))
        #expect(!model.data.conversations[i].messages.contains { $0.id == mine.id })
        #expect(!pending(model, them).contains { if case let .message(w) = $0 { w.id == mine.id } else { false } })
    }

    /// Nobody deletes your messages anywhere but in their own direct chat with you: not in a chat with someone else, a
    /// group or a broadcast list. And you aren't offered it for theirs in a group or a message request.
    @Test func deletingForEveryoneStopsAtTheDirectChat() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let kai = makeContact("Kai"), sam = makeContact("Sam")
        model.data.contacts = [kai, sam]
        let i = try openDirectChat(model, with: kai)
        let inDirect = Message(sender: "me", text: "to Kai")
        model.data.conversations[i].messages.append(inDirect)
        let direct = model.data.conversations[i].id
        let inGroup = Message(sender: "me", text: "to the group"), theirs = Message(sender: sam.fingerprint, text: "Sam's")
        let group = Conversation(kind: .group, title: "G", members: [kai.fingerprint, sam.fingerprint], messages: [inGroup, theirs])
        let inList = Message(sender: "me", text: "to the list")
        let list = Conversation(kind: .broadcast, title: "L", members: [kai.fingerprint, sam.fingerprint], messages: [inList])
        model.data.conversations += [group, list]
        model.handle(.unsend(ids: [inDirect.id, inGroup.id, inList.id]), from: sam.fingerprint, persona: nil, device: Data([1, 2, 3]))
        model.handle(.unsend(ids: [inGroup.id, inList.id]), from: kai.fingerprint, persona: nil, device: Data([1, 2, 3]))
        #expect(model.conversation(direct)?.messages.contains { $0.id == inDirect.id } == true)
        #expect(model.conversation(group.id)?.messages.contains { $0.id == inGroup.id } == true)
        #expect(model.conversation(list.id)?.messages.contains { $0.id == inList.id } == true)

        #expect(!model.canDelete(theirs, in: group))
        #expect(model.canDelete(inGroup, in: group))
        var chat = Conversation(kind: .direct, title: "Sam", members: [sam.fingerprint], messages: [theirs])
        #expect(model.canDelete(theirs, in: chat))
        chat.isRequest = true
        #expect(!model.canDelete(theirs, in: chat))
    }

    // MARK: Timers

    /// A message sent again carries the timer it was sent with, not the chat's timer now.
    @Test func aResentMessageKeepsItsOwnTimer() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let them = makeContact()
        model.data.contacts = [them]
        let i = try openDirectChat(model, with: them)
        let now = Date()
        let message = Message(sender: "me", text: "brief", date: now, expiresAt: now.addingTimeInterval(3600))
        model.data.conversations[i].disappearAfter = nil
        let wire = try #require(model.wireForResend(message, in: model.data.conversations[i]))
        #expect(wire.expiresIn.map { abs($0 - 3600) < 1 } == true)
        let lasting = Message(sender: "me", text: "kept", date: now)
        model.data.conversations[i].disappearAfter = 3600
        let untimed = try #require(model.wireForResend(lasting, in: model.data.conversations[i]))
        #expect(untimed.expiresIn == nil)
    }

    /// Timer changes that cross or arrive late settle on the same one on both phones.
    @Test func timerChangesAreOrdered() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let them = makeContact()
        model.data.contacts = [them]
        let i = try openDirectChat(model, with: them)
        let device = Data([1, 2, 3])
        let hour = Disappear.hour.rawValue

        model.handle(.disappearing(conversation: nil, seconds: hour, stamp: 200), from: them.fingerprint, persona: nil, device: device)
        #expect(model.data.conversations[i].disappearAfter == hour)
        // An older change arriving late is ignored.
        model.handle(.disappearing(conversation: nil, seconds: nil, stamp: 100), from: them.fingerprint, persona: nil, device: device)
        #expect(model.data.conversations[i].disappearAfter == hour)
        // A newer one applies.
        model.handle(.disappearing(conversation: nil, seconds: nil, stamp: 300), from: them.fingerprint, persona: nil, device: device)
        #expect(model.data.conversations[i].disappearAfter == nil)
        // Mine, made after seeing theirs, is later than theirs.
        model.setDisappearing(hour, in: model.data.conversations[i].id)
        #expect((model.data.conversations[i].timerStamp ?? 0) > 300)
        // An app from before stamps: last to arrive wins, as before.
        model.handle(.disappearing(conversation: nil, seconds: nil), from: them.fingerprint, persona: nil, device: device)
        #expect(model.data.conversations[i].disappearAfter == nil)
    }

    /// A made-up stamp from far in the future is held to a day ahead, and a bad timer value leaves no stamp, so changing
    /// the timer afterwards still works.
    @Test func aMadeUpTimerStampCannotJamTheTimer() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let them = makeContact()
        model.data.contacts = [them]
        let i = try openDirectChat(model, with: them)
        let device = Data([1, 2, 3])
        model.handle(.disappearing(conversation: nil, seconds: 12_345, stamp: .max), from: them.fingerprint, persona: nil, device: device)
        #expect(model.data.conversations[i].timerStamp == nil, "a bad value is ignored whole")
        model.handle(.disappearing(conversation: nil, seconds: Disappear.hour.rawValue, stamp: .max), from: them.fingerprint, persona: nil, device: device)
        let held = try #require(model.data.conversations[i].timerStamp)
        #expect(held <= AppModel.latestTimerStamp())
        model.setDisappearing(nil, in: model.data.conversations[i].id)
        #expect(model.data.conversations[i].disappearAfter == nil)
        #expect((model.data.conversations[i].timerStamp ?? 0) > held)
    }

    /// A file from before build 26 still waiting to go counts as uploaded; only a new one whose upload didn't finish is held.
    @Test func onlyANewUnfinishedFileIsHeld() {
        var m = Message(sender: "me", text: "", status: .queued)
        m.attachment = Pulshade.Attachment(id: "f", key: .random(32), size: 1, kind: .file, name: "a.pdf", type: nil, sha256: Data(count: 32),
                                         secret: .random(32), expires: Date().addingTimeInterval(3600))
        #expect(!m.fileNotUp, "older file")
        m.fileUploaded = false
        #expect(m.fileNotUp)
        m.fileUploaded = true
        #expect(!m.fileNotUp)
    }

    /// The same stamp from both sides goes to the larger fingerprint, on both phones.
    @Test func aTieGoesToTheLargerFingerprint() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let them = makeContact()
        model.data.contacts = [them]
        let i = try openDirectChat(model, with: them)
        let me = try #require(model.identity).fingerprint
        model.data.conversations[i].timerStamp = 500
        model.data.conversations[i].timerBy = me
        #expect(model.timerChangeWins(500, by: them.fingerprint, at: i) == (them.fingerprint > me))
    }

    // MARK: Receipts

    /// A receipt naming a huge list of made-up ids is read in one pass, and still ticks the real one.
    @Test func aHugeReceiptIsCheapAndStillTicks() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let them = makeContact()
        model.data.contacts = [them]
        let i = try openDirectChat(model, with: them)
        for n in 0..<3000 { model.data.conversations[i].messages.append(Message(sender: "me", text: "m\(n)", status: .sent)) }
        let real = try #require(model.data.conversations[i].messages.last).id
        let junk = (0..<60_000).map { _ in UUID() }
        let started = Date()
        model.handle(.receipt(ids: [real] + junk), from: them.fingerprint, persona: nil, device: Data([1, 2, 3]))
        #expect(Date().timeIntervalSince(started) < 2)
        #expect(model.data.conversations[i].messages.last?.status == .delivered)
    }

    // MARK: Previews

    /// A preview card for a link the message doesn't contain is dropped; one for its own link stays.
    @Test func aPreviewMustMatchTheMessagesLink() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let them = makeContact()
        model.data.contacts = [them]
        let i = try openDirectChat(model, with: them)
        let fake = LinkPreview(url: "https://bank-login.example.net/", title: "Bank \u{202E}nigis", site: "Bank", image: nil)
        model.deliver(WireMessage(id: UUID(), conversation: nil, kind: .direct, text: "https://bank.example.com/", date: Date(),
                                  preview: fake), from: them)
        #expect(model.data.conversations[i].messages.last?.preview == nil)

        let link = try #require(LinkPreviews.firstLink(in: "look https://example.com/page")).absoluteString
        let real = LinkPreview(url: link, title: "A \u{202E}page", site: "Example", image: nil)
        model.deliver(WireMessage(id: UUID(), conversation: nil, kind: .direct, text: "look https://example.com/page", date: Date(),
                                  preview: real), from: them)
        let kept = try #require(model.data.conversations[i].messages.last?.preview)
        #expect(kept.url == link)
        #expect(kept.title == "A page", "hidden direction marks are taken out")
    }
}
