import Testing
import Foundation
@testable import Pulshade

/// Things the app can be stopped in the middle of: none may leave an account that opens empty, a passcode nobody knows of,
/// or part of a Burn that is never finished.
@MainActor
@Suite(.serialized) struct CutShortTests {
    private func model(in dir: URL) -> AppModel {
        let model = AppModel(vault: Vault(directory: dir), watchSystem: false)
        model.callAudio = false
        model.trafficShaping = false
        model.cutOffOnLock = false
        model.unlockSettle = .zero
        return model
    }

    private func dataFiles(_ dir: URL) -> Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".vault") }.count
    }

    private func backup(named name: String) -> AppData {
        var data = AppData()
        data.profile.name = name
        return data
    }

    // MARK: Making or recovering an account

    @Test func aRecoveryWhoseDataCannotBeSavedMakesNoAccount() async throws {
        let dir = testDirectory("pulshade-cut-short")
        let identity = Identity.generate()
        StagedWrite.failsForTests = { $0.path.contains(dir.lastPathComponent) && $0.lastPathComponent.hasPrefix("data-") }
        defer { StagedWrite.failsForTests = nil }
        let first = model(in: dir)
        await #expect(throws: (any Error).self) {
            try await first.restore(seed: identity.seed, passcode: "test-passcode", from: self.backup(named: "Zee"))
        }
        // A lock file with no data behind it opened as an empty account the next time.
        #expect(!first.vault.exists && model(in: dir).phase == .welcome)
    }

    @Test func aRecoveryStoppedBeforeTheLockFileCanBeDoneAgain() async throws {
        let dir = testDirectory("pulshade-cut-short")
        let identity = Identity.generate()
        StagedWrite.failsForTests = { $0.path.contains(dir.lastPathComponent) && $0.lastPathComponent == "identity.lock" }
        defer { StagedWrite.failsForTests = nil }
        await #expect(throws: (any Error).self) {
            try await self.model(in: dir).restore(seed: identity.seed, passcode: "test-passcode", from: self.backup(named: "Zee"))
        }
        StagedWrite.failsForTests = nil

        let again = model(in: dir)
        #expect(again.phase == .welcome)
        #expect(try again.vault.load(with: identity)?.profile.name == "Zee", "the data is there and opens before there is a lock file")
        try await again.restore(seed: identity.seed, passcode: "test-passcode", from: backup(named: "Zee again"))
        #expect(dataFiles(dir) == Vault.dataFileCount)
        again.lock()
        let relaunched = model(in: dir)
        #expect(await relaunched.unlock(passcode: "test-passcode"))
        #expect(relaunched.data.profile.name == "Zee again" && relaunched.identity?.seed == identity.seed)
        relaunched.lock()
    }

    @Test func aFileLeftByAStoppedRecoveryDoesNotTroubleAnotherAccount() async throws {
        let dir = testDirectory("pulshade-cut-short")
        let left = Identity.generate(), other = Identity.generate()
        try Vault(directory: dir).save(backup(named: "Left behind"), with: left)

        let model = self.model(in: dir)
        #expect(model.phase == .welcome)
        try await model.create(identity: other, profile: Profile(name: "Other"), passcode: "other-pass")
        #expect(dataFiles(dir) == Vault.dataFileCount, "it counts as one of the filler files")
        model.lock()
        #expect(await model.unlock(passcode: "other-pass"))
        #expect(model.data.profile.name == "Other" && model.data.recoveryUnsaved == true)
        model.lock()
    }

    // MARK: Decoy and panic passcodes

    @Test(arguments: [false, true]) func lockingWhileADisguiseIsSetTakesItAway(panic: Bool) async throws {
        let dir = testDirectory("pulshade-cut-short")
        let model = self.model(in: dir)
        try await model.create(identity: .generate(), profile: Profile(name: "Real"), passcode: "real-pass")
        let setting = Task {
            if panic { try await model.setPanic(passcode: "other-pass") } else { try await model.setDecoy(passcode: "other-pass") }
        }
        // It runs up to its first wait, then the app locks.
        await Task.yield()
        model.lock()
        await #expect(throws: (any Error).self) { try await setting.value }

        #expect(!model.vault.passcodeInUse("other-pass"), "a passcode the account doesn't know of doesn't work")
        #expect(await model.unlock(passcode: "real-pass"))
        #expect(!model.hasDecoy && !model.hasPanic && model.data.profile.name == "Real")
        // And it can be set again.
        if panic { try await model.setPanic(passcode: "other-pass") } else { try await model.setDecoy(passcode: "other-pass") }
        #expect(panic ? model.hasPanic : model.hasDecoy)
        #expect(dataFiles(dir) == Vault.dataFileCount)
        model.lock()
    }
}

