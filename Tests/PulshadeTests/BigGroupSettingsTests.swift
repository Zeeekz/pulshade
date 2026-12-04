import Testing
import Foundation
import CryptoKit
@testable import Pulshade

/// Group settings too big for one envelope go through the blob store (`SettingsRef`): what is named, what is checked, and
/// what is refused. The relay round trips and whole groups are in `BigGroupSettingsRelayTests`.
struct BigGroupSettingsTests {
    let group = UUID()

    /// A long name: 64 characters of four bytes each, the most a card allows.
    static let longName = String(repeating: "\u{1D504}", count: 64)

    static func settings(group: UUID, members count: Int, owner: GroupMemberKeys) -> GroupSettings {
        var cards = [MemberCard.make(owner, group: group, name: longName, avatar: nil, color: 1).withoutAvatar]
        for _ in 1..<count {
            cards.append(MemberCard.make(GroupMemberKeys(seed: .random(32), group: group), group: group, name: longName, avatar: nil, color: 3).withoutAvatar)
        }
        var s = GroupSettings(group: group, kind: .group, version: 7, epoch: 3, title: String(repeating: "\u{1D504}", count: 100),
                              about: String(repeating: "\u{1D504}", count: 500), owner: owner.publicKey, members: cards,
                              epochCheck: GroupEpoch.fresh(number: 3).check)
        s.sign(with: owner)
        return s
    }

    @Test func fiveThousandMembersWithLongNamesGoThroughTheBlobStore() throws {
        let owner = GroupMemberKeys(seed: .random(32), group: group)
        let s = Self.settings(group: group, members: 5_000, owner: owner)
        let inline = try Payload.groupSettings(s).wire(framed: false)
        #expect(!GroupSeal.fits(payload: inline.count), "far past one envelope (\(inline.count) bytes)")
        #expect(SettingsRef.needsBlob(s))
        let plain = try #require(SettingsRef.encode(s))
        #expect(plain.count <= SettingsRef.maxSize, "within what a reference may name (\(plain.count) bytes)")
        #expect(s.fitsInMailbox, "so it can be posted")

        let upload = try #require(SettingsRef.prepare(plain, settings: s))
        let ref = upload.ref
        #expect(ref.isValid && ref.group == group && ref.version == s.version && ref.size == plain.count)
        #expect(ref.expires.timeIntervalSinceNow > SettingsRef.reuseLeft)
        // What goes in the envelope is small.
        let posted = try Payload.groupSettingsRef(ref).wire(framed: false)
        #expect(posted.count < 1_024 && GroupSeal.fits(payload: posted.count))
        #expect(try Payload.fromWire(posted) == .groupSettingsRef(ref))

        // Sealed piece by piece as the upload does, and opened as the download does.
        let prepared = try #require(upload.prepared)
        var sealed = Data()
        for i in 0..<prepared.attachment.pieceCount {
            let from = i * BlobCrypto.plainPiece
            sealed += try BlobCrypto.seal(plain.subdata(in: from..<min(from + BlobCrypto.plainPiece, plain.count)), key: ref.key, id: ref.id,
                                          index: i, last: i == prepared.attachment.pieceCount - 1)
        }
        var opened = Data()
        for i in 0..<prepared.attachment.pieceCount {
            let r = BlobCrypto.sealedRange(of: i)
            opened += try BlobCrypto.open(sealed.subdata(in: r.lowerBound..<min(r.upperBound + 1, sealed.count)), key: ref.key, id: ref.id,
                                          index: i, last: i == prepared.attachment.pieceCount - 1)
        }
        let back = try #require(ref.settings(from: opened))
        #expect(back == s && back.signatureIsValid, "the same signed settings, checked as if they came inline")
        #expect(!back.wellFormed(), "a group still holds at most \(GroupSettings.maxMembers): a new epoch's key goes to everyone in one envelope")

        // Anything else than what was named is refused.
        var changed = opened
        changed[changed.count / 2] ^= 1
        #expect(ref.settings(from: changed) == nil)
        #expect(ref.settings(from: opened.dropLast()) == nil)
        var otherGroup = ref
        otherGroup.group = UUID()
        #expect(otherGroup.settings(from: opened) == nil)
        var otherVersion = ref
        otherVersion.version += 1
        #expect(otherVersion.settings(from: opened) == nil)
    }

