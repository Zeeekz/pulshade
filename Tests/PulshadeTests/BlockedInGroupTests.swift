import Testing
import Foundation
@testable import Pulshade

/// Someone you blocked, in a group you share: like Telegram, nothing changes for them or the rest of the group. Only
/// your phone folds their messages away, and they bring no unread count or notification.
@MainActor
@Suite(.serialized) struct BlockedInGroupTests {
    private func makeModel() async throws -> AppModel {
        let model = testModel("pulshade-blocked-group")
        try await model.create(identity: .generate(), profile: Profile(name: "Me"), passcode: "test-passcode")
        return model
    }

    private func makeContact(_ name: String) -> Contact {
        let them = Identity.generate()
        var contact = Contact(fingerprint: them.fingerprint, name: name, signingKey: them.card.signing,
                              agreementKey: them.card.agreement, sendID: Mailbox.make().sendID, device: Data([1]))
        contact.persona = nil
        contact.hidden = true
        return contact
    }

    @Test func aBlockedMembersGroupMessageIsKeptFoldedAndQuiet() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let blocked = makeContact("Alex"), friend = makeContact("Sam")
        model.data.contacts = [blocked, friend]
        model.data.blocked = [blocked.fingerprint]
        var group = Conversation(kind: .group, title: "Group", members: [blocked.fingerprint, friend.fingerprint])
        group.shared = SharedGroup(settings: GroupSettings(group: group.id, kind: .group, version: 1, epoch: 1, title: "Group",
                                                           owner: Data.random(32), members: []), epochs: [])
        model.data.conversations = [group]

        model.deliver(WireMessage(id: UUID(), conversation: group.id, kind: .group, text: "from Alex", date: Date()), from: blocked)
        let c = try #require(model.data.conversations.first)
        let kept = try #require(c.messages.last)
        #expect(kept.text == "from Alex")
        #expect(c.unread == 0)
        #expect(model.foldedAsBlocked(kept, in: c))

        model.deliver(WireMessage(id: UUID(), conversation: group.id, kind: .group, text: "from Sam", date: Date()), from: friend)
        let after = try #require(model.data.conversations.first)
        #expect(after.unread == 1)
        #expect(!model.foldedAsBlocked(try #require(after.messages.last), in: after))
    }

    @Test func onlyOtherPeoplesGroupMessagesFold() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let fp = makeContact("Alex").fingerprint
        model.data.blocked = [fp]
        let theirs = Message(sender: fp, text: "hi")
        #expect(model.foldedAsBlocked(theirs, in: Conversation(kind: .channel, title: "", members: [fp])))
        #expect(!model.foldedAsBlocked(theirs, in: Conversation(kind: .direct, title: "", members: [fp])))
        #expect(!model.foldedAsBlocked(Message(sender: "me", text: "hi"), in: Conversation(kind: .group, title: "", members: [fp])))
        #expect(!model.foldedAsBlocked(Message(sender: "system", text: "Alex joined"), in: Conversation(kind: .group, title: "", members: [fp])))
        model.unblock(fp)
        #expect(!model.foldedAsBlocked(theirs, in: Conversation(kind: .group, title: "", members: [fp])))
    }
}
