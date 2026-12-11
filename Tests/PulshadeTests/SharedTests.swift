import Testing
import Foundation
import CryptoKit
import PulshadeShared

/// What the app and Pulshade Admin both rely on: sealed reports, signed announcements and the reports mailbox.
struct SharedTests {
    private let card = ReportCard(subjectKey: Data(repeating: 7, count: 32), subjectHandle: "nova", subjectName: "Nova",
                                  reason: "Spam or scams", details: "sends links to everyone", reporterHandle: nil)

    /// A report is sealed to the X25519 reports key and the ML-KEM one together: it takes both to open it, so neither
    /// kind of key broken on its own is enough.
    @Test func onlyBothReportsKeysOpenAReport() throws {
        let key = Curve25519.KeyAgreement.PrivateKey(), kem = try MLKEM768.PrivateKey()
        let sealed = try ReportSeal.seal(card, to: key.publicKey.rawRepresentation, kem: kem.publicKey.rawRepresentation)
        #expect(ReportSeal.isHybrid(sealed))
        #expect(try ReportSeal.open(sealed, with: key, kem: kem) == card)
        #expect(throws: (any Error).self) { try ReportSeal.open(sealed, with: Curve25519.KeyAgreement.PrivateKey(), kem: kem) }
        #expect(throws: (any Error).self) { try ReportSeal.open(sealed, with: key, kem: try MLKEM768.PrivateKey()) }
        #expect(throws: (any Error).self) { try ReportSeal.open(sealed, with: key) }
        // Every part is authenticated: the throwaway key, the ML-KEM ciphertext and the box.
        for at in [20, 60, sealed.count - 1] {
            var tampered = sealed
            tampered[at] ^= 1
            #expect(throws: (any Error).self) { try ReportSeal.open(tampered, with: key, kem: kem) }
        }
        // Cut short anywhere, it is refused and never read past its end.
        for length in [0, 10, 18, 50, 1_138, 1_139] {
            #expect(throws: (any Error).self) { try ReportSeal.open(sealed.prefix(length), with: key, kem: kem) }
        }
    }

    /// Apps up to 1.1 seal to the X25519 key alone. Those still open, with or without the ML-KEM key at hand; one can't
    /// be passed off as the newer kind, or the other way round.
    @Test func reportsFromOlderAppsStillOpen() throws {
        let key = Curve25519.KeyAgreement.PrivateKey(), kem = try MLKEM768.PrivateKey()
        let older = try ReportSeal.sealClassical(card, to: key.publicKey.rawRepresentation)
        #expect(!ReportSeal.isHybrid(older))
        #expect(try ReportSeal.open(older, with: key) == card)
        #expect(try ReportSeal.open(older, with: key, kem: kem) == card)
        #expect(throws: (any Error).self) { try ReportSeal.open(older, with: Curve25519.KeyAgreement.PrivateKey()) }
        var relabelled = older
        relabelled[17] = UInt8(ascii: "3")
        #expect(throws: (any Error).self) { try ReportSeal.open(relabelled, with: key, kem: kem) }
        var newer = try ReportSeal.seal(card, to: key.publicKey.rawRepresentation, kem: kem.publicKey.rawRepresentation)
        newer[17] = UInt8(ascii: "2")
        #expect(throws: (any Error).self) { try ReportSeal.open(newer, with: key, kem: kem) }
    }

    @Test func reportSizesGiveLittleAway() throws {
        let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation, kem = try MLKEM768.PrivateKey().publicKey.rawRepresentation
        var long = card
        long.details = String(repeating: "x", count: 600)
        #expect(try ReportSeal.seal(card, to: key, kem: kem).count == ReportSeal.seal(long, to: key, kem: kem).count)
    }

    @Test func announcementsCountOnlyFromTheAdminKeyAndUnchanged() throws {
        let admin = Curve25519.Signing.PrivateKey(), adminKey = admin.publicKey.rawRepresentation
        let news = try Announcement.make("Calls are here.", signedBy: admin)
        #expect(news.isGenuine(adminKey: adminKey))
        #expect(!news.isGenuine(adminKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation))
        #expect(!news.isGenuine(adminKey: nil), "a build without the admin key trusts none")
        var edited = news
        edited.text = "Calls are gone."
        #expect(!edited.isGenuine(adminKey: adminKey), "the relay can't change a word")
        var redated = news
        redated.date += 1
        #expect(!redated.isGenuine(adminKey: adminKey))
    }

    @Test func theReportsMailboxMustBeSignedByTheAdminKey() throws {
        let admin = Curve25519.Signing.PrivateKey()
        var inbox = ReportInbox(sendID: "c2VuZA==", agreementKey: "YWdyZWU=", signingKey: admin.publicKey.rawRepresentation.base64EncodedString())
        inbox.sig = try admin.signature(for: ReportInbox.signedPart(inbox)).base64EncodedString()
        #expect(inbox.isGenuine(adminKey: admin.publicKey.rawRepresentation))
        #expect(!inbox.isGenuine(adminKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation))
        var moved = inbox
        moved.sendID = "ZWxzZXdoZXJl"
        #expect(!moved.isGenuine(adminKey: admin.publicKey.rawRepresentation), "a relay can't point reports elsewhere")
    }