    /// A full group of 1,000 with long names and a long description doesn't fit one envelope; it used to be refused when
    /// someone was added. Now it goes through the blob store and the change is taken as before.
    @Test func aFullGroupWithLongNamesCanStillBeChanged() throws {
        let owner = GroupMemberKeys(seed: .random(32), group: group)
        let full = Self.settings(group: group, members: GroupSettings.maxMembers, owner: owner)
        var base = full
        base.members.removeLast()
        base.version -= 1
        base.sign(with: owner)
        #expect(base.wellFormed() && full.wellFormed())
        #expect(!GroupSeal.fits(payload: try Payload.groupSettings(full).wire(framed: false).count), "too big for one envelope")
        #expect(full.fitsInMailbox && SettingsRef.needsBlob(full))
        let plain = try #require(SettingsRef.encode(full))
        let ref = try #require(SettingsRef.prepare(plain, settings: full)).ref
        let back = try #require(ref.settings(from: plain))
        #expect(base.accepts(back), "adding the thousandth member is taken")
    }

    @Test func smallSettingsStayInline() {
        let owner = GroupMemberKeys(seed: .random(32), group: group)
        let s = Self.settings(group: group, members: 3, owner: owner)
        #expect(!SettingsRef.needsBlob(s), "apps from before read these")
        #expect(SettingsRef.needsBlob(s, limit: 0))
    }

    @Test func aReferenceNamingTooMuchOrSomethingOddIsRefused() throws {
        let owner = GroupMemberKeys(seed: .random(32), group: group)
        let s = Self.settings(group: group, members: 2, owner: owner)
        let plain = try #require(SettingsRef.encode(s))
        let good = try #require(SettingsRef.prepare(plain, settings: s)).ref
        #expect(good.isValid)
        var r = good
        r.size = SettingsRef.maxSize + 1
        #expect(!r.isValid, "over the cap: never fetched")
        r = good
        r.padded = BlobPadding.relayMax
        #expect(!r.isValid, "padding past what the cap could need")
        r = good
        r.padded = 10
        #expect(!r.isValid, "padding smaller than the sealed copy")
        r = good
        r.id = good.id.uppercased()
        #expect(!r.isValid)
        r = good
        r.id = "../" + good.id.dropFirst(3)
        #expect(!r.isValid)
        r = good
        r.key = Data(count: 16)
        #expect(!r.isValid)
        r = good
        r.sha256 = Data(count: 31)
        #expect(!r.isValid)
        r = good
        r.version = 0
        #expect(!r.isValid)
        #expect(r.settings(from: plain) == nil, "an invalid reference opens nothing")
        // Nobody handed a reference can erase the copy: it carries no erase secret.
        #expect(good.attachment.secret == Data(count: 32))
        let wire = try JSONEncoder.pulshade.encode(good)
        let upload = try #require(SettingsRef.prepare(plain, settings: s))
        #expect(wire.range(of: upload.secret) == nil)
    }

    @Test func anUploadResumesWithTheSameBytesOrNotAtAll() throws {
        let owner = GroupMemberKeys(seed: .random(32), group: group)
        let s = Self.settings(group: group, members: 2, owner: owner)
        let plain = try #require(SettingsRef.encode(s))
        var upload = try #require(SettingsRef.prepare(plain, settings: s))
        let prepared = try #require(upload.prepared)
        #expect(prepared.memory == plain && prepared.attachment.secret == upload.secret && prepared.attachment.id == upload.ref.id)
        #expect(prepared.pieceHashes.count == prepared.attachment.pieceCount)
        upload.plain = plain.dropLast()
        #expect(upload.prepared == nil, "other bytes would go under the same key and nonce")
        upload.plain = nil
        #expect(upload.prepared == nil)
        #expect(SettingsRef.encode(s) == plain, "the same settings encode to the same bytes, so a copy can be named again")
    }

