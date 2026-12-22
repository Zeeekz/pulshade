import Testing
import Foundation
@testable import Pulshade

/// Small things about using a chat: what a tap on a file does, what was being written, what a search finds, and what an
/// anonymous voice note says.
@MainActor
@Suite(.serialized) struct ChatScreenFixTests {
    private func makeModel() async throws -> AppModel {
        let model = testModel("pulshade-chat-screen")
        try await model.create(identity: .generate(), profile: Profile(name: "Me"), passcode: "test-passcode")
        return model
    }

    private func file(from sender: String, up: Bool?, status: MessageStatus) -> Message {
        var m = Message(sender: sender, text: "", status: status)
        m.attachment = Pulshade.Attachment(id: "f", key: .random(32), size: 1, kind: .file, name: "a.pdf", type: nil, sha256: Data(count: 32),
                                         secret: .random(32), expires: Date().addingTimeInterval(3600))
        m.fileUploaded = up
        return m
    }

    /// Opening a file you had already sent failed (offline, say): the next tap tries again. It used to take the message
    /// away and erase the file for everyone.
    @Test func onlyAFileThatNeverWentUpIsRemovedByATap() {
        #expect(FileBubble.tapRemoves(file(from: "me", up: false, status: .queued), failed: true))
        #expect(!FileBubble.tapRemoves(file(from: "me", up: false, status: .queued), failed: false), "still going up")
        #expect(!FileBubble.tapRemoves(file(from: "me", up: true, status: .queued), failed: true), "up, its message still waiting to go")
        #expect(!FileBubble.tapRemoves(file(from: "me", up: true, status: .delivered), failed: true))
        #expect(!FileBubble.tapRemoves(file(from: "me", up: nil, status: .sent), failed: true), "sent by an older build")
        #expect(!FileBubble.tapRemoves(file(from: "them", up: nil, status: .delivered), failed: true))
    }

    @Test func aDraftWaitsForItsChatAndGoesWithALock() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let one = Conversation(kind: .direct, title: "One", members: ["one"]), two = Conversation(kind: .direct, title: "Two", members: ["two"])
        model.data.conversations = [one, two]
        model.keepDraft("half a thou", for: one.id)
        model.keepDraft("another", for: two.id)
        #expect(model.draft(for: one.id) == "half a thou" && model.draft(for: two.id) == "another")

        // Sent, or rubbed out.
        model.keepDraft("", for: two.id)
        #expect(model.draft(for: two.id).isEmpty)

        // An automatic lock only covers, with the account still open behind it.
        model.lock(keepingKeys: true)
        #expect(model.covered)
        #expect(model.draft(for: one.id) == "half a thou")
        model.keepDraft("typed behind the cover", for: one.id)
        #expect(model.draft(for: one.id) == "half a thou")
    }

    @Test func aFullLockForgetsDrafts() async throws {
        let model = try await makeModel()
        let chat = Conversation(kind: .direct, title: "One", members: ["one"])
        model.data.conversations = [chat]
        model.keepDraft("half a thou", for: chat.id)
        model.lock()
        #expect(model.phase == .locked)
        #expect(model.draft(for: chat.id).isEmpty)
    }

    @Test func aDeletedChatTakesItsDraftWithIt() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let gone = Conversation(kind: .direct, title: "One", members: ["one"]), stays = Conversation(kind: .direct, title: "Two", members: ["two"])
        model.data.conversations = [gone, stays]
        model.keepDraft("secret", for: gone.id)
        model.data.conversations = [stays]
        model.keepDraft("hi", for: stays.id)
        #expect(model.draft(for: gone.id).isEmpty)
        #expect(model.draft(for: stays.id) == "hi")
    }

    /// The search over every chat leaves out what is folded away in the chat itself.
    @Test func searchLeavesOutPeopleYouBlocked() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        var group = Conversation(kind: .group, title: "Group", members: ["blocked", "friend"])
        let folded = Message(sender: "blocked", text: "lunch at noon"), shown = Message(sender: "friend", text: "Lunch at one")
        group.messages = [folded, shown]
        model.data.conversations = [group]
        #expect(Set(ChatSearchResults.messages(with: "lunch", in: model).map(\.message.id)) == [folded.id, shown.id])
        model.data.blocked = ["blocked"]
        #expect(ChatSearchResults.messages(with: "lunch", in: model).map(\.message.id) == [shown.id])
    }

    @Test func aRowSaysMoreThanItsName() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        var chat = Conversation(kind: .direct, title: "Sam", members: ["sam"])
        chat.messages = [file(from: "me", up: true, status: .sent)]
        chat.unread = 2
        model.data.conversations = [chat]
        let said = ChatRow.spoken(chat, model: model)
        #expect(said.hasPrefix("Sam, 2 unread, You: "))
        #expect(said.contains("a.pdf"), "a file is named, not left blank")
    }

    /// Too much for one note is refused. It used to be cut short and sent as if it were everything.
    @Test func anAnonymousNoteIsNeverCutShort() async throws {
        let most = String(repeating: "a", count: AnonymousVoice.longestText)
        #expect(try AnonymousVoice.words(in: "  \(most)\n") == most)
        #expect(throws: AnonymousVoice.Failure.tooLong) { try AnonymousVoice.words(in: most + "b") }
        #expect(throws: AnonymousVoice.Failure.nothingHeard) { try AnonymousVoice.words(in: " \n") }
        await #expect(throws: AnonymousVoice.Failure.tooLong) { _ = try await AnonymousVoice.speak(most + "b", language: "en_GB") }
    }
}
