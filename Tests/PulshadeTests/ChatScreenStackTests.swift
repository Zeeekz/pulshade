import Testing
import SwiftUI
@testable import Pulshade

/// An iPhone gives the main thread 1 MB of stack. The chat screen built as one value took two thirds of it, and a message
/// that came in with the chat open (which redraws it from inside the receiving code) crashed Pulshade.
@MainActor struct ChatScreenStackTests {
    @Test func theChatScreenIsBuiltInPartsSmallEnoughForAnIPhone() {
        let size = MemoryLayout<ConversationView.Body>.size
        #expect(size < 6_000, "\(size) bytes: each is copied many times over while drawing. Put new parts in a ScreenPart")
    }
}