    /// Apps from before don't know these: they can't read them, and so drop them, rather than act on part of one.
    @Test func anOlderAppCantReadWhatNamesTheBlobStore() throws {
        let owner = GroupMemberKeys(seed: .random(32), group: group)
        let s = Self.settings(group: group, members: 2, owner: owner)
        let plain = try #require(SettingsRef.encode(s))
        let ref = try #require(SettingsRef.prepare(plain, settings: s)).ref
        let invite = GroupInvite(settings: s, epoch: GroupEpoch(number: 3, key: .random(32), days: 7, started: Date(timeIntervalSince1970: 1_900_000_000)))
        let inviteRef = GroupInviteRef(invite, settings: ref)
        #expect(inviteRef.invite(s) == invite)
        // The invite type apps from before decode needs settings, which this hasn't got.
        #expect(throws: (any Error).self) { try JSONDecoder.pulshade.decode(GroupInvite.self, from: JSONEncoder.pulshade.encode(inviteRef)) }
        // A payload case an app doesn't know isn't read at all.
        let unknown = Data(#"{"groupSettingsFromTheFuture":{"_0":{}}}"#.utf8)
        #expect(throws: (any Error).self) { try Payload.fromWire(unknown) }
        for payload in [Payload.groupSettingsRef(ref), .groupInviteRef(inviteRef)] {
            #expect(try Payload.fromWire(payload.wire(framed: false)) == payload)
        }
        #expect(try JSONDecoder.pulshade.decode(JoinMail.self, from: JSONEncoder.pulshade.encode(JoinMail.admittedRef(inviteRef))) == .admittedRef(inviteRef))
        #expect(Payload.groupSettingsRef(ref).goesWithoutChain && !Payload.groupSettingsRef(ref).isChat && Payload.groupInviteRef(inviteRef).isInvite)
    }
}

/// The same through a real relay (see scripts/test.sh): a 5,000-member copy up and back, and whole groups whose settings
/// travel by the blob store.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PULSHADE_RELAY_TEST"] == "1"), .serialized)
struct BigGroupSettingsRelayTests {
    private func makeUser(_ name: String) async throws -> AppModel {
        let model = testModel("pulshade-bigsettings")
        try await model.create(identity: .generate(), profile: Profile(name: name), passcode: "test-passcode")
        return model
    }

    private func settle(_ models: AppModel..., rounds: Int = 6) async {
        for _ in 0..<rounds { for m in models { await m.syncOnceFully() } }
    }

