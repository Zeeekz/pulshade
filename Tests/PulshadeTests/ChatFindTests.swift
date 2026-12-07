import Testing
import Foundation
@testable import Pulshade

/// Searching inside a chat finds messages by their words, whatever the case or accents, and never the app's own notices
/// or messages folded away.
@Suite struct ChatFindTests {
    @Test func findsEveryWordWhateverTheCaseOrAccents() {
        let a = Message(sender: "them", text: "Meet at the Café tomorrow")
        let b = Message(sender: "me", text: "cafe is closed, try the bar")
        let c = Message(sender: "them", text: "ok")
        let notice = Message(sender: "system", text: "cafe was added")
        let all = [a, b, c, notice]
        #expect(ChatFind.hits("cafe", in: all) == [a.id, b.id])
        #expect(ChatFind.hits("  CAFE   closed ", in: all) == [b.id])
        #expect(ChatFind.hits("", in: all).isEmpty && ChatFind.hits("   ", in: all).isEmpty)
        #expect(ChatFind.hits("zebra", in: all).isEmpty)
        // One folded away (from someone blocked) isn't found.
        #expect(ChatFind.hits("cafe", in: all) { $0.id == a.id } == [b.id])
    }
}