/// What a Burn has left to do on the server, with contacts who can't be reached and an earlier Burn in the way.
struct BurnLeftoverTests {
    private func farewell(_ n: UInt8) -> BurnOrder.Farewell {
        .init(sendID: Data(repeating: n, count: 32), blob: .random(64), relay: "http://127.0.0.1:9")
    }

    @Test func fullMailboxesHoldUpNobodyElse() async {
        let all = (0..<20).map { farewell($0) }
        // Eight at the front never take anything: more than one handful of them.
        let send: @Sendable (BurnOrder.Farewell) async -> Bool = { $0.sendID[0] >= 8 }
        let once = await BurnOrder.drop(all, send: send)
        #expect(once.first == all[6], "the next try starts with the ones not tried yet")
        let twice = await BurnOrder.drop(once, send: send)
        #expect(Set(twice.map { $0.sendID[0] }) == Set(0..<8), "everyone who could be told was told")

        let mixed = await BurnOrder.drop(Array(all[5...]), send: send)
        #expect(mixed.map { $0.sendID[0] } == [5, 6, 7], "in one go when a handful isn't all stuck")
    }

    @Test func nothingIsLostWhenTheServerCannotBeReached() async {
        let all = (0..<9).map { farewell($0) }
        let left = await BurnOrder.drop(all) { _ in false }
        #expect(left.count == 9 && Set(left.map(\.sendID)) == Set(all.map(\.sendID)))
        #expect(await BurnOrder.drop(all) { _ in true }.isEmpty)
    }

    @Test func aSecondBurnTakesOverWhatTheFirstHadLeft() {
        let now = UInt64(Date().timeIntervalSince1970)
        var done = BurnOrder.Part(ts: now - 500)
        done.recall = [.random(32)]
        done.done = true
        var waiting = BurnOrder.Part(ts: now - 400)
        waiting.mailboxes = [.random(32)]
        var earlier = BurnOrder(ts: now - 500, relay: "http://127.0.0.1:9")
        earlier.parts = [done, waiting]
        earlier.farewells = [farewell(1)]

        var own = BurnOrder.Part(ts: now)
        own.recall = [.random(32)]
        var order = BurnOrder(ts: now, relay: "http://127.0.0.1:9")
        order.parts = [own]
        order.farewells = [farewell(2)]
        order.take(unfinishedOf: earlier)
        #expect(order.parts == [own, waiting], "only what isn't done, signed when it was")
        #expect(order.farewells.map { $0.sendID[0] } == [2, 1])
        #expect(order.ts == now && !order.isFinished)
    }

    @Test func anOrderFromBeforePartsIsTakenOverWhole() {
        var earlier = BurnOrder(ts: 1_900_000_000, relay: "http://127.0.0.1:9")
        earlier.handles = [.init(key: .random(32), sig: .random(64))]
        earlier.mailboxes = [.random(32)]
        var order = BurnOrder(ts: 1_900_000_500, relay: "http://127.0.0.1:9")
        order.parts = []
        order.take(unfinishedOf: earlier)
        #expect(order.parts?.count == 1 && order.parts?.first?.ts == earlier.ts)
        #expect(order.parts?.first?.handles == earlier.handles && order.parts?.first?.mailboxes == earlier.mailboxes)
        // One that had finished with the server adds nothing.
        earlier.serverDone = true
        var clean = BurnOrder(ts: 1_900_000_500, relay: "http://127.0.0.1:9")
        clean.parts = []
        clean.take(unfinishedOf: earlier)
        #expect(clean.parts?.isEmpty == true)
    }
}

