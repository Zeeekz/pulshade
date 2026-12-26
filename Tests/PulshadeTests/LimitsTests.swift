import Testing
import Foundation
import CryptoKit
@testable import Pulshade

struct LimitsTests {
    @Test func readsOpenGraphTagsInAnyOrder() {
        let html = """
        <html><head><title>Fallback</title>
        <meta content="A &amp; B" property="og:title">
        <META PROPERTY='og:site_name' CONTENT='Example'>
        <meta property="og:image" content="/img/card.png">
        </head></html>
        """
        let meta = LinkPreviews.Meta(html: html)
        #expect(meta.title == "A & B")
        #expect(meta.site == "Example")
        #expect(meta.image == "/img/card.png")
    }

    @Test func fallsBackToTheTitleTag() {
        let meta = LinkPreviews.Meta(html: "<head><title>\n  Just   a page </title></head>")
        #expect(meta.title == "Just a page")
        #expect(meta.site == nil && meta.image == nil)
    }

    @Test func clockOffsetRoundTrips() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(RelayClock.local(RelayClock.relay(date)) == date)
    }

    /// The relay checks the same vector, so both hash a proof the same way. (19 bits here: the vector is about the hash, not the
    /// difficulty, which is the relay's to ask for.)
    @Test func proofOfWorkMatchesTheRelay() {
        let first = (0...).first { n in
            Work.leadingZeroBits(SHA256.hash(data: Data("pulshade.pow.v2|vector|1800000000|\(n)".utf8))) >= 19
        }
        #expect(first == 30409)
        let proof = Work.proof(for: "lookup|someone", bits: 19).split(separator: ":")
        #expect(proof.count == 3 && proof[0] == "2")
        let digest = SHA256.hash(data: Data("pulshade.pow.v2|lookup|someone|\(proof[1])|\(proof[2])".utf8))
        #expect(Work.leadingZeroBits(digest) >= 19)
        // The faster solver finds the same kind of proof as hashing a whole string would.
        let nonce = Work.solve(prefix: "pulshade.pow.v2|x|1|", bits: 16)
        #expect(Work.leadingZeroBits(SHA256.hash(data: Data("pulshade.pow.v2|x|1|\(nonce)".utf8))) >= 16)
    }

    /// How long the work takes here, for the record: what a drop asks for.
    @Test func aDropsProofIsQuick() {
        let start = Date()
        _ = Work.proof(for: Work.dropBound("speed"), bits: Work.dropDefault)
        let seconds = Date().timeIntervalSince(start)
        print("PoW \(Work.dropDefault) bits took \(seconds) s")
        // A loose bound: catches a serious slowdown, tolerates a busy or sanitizer-instrumented machine.
        #expect(seconds < (runningUnderSanitizer ? 180 : 30))
    }
}
