import Testing
import Foundation
@testable import Pulshade

/// A profile shows every @handle its owner uses, not only the main one. The others travel as claims and are tidied here;
/// each is shown only after the directory confirms it (covered with a relay in `MoreHandlesRelayTests`).
@MainActor
@Suite struct MoreHandlesTests {
    @Test func claimsAreTidiedAndCapped() {
        let tidy = DirectoryProfile.claimedExtras(["@Second", "main", "second", "bad handle!", "third", "fourth"], main: "main")
        #expect(tidy == ["second", "third"])
        #expect(DirectoryProfile.claimedExtras(nil, main: "main").isEmpty)
    }

    @Test func theProfileMessageCarriesThemAndOlderOnesStillRead() throws {
        let sent = Payload.profile(name: "Ann", avatar: nil, color: nil, handle: "ann", handles: ["ann_work"])
        let back = try JSONDecoder.pulshade.decode(Payload.self, from: JSONEncoder.pulshade.encode(sent))
        #expect(back == sent)
        // One from a build before this has no list, and reads as before.
        let old = try JSONEncoder.pulshade.encode(Payload.profile(name: "Ann", avatar: nil, color: nil, handle: "ann"))
        #expect(try JSONDecoder.pulshade.decode(Payload.self, from: old) == .profile(name: "Ann", avatar: nil, color: nil, handle: "ann"))
    }

    @Test func aContactKeepsThemAcrossTheVaultAndOldContactsHaveNone() throws {
        let id = Identity.generate()
        var c = Contact(fingerprint: id.fingerprint, name: "Ann", signingKey: id.card.signing, agreementKey: id.card.agreement,
                        sendID: Mailbox.make().sendID, receiveKey: Mailbox.make().receiveKey)
        c.handle = "ann"
        c.moreHandles = ["ann_work"]
        c.claimedHandles = ["ann_work", "ann_new"]
        let back = try JSONDecoder().decode(Contact.self, from: JSONEncoder().encode(c))
        #expect(back.moreHandles == ["ann_work"] && back.claimedHandles == ["ann_work", "ann_new"])
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(c)) as! [String: Any]
        old["moreHandles"] = nil
        #expect(try JSONDecoder().decode(Contact.self, from: JSONSerialization.data(withJSONObject: old)).moreHandles == nil)
    }

    /// A handle kept off the profile is named nowhere, and its own listing names no other.
    @Test func aHandleKeptOffTheProfileIsNamedNowhere() throws {
        let model = AppModel.demo()
        var profile = model.activeProfile
        profile.handle = "main"
        profile.moreHandles = ["second", "third"]
        model.setProfile(profile, for: model.activePersona)
        func others(_ handle: String) throws -> [String]? {
            let entry = try model.signedEntry(handle: handle, persona: model.activePersona)
            return try JSONDecoder.pulshade.decode(DirectoryProfile.self, from: #require(Data(base64Encoded: entry.blob))).moreHandles
        }
        #expect(try others("main") == ["second", "third"])

        model.showOnProfile("second", false)
        #expect(model.activeProfile.quietHandles == ["second"] && model.activeProfile.shownExtras == ["third"])
        #expect(try others("main") == ["third"] && others("third") == ["main"])
        #expect(try others("second") == nil)
        // The main one can't be kept off, nor one that isn't in use.
        model.showOnProfile("main", false)
        model.showOnProfile("nobody", false)
        #expect(model.activeProfile.quietHandles == ["second"])

        // Made the main one, it shows; shown again, the list is gone.
        model.makeMainHandle("second")
        #expect(model.activeProfile.quietHandles == nil && model.activeProfile.shownExtras == ["main", "third"])
        model.showOnProfile("third", false)
        model.showOnProfile("third", true)
        #expect(model.activeProfile.quietHandles == nil)
    }
}

/// End to end through a real relay (see scripts/test.sh).
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PULSHADE_RELAY_TEST"] == "1"), .serialized)
struct MoreHandlesRelayTests {
    private func makeUser(_ name: String) async throws -> AppModel {
        let model = testModel("pulshade-handles")
        try await model.create(identity: .generate(), profile: Profile(name: name), passcode: "test-passcode")
        model.data.security.keepBackup = false
        return model
    }