    private func until(_ models: [AppModel], seconds: Double = 20, _ done: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end {
            for m in models { await m.syncOnceFully() }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Alice knows Bob and Cara, and every app has heard from the others'.
    private func trio() async throws -> (AppModel, AppModel, AppModel, String, String) {
        let alice = try await makeUser("Alice"), bob = try await makeUser("Bob"), cara = try await makeUser("Cara")
        _ = try #require(bob.addContact(code: alice.makeInviteCode(), nickname: ""))
        _ = try #require(cara.addContact(code: alice.makeInviteCode(), nickname: ""))
        await settle(alice, bob, cara)
        await until([alice, bob, cara]) {
            alice.visibleContacts.contains { $0.name == "Bob" } && alice.visibleContacts.contains { $0.name == "Cara" }
        }
        let bobFP = try #require(alice.visibleContacts.first { $0.name == "Bob" }).fingerprint
        let caraFP = try #require(alice.visibleContacts.first { $0.name == "Cara" }).fingerprint
        for fp in [bobFP, caraFP] { alice.send("hi", in: alice.startConversation(kind: .direct, title: "", members: [fp]).id) }
        await settle(alice, bob, cara)
        for m in [bob, cara] {
            if let chat = m.data.conversations.first(where: { $0.kind == .direct }) { m.send("hey", in: chat.id) }
        }
        await settle(alice, bob, cara)
        return (alice, bob, cara, bobFP, caraFP)
    }

    private var relay: RelayClient { RelayClient(base: URL(string: AppData.defaultRelay)!, lane: "big-settings-check") }

    @Test func aFiveThousandMemberCopyGoesUpAndComesBack() async throws {
        let group = UUID()
        let owner = GroupMemberKeys(seed: .random(32), group: group)
        let s = BigGroupSettingsTests.settings(group: group, members: 5_000, owner: owner)
        let plain = try #require(SettingsRef.encode(s))
        let upload = try #require(SettingsRef.prepare(plain, settings: s))
        try await BlobTransfer.upload(try #require(upload.prepared), to: relay) { _ in }
        let (fetched, gone) = await AppModel.fetchSettings(upload.ref, from: relay)
        #expect(!gone)
        let back = try #require(fetched.flatMap { upload.ref.settings(from: $0) })
        #expect(back == s && back.signatureIsValid)
        // A reference whose hash doesn't match what the relay holds is never worth trying again; nor is one it doesn't have.
        var wrong = upload.ref
        wrong.sha256 = Data(SHA256.hash(data: Data("other".utf8)))
        let (none, damaged) = await AppModel.fetchSettings(wrong, from: relay)
        #expect(none == nil && damaged)
        var missing = upload.ref
        missing.id = Data.random(16).hex
        let (nothing, absent) = await AppModel.fetchSettings(missing, from: relay)
        #expect(nothing == nil && absent)
        _ = try? await relay.blobDelete(upload.ref.id, secret: upload.secret)
    }

    /// Alice's phone treats every settings change as too big for an envelope: invites, new members, changes and a removal
    /// all go through the blob store, and the group works as ever.
    @Test func aGroupWhoseSettingsGoByTheBlobStoreWorks() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        alice.settingsInlineLimit = 0
        let group = alice.startConversation(kind: .group, title: "Night owls", members: [bobFP, caraFP])
        await until([alice, bob, cara], seconds: 30) {
            alice.conversation(group.id)?.members.count == 2
                && bob.conversation(group.id)?.members.count == 2 && cara.conversation(group.id)?.members.count == 2
                && bob.conversation(group.id)?.shared?.joining == false && cara.conversation(group.id)?.shared?.joining == false
        }
        #expect(bob.conversation(group.id)?.title == "Night owls" && cara.conversation(group.id)?.shared?.joining == false)
        let uploads = try #require(alice.conversation(group.id)?.shared?.settingsUploads)
        #expect(!uploads.isEmpty && uploads.allSatisfy { $0.done && $0.plain == nil }, "uploaded, and the plain copy let go")
        #expect(try await relay.blobHead(try #require(uploads.last).ref.id) != nil, "one sealed copy is there for the group")

        alice.updateDetails(group.id, title: "Early birds", about: "", avatar: nil)
        await until([alice, bob, cara], seconds: 30) { bob.conversation(group.id)?.title == "Early birds" && cara.conversation(group.id)?.title == "Early birds" }
        #expect(bob.conversation(group.id)?.title == "Early birds" && cara.conversation(group.id)?.title == "Early birds")
        #expect(bob.conversation(group.id)?.shared?.settingsFetches?.isEmpty ?? true)

        bob.send("hi all", in: group.id)
        await until([alice, bob, cara]) { cara.conversation(group.id)?.messages.contains { $0.text == "hi all" } == true }
        #expect(cara.conversation(group.id)?.messages.contains { $0.text == "hi all" } == true)

        // A removal: the new key, then settings that move to it, through the blob store.
        let caraInGroup = try #require(alice.conversation(group.id)?.members.first { alice.displayName($0) == "Cara" })
        let before = try #require(alice.conversation(group.id)?.shared?.current?.number)
        alice.removeMember(group.id, caraInGroup)
        await until([alice, bob, cara], seconds: 30) {
            cara.conversation(group.id)?.shared?.gone == true && bob.conversation(group.id)?.shared?.current?.number == before + 1
        }
        #expect(cara.conversation(group.id)?.shared?.gone == true)
        #expect(bob.conversation(group.id)?.members.count == 1)
        bob.send("just us now", in: group.id)
        await until([alice, bob]) { alice.conversation(group.id)?.messages.contains { $0.text == "just us now" } == true }
        #expect(alice.conversation(group.id)?.messages.contains { $0.text == "just us now" } == true)
    }

    /// A copy the relay no longer has is let go of: the group isn't, and the next change (signed by the owner, who may
    /// skip versions) brings the member up to date.
    @Test func aCopyThatIsGoneDoesntBreakTheGroup() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        alice.settingsInlineLimit = 0
        let group = alice.startConversation(kind: .group, title: "Crew", members: [bobFP, caraFP])
        await until([alice, bob, cara], seconds: 30) {
            bob.conversation(group.id)?.members.count == 2 && cara.conversation(group.id)?.members.count == 2
                && bob.conversation(group.id)?.shared?.joining == false && cara.conversation(group.id)?.shared?.joining == false
        }
        // Bob is away while Alice changes the title and her copy goes up, and the relay then loses it.
        alice.updateDetails(group.id, title: "Lost", about: "", avatar: nil)
        await until([alice], seconds: 30) {
            alice.conversation(group.id)?.shared?.outbox.isEmpty == true && alice.conversation(group.id)?.shared?.settingsUploads?.last?.done == true
        }
        let lost = try #require(alice.conversation(group.id)?.shared?.settingsUploads?.last)
        #expect(lost.ref.version == alice.conversation(group.id)?.shared?.settings.version)
        try await relay.blobDelete(lost.ref.id, secret: lost.secret)
        await settle(bob, rounds: 4)
        await until([bob], seconds: 40) { bob.conversation(group.id)?.shared?.settingsFetches?.isEmpty ?? true }
        #expect(bob.conversation(group.id)?.shared?.settingsFetches?.isEmpty ?? true, "let go of")
        #expect(bob.conversation(group.id)?.shared?.missedKey == true, "a newer version may have moved to a new key: asked for")
        #expect(bob.conversation(group.id)?.title == "Crew" && bob.conversation(group.id)?.shared?.gone == false)

        alice.updateDetails(group.id, title: "Found", about: "", avatar: nil)
        await until([alice, bob], seconds: 30) { bob.conversation(group.id)?.title == "Found" }
        #expect(bob.conversation(group.id)?.title == "Found")
        bob.send("still here", in: group.id)
        await until([alice, bob]) { alice.conversation(group.id)?.messages.contains { $0.text == "still here" } == true }
        #expect(alice.conversation(group.id)?.messages.contains { $0.text == "still here" } == true)
    }

    /// A removal whose settings can't be uploaded is given up: the phone that made it goes back to the version and epoch
    /// before (nobody else ever saw the new ones), so it still reads and is read, and makes the removal again later.
    @Test func aChangeWhoseUploadIsGivenUpIsRolledBack() async throws {
        let (alice, bob, cara, bobFP, caraFP) = try await trio()
        defer { for m in [alice, bob, cara] { m.lock() } }
        alice.settingsInlineLimit = 0
        let group = alice.startConversation(kind: .group, title: "Crew", members: [bobFP, caraFP])
        await until([alice, bob, cara], seconds: 30) {
            bob.conversation(group.id)?.members.count == 2 && cara.conversation(group.id)?.members.count == 2
                && bob.conversation(group.id)?.shared?.joining == false && cara.conversation(group.id)?.shared?.joining == false
        }
        let held = try #require(alice.conversation(group.id)?.shared?.settings)
        let epoch = try #require(alice.conversation(group.id)?.shared?.current?.number)
        alice.failsSettingsUploadsForTests = true
        let caraInGroup = try #require(alice.conversation(group.id)?.members.first { alice.displayName($0) == "Cara" })
        alice.removeMember(group.id, caraInGroup)
        #expect(alice.conversation(group.id)?.shared?.current?.number == epoch + 1)
        await until([alice], seconds: 10) { alice.conversation(group.id)?.shared?.settings == held }
        #expect(alice.conversation(group.id)?.shared?.settings == held, "back on the version before")
        #expect(alice.conversation(group.id)?.shared?.current?.number == epoch, "and its epoch")
        alice.failsSettingsUploadsForTests = false
        // Tried again, and this time it goes up: everyone moves on without Cara.
        await until([alice, bob, cara], seconds: 60) {
            cara.conversation(group.id)?.shared?.gone == true && bob.conversation(group.id)?.shared?.current?.number == epoch + 1
                && alice.conversation(group.id)?.shared?.current?.number == epoch + 1
        }
        #expect(bob.conversation(group.id)?.shared?.current?.number == epoch + 1)
        alice.send("just us", in: group.id)
        await until([alice, bob]) { bob.conversation(group.id)?.messages.contains { $0.text == "just us" } == true }
        #expect(bob.conversation(group.id)?.messages.contains { $0.text == "just us" } == true)
    }
}
