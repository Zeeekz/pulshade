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

        dana.askToJoin(seen, persona: nil)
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
        let blob = try #require(JoinSeal.seal(.admitted(GroupInvite(settings: fake, epoch: epoch)), from: bobKeys, to: danaCard.agreement.publicKey.rawRepresentation))
        let relay = RelayClient(base: try #require(URL(string: AppData.defaultRelay)), lane: "forger")
        try await relay.deposit(blob, to: Mailbox.sendID(for: ask.reply))
        let decline = try #require(JoinSeal.seal(.declined(group: group.id), from: bobKeys, to: danaCard.agreement.publicKey.rawRepresentation))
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
        let blob = try #require(JoinSeal.seal(.request(request), from: joiner, to: link.requestPublic))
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