extension BridgeStorageTests {
    /// Right after the iPhone is switched on, before it has been unlocked, the file is there but can't be read.
    @Test func aChoiceThatCannotBeReadYetIsNeitherForgottenNorWrittenOver() throws {
        let folder = testDirectory("pulshade-bridges-locked")
        Bridges.file = folder.appendingPathComponent("bridges.sealed")
        let files = FileManager.default
        defer { Bridges.forget(); try? files.removeItem(at: folder) }
        let line = "webtunnel 192.0.2.7:443 0123456789ABCDEF0123456789ABCDEF01234567 url=https://bridge.example/secret-path"
        Bridges.remember(.custom, custom: line)
        Bridges.rememberTor(false)
        #expect(!Bridges.isLocked)

        try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: Bridges.file.path)
        Bridges.reload()
        #expect(Bridges.isLocked && Bridges.torSwitch == nil && !Bridges.knownTorSwitch.settled)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Bridges.file.path)
        #expect(!Bridges.isLocked && Bridges.current == .custom && Bridges.customLines == line, "read again once it can be")
        #expect(Bridges.torSwitch == false)

        // An automatic switch meanwhile leaves the file alone.
        try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: Bridges.file.path)
        Bridges.reload()
        Bridges.switchAuto(toSnowflake: true)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Bridges.file.path)
        Bridges.reload()
        #expect(Bridges.current == .custom && Bridges.customLines == line)
    }

    @Test func switchingToSnowflakeByItselfKeepsTheTorSwitch() {
        let folder = testDirectory("pulshade-bridges-switch")
        Bridges.file = folder.appendingPathComponent("bridges.sealed")
        defer { Bridges.forget(); try? FileManager.default.removeItem(at: folder) }
        Bridges.forget()
        Bridges.rememberTor(true)
        Bridges.switchAuto(toSnowflake: true)
        Bridges.reload()
        #expect(Bridges.torSwitch == true && Bridges.autoUsesSnowflake)
    }
}

struct RecoveryCodeLooksTests {
    /// Written down by hand, 0 is easily an O and 1 an I or an L, in the checksum at the end as much as anywhere.
    @Test func lookAlikeLettersAreReadAsDigitsThroughout() {
        var tried = 0
        for _ in 0..<2_000 where tried < 20 {
            let id = Identity.generate()
            guard id.recoveryCode.suffix(4).contains(where: { $0 == "0" || $0 == "1" }) else { continue }
            tried += 1
            let round = id.recoveryCode.replacingOccurrences(of: "0", with: "O")
            #expect(Identity.seed(fromRecoveryCode: round.replacingOccurrences(of: "1", with: "I")) == id.seed)
            #expect(Identity.seed(fromRecoveryCode: round.replacingOccurrences(of: "1", with: "l")) == id.seed)
        }
        #expect(tried == 20)
    }
}

struct PreviewPageTests {
    /// Tags that never close: each one used to be looked through to the end of the page.
    @Test(arguments: ["<title ", "<meta ", "<title a>", "<meta a>"]) func aPageMadeToBeSlowIsReadQuickly(tag: String) {
        let page = "<meta property=\"og:title\" content=\"Real\">" + String(repeating: tag, count: 60_000)
        let began = Date()
        #expect(LinkPreviews.Meta(html: page).title == "Real")
        #expect(LinkPreviews.Meta(html: page + ">").title == "Real", "closed only at the very end")
        if !runningUnderSanitizer { #expect(Date().timeIntervalSince(began) < 30) }
    }

    @Test func ordinaryTagsReadAsBefore() {
        let meta = LinkPreviews.Meta(html: """
            <html><head><title lang="en">Plain title</title>
            <meta property="og:title" content="One < two"><meta name="twitter:image" content="/a.jpg"></head><body>text
            """)
        #expect(meta.title == "One < two" && meta.image == "/a.jpg")
        #expect(LinkPreviews.Meta(html: "<title lang=\"en\">Plain title</title>").title == "Plain title")
    }
}
