import Testing
import Foundation
import SwiftUI
@testable import Pulshade

/// Holding a chat in the list shows its last messages without opening it: nothing is marked read, no timer starts,
/// and a message whose timer starts when it's seen isn't shown.
@MainActor
@Suite struct ChatPeekTests {
    @Test func aMessageWhoseTimerStartsWhenSeenIsNotShown() {
        var waiting = Message(sender: "them", text: "the code is 4471")
        waiting.expiresAfter = 60
        let shown = ChatPeek.summary(of: waiting)
        #expect(!shown.text.contains("4471") && shown.symbol == "timer")
        // Once its timer is running (the chat was opened), it reads like any other.
        var started = waiting
        started.expiresAfter = nil
        started.expiresAt = Date().addingTimeInterval(60)
        #expect(ChatPeek.summary(of: started).text == "the code is 4471")
    }

    @Test func typingIsNamedInAGroupOnly() {
        #expect(ChatPeek.typingLine(["Ann"], direct: true) == "typing…")
        #expect(ChatPeek.typingLine(["Ann"], direct: false) == "Ann is typing…")
        #expect(ChatPeek.typingLine(["Ann", "Bo"], direct: false) == "Ann and Bo are typing…")
        #expect(ChatPeek.typingLine(["Ann", "Bo", "Cy"], direct: false) == "Ann and 2 others are typing…")
    }

    @Test func mediaIsNamedNotOpened() {
        var photo = Message(sender: "them", text: "")
        photo.image = Data([1, 2, 3])
        #expect(ChatPeek.summary(of: photo).text == "Photo")
        #expect(ChatPeek.summary(of: Message(sender: "them", text: "hello")).symbol == nil)
    }

    @Test func lookingChangesNothing() throws {
        let model = AppModel.demo()
        var waiting = Message(sender: model.data.conversations[0].members[0], text: "burn after reading")
        waiting.expiresAfter = 30
        model.data.conversations[0].messages.append(waiting)
        model.data.conversations[0].unread = 2
        let id = model.data.conversations[0].id
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let before = try encoder.encode(model.data.conversations)
        let renderer = ImageRenderer(content: ChatPeek(request: ChatPeekRequest(id: id, actions: [
            .init(title: "Pin", symbol: "pin") {}, .init(title: "Delete…", symbol: "trash", destructive: true) {},
        ], open: {}), close: {})
            .environment(model).environment(\.theme, model.theme)
            .frame(width: 430, height: 932))
        renderer.scale = 2
        #expect(renderer.cgImage != nil)
        let c = model.data.conversations[0]
        #expect(c.unread == 2)
        #expect(c.messages.last?.expiresAfter == 30 && c.messages.last?.expiresAt == nil)
        #expect(try encoder.encode(model.data.conversations) == before)
    }
}