    /// The mailbox names an ML-KEM key as well, under a second signature from the admin key. Reports are sealed only
    /// to a mailbox that has both keys and both signatures: with the ML-KEM key taken off or swapped (by the relay,
    /// say), there is nothing to seal to, and no report goes out under the X25519 key alone.
    @Test func reportsAreSealedOnlyToAMailboxWithBothKeysSigned() throws {
        let admin = Curve25519.Signing.PrivateKey(), adminKey = admin.publicKey.rawRepresentation
        let agreement = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let kem = try MLKEM768.PrivateKey().publicKey.rawRepresentation
        var inbox = ReportInbox(sendID: "c2VuZA==", agreementKey: agreement.base64EncodedString(), signingKey: adminKey.base64EncodedString(),
                                kemKey: kem.base64EncodedString(), issued: 1_800_000_000)
        try inbox.sign(with: admin)
        let keys = try #require(inbox.sealingKeys(adminKey: adminKey))
        #expect(keys.agreement == agreement && keys.kem == kem && keys.issued == 1_800_000_000)
        #expect(inbox.isGenuine(adminKey: adminKey), "apps up to 1.1 still take it: the first signature leaves the new key out")
        #expect(inbox.sealingKeys(adminKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation) == nil)
        #expect(inbox.sealingKeys(adminKey: nil) == nil)

        var stripped = inbox
        stripped.kemKey = nil
        stripped.kemSig = nil
        #expect(stripped.isGenuine(adminKey: adminKey) && stripped.sealingKeys(adminKey: adminKey) == nil, "the key can't be taken off")
        var swapped = inbox
        swapped.kemKey = try MLKEM768.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        #expect(swapped.sealingKeys(adminKey: adminKey) == nil, "or swapped for another")
        var unsigned = inbox
        unsigned.kemSig = nil
        #expect(unsigned.sealingKeys(adminKey: adminKey) == nil)
        var moved = inbox
        moved.sendID = "ZWxzZXdoZXJl"
        #expect(moved.sealingKeys(adminKey: adminKey) == nil)
        var other = inbox
        other.agreementKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        #expect(other.sealingKeys(adminKey: adminKey) == nil)
        // The date it was published is under the same signature: it can't be changed or taken off, and one without a
        // date (signed or not) is nothing to seal to.
        var redated = inbox
        redated.issued = 1_900_000_000
        #expect(redated.sealingKeys(adminKey: adminKey) == nil, "the date can't be moved on")
        var undated = inbox
        undated.issued = nil
        #expect(undated.sealingKeys(adminKey: adminKey) == nil)
        try undated.sign(with: admin)
        #expect(undated.sealingKeys(adminKey: adminKey) == nil, "nor is one the admin key signed without a date")
        // One an admin app from before published: genuine, and nothing to seal to.
        var older = ReportInbox(sendID: "c2VuZA==", agreementKey: agreement.base64EncodedString(), signingKey: adminKey.base64EncodedString())
        try older.sign(with: admin)
        #expect(older.kemSig == nil && older.isGenuine(adminKey: adminKey) && older.sealingKeys(adminKey: adminKey) == nil)
        // A key that isn't an ML-KEM-768 key, even signed.
        var short = inbox
        short.kemKey = Data(repeating: 1, count: 40).base64EncodedString()
        try short.sign(with: admin)
        #expect(short.sealingKeys(adminKey: adminKey) == nil)
        // A device uses no mailbox older than the newest it has seen, nor one dated more than a day ahead of its clock.
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(ReportInbox.isCurrent(1_800_000_000, newest: nil, now: now))
        #expect(ReportInbox.isCurrent(1_800_000_000, newest: 1_800_000_000, now: now), "the same one again")
        #expect(ReportInbox.isCurrent(1_800_000_001, newest: 1_800_000_000, now: now))
        #expect(!ReportInbox.isCurrent(1_799_999_999, newest: 1_800_000_000, now: now), "an older one put back")
        #expect(ReportInbox.isCurrent(1_800_080_000, newest: nil, now: now), "the admin Mac's clock a little ahead")
        #expect(!ReportInbox.isCurrent(1_800_090_000, newest: nil, now: now), "dated far ahead: it would shut out every later one")
        // One the admin app hasn't published again for too long isn't used, even by a phone that has seen no other.
        #expect(ReportInbox.isCurrent(1_800_000_000 - ReportInbox.life + 1, newest: nil, now: now))
        #expect(!ReportInbox.isCurrent(1_800_000_000 - ReportInbox.life, newest: nil, now: now), "too old to send to")
        #expect(ReportInbox.republishAfter * 2 < ReportInbox.life, "the admin app publishes again well inside that time")
        // It comes back from JSON the same, as the relay hands it on.
        #expect(try JSONDecoder().decode(ReportInbox.self, from: JSONEncoder().encode(inbox)).sealingKeys(adminKey: adminKey)?.kem == kem)
    }
}
