import Testing
import Foundation
import CryptoKit
@testable import Pulshade

/// Join links for groups that share one mailbox, end to end through a real relay (see scripts/test.sh): someone nobody in
/// the group knows reads a link's preview, asks, and is let in (or waits for a yes, or is turned down).
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PULSHADE_RELAY_TEST"] == "1"), .serialized)
struct JoinLinkFlowTests {
    private func makeUser(_ name: String) async throws -> AppModel {
        let model = testModel("pulshade-joinlink")
        try await model.create(identity: .generate(), profile: Profile(name: name), passcode: "test-passcode")
        return model
    }

    private func settle(_ models: AppModel..., rounds: Int = 6) async {
        for _ in 0..<rounds { for m in models { await m.syncOnceFully() } }
    }

    /// Syncs and reads join mailboxes until `done`, or for `seconds`.
    private func until(_ models: [AppModel], seconds: Double = 20, _ done: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end {
            for m in models {
                await m.syncOnce()
                m.tendJoinLinks(force: true)
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    /// A link as Alice (the owner) shares it.
    private func code(_ owner: AppModel, _ link: JoinLink, _ group: Conversation) -> GroupLinkCode {
        owner.linkCode(link, in: group.id) ?? GroupLinkCode(secret: Data(), check: Data())
    }

    private func preview(_ who: AppModel, _ code: GroupLinkCode) async -> GroupPreview? {
        for _ in 0..<40 {
            if let found = await who.previewGroup(code) { return found }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return nil
    }

    /// Alice owns a shared group with Bob in it; Dana knows neither.
    private func group() async throws -> (AppModel, AppModel, AppModel, Conversation) {
        let alice = try await makeUser("Alice"), bob = try await makeUser("Bob"), dana = try await makeUser("Dana")
        let b = try #require(alice.addContact(code: bob.makeInviteCode(), nickname: ""))
        await settle(alice, bob)
        let chat = alice.startConversation(kind: .direct, title: "", members: [b.fingerprint])
        alice.send("hi", in: chat.id)
        await settle(alice, bob)
        if let back = bob.data.conversations.first(where: { $0.kind == .direct }) { bob.send("hey", in: back.id) }
        // Alice has heard from Bob's app, so she knows it takes part in groups that share one mailbox.
        await until([alice, bob]) { alice.contact(b.fingerprint, in: nil).map { alice.takes($0, .group) } == true }
        let group = alice.startConversation(kind: .group, title: "Night owls", members: [b.fingerprint])
        #expect(group.shared != nil)
        await until([alice, bob]) { bob.conversation(group.id)?.shared?.joining == false }
        return (alice, bob, dana, group)
    }

    @Test func someoneWithAnOpenLinkSeesThePreviewJoinsAndTalks() async throws {
        let (alice, bob, dana, group) = try await group()
        defer { for m in [alice, bob, dana] { m.lock() } }
        bob.send("before dana", in: group.id)
        await until([alice, bob]) { alice.conversation(group.id)?.messages.contains { $0.text == "before dana" } == true }

        let link = try #require(alice.makeJoinLink(in: group.id, label: "Friends", approval: false))
        await until([alice, bob]) { bob.joinLinks(group.id)?.links.count == 1 }
        #expect(bob.joinLinks(group.id)?.link(link.id) == link, "every member holds the links")
        #expect(bob.makeJoinLink(in: group.id, label: "Mine", approval: false) == nil, "only admins make links")

        let code = try #require(GroupLinkCode(code(alice, link, group).link))
        let seen = try #require(await preview(dana, code))
        #expect(seen.title == "Night owls" && seen.members == 2 && !seen.approval)
        // The link has an ML-KEM key next to its X25519 one, and a mailbox for requests sealed to both.
        let secrets = try #require(alice.conversation(group.id)?.shared?.linkSecrets?[link.id.uuidString])
        #expect(seen.hybrid != nil && seen.hybrid?.kem == secrets.kemPublicKey && seen.hybrid?.mailbox == secrets.pqMailboxSendID)

        dana.askToJoin(seen, persona: nil)
        let ask = try #require(dana.data.joinAsks.first)
        #expect(ask.request.first == EnvelopeCore.versionPQ && ask.mailbox == secrets.pqMailboxSendID, "sealed to both keys, to that mailbox")
        #expect(JoinSeal.open(ask.request, with: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: secrets.requestKey)) == nil,
                "the X25519 key alone doesn't open it")
        await until([alice, bob, dana]) {
            dana.conversation(group.id)?.shared?.joining == false && bob.conversation(group.id)?.members.count == 2
        }
        let danaGroup = try #require(dana.conversation(group.id))
        #expect(danaGroup.members.count == 2 && danaGroup.title == "Night owls")
        #expect(dana.data.joinAsks.isEmpty, "answered")
        #expect(!danaGroup.messages.contains { $0.text == "before dana" }, "a newcomer can't read what was said before")
        #expect(alice.joinLinks(group.id)?.link(link.id)?.used == 1)
        // Nobody learnt anyone's account: Dana is known to the group by a key made for it.
        let danaForBob = try #require(bob.data.contacts.first { $0.name == "Dana" })
        #expect(danaForBob.hidden && danaForBob.signingKey != dana.identity?.signingKey.publicKey.rawRepresentation)

        dana.send("hi all", in: group.id)
        await until([alice, bob, dana]) { bob.conversation(group.id)?.messages.contains { $0.text == "hi all" } == true }
        #expect(bob.conversation(group.id)?.messages.contains { $0.text == "hi all" } == true)
        bob.send("welcome", in: group.id)
        await until([alice, bob, dana]) { dana.conversation(group.id)?.messages.contains { $0.text == "welcome" } == true }
        #expect(dana.conversation(group.id)?.messages.contains { $0.text == "welcome" } == true)
    }

    @Test func aGroupsPublicNameOpensItsJoinScreen() async throws {
        let (alice, bob, dana, group) = try await group()
        defer { for m in [alice, bob, dana] { m.lock() } }
        let name = "owls_" + String(UUID().uuidString.prefix(8)).lowercased()

        await #expect(throws: AppModel.PublicNameError.self, "only the owner names a group") {
            try await bob.setPublicName(name, for: group.id)
        }
        try await alice.setPublicName(name, for: group.id, approval: false)
        let claimed = try #require(alice.publicName(group.id))
        let linkID = try #require(claimed.link)
        let link = try #require(alice.joinLinks(group.id)?.link(linkID))
        #expect(!link.approval && link.label == "Public name")

        // Looking the name up opens nothing by itself (a contact's handle is checked in the background too); Contacts
        // and chat search then open the group's join screen.
        await #expect(throws: AppModel.DirectoryError.publicName) { _ = try await dana.findProfile(name) }
        #expect(dana.openedGroupLink == nil && dana.openedCode == nil)
        #expect(dana.openFoundPublicName(name))
        let opened = try #require(dana.openedGroupLink)
        #expect(opened.code == code(alice, link, group))
        let seen = try #require(await preview(dana, opened.code))
        #expect(seen.title == "Night owls")
        dana.askToJoin(seen, persona: nil)
        await until([alice, bob, dana]) { dana.conversation(group.id)?.shared?.joining == false }
        #expect(dana.conversation(group.id)?.title == "Night owls")

        // Reset its link: the name follows the new code.
        alice.resetJoinLink(link.id, in: group.id)
        let fresh = try #require(alice.joinLinks(group.id)?.link(link.id))
        for _ in 0..<40 {
            dana.openedGroupLink = nil
            _ = try? await dana.findProfile(name)
            dana.openFoundPublicName(name)
            if dana.openedGroupLink?.code == code(alice, fresh, group) { break }
            try? await Task.sleep(for: .milliseconds(150))
        }
        #expect(dana.openedGroupLink?.code == code(alice, fresh, group))

        // Let go of: nobody finds it, and its link is gone with it.
        await alice.removePublicName(for: group.id)
        #expect(alice.publicName(group.id) == nil && alice.joinLinks(group.id)?.link(link.id) == nil)
        #expect(alice.data.namesToRelease.isEmpty, "the relay let go of it")
        dana.openedGroupLink = nil
        #expect(try await dana.findProfile(name) == nil && dana.openedGroupLink == nil)
    }

    @Test func deletingANamedGroupLetsItsNameGo() async throws {
        let (alice, bob, dana, group) = try await group()
        defer { for m in [alice, bob, dana] { m.lock() } }
        let name = "gone_" + String(UUID().uuidString.prefix(8)).lowercased()
        try await alice.setPublicName(name, for: group.id)
        await #expect(throws: AppModel.DirectoryError.publicName) { _ = try await dana.findProfile(name) }
        alice.delete(group.id)
        for _ in 0..<40 where !alice.data.namesToRelease.isEmpty { try? await Task.sleep(for: .milliseconds(150)) }
        #expect(alice.data.namesToRelease.isEmpty && alice.data.publicNames.isEmpty)
        #expect(try await dana.findProfile(name) == nil)
    }

    @Test func aShortLinkOpensTheGroupLinkAndOnlyItsMakerCanChangeIt() async throws {
        let (alice, bob, dana, group) = try await group()
        defer { for m in [alice, bob, dana] { m.lock() } }
        WebLinks.domainOverride = "pul.sh"
        defer { WebLinks.domainOverride = nil }
        let link = try #require(alice.makeJoinLink(in: group.id, label: "Short", approval: false))
        let target = code(alice, link, group).text
        #expect(alice.sharedLink(target) == nil, "nothing to share until it's on the relay")
        await alice.prepareShortLink(target)
        let shared = try #require(alice.sharedLink(target))
        #expect(shared.count < 45)
        guard case let .short(short) = try #require(WebLinks.parse(URL(string: shared)!)) else { Issue.record("not short"); return }

        // Dana opens it: it stands for the group's link.
        #expect(try await dana.resolveShortLink(short) == .group(code(alice, link, group)))

        // Dana, who has the letters, can't point it somewhere else.
        let danas = Curve25519.Signing.PrivateKey()
        let invite = dana.makeInviteCode()
        let hijack = try #require(short.entry(.init(target: invite), key: danas, updated: alice.directoryStamp(short.listing) + 600_000))
        let client = try #require(dana.client(nil, lane: "test-hijack"))
        await #expect(throws: RelayClient.DirectoryError.self) { try await client.claim(short.listing, hijack) }
        #expect(try await dana.resolveShortLink(short) == .group(code(alice, link, group)))

        // The link reset: the short link says it no longer works.
        alice.resetJoinLink(link.id, in: group.id)
        await alice.tendShortLinks()
        await #expect(throws: AppModel.ShortLinkError.gone) { _ = try await dana.resolveShortLink(short) }
        #expect(alice.data.shortLinks.allSatisfy { $0.target != target }, "done with once the relay has the note")
    }

    @Test func aLinkThatNeedsApprovalWaitsForAnAdmin() async throws {
        let (alice, bob, dana, group) = try await group()
        let erin = try await makeUser("Erin")
        defer { for m in [alice, bob, dana, erin] { m.lock() } }
        let link = try #require(alice.makeJoinLink(in: group.id, label: "", approval: true))
        let seen = try #require(await preview(dana, code(alice, link, group)))
        #expect(seen.approval)

        dana.askToJoin(seen, note: "Bob told me about it", persona: nil)
        erin.askToJoin(try #require(await preview(erin, code(alice, link, group))), persona: nil)
        await until([alice, dana, erin]) { alice.heldJoins(group.id).count == 2 }
        let held = alice.heldJoins(group.id)
        #expect(held.count == 2)
        #expect(held.first { $0.request.card.name == "Dana" }?.request.note == "Bob told me about it")
        #expect(dana.conversation(group.id) == nil, "not in until someone says yes")

        let danaKey = try #require(held.first { $0.request.card.name == "Dana" }?.id)
        let erinKey = try #require(held.first { $0.request.card.name == "Erin" }?.id)
        alice.approveJoin(danaKey, in: group.id)
        alice.declineJoin(erinKey, in: group.id)
        await until([alice, bob, dana, erin]) {
            dana.conversation(group.id)?.shared?.joining == false && erin.data.joinAsks.first?.declined == true
        }
        #expect(dana.conversation(group.id)?.shared?.joining == false)
        #expect(erin.data.joinAsks.first?.declined == true && erin.conversation(group.id) == nil)
        await until([alice]) { alice.heldJoins(group.id).isEmpty }
        #expect(alice.heldJoins(group.id).isEmpty, "both let go of on the relay")
    }

    @Test func bansUseLimitsAndResetsAreKept() async throws {
        let (alice, bob, dana, group) = try await group()
        let erin = try await makeUser("Erin")
        defer { for m in [alice, bob, dana, erin] { m.lock() } }
        let link = try #require(alice.makeJoinLink(in: group.id, label: "One", approval: false, limit: 1))
        dana.askToJoin(try #require(await preview(dana, code(alice, link, group))), persona: nil)
        await until([alice, dana]) { dana.conversation(group.id)?.shared?.joining == false }
        #expect(dana.conversation(group.id)?.shared?.joining == false)

        // Used up: the next person is turned down, and the preview stops being offered once it's rewritten.
        erin.askToJoin(try #require(await preview(erin, code(alice, link, group))), persona: nil)
        await until([alice, erin]) { erin.data.joinAsks.first?.declined == true }
        #expect(erin.data.joinAsks.first?.declined == true)

        // Dana is banned: out, and turned down when she asks again through another link.
        let danaFP = try #require(alice.conversation(group.id)?.members.first { alice.displayName($0) == "Dana" })
        alice.banMember(danaFP, in: group.id)
        await until([alice, bob, dana]) { dana.conversation(group.id)?.shared?.gone == true }
        #expect(dana.conversation(group.id)?.shared?.gone == true)
        let open = try #require(alice.makeJoinLink(in: group.id, label: "Open", approval: false))
        dana.cancelJoinAsk(dana.data.joinAsks.first?.id ?? UUID())
        dana.askToJoin(try #require(await preview(dana, code(alice, open, group))), persona: nil)
        await until([alice, dana]) { dana.data.joinAsks.first?.declined == true }
        #expect(dana.data.joinAsks.first?.declined == true)
        #expect(alice.conversation(group.id)?.shared?.settings.members.count == 2)

        // Reset: the old link's preview is gone, the new one works.
        alice.resetJoinLink(open.id, in: group.id)
        let fresh = try #require(alice.joinLinks(group.id)?.link(open.id))
        #expect(fresh.secret != open.secret)
        var gone = false
        for _ in 0..<40 where !gone {
            gone = await erin.previewGroup(code(alice, open, group)) == nil
            try? await Task.sleep(for: .milliseconds(150))
        }
        #expect(gone, "the old link stops working")
        #expect(await preview(erin, code(alice, fresh, group)) != nil)
    }

    /// Members see a link's public parts only: the keys that read and open requests are sealed to the admins. A forged
    /// "you're in" from a member who isn't an admin, offering a group of their own, is refused by the newcomer's phone.
    @Test func onlyAdminsHoldTheLinkKeysAndAForgedAnswerIsRefused() async throws {
        let (alice, bob, dana, group) = try await group()
        defer { for m in [alice, bob, dana] { m.lock() } }
        let link = try #require(alice.makeJoinLink(in: group.id, label: "", approval: true))
        await until([alice, bob]) { bob.joinLinks(group.id)?.link(link.id) != nil }
        #expect(alice.conversation(group.id)?.shared?.linkSecrets?[link.id.uuidString] != nil, "the admin holds the keys")
        #expect(bob.conversation(group.id)?.shared?.linkSecrets == nil, "a member doesn't")
        let bobKeys = try #require(bob.memberKeys(nil, group: group.id))
        #expect(bob.joinLinks(group.id)?.open(with: bobKeys) == nil, "and can't open the admins' copy")

        let seen = try #require(await preview(dana, code(alice, link, group)))
        #expect(seen.owner == alice.memberKeys(nil, group: group.id)?.publicKey)
        dana.askToJoin(seen, persona: nil)
        await until([alice, dana]) { dana.data.joinAsks.first?.sent == true }
        let ask = try #require(dana.data.joinAsks.first)
        let danaCard = try #require(dana.memberKeys(nil, group: group.id))

        // Bob, a member, makes a group of his own under the same id, with Dana in it, and answers her first.
        var fake = try #require(bob.conversation(group.id)?.shared?.settings)
        let epoch = GroupEpoch.fresh(number: fake.epoch + 1)
        fake.owner = bobKeys.publicKey
        fake.admins = []
        fake.members.append(MemberCard.make(danaCard, group: group.id, name: "Dana", avatar: nil, color: nil))
        fake.version += 5
        fake.epoch = epoch.number
        fake.epochCheck = epoch.check
        fake.sign(with: bobKeys)
        let blob = try #require(JoinSeal.sealClassical(.admitted(GroupInvite(settings: fake, epoch: epoch)), from: bobKeys, to: danaCard.agreement.publicKey.rawRepresentation))
        let relay = RelayClient(base: try #require(URL(string: AppData.defaultRelay)), lane: "forger")
        try await relay.deposit(blob, to: Mailbox.sendID(for: ask.reply))
        let decline = try #require(JoinSeal.sealClassical(.declined(group: group.id), from: bobKeys, to: danaCard.agreement.publicKey.rawRepresentation))
        try await relay.deposit(decline, to: Mailbox.sendID(for: ask.reply))
        await until([dana], seconds: 4) { dana.conversation(group.id) != nil }
        #expect(dana.conversation(group.id) == nil, "Bob's group isn't taken")
        #expect(dana.data.joinAsks.first?.declined == false, "nor his \"no\"")

        // The real admin says yes, and that's taken.
        await until([alice, dana]) { alice.heldJoins(group.id).count == 1 }
        alice.approveJoin(try #require(alice.heldJoins(group.id).first?.id), in: group.id)
        await until([alice, bob, dana]) { dana.conversation(group.id)?.shared?.joining == false }
        #expect(dana.conversation(group.id)?.shared?.settings.owner == alice.memberKeys(nil, group: group.id)?.publicKey)
    }

    /// Someone who stops being an admin had the links' keys: every link gets new ones, sealed to the admins left.
    @Test func linksGetNewKeysWhenSomeoneStopsBeingAnAdmin() async throws {
        let (alice, bob, dana, group) = try await group()
        defer { for m in [alice, bob, dana] { m.lock() } }
        let bobInAlice = try #require(alice.conversation(group.id)?.members.first)
        alice.setAdmin(group.id, bobInAlice, true)
        await until([alice, bob]) { bob.conversation(group.id)?.amAdmin == true }
        let link = try #require(alice.makeJoinLink(in: group.id, label: "", approval: false))
        await until([alice, bob]) { bob.conversation(group.id)?.shared?.linkSecrets?[link.id.uuidString] != nil }
        #expect(bob.conversation(group.id)?.shared?.linkSecrets?[link.id.uuidString] != nil, "an admin gets the keys")

        alice.setAdmin(group.id, bobInAlice, false)
        await until([alice, bob]) {
            bob.conversation(group.id)?.amAdmin == false && bob.joinLinks(group.id)?.link(link.id)?.secret != link.secret
        }
        let renewed = try #require(alice.joinLinks(group.id)?.link(link.id))
        #expect(renewed.secret != link.secret && renewed.requestPublic != link.requestPublic, "new keys for the link")
        #expect(bob.conversation(group.id)?.shared?.linkSecrets == nil, "and none for Bob")
        #expect(await dana.previewGroup(code(alice, link, group)) == nil, "the old link stops working")
        #expect(await preview(dana, code(alice, renewed, group)) != nil, "the new one works")
    }

    /// A link made before build 28 has no second secret. The owner's phone gives it one, seals it to the admins and writes
    /// the preview again with the ML-KEM key; a request is then sealed to both keys. A request from an older app, sealed
    /// to the X25519 key alone into the link's first mailbox, is still let in. And when an admin's older app seals the
    /// links' keys again without the second secret, the owner's phone keeps it and hands it out once more.
    @Test func aLinkFromBeforeGetsItsSecondKeyAndOlderAppsStillWork() async throws {
        let (alice, bob, dana, group) = try await group()
        defer { for m in [alice, bob, dana] { m.lock() } }
        let bobInAlice = try #require(alice.conversation(group.id)?.members.first)
        alice.setAdmin(group.id, bobInAlice, true)
        await until([alice, bob]) { bob.conversation(group.id)?.amAdmin == true }
        let link = try #require(alice.makeJoinLink(in: group.id, label: "", approval: false))
        let id = link.id.uuidString
        await until([alice, bob]) { bob.conversation(group.id)?.shared?.linkSecrets?[id] != nil }
        /// Takes the link's second secret off someone's phone, as an app from before build 28 holds its keys.
        func forgetSecond(_ who: AppModel, _ id: String = id) throws {
            let i = try #require(who.index(of: group.id))
            who.data.conversations[i].shared?.linkSecrets?[id]?.pq = nil
        }

        // As it was before build 28: nobody holds a second secret for the link.
        try forgetSecond(alice)
        try forgetSecond(bob)
        await until([alice, bob]) {
            alice.conversation(group.id)?.shared?.linkSecrets?[id]?.pq != nil
                && bob.conversation(group.id)?.shared?.linkSecrets?[id]?.pq == alice.conversation(group.id)?.shared?.linkSecrets?[id]?.pq
        }
        let second = try #require(alice.conversation(group.id)?.shared?.linkSecrets?[id])
        #expect(second.pq != nil && second.requestKey == bob.conversation(group.id)?.shared?.linkSecrets?[id]?.requestKey)
        #expect(bob.conversation(group.id)?.shared?.linkSecrets?[id]?.pq == second.pq, "sealed to the other admin too")
        #expect(alice.joinLinks(group.id)?.link(link.id)?.secret == link.secret, "the link itself is the one people already have")
        var seen: GroupPreview?
        for _ in 0..<40 where seen?.hybrid?.kem != second.kemPublicKey {
            seen = await dana.previewGroup(code(alice, link, group))
            try? await Task.sleep(for: .milliseconds(150))
        }
        #expect(seen?.hybrid?.kem == second.kemPublicKey && seen?.hybrid?.mailbox == second.pqMailboxSendID, "the preview written again")

        // An admin's app from before changes the links (a ban, say): it seals the keys again without the second secret.
        await until([alice, bob]) { bob.joinLinks(group.id)?.version == alice.joinLinks(group.id)?.version }
        try forgetSecond(bob)
        let version = try #require(alice.joinLinks(group.id)?.version)
        bob.unban(Data(repeating: 9, count: 32), in: group.id)
        #expect(bob.joinLinks(group.id)?.version == version + 1)
        await until([alice, bob]) {
            (alice.joinLinks(group.id)?.version ?? 0) > version + 1
                && bob.conversation(group.id)?.shared?.linkSecrets?[id]?.pq == second.pq
        }
        #expect(alice.conversation(group.id)?.shared?.linkSecrets?[id]?.pq == second.pq, "the owner's phone kept it")
        #expect(bob.conversation(group.id)?.shared?.linkSecrets?[id]?.pq == second.pq, "and sealed it to the admins again")

        // Someone on an older app asks through the link: sealed to the X25519 key alone, into the first mailbox.
        let older = try await ask(through: link, in: group.id, sealedAgo: 5, name: "Older")
        await until([alice, bob]) { alice.conversation(group.id)?.shared?.settings.isMember(older) == true }
        #expect(alice.conversation(group.id)?.shared?.settings.isMember(older) == true, "still let in")

        // Dana, on this build, asks with both keys.
        dana.askToJoin(try #require(seen), persona: nil)
        #expect(dana.data.joinAsks.first?.request.first == EnvelopeCore.versionPQ)
        await until([alice, bob, dana]) { dana.conversation(group.id)?.shared?.joining == false }
        #expect(dana.conversation(group.id)?.shared?.joining == false)

        // Later, an admin's older app makes another link: its keys come without a second secret. The owner's phone gives
        // it one as well (not only the first time it meets such a link), and never signs a preview for it without the
        // ML-KEM key in the meantime.
        let later = try #require(bob.makeJoinLink(in: group.id, label: "Later", approval: false))
        #expect(bob.conversation(group.id)?.shared?.linkSecrets?[later.id.uuidString].map { $0.pq == nil } == true,
                "an admin who isn't the owner leaves the second secret to the owner's phone, on this build too")
        await until([alice, bob]) { alice.conversation(group.id)?.shared?.linkSecrets?[later.id.uuidString] != nil }
        try forgetSecond(alice, later.id.uuidString)
        try forgetSecond(bob, later.id.uuidString)
        let owner = try #require(alice.index(of: group.id))
        alice.data.conversations[owner].shared?.previews?[later.id.uuidString] = nil
        alice.writePreviews(at: owner)
        #expect(alice.conversation(group.id)?.shared?.previews?[later.id.uuidString] == nil, "no preview with one key from this build")
        await until([alice, bob]) {
            let mine = alice.conversation(group.id)?.shared?.linkSecrets?[later.id.uuidString]?.pq
            return mine != nil && bob.conversation(group.id)?.shared?.linkSecrets?[later.id.uuidString]?.pq == mine
        }
        let laterKeys = try #require(alice.conversation(group.id)?.shared?.linkSecrets?[later.id.uuidString])
        #expect(laterKeys.pq != nil && bob.conversation(group.id)?.shared?.linkSecrets?[later.id.uuidString]?.pq == laterKeys.pq)
        var laterSeen: GroupPreview?
        for _ in 0..<40 where laterSeen?.hybrid?.kem != laterKeys.kemPublicKey {
            laterSeen = await dana.previewGroup(code(alice, later, group))
            try? await Task.sleep(for: .milliseconds(150))
        }
        #expect(laterSeen?.hybrid?.kem == laterKeys.kemPublicKey && laterSeen?.hybrid?.mailbox == laterKeys.pqMailboxSendID)

        // The owner's phone loses what it held while the newest version is one that left the second secret out (and no
        // other admin has it either): it makes the very same secret again, from its own keys and the link's, so the
        // mailbox requests were sent to is the one read from then on, and nothing waiting there is left behind.
        let aliceKeys = try #require(alice.memberKeys(nil, group: group.id))
        #expect(laterKeys.pq == aliceKeys.linkSecond(requestPublic: later.requestPublic, mailboxSendID: later.mailboxSendID))
        try forgetSecond(alice, later.id.uuidString)
        try forgetSecond(bob, later.id.uuidString)
        await until([alice, bob]) {
            let mine = alice.conversation(group.id)?.shared?.linkSecrets?[later.id.uuidString]?.pq
            return mine != nil && bob.conversation(group.id)?.shared?.linkSecrets?[later.id.uuidString]?.pq == mine
        }
        #expect(alice.conversation(group.id)?.shared?.linkSecrets?[later.id.uuidString]?.pq == laterKeys.pq, "the same secret, so the same mailbox")
        #expect(bob.conversation(group.id)?.shared?.linkSecrets?[later.id.uuidString]?.pq == laterKeys.pq)

        // Someone holding the link (or the relay, with an older copy) puts a preview without the ML-KEM key in its
        // place: the two older signatures still check, since they leave that key out. Dana's phone has seen this link
        // with the key, and doesn't take the link without it again.
        var stripped = try #require(laterSeen)
        stripped.requestKem = nil
        stripped.pqMailbox = nil
        stripped.pqSignature = nil
        let slot = try #require(JoinSlot.keys(later.secret))
        let sealed = try #require(JoinSlot.seal(stripped, with: slot))
        let relay = RelayClient(base: try #require(URL(string: AppData.defaultRelay)), lane: "stripper")
        let put = SpareSlot.proof("pulshade.backup.put.v1", slot, body: sealed)
        try await relay.putBackup(sealed, key: put.0, sig: put.1, ts: put.2)
        let get = SpareSlot.proof("pulshade.backup.get.v1", slot)
        let inSlot = JoinSlot.open(try #require(try await relay.backup(key: get.0, sig: get.1, ts: get.2, limit: JoinSlot.maxBlob)), with: slot)
        #expect(inSlot?.hybrid == nil && inSlot?.link == later.id, "the slot holds the preview with one key")
        #expect(await dana.previewGroup(code(alice, later, group)) == nil, "not taken for a link seen with both")
        #expect(dana.data.hybridLinks.contains(JoinSlot.tag(later.secret)))
    }

    /// A request already dealt with can't be sent again (by the relay, say) to put someone back after they've left.
    @Test func aReplayedRequestDoesntBringSomeoneBack() async throws {
        let (alice, bob, dana, group) = try await group()
        defer { for m in [alice, bob, dana] { m.lock() } }
        let link = try #require(alice.makeJoinLink(in: group.id, label: "", approval: false))
        dana.askToJoin(try #require(await preview(dana, code(alice, link, group))), persona: nil)
        let ask = try #require(dana.data.joinAsks.first)
        await until([alice, dana]) { dana.conversation(group.id)?.shared?.joining == false }
        let danaKey = try #require(dana.memberKeys(nil, group: group.id)?.publicKey)
        #expect(alice.conversation(group.id)?.shared?.settings.isMember(danaKey) == true)

        // Dana leaves; the owner's phone takes her out.
        dana.delete(try #require(dana.conversation(group.id)?.id))
        await until([alice, dana]) { alice.conversation(group.id)?.shared?.settings.isMember(danaKey) == false }
        #expect(alice.conversation(group.id)?.shared?.settings.isMember(danaKey) == false)

        // Her old request turns up again.
        let relay = RelayClient(base: try #require(URL(string: AppData.defaultRelay)), lane: "replayer")
        try await relay.deposit(ask.request, to: ask.mailbox)
        await until([alice], seconds: 4) { alice.conversation(group.id)?.shared?.settings.isMember(danaKey) == true }
        #expect(alice.conversation(group.id)?.shared?.settings.isMember(danaKey) == false, "not added again")
    }

    /// A request someone sealed `age` ago through `link`, as their app would have, put in the link's mailbox. Returns the
    /// asker's key in the group.
    @discardableResult
    private func ask(through link: JoinLink, in group: UUID, sealedAgo age: TimeInterval, name: String = "Asker") async throws -> Data {
        let keys = GroupMemberKeys(seed: .random(32), group: group)
        let card = MemberCard.make(keys, group: group, name: name, avatar: nil, color: nil)
        let request = JoinRequest(group: group, link: link.id, card: card, reply: .random(32), note: nil, at: Date().addingTimeInterval(-age))
        let body = try JSONEncoder.pulshade.encode(JoinMail.request(request))
        let blob = try EnvelopeCore.seal(body: body, framed: true, signing: keys.signing, agreement: keys.agreement, device: Data(),
                                         caps: 0, at: Date().addingTimeInterval(-age), to: link.requestPublic)
        let relay = RelayClient(base: try #require(URL(string: AppData.defaultRelay)), lane: "asker")
        try await relay.deposit(blob, to: link.mailboxSendID)
        return keys.publicKey
    }

    /// A request that waited for a yes is still there after the admin's phone restarts more than a day after it was sent,
    /// and can be let in; one that reached the relay late (two days after it was sealed) is taken too, but even through an
    /// open link only with a yes. One past a week goes.
    @Test func aWaitingRequestOutlastsADayAndARestart() async throws {
        let (alice, bob, dana, group) = try await group()
        defer { for m in [alice, bob, dana] { m.lock() } }
        let link = try #require(alice.makeJoinLink(in: group.id, label: "", approval: true))
        await until([alice, bob]) { bob.joinLinks(group.id)?.link(link.id) != nil }
        let late = try await ask(through: link, in: group.id, sealedAgo: 2 * 86_400, name: "Late")
        try await ask(through: link, in: group.id, sealedAgo: 8 * 86_400, name: "Too late")
        await until([alice]) { alice.heldJoins(group.id).count == 1 }
        #expect(alice.heldJoins(group.id).map(\.request.card.name) == ["Late"], "two days old is taken, eight is not")
        let held = try #require(alice.heldJoins(group.id).first)
        #expect(held.digest != nil && held.sent != nil)
        // The phone restarts (nothing opened is remembered in memory): the request is known by its hash, not judged afresh.
        alice.joinOpened = [:]
        for _ in 0..<3 { alice.tendJoinLinks(force: true); try? await Task.sleep(for: .milliseconds(400)) }
        #expect(alice.heldJoins(group.id).count == 1, "still waiting after a restart")
        alice.approveJoin(held.id, in: group.id)
        await until([alice, bob]) { alice.conversation(group.id)?.shared?.settings.isMember(late) == true }
        #expect(alice.conversation(group.id)?.shared?.settings.isMember(late) == true)

        // Through an open link a late request isn't let in on its own: it waits for a yes.
        let open = try #require(alice.makeJoinLink(in: group.id, label: "Open", approval: false))
        await until([alice, bob]) { bob.joinLinks(group.id)?.link(open.id) != nil }
        let lateOpen = try await ask(through: open, in: group.id, sealedAgo: 30 * 3600, name: "Late open")
        await until([alice]) { alice.heldJoins(group.id).count == 1 }
        #expect(alice.heldJoins(group.id).first?.request.card.signingKey == lateOpen)
        #expect(alice.conversation(group.id)?.shared?.settings.isMember(lateOpen) == false)
    }

    /// A request dated more than a few minutes ahead is dropped: dated a day on, it would stay "fresh" (let in on its own
    /// through an open link) for a day longer than the requests dealt with are remembered. One a little ahead (a phone
    /// whose clock is fast) is taken.
    @Test func aRequestDatedAheadIsDropped() async throws {
        let (alice, bob, dana, group) = try await group()
        defer { for m in [alice, bob, dana] { m.lock() } }
        let link = try #require(alice.makeJoinLink(in: group.id, label: "", approval: true))
        await until([alice, bob]) { bob.joinLinks(group.id)?.link(link.id) != nil }
        try await ask(through: link, in: group.id, sealedAgo: -3600, name: "An hour ahead")
        try await ask(through: link, in: group.id, sealedAgo: -120, name: "Fast clock")
        await until([alice]) { !alice.heldJoins(group.id).isEmpty }
        for _ in 0..<3 { alice.tendJoinLinks(force: true); try? await Task.sleep(for: .milliseconds(400)) }
        #expect(alice.heldJoins(group.id).map(\.request.card.name) == ["Fast clock"])
    }

    /// More requests than the relay hands over from one mailbox at a time (64) are all seen, by every admin: past that the
    /// admin's phone moves them to the link's held box. "Decline all" by one admin clears them for the other too.
    @Test func moreThan64RequestsAreAllSeenAndCanBeDeclinedAtOnce() async throws {
        let (alice, bob, dana, group) = try await group()
        defer { for m in [alice, bob, dana] { m.lock() } }
        let bobInAlice = try #require(alice.conversation(group.id)?.members.first)
        alice.setAdmin(group.id, bobInAlice, true)
        await until([alice, bob]) { bob.conversation(group.id)?.amAdmin == true }
        let link = try #require(alice.makeJoinLink(in: group.id, label: "", approval: true))
        await until([alice, bob]) { bob.conversation(group.id)?.shared?.linkSecrets?[link.id.uuidString] != nil }
        let count = 70
        for n in 0..<count { try await ask(through: link, in: group.id, sealedAgo: 60, name: "Asker \(n)") }
        await until([alice, bob], seconds: 60) { alice.heldJoins(group.id).count == count && bob.heldJoins(group.id).count == count }
        #expect(alice.heldJoins(group.id).count == count, "every request, not only the first 64")
        #expect(bob.heldJoins(group.id).count == count, "and another admin sees them all too")
        #expect(alice.heldJoins(group.id).contains { $0.boxed == true }, "some went to the held box")

        bob.declineAllJoins(link: link.id, in: group.id)
        #expect(bob.heldJoins(group.id).isEmpty)
        await until([alice, bob], seconds: 30) { alice.heldJoins(group.id).isEmpty }
        #expect(alice.heldJoins(group.id).isEmpty, "declined by one admin, gone for the other")
        // And they don't come back.
        for _ in 0..<3 { alice.tendJoinLinks(force: true); bob.tendJoinLinks(force: true); try? await Task.sleep(for: .milliseconds(400)) }
        #expect(alice.heldJoins(group.id).isEmpty && bob.heldJoins(group.id).isEmpty)
    }

    /// The same for requests sealed to both of the link's keys, which come through its second mailbox: past 64 they
    /// move to the held box that goes with that mailbox (keyed from the link's second secret, which the relay never
    /// sees), every admin sees them all, and "decline all" by one admin clears them for the other.
    @Test func moreThan64RequestsSealedToBothKeysAreAllSeenToo() async throws {
        let (alice, bob, dana, group) = try await group()
        defer { for m in [alice, bob, dana] { m.lock() } }
        let bobInAlice = try #require(alice.conversation(group.id)?.members.first)
        alice.setAdmin(group.id, bobInAlice, true)
        await until([alice, bob]) { bob.conversation(group.id)?.amAdmin == true }
        let link = try #require(alice.makeJoinLink(in: group.id, label: "", approval: true))
        await until([alice, bob]) { bob.conversation(group.id)?.shared?.linkSecrets?[link.id.uuidString]?.pq != nil }
        let secrets = try #require(alice.conversation(group.id)?.shared?.linkSecrets?[link.id.uuidString])
        let kem = try #require(secrets.kemPublicKey), mailbox = try #require(secrets.pqMailboxSendID)
        let relay = RelayClient(base: try #require(URL(string: AppData.defaultRelay)), lane: "asker")
        let count = 70
        for n in 0..<count {
            let keys = GroupMemberKeys(seed: .random(32), group: group.id)
            let card = MemberCard.make(keys, group: group.id, name: "Asker \(n)", avatar: nil, color: nil)
            let request = JoinRequest(group: group.id, link: link.id, card: card, reply: .random(32), note: nil, at: wholeSecond(Date()))
            try await relay.deposit(try #require(JoinSeal.seal(.request(request), from: keys, to: link.requestPublic, kem: kem)), to: mailbox)
        }
        await until([alice, bob], seconds: 60) { alice.heldJoins(group.id).count == count && bob.heldJoins(group.id).count == count }
        #expect(alice.heldJoins(group.id).count == count, "every request, not only the first 64")
        #expect(bob.heldJoins(group.id).count == count, "and another admin sees them all too")
        #expect(alice.heldJoins(group.id).allSatisfy { $0.second == true }, "each known by the mailbox it came through")
        #expect(alice.heldJoins(group.id).contains { $0.boxed == true }, "some went to the held box")
        // What went to a held box went to the second one: the first, whose keys the relay could make, holds nothing.
        let first = try await relay.fetch([], groups: [(JoinHeldBox.receiveKey(secrets), 0)]).groups
        let second = try await relay.fetch([], groups: [(try #require(JoinHeldBox.receiveKey(secrets, second: true)), 0)]).groups
        #expect(first.isEmpty && !second.isEmpty)
        #expect(second.allSatisfy { JoinHeldBox.openRequest($0.blob, secrets) == nil }, "and the first box's key opens none of it")
        #expect(second.contains { JoinHeldBox.openRequest($0.blob, secrets, second: true) != nil })

        bob.declineAllJoins(link: link.id, in: group.id)
        #expect(bob.heldJoins(group.id).isEmpty)
        await until([alice, bob], seconds: 30) { alice.heldJoins(group.id).isEmpty }
        #expect(alice.heldJoins(group.id).isEmpty, "declined by one admin, gone for the other")
        for _ in 0..<3 { alice.tendJoinLinks(force: true); bob.tendJoinLinks(force: true); try? await Task.sleep(for: .milliseconds(400)) }
        #expect(alice.heldJoins(group.id).isEmpty && bob.heldJoins(group.id).isEmpty, "and they don't come back")
    }

    /// The first held box's keys come from a value the relay sees, so the relay could put a note or a copy of a request
    /// there itself. Neither does anything to a request sealed to both keys, which is only ever judged by its own box.
    @Test func aNoteInTheFirstHeldBoxDoesNothingToARequestSealedToBothKeys() async throws {
        let (alice, bob, dana, group) = try await group()
        defer { for m in [alice, bob, dana] { m.lock() } }
        let link = try #require(alice.makeJoinLink(in: group.id, label: "", approval: true))
        let secrets = try #require(alice.conversation(group.id)?.shared?.linkSecrets?[link.id.uuidString])
        let kem = try #require(secrets.kemPublicKey), mailbox = try #require(secrets.pqMailboxSendID)
        let relay = RelayClient(base: try #require(URL(string: AppData.defaultRelay)), lane: "asker")
        let keys = GroupMemberKeys(seed: .random(32), group: group.id)
        let card = MemberCard.make(keys, group: group.id, name: "Asker", avatar: nil, color: nil)
        let request = JoinRequest(group: group.id, link: link.id, card: card, reply: .random(32), note: nil, at: wholeSecond(Date()))
        let blob = try #require(JoinSeal.seal(.request(request), from: keys, to: link.requestPublic, kem: kem))
        try await relay.deposit(blob, to: mailbox)
        await until([alice]) { alice.heldJoins(group.id).count == 1 }
        let held = try #require(alice.heldJoins(group.id).first)
        let digest = try #require(held.digest)
        #expect(held.second == true)

        // What the relay could make: a note in the first box naming the request, and a copy of the request beside it.
        _ = try await relay.depositGroup(try #require(JoinHeldBox.decided([digest], secrets)), to: JoinHeldBox.sendID(secrets),
                                         days: JoinHeldBox.days, wake: false, prove: true)
        _ = try await relay.depositGroup(try #require(JoinHeldBox.sealRequest(blob, secrets)), to: JoinHeldBox.sendID(secrets),
                                         days: JoinHeldBox.days, wake: false)
        #expect(try await relay.fetch([], groups: [(JoinHeldBox.receiveKey(secrets), 0)]).groups.count == 2, "both are in the first box")
        for _ in 0..<4 {
            await alice.syncOnce()
            alice.tendJoinLinks(force: true)
            try? await Task.sleep(for: .milliseconds(400))
        }
        #expect(alice.heldJoins(group.id).map(\.digest) == [digest], "the request still waits for a yes")
        #expect(alice.heldJoins(group.id).first?.second == true)

        // The same two in the second box, which only an admin can write to, do count: another admin decided.
        let box = try #require(JoinHeldBox.sendID(secrets, second: true))
        _ = try await relay.depositGroup(try #require(JoinHeldBox.sealRequest(blob, secrets, second: true)), to: box,
                                         days: JoinHeldBox.days, wake: false, prove: true)
        _ = try await relay.depositGroup(try #require(JoinHeldBox.decided([digest], secrets, second: true)), to: box,
                                         days: JoinHeldBox.days, wake: false)
        await until([alice], seconds: 30) { alice.heldJoins(group.id).isEmpty }
        #expect(alice.heldJoins(group.id).isEmpty)
    }

    /// The owner's phone signs every link's preview, and names in it the keys requests are sealed to. For a link whose
    /// keys it doesn't hold it signs none (it couldn't name the second key), and gives the link new keys.
    @Test func aLinkWhoseKeysTheOwnersPhoneDoesntHoldGetsNewOnesAndNoPreviewWithOneKey() async throws {
        let (alice, bob, dana, group) = try await group()
        defer { for m in [alice, bob, dana] { m.lock() } }
        let bobInAlice = try #require(alice.conversation(group.id)?.members.first)
        alice.setAdmin(group.id, bobInAlice, true)
        await until([alice, bob]) { bob.conversation(group.id)?.amAdmin == true }
        let link = try #require(alice.makeJoinLink(in: group.id, label: "", approval: false))
        let id = link.id.uuidString
        await until([alice, bob]) { bob.conversation(group.id)?.shared?.linkSecrets?[id]?.pq != nil }

        let i = try #require(alice.index(of: group.id))
        alice.data.conversations[i].shared?.linkSecrets?[id] = nil
        alice.data.conversations[i].shared?.previews?[id] = nil
        alice.writePreviews(at: i)
        #expect(alice.conversation(group.id)?.shared?.previews?[id] == nil, "no preview for keys this phone can't name")

        await until([alice, bob]) {
            guard let now = alice.conversation(group.id)?.shared?.links?.link(link.id), now.secret != link.secret,
                  let mine = alice.conversation(group.id)?.shared?.linkSecrets?[id], now.matches(mine), mine.pq != nil else { return false }
            return bob.conversation(group.id)?.shared?.linkSecrets?[id] == mine
        }
        let renewed = try #require(alice.conversation(group.id)?.shared?.links?.link(link.id))
        let mine = try #require(alice.conversation(group.id)?.shared?.linkSecrets?[id])
        #expect(renewed.secret != link.secret && renewed.requestPublic != link.requestPublic, "new keys and a new link")
        #expect(renewed.matches(mine) && mine.pq != nil)
        #expect(bob.conversation(group.id)?.shared?.linkSecrets?[id] == mine, "sealed to the other admin")
        // (The preview itself isn't read back here: the relay takes only so many preview reads and writes an hour from
        // one address, and this suite uses most of them. `aLinkFromBeforeGetsItsSecondKeyAndOlderAppsStillWork` reads
        // one written the same way.)
        #expect(mine.kemPublicKey != nil && mine.pqMailboxSendID != nil, "all its preview needs to name both keys")
    }
}

/// Links, previews and requests on their own, without a relay.
struct JoinLinkTests {
    @Test func aLinkReadsBackAndOnlyAStaffMembersPreviewPasses() throws {
        let group = UUID()
        let admin = GroupMemberKeys(seed: .random(32), group: group)
        let other = GroupMemberKeys(seed: .random(32), group: group)
        let (link, secrets) = try #require(JoinLink.make(label: "x", approval: false, expires: nil, limit: nil, creator: admin.publicKey))
        #expect(link.matches(secrets))
        let code = try #require(GroupLinkCode(link.code(owner: admin.publicKey).link))
        #expect(code == link.code(owner: admin.publicKey) && code.check.count == 16)
        #expect(GroupLinkCode("pulshade://invite/abc") == nil && GroupLinkCode(link.code(owner: admin.publicKey).text) == nil, "only a group link")

        func preview(owner: Data, admins: [Data], by keys: GroupMemberKeys) -> GroupPreview {
            var p = GroupPreview(group: group, link: link.id, title: "T", about: nil, avatar: nil, members: 3, approval: false, expires: nil,
                                 requestKey: link.requestPublic, mailbox: link.mailboxSendID, owner: owner, admins: admins, made: wholeSecond(Date()))
            p.sign(with: keys)
            return p
        }
        let good = preview(owner: admin.publicKey, admins: [], by: admin)
        #expect(good.verified(by: code))
        var forged = good
        forged.title = "Something else"
        #expect(!forged.verified(by: code), "changed after signing")
        #expect(!preview(owner: admin.publicKey, admins: [], by: other).verified(by: code), "signed by someone the link doesn't name")
        #expect(!preview(owner: other.publicKey, admins: [], by: admin).verified(by: code), "its maker isn't the owner or an admin by it")

        let slot = try #require(JoinSlot.keys(link.secret))
        let sealed = try #require(JoinSlot.seal(good, with: slot))
        #expect(sealed.count > 32 * 1024 && sealed.count < 33 * 1024, "every preview one size")
        #expect(JoinSlot.open(sealed, with: slot) == good)
        let wrong = try #require(JoinSlot.keys(.random(32)))
        #expect(JoinSlot.open(sealed, with: wrong) == nil)
    }

    @Test func linkKeysOpenOnlyForTheAdminsTheyWereSealedTo() throws {
        let group = UUID()
        let owner = GroupMemberKeys(seed: .random(32), group: group)
        let admin = GroupMemberKeys(seed: .random(32), group: group)
        let member = GroupMemberKeys(seed: .random(32), group: group)
        let (link, secrets) = try #require(JoinLink.make(label: "", approval: false, expires: nil, limit: nil, creator: owner.publicKey))
        var links = GroupLinks(group: group, version: 1, links: [link])
        links.seal([link.id: secrets], to: [MemberCard.make(owner, group: group, name: "", avatar: nil, color: nil),
                                            MemberCard.make(admin, group: group, name: "", avatar: nil, color: nil)])
        links.sign(with: owner)
        #expect(links.signatureIsValid && links.wellFormed)
        #expect(links.open(with: owner)?[link.id] == secrets && links.open(with: admin)?[link.id] == secrets)
        #expect(links.open(with: member) == nil, "a member has no copy")
        #expect(links.sealedTo == [owner.publicKey, admin.publicKey])
        // A copy that doesn't match the link (someone swapped the keys) isn't taken.
        var swapped = links
        swapped.links[0].requestPublic = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        #expect(swapped.open(with: admin)?[link.id] == nil)
    }

    @Test func theOwnersVersionOfTheLinksWinsATie() throws {
        let group = UUID()
        let owner = GroupMemberKeys(seed: .random(32), group: group)
        let admin = GroupMemberKeys(seed: .random(32), group: group)
        let second = GroupMemberKeys(seed: .random(32), group: group)
        let settings = GroupSettings(group: group, kind: .group, version: 1, epoch: 1, title: "Crew", owner: owner.publicKey,
                                     admins: [admin.publicKey, second.publicKey],
                                     members: [owner, admin, second].map { MemberCard.make($0, group: group, name: "m", avatar: nil, color: nil) })
        var mine = GroupLinks(group: group, version: 4)
        mine.sign(with: owner)
        var theirs = GroupLinks(group: group, version: 4, bans: [Data.random(32)])
        theirs.sign(with: admin)
        #expect(mine.winsOver(theirs, settings: settings) && !theirs.winsOver(mine, settings: settings))
        // Between two admins, the one the owner listed first, however often the other signs again.
        for n in 0..<20 {
            var retry = GroupLinks(group: group, version: 4, bans: [Data(repeating: UInt8(n), count: 32)])
            retry.sign(with: second)
            #expect(theirs.winsOver(retry, settings: settings) && !retry.winsOver(theirs, settings: settings))
        }
        var tooFar = GroupLinks(group: group, version: GroupLinks.maxVersion + 1)
        tooFar.sign(with: admin)
        #expect(!tooFar.wellFormed, "no jumping to the end of the range")
    }

    @Test func aRequestOpensOnlyWithTheLinksKeyAndSaysWhoSealedIt() throws {
        let group = UUID()
        let joiner = GroupMemberKeys(seed: .random(32), group: group)
        let (link, secrets) = try #require(JoinLink.make(label: "", approval: true, expires: nil, limit: nil, creator: Data.random(32)))
        let card = MemberCard.make(joiner, group: group, name: "Dana", avatar: nil, color: nil)
        let request = JoinRequest(group: group, link: link.id, card: card, reply: .random(32), note: "hi", at: Date())
        let blob = try #require(JoinSeal.sealClassical(.request(request), from: joiner, to: link.requestPublic))
        let opened = try #require(JoinSeal.open(blob, with: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: secrets.requestKey)))
        guard case let .request(got) = opened.mail else { Issue.record("not a request"); return }
        #expect(got.card == card && got.note == "hi" && got.reply == request.reply && got.link == link.id)
        #expect(opened.signer == joiner.publicKey && opened.agreement == card.agreementKey)
        #expect(JoinSeal.open(blob, with: Curve25519.KeyAgreement.PrivateKey()) == nil)
    }

    @Test func linksAreSignedAndOnlyWellFormedOnesPass() throws {
        let group = UUID()
        let admin = GroupMemberKeys(seed: .random(32), group: group)
        let (first, _) = try #require(JoinLink.make(label: "a", approval: false, expires: nil, limit: 5, creator: admin.publicKey))
        var links = GroupLinks(group: group, version: 1, links: [first])
        links.sign(with: admin)
        #expect(links.signatureIsValid && links.wellFormed)
        var changed = links
        changed.links[0].used = 99
        #expect(!changed.signatureIsValid)
        var tooMany = links
        tooMany.links = try (0...GroupLinks.maxLinks).map { _ in try #require(JoinLink.make(label: "", approval: false, expires: nil, limit: nil, creator: admin.publicKey)).0 }
        tooMany.sign(with: admin)
        #expect(!tooMany.wellFormed)
        let (used, _) = try #require(JoinLink.make(label: "", approval: false, expires: nil, limit: 1, creator: admin.publicKey))
        var full = used
        full.used = 1
        #expect(used.isOpen() && !full.isOpen())
        let (late, _) = try #require(JoinLink.make(label: "", approval: false, expires: Date().addingTimeInterval(-1), limit: nil, creator: admin.publicKey))
        #expect(!late.isOpen())
    }
}
