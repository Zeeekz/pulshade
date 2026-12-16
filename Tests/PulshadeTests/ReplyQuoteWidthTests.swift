import Testing
import SwiftUI
@testable import Pulshade

/// A reply to a long message pushed its whole row off the screen: the quote asked for the quoted words on one line.
/// The quote now goes in a `WidthLimit`, which wraps at the limit even when nothing above it gives a width.
@MainActor struct ReplyQuoteWidthTests {
    @Test func aLongQuoteWrapsAtTheLimitInsteadOfAskingForOneLine() throws {
        let long = String(repeating: "we should meet on Saturday by the river ", count: 6)
        let quote = WidthLimit(limit: 320) { Text(long).font(.system(size: 13)).lineLimit(2) }
        let size = try #require(ImageRenderer(content: quote).cgImage).width
        #expect(size <= 320, "\(size) points wide")
    }

    @Test func aShortQuoteStillHugsItsWords() throws {
        let quote = WidthLimit(limit: 320) { Text("ok").font(.system(size: 13)) }
        let size = try #require(ImageRenderer(content: quote).cgImage).width
        #expect(size < 60, "\(size) points wide")
    }
}
