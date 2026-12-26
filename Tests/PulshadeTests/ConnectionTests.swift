import Testing
import Foundation
import CryptoKit
@testable import Pulshade
import PulshadeShared

/// Someone who used Tor in a build that had it is asked before Pulshade connects straight to the server (`Connection`).
@Suite(.serialized) struct ConnectionTests {
    private let folder = testDirectory("pulshade-connection")
    private let defaults = UserDefaults(suiteName: "pulshade-connection-" + UUID().uuidString)!

    private func store(unasked: Bool = false) -> Connection.Store {
        Connection.Store(folder: folder, caches: folder.appendingPathComponent("caches", isDirectory: true), defaults: defaults,
                         usedTorUnasked: { unasked })
    }

    /// The file as builds with Tor wrote it: the bridges chosen and the Tor switch, sealed with a key of its own.
    private func writeOlder(_ json: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let key = SymmetricKey(size: .bits256)
        try FileKeys(directory: folder, file: "bridges.sealed").store([key])
        try #require(try AES.GCM.seal(Data(json.utf8), using: key).combined).write(to: folder.appendingPathComponent("bridges.sealed"))
    }

    private func clean(_ store: Connection.Store) {
        store.forget()
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func whoeverHadTorOnIsAskedAndWhoeverHadNotIsNot() throws {
        let s = store()
        defer { clean(s) }
        try writeOlder(#"{"choice":"custom","custom":"webtunnel 192.0.2.7:443 url=https://bridge.example/secret","tor":true}"#)
        #expect(s.load() == true)
        try writeOlder(#"{"choice":"auto","custom":"","fallback":true,"tor":false}"#)
        #expect(s.load() == false)
        // Older still: the switch was in the preferences.
        try FileManager.default.removeItem(at: s.olderFile)
        defaults.set(true, forKey: "pulshade.tor")
        #expect(s.load() == true)
    }

    @Test func anAccountFromWhenTorWasSimplyOnIsAsked() throws {
        #expect(store(unasked: true).load() == true)
        #expect(store(unasked: false).load() == false, "a new phone has nobody to ask")
        // Bridges chosen, the switch never touched.
        defer { clean(store()) }
        try writeOlder(#"{"choice":"snowflake","custom":""}"#)
        #expect(store(unasked: true).load() == true)
    }

    @Test func theAnswerIsKeptAndWhatTorLeftGoes() throws {
        let s = store(unasked: true)
        defer { clean(s) }
        let files = FileManager.default
        try writeOlder(#"{"choice":"custom","custom":"webtunnel 192.0.2.7:443","tor":true}"#)
        defaults.set("snowflake", forKey: "pulshade.bridges")
        for dir in [folder.appendingPathComponent("tor/state"), s.caches.appendingPathComponent("tor")] {
            try files.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("guards".utf8).write(to: dir.appendingPathComponent("guards.json"))
        }
        s.keep(true)
        #expect(s.load() == true, "still asked: only written down anew")
        #expect(!files.fileExists(atPath: s.olderFile.path) && defaults.object(forKey: "pulshade.bridges") == nil, "the bridges are gone")
        s.keep(false)
        #expect(s.load() == false, "agreed once, not asked again")
        let raw = try Data(contentsOf: s.file)
        #expect(!String(decoding: raw, as: UTF8.self).contains("askFirst"), "sealed on the disk")
        s.clearTorFiles()
        #expect(!files.fileExists(atPath: folder.appendingPathComponent("tor").path) && !files.fileExists(atPath: s.caches.path))
        s.forget()
        #expect(!files.fileExists(atPath: s.file.path), "Burn leaves nothing that says how this phone connected")
    }

    /// Right after the iPhone is switched on, before it has been unlocked, the files are there but can't be read.
    @Test func whileItCannotBeReadTheAnswerIsNotTakenForGranted() throws {
        let s = store()
        defer { clean(s) }
        let files = FileManager.default
        try writeOlder(#"{"choice":"auto","custom":"","tor":true}"#)
        try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: s.olderFile.path)
        #expect(s.load() == nil)
        try files.createDirectory(at: folder.appendingPathComponent("tor"), withIntermediateDirectories: true)
        s.clearTorFiles()
        #expect(files.fileExists(atPath: folder.appendingPathComponent("tor").path), "left until it can be written over")
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: s.olderFile.path)
        #expect(s.load() == true)
        s.keep(false)
        try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: s.file.path)
        #expect(s.load() == nil)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: s.file.path)
        #expect(s.load() == false)
    }

    /// Every connection to the server is opened through one place, which refuses until the person has agreed.
    @Test func nothingConnectsBeforeTheYesButWhatErases() async throws {
        let url = try #require(URL(string: "https://relay.pulshade.example"))
        await Connection.$askingForTests.withValue(true) {
            for lane in ["main", "send~1", "announcements-watch", "report", "call|00", Lanes.once("push"), Lanes.once("blob"), Lanes.once("farewell"), "backup",
                         "burn", "x|once|burn|1"] {
                #expect(throws: URLError.self, "\(lane)") { try RelayClient.configuration(for: url, lane: lane) }
            }
            #expect(throws: Never.self) { try RelayClient.configuration(for: url, lane: Lanes.once("burn")) }
            #expect(throws: Never.self) { try RelayClient.configuration(for: url, lane: Lanes.once("forget")) }
            #expect(!LinkPreviews.available)
            #expect(await LinkPreviews.fetch(URL(string: "https://example.com/")!) == nil)
            #expect(await RelayClient(base: url, lane: "test-gate-" + UUID().uuidString).health() == false)
        }
        Connection.$askingForTests.withValue(false) {
            #expect(throws: Never.self) { try RelayClient.configuration(for: url, lane: "main") }
        }
    }

    @Test func theSwitchOlderBuildsSavedIsWhatIsAskedAbout() throws {
        func opened(_ json: String) throws -> SecuritySettings { try JSONDecoder().decode(SecuritySettings.self, from: Data(json.utf8)) }
        #expect(try opened(#"{"tor":true,"torFromStart":true}"#).usedTor)
        #expect(try !opened(#"{"tor":false}"#).usedTor)
        #expect(try !opened(#"{"tor":true,"usedTor":false}"#).usedTor, "answered since")
        #expect(!SecuritySettings().usedTor, "a new account is not asked")
        var asked = SecuritySettings()
        asked.usedTor = true
        #expect(try JSONDecoder().decode(SecuritySettings.self, from: JSONEncoder().encode(asked)).usedTor, "kept until answered")
    }

    /// Agreeing lifts it for good, and doesn't switch on anything Tor had kept off.
    @MainActor @Test func agreeingConnectsAndLeavesLinkPreviewsOff() async throws {
        let model = testModel("pulshade-agree")
        try await model.create(identity: .generate(), profile: Profile(name: "N"), passcode: "test-passcode")
        defer { model.lock() }
        #expect(!model.asksBeforeConnecting)
        model.data.security.usedTor = true
        model.data.security.linkPreviews = true
        #expect(model.asksBeforeConnecting && !model.lockedDeliveryOn, "the helper waits as well")
        model.agreeToConnect()
        #expect(!model.asksBeforeConnecting && !model.data.security.linkPreviews)
        #expect(!model.data.security.lockedDeliveryChosen && model.hidesCollection, "nor does collecting mail while locked start")
        #expect(SecuritySettings().lockedDeliveryChosen, "on for a new account")
    }

    /// A wipe takes the answer off the disk without opening the way for what it still tells the server.
    @Test func aWipeBeforeTheYesStaysClosed() throws {
        let s = store(unasked: true)
        defer { clean(s) }
        let gate = Connection.Gate { s }
        gate.settle(askFirst: true)
        gate.forget()
        #expect(gate.asksFirst && !FileManager.default.fileExists(atPath: s.file.path))
        gate.settle(askFirst: false)
        #expect(!gate.asksFirst, "whoever goes on from the first screen can agree")
        gate.forget()
        #expect(!gate.asksFirst, "someone who had agreed isn't asked again")
        // Never asked in this run: what is on the disk counts, not that it has just gone.
        s.keep(true)
        let fresh = Connection.Gate { s }
        fresh.forget()
        #expect(fresh.asksFirst)
    }

    /// Someone who never had Tor on: the old bridges go all the same, and the answer is written down once.
    @Test func whatTorLeftGoesForThoseWhoHadItOffToo() throws {
        let s = store(unasked: true)
        defer { clean(s) }
        #expect(s.needsWriting, "a new account's answer isn't there yet")
        try writeOlder(#"{"choice":"custom","custom":"webtunnel 192.0.2.7:443","tor":false}"#)
        defaults.set("webtunnel 192.0.2.7:443", forKey: "pulshade.bridges.custom")
        s.keep(false)
        #expect(!s.needsWriting && !FileManager.default.fileExists(atPath: s.olderFile.path))
        #expect(defaults.object(forKey: "pulshade.bridges.custom") == nil)
        #expect(s.load() == false, "after a restart as well, whatever Tor's default was")
    }

    /// Settings that can't be read must not pass for never having used Tor.
    @Test func settingsThatCannotBeReadAreAskedAbout() throws {
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(AppData())) as? [String: Any])
        json["security"] = nil
        let opened = try JSONDecoder().decode(AppData.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(opened.security.usedTor == Connection.torWasOnByDefault)
    }

    /// The account behind a decoy or panic passcode waits for the same yes, from the moment it is made.
    @MainActor @Test func aDecoyWaitsAsTheRealAccountDoes() async throws {
        let model = testModel("pulshade-decoy-asks")
        try await model.create(identity: .generate(), profile: Profile(name: "N"), passcode: "test-passcode")
        defer { model.lock() }
        model.data.security.usedTor = true
        try await model.setDecoy(passcode: "decoy-passcode")
        try await model.setPanic(passcode: "panic-passcode")
        for seed in [model.data.decoySeed, model.data.panicSeed] {
            let other = try Identity(seed: try #require(seed))
            #expect(try model.vault.load(with: other)?.security.usedTor == true)
        }
    }

    /// Codes, contacts and Burn orders name Pulshade's relay by its onion address: it is reached at its https one.
    @Test func anOnionAddressIsOnlyAName() throws {
        #expect(Invite.isOnion("http://PulshadeXYZ.onion:80/") && !Invite.isOnion("https://relay.example.com"))
        #expect(Invite.route("http://someoneelses.onion") == nil, "never connected to")
        #expect(Invite.route("https://other.example") == "https://other.example")
    }
}

/// A relay that's gone covers the app with the offline screen within half a minute, and coming back lifts it.
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["PULSHADE_RELAY_TEST"] == "1")) struct RelayOfflineTests {
    @Test func aDeadRelayShowsAsOffline() async throws {
        let model = testModel("pulshade-offline")
        model.trafficShaping = true
        try await model.create(identity: .generate(), profile: Profile(name: "Ann"), passcode: "test-passcode")
        defer { model.lock() }
        let alive = model.data.relay
        model.data.relay = "http://127.0.0.1:9"  // nothing listens here
        let end = Date().addingTimeInterval(40)
        while Date() < end, !model.relayUnreachable { try await Task.sleep(for: .milliseconds(250)) }
        #expect(model.relayUnreachable)

        model.data.relay = alive
        await model.retryRelay()
        #expect(!model.relayUnreachable)
    }
}

/// `pulshade://u/<handle>`, the link a website's Pulshade button opens.
@MainActor @Suite struct ProfileLinkTests {
    @Test func profileLinksNameAHandleAndNothingElse() throws {
        let handle = { (text: String) in URL(string: text).flatMap(DirectoryProfile.handle(fromLink:))?.handle }
        #expect(DirectoryProfile.link("nova") == "pulshade://u/nova")
        #expect(handle("pulshade://u/nova") == "nova")
        #expect(handle("PULSHADE://U/Nova") == "nova")
        #expect(handle("pulshade://u/1") == "1")
        #expect(handle("pulshade://u/no-dashes") == nil)
        #expect(handle("pulshade://u/") == nil)
        #expect(handle("pulshade://u/a/b") == nil)
        #expect(handle("pulshade://invite/nova") == nil)
        #expect(handle("https://u/nova") == nil)
    }

    @Test func aKeyedLinkOnlyMatchesItsOwnAccount() throws {
        let owner = try Identity(seed: Data(repeating: 1, count: 32))
        let stranger = try Identity(seed: Data(repeating: 2, count: 32))
        let text = DirectoryProfile.link("nova", key: owner.card.signing)
        #expect(text.hasPrefix("pulshade://u/nova?k="))
        let link = try #require(URL(string: text).flatMap(DirectoryProfile.handle(fromLink:)))
        #expect(link.handle == "nova")
        let check = try #require(link.keyCheck)
        let profile = { (id: Identity) in
            DirectoryProfile(handle: "nova", name: "", bio: "", avatar: nil, color: nil, signingKey: id.card.signing,
                             agreementKey: Data(), sendID: Data(), relay: nil)
        }
        #expect(profile(owner).matches(keyCheck: check))
        #expect(!profile(stranger).matches(keyCheck: check))
        #expect(URL(string: "pulshade://u/nova").flatMap(DirectoryProfile.handle(fromLink:))?.keyCheck == nil)
    }

    @Test func openingOneWaitsForContactsAndSendsNothing() throws {
        let model = testModel("pulshade-profile-link")
        model.open(try #require(URL(string: "pulshade://u/nova")))
        #expect(model.openedHandle == "nova")
        #expect(model.openedKeyCheck == nil)
        #expect(model.openedCode == nil)
        #expect(model.sentRequests.isEmpty)
        model.open(try #require(URL(string: "pulshade://invite/abc")))
        #expect(model.openedCode == "pulshade://invite/abc")
    }
}


/// Payloads from older apps, without the fields added since, still read.
@Suite struct PayloadCompatibilityTests {
    @Test func olderProfilesAndReceiptsStillDecode() throws {
        let id = UUID()
        let receipt = try JSONDecoder().decode(Payload.self, from: Data(#"{"receipt":{"ids":["\#(id.uuidString)"]}}"#.utf8))
        #expect(receipt == .receipt(ids: [id], read: nil))
        let profile = try JSONDecoder().decode(Payload.self, from: Data(#"{"profile":{"name":"Ann"}}"#.utf8))
        #expect(profile == .profile(name: "Ann", avatar: nil, color: nil, banner: nil, bio: nil))
        #expect(MessageStatus.read.rank > MessageStatus.delivered.rank)
    }
}