    private func until(_ models: [AppModel], seconds: Double = 60, _ done: () async -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if await done() { return }
            for m in models { await m.syncOnceFully() }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    /// Someone who finds one handle sees the others, once the directory confirms them; a handle that belongs to
    /// somebody else is never shown, whatever the profile claims.
    @Test func findingOneHandleShowsTheOthersButOnlyTheirOwn() async throws {
        let alice = try await makeUser("Alice"), bob = try await makeUser("Bob")
        defer { for m in [alice, bob] { m.lock() } }
        let n = Int.random(in: 10000...99999)
        let (first, second, bobs) = ("alice_\(n)", "alice_alt_\(n)", "bob_\(n)")
        try await alice.publishProfile(handle: first)
        try await alice.publishProfile(handle: second)
        try await bob.publishProfile(handle: bobs)
        #expect(alice.activeProfile.handle == first && alice.activeProfile.moreHandles == [second])

        // The first handle's listing is made again with the second on it a moment after the second is taken.
        var found: DirectoryProfile?
        await until([alice]) {
            found = try? await bob.findProfile(first)
            return found?.moreHandles == [second]
        }
        let card = try #require(found)
        #expect(card.moreHandles == [second])
        #expect(await bob.confirmedHandles(of: card) == [second])
        // And from the other one, the main handle shows.
        let other = try #require(try await bob.findProfile(second))
        #expect(await bob.confirmedHandles(of: other) == [first])

        // A profile that lists a handle it doesn't own: not shown.
        var lying = card
        lying.moreHandles = [bobs, second]
        #expect(await bob.confirmedHandles(of: lying) == [second])
    }

    /// A contact's profile shows their other handles too, each after it has been checked.
    @Test func aContactsOtherHandlesArriveAndAreChecked() async throws {
        let alice = try await makeUser("Alice"), bob = try await makeUser("Bob")
        defer { for m in [alice, bob] { m.lock() } }
        let n = Int.random(in: 10000...99999)
        let (first, second) = ("alice_\(n)", "alice_alt_\(n)")
        let a = try #require(bob.addContact(code: alice.makeInviteCode(), nickname: ""))
        for _ in 0..<6 { await alice.syncOnceFully(); await bob.syncOnceFully() }
        try await alice.publishProfile(handle: first)
        try await alice.publishProfile(handle: second)
        await until([alice, bob], seconds: 90) {
            let c = bob.contact(a.fingerprint)
            return c?.handle == first && c?.moreHandles == [second]
        }
        let c = try #require(bob.contact(a.fingerprint))
        #expect(c.handle == first && c.moreHandles == [second])

        // She keeps the second off her profile: it leaves his copy and the first one's listing, and its own names no other.
        alice.showOnProfile(second, false)
        await until([alice, bob], seconds: 60) { bob.contact(a.fingerprint)?.moreHandles == nil }
        #expect(bob.contact(a.fingerprint)?.moreHandles == nil && bob.contact(a.fingerprint)?.handle == first)
        var listing: DirectoryProfile?
        await until([alice], seconds: 30) {
            listing = try? await bob.findProfile(first)
            return listing?.moreHandles == nil
        }
        #expect(listing?.moreHandles == nil)
        #expect(try await bob.findProfile(second)?.moreHandles == nil)
        // Shown again, it comes back.
        alice.showOnProfile(second, true)
        await until([alice, bob], seconds: 90) { bob.contact(a.fingerprint)?.moreHandles == [second] }
        #expect(bob.contact(a.fingerprint)?.moreHandles == [second])

        // A check that never finished (the app closed first) is made again at the next unlock.
        let i = try #require(bob.data.contacts.firstIndex { $0.fingerprint == a.fingerprint })
        bob.data.contacts[i].moreHandles = nil
        #expect(bob.data.contacts[i].claimedHandles == [second])
        bob.recheckClaimedHandles()
        await until([bob], seconds: 60) { bob.contact(a.fingerprint)?.moreHandles == [second] }
        #expect(bob.contact(a.fingerprint)?.moreHandles == [second])

        // She stops using the second: it leaves his copy of her profile.
        await alice.stopUsingHandle(second)
        await until([alice, bob], seconds: 60) { bob.contact(a.fingerprint)?.moreHandles == nil }
        #expect(bob.contact(a.fingerprint)?.moreHandles == nil && bob.contact(a.fingerprint)?.handle == first)
    }
}
