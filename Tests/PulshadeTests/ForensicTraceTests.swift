import Testing
import Foundation
import Security
import CryptoKit
@testable import Pulshade

/// What a copy of the phone gives up without any passcode: the Keychain's own records of each item (when it was made,
/// when it was last written, how long it is) and the dates and sizes of the files. None of it may say which data files
/// are real accounts and which are filler, or whether the last session was the real account's or a decoy's.

private func inode(_ url: URL) -> Int? {
    (try? FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)?.intValue
}

private func modified(_ url: URL) -> Date? {
    try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
}

private func size(_ url: URL) -> Int? {
    try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int
}

private func dataFiles(_ dir: URL) -> [URL] {
    ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
        .filter { $0.hasPrefix("data-") && $0.hasSuffix(".vault") }.sorted().map { dir.appendingPathComponent($0) }
}

@MainActor private func accountModel(_ prefix: String) async throws -> AppModel {
    let model = testModel(prefix)
    try await model.create(identity: .generate(), profile: Profile(name: "Real"), passcode: "real-pass")
    return model
}

@MainActor
@Suite(.serialized) struct KeychainTraceTests {
    private let full = FileKeys.paddedSlots * 32

    @Test func everyDataFilesItemLooksAlikeAfterSetUpAndLocks() async throws {
        let model = try await accountModel("pulshade-trace-dates")
        _ = model.startConversation(kind: .channel, title: "Secret plans", members: [])
        try await model.setDecoy(passcode: "decoy-pass")
        try await model.setPanic(passcode: "panic-pass")
        model.lock()
        let items = model.vault.allDataKeysForTests
        #expect(items.count == Vault.dataFileCount)
        #expect(items.allSatisfy { $0.valueLength == full }, "every item holds the same number of bytes")
        let made = try items.map { try #require($0.dates).created }
        #expect(try #require(made.max()).timeIntervalSince(try #require(made.min())) < 2, "made in one pass")
        #expect(!model.vault.dataKeysStandOut)

        // Locks of the real account and of the decoy: no item is made anew by any of them (that was what gave the
        // fillers away), every item is written, and all stay the same length.
        var written = try items.map { try #require($0.dates).modified }
        for passcode in ["real-pass", "decoy-pass", "real-pass", "decoy-pass", "real-pass"] {
            #expect(await model.unlock(passcode: passcode))
            try await Task.sleep(for: .milliseconds(20))
            model.lock()
            let now = try items.map { try #require($0.dates) }
            #expect(now.map(\.created) == made, "no creation date moved in a session opened with \(passcode)")
            #expect(zip(now.map(\.modified), written).allSatisfy { $0 > $1 }, "every item was written in a session opened with \(passcode)")
            #expect(items.allSatisfy { $0.valueLength == full })
            written = now.map(\.modified)
        }

        // And every passcode still opens what it opened.
        #expect(await model.unlock(passcode: "real-pass"))
        #expect(model.isPrimary && model.data.conversations.map(\.title) == ["Secret plans"])
        model.lock()
        #expect(await model.unlock(passcode: "decoy-pass"))
        #expect(!model.isPrimary && model.data.profile.name == "Real")
        model.lock()
        guard case .panic = try model.vault.unlock(passcode: "panic-pass") else {
            Issue.record("the panic passcode no longer opens its slot")
            return
        }
    }

    /// An install from before: the real file's item was made at its first save and never again, and held one to three
    /// keys with nothing added; each filler's was deleted and added at every lock.
    @Test func anOlderInstallsItemsAreEvenedOutOnceByTheMainAccount() async throws {
        let model = try await accountModel("pulshade-trace-legacy")
        _ = model.startConversation(kind: .channel, title: "Secret plans", members: [])
        try await model.setDecoy(passcode: "decoy-pass")
        model.lock()
        let vault = model.vault
        guard case let .identity(real, 0) = try vault.unlock(passcode: "real-pass"),
              case let .identity(decoy, 1) = try vault.unlock(passcode: "decoy-pass") else {
            Issue.record("the passcodes don't open their slots")
            return
        }
        let realItem = vault.dataKeysForTests(real), decoyItem = vault.dataKeysForTests(decoy)
        for item in vault.allDataKeysForTests {
            if item.account == realItem.account || item.account == decoyItem.account {
                // One key, as an older build's save left it, in an item made long ago.
                let key = try #require(item.load().last)
                try item.store([key])
                item.backdateForTests(by: item.account == realItem.account ? 90 * 86_400 : 30 * 86_400)
            } else {
                item.forget()
                try item.store([SymmetricKey(size: .bits256)])
            }
        }
        // A third key list length an older build could leave: a save that couldn't be read back while the phone was locked.
        let older = try #require(realItem.load().last)
        try realItem.store([SymmetricKey(size: .bits256), older])
        #expect(Set(vault.allDataKeysForTests.compactMap(\.valueLength)) == [32, 64])
        #expect(vault.dataKeysStandOut)

        // A decoy's session doesn't make anything anew: the old dates stay as they were.
        let before = try vault.allDataKeysForTests.map { try #require($0.dates).created }
        #expect(await model.unlock(passcode: "decoy-pass"))
        model.lock()
        #expect(try vault.allDataKeysForTests.map { try #require($0.dates).created } == before)

        // The main account's next unlock does, once.
        #expect(await model.unlock(passcode: "real-pass"))
        #expect(model.data.conversations.map(\.title) == ["Secret plans"], "the real account opened with the key it had")
        let items = vault.allDataKeysForTests
        let made = try items.map { try #require($0.dates).created }
        #expect(try #require(made.max()).timeIntervalSince(try #require(made.min())) < 2)
        #expect(items.allSatisfy { $0.valueLength == full })
        #expect(!vault.dataKeysStandOut)
        #expect(items.allSatisfy { !$0.hasSpareForTests })
        model.lock()

        // Not again at the next unlock, and both accounts still open.
        #expect(await model.unlock(passcode: "real-pass"))
        #expect(try vault.allDataKeysForTests.map { try #require($0.dates).created } == made)
        #expect(model.data.conversations.map(\.title) == ["Secret plans"])
        model.lock()
        #expect(await model.unlock(passcode: "decoy-pass"))
        #expect(!model.isPrimary && model.data.profile.name == "Real")
        model.lock()
    }

    /// Making an item anew takes it out of the Keychain for a moment. Wherever the app dies in that, the key must
    /// still be there for the file the next time it is opened.
    @Test(arguments: [1, 2, 3]) func aPassCutShortLosesNoKey(step: Int) throws {
        let vault = Vault(directory: testDirectory("pulshade-trace-cut"))
        let real = Identity.generate(), decoy = Identity.generate()
        try vault.create(real, passcode: "real-pass")
        try vault.setSlot(1, identity: decoy, passcode: "decoy-pass")
        var mine = AppData(), theirs = AppData()
        mine.profile.name = "Real"
        theirs.profile.name = "Decoy"
        try vault.save(mine, with: real)
        try vault.save(theirs, with: decoy)
        vault.rebalance(real: [real, decoy])
        let item = vault.dataKeysForTests(real)
        let held = try #require(item.rawForTests)

        FileKeys.cutShortForTests(item, after: step)
        vault.evenOutDataKeys()
        FileKeys.cutShortForTests(item, after: nil)
        #expect(item.hasSpareForTests, "the copy is still there when the pass stops after step \(step)")
        if step == 2 { #expect(item.rawForTests == nil, "the item itself is out of the Keychain") }

        // The next launch: the file opens, the copy is gone, and the keys are the ones it had.
        #expect(try vault.load(with: real)?.profile.name == "Real")
        if step == 2 {
            #expect(!item.hasSpareForTests)
            #expect(item.rawForTests == held)
        }
        #expect(try vault.load(with: decoy)?.profile.name == "Decoy")
        // Saving and the next pass carry on from there.
        mine.profile.name = "Real, later"
        try vault.save(mine, with: real)
        vault.evenOutDataKeys()
        #expect(!item.hasSpareForTests)
        #expect(try vault.load(with: real)?.profile.name == "Real, later")
        #expect(!vault.dataKeysStandOut)
    }

    /// The same, when the first thing after the cut is a save rather than an open.
    @Test func aSaveAfterAPassCutShortKeepsTheAccount() throws {
        let vault = Vault(directory: testDirectory("pulshade-trace-cut-save"))
        let real = Identity.generate()
        try vault.create(real, passcode: "real-pass")
        var mine = AppData()
        mine.profile.name = "Real"
        try vault.save(mine, with: real)
        let item = vault.dataKeysForTests(real)
        FileKeys.cutShortForTests(item, after: 2)
        vault.evenOutDataKeys()
        FileKeys.cutShortForTests(item, after: nil)
        mine.profile.name = "Real, later"
        try vault.save(mine, with: real)
        #expect(try vault.load(with: real)?.profile.name == "Real, later")
        vault.evenOutDataKeys()
        #expect(!item.hasSpareForTests)
        #expect(try vault.load(with: real)?.profile.name == "Real, later")
    }

    /// A key that was taken away (a panic, a removed decoy) takes its spare copy with it.
    @Test func forgettingAKeyForgetsItsSpareCopy() throws {
        let vault = Vault(directory: testDirectory("pulshade-trace-spare"))
        let real = Identity.generate()
        try vault.create(real, passcode: "real-pass")
        try vault.save(AppData(), with: real)
        let item = vault.dataKeysForTests(real)
        FileKeys.cutShortForTests(item, after: 1)
        vault.evenOutDataKeys()
        FileKeys.cutShortForTests(item, after: nil)
        #expect(item.hasSpareForTests)
        item.forget()
        #expect(!item.hasSpareForTests && item.rawForTests == nil)
    }

    /// Lists an older build wrote (one, two or three keys, nothing added) and ones this build writes read the same,
    /// and an older build reading this build's list finds the real keys where it looks.
    @Test func paddedAndUnpaddedKeyListsBothRead() throws {
        let keys = FileKeys(directory: testDirectory("pulshade-trace-pad"), file: "data-test.vault")
        let a = SymmetricKey(size: .bits256), b = SymmetricKey(size: .bits256), c = SymmetricKey(size: .bits256)
        for list in [[a], [a, b], [a, b, c]] {
            try keys.store(list)
            #expect(keys.load().map(\.bytes) == list.map(\.bytes))
            try keys.storePadded(list)
            #expect(keys.valueLength == full)
            // The real keys are last, newest last, as an older build's reader (newest first, or the last two) expects.
            #expect(keys.load().suffix(list.count).map(\.bytes) == list.map(\.bytes))
        }
        // Four keys were never written by any build, but nothing is cut from a list that long.
        let d = SymmetricKey(size: .bits256)
        try keys.storePadded([a, b, c, d])
        #expect(keys.load().map(\.bytes) == [a, b, c, d].map(\.bytes))
        keys.forget()
    }

    /// The in-memory Keychain these tests use says an item's creation date is set when it is added and kept when it is
    /// written over. This checks the Mac's real Keychain says the same (the iPhone's can only be checked on one).
    @Test func theRealKeychainKeepsACreationDateAcrossAnUpdate() async throws {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: "app.pulshade.test.trace-dates",
                                   kSecAttrAccount as String: UUID().uuidString]
        func dates() -> (created: Date, modified: Date)? {
            var query = base
            query[kSecReturnAttributes as String] = true
            var found: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let item = found as? [String: Any],
                  let created = item[kSecAttrCreationDate as String] as? Date,
                  let modified = item[kSecAttrModificationDate as String] as? Date else { return nil }
            return (created, modified)
        }
        defer { SecItemDelete(base as CFDictionary) }
        var add = base
        add[kSecValueData as String] = Data.random(96)
        try #require(SecItemAdd(add as CFDictionary, nil) == errSecSuccess, "the Mac's Keychain isn't answering (is the screen locked?)")
        let first = try #require(dates())
        try await Task.sleep(for: .milliseconds(1_200))
        #expect(SecItemUpdate(base as CFDictionary, [kSecValueData as String: Data.random(96)] as CFDictionary) == errSecSuccess)
        let updated = try #require(dates())
        #expect(updated.created == first.created, "written over: the creation date stays")
        #expect(updated.modified > first.modified, "and the date it was last written moves")
        try await Task.sleep(for: .milliseconds(1_200))
        #expect(SecItemDelete(base as CFDictionary) == errSecSuccess)
        #expect(SecItemAdd(add as CFDictionary, nil) == errSecSuccess)
        #expect(try #require(dates()).created > first.created, "deleted and added: a new creation date")
    }
}

@MainActor
@Suite(.serialized) struct SessionTraceTests {
    private struct Trace: Equatable {
        var inode: Int?
        var modified: Date?
        var size: Int?
    }

    private func traces(_ dir: URL) -> [String: Trace] {
        Dictionary(uniqueKeysWithValues: dataFiles(dir).map {
            ($0.lastPathComponent, Trace(inode: inode($0), modified: modified($0), size: size($0)))
        })
    }

    @Test func aDecoysSessionRewritesEveryDataFileAsTheRealOneDoes() async throws {
        let model = try await accountModel("pulshade-trace-decoy")
        _ = model.startConversation(kind: .channel, title: "Secret plans", members: [])
        try await model.setDecoy(passcode: "decoy-pass")
        try await model.setPanic(passcode: "panic-pass")
        model.lock()
        let dir = model.vault.directory
        guard case let .identity(decoy, 1) = try model.vault.unlock(passcode: "decoy-pass") else {
            Issue.record("the decoy passcode doesn't open its slot")
            return
        }
        let own = model.vault.dataURLForTests(decoy).lastPathComponent

        for passcode in ["decoy-pass", "real-pass", "decoy-pass"] {
            let before = traces(dir)
            let bytes = Dictionary(uniqueKeysWithValues: try dataFiles(dir).map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
            #expect(before.count == Vault.dataFileCount)
            #expect(await model.unlock(passcode: passcode))
            try await Task.sleep(for: .milliseconds(20))
            model.lock()
            let after = traces(dir)
            #expect(Set(after.keys) == Set(before.keys), "the same files are there after a session opened with \(passcode)")
            for (name, was) in before {
                let now = try #require(after[name])
                #expect(now.inode != was.inode, "\(name) is a new file after a session opened with \(passcode)")
                #expect(try #require(now.modified) > (try #require(was.modified)), "\(name) has a new date after a session opened with \(passcode)")
                #expect(now.size == was.size, "\(name) kept its size")
            }
            if passcode == "decoy-pass" {
                // A decoy can only put the others back as they were, byte for byte.
                for url in dataFiles(dir) where url.lastPathComponent != own {
                    #expect(try Data(contentsOf: url) == bytes[url.lastPathComponent])
                }
            }
        }

        #expect(await model.unlock(passcode: "real-pass"))
        #expect(model.isPrimary && model.data.conversations.map(\.title) == ["Secret plans"])
        model.lock()
        #expect(await model.unlock(passcode: "decoy-pass"))
        #expect(!model.isPrimary && model.data.conversations.isEmpty)
        model.lock()
        guard case .panic = try model.vault.unlock(passcode: "panic-pass") else {
            Issue.record("the panic passcode no longer opens its slot")
            return
        }
    }

    @Test func rewritingTheOthersNeverBringsBackWhatAPanicTookAway() throws {
        let vault = Vault(directory: testDirectory("pulshade-trace-panic"))
        let real = Identity.generate(), decoy = Identity.generate(), landing = Identity.generate()
        try vault.create(real, passcode: "real-pass")
        try vault.setSlot(1, identity: decoy, passcode: "decoy-pass")
        try vault.setSlot(2, identity: landing, passcode: "panic-pass", panic: true)
        try vault.save(AppData(), with: real)
        try vault.save(AppData(), with: decoy)
        try vault.save(AppData(), with: landing)
        vault.rebalance(real: [real, decoy, landing])
        let realFile = vault.dataURLForTests(real), realItem = vault.dataKeysForTests(real)
        let decoyFile = vault.dataURLForTests(decoy), decoyItem = vault.dataKeysForTests(decoy)

        try vault.panic(keeping: landing, slot: 2, passcode: "panic-pass")
        vault.rewriteOthers(than: landing)
        #expect(!FileManager.default.fileExists(atPath: realFile.path) && !FileManager.default.fileExists(atPath: decoyFile.path))
        #expect(realItem.rawForTests == nil && decoyItem.rawForTests == nil, "their keys stay gone")
        #expect(!realItem.touch(), "an item that is gone is never made again")
        #expect(realItem.rawForTests == nil)
        #expect(dataFiles(vault.directory).count == Vault.dataFileCount)
        #expect(try vault.load(with: landing) != nil)
    }

    @Test func fillersKeepTheirSizesUntilTheRealFileGrows() throws {
        let vault = Vault(directory: testDirectory("pulshade-trace-sizes"))
        let real = Identity.generate()
        try vault.create(real, passcode: "real-pass")
        var mine = AppData()
        try vault.save(mine, with: real)
        vault.noteLargest(real: [real])
        let own = vault.dataURLForTests(real).lastPathComponent
        func fillers() -> [URL] { dataFiles(vault.directory).filter { $0.lastPathComponent != own } }
        let sizes = fillers().map { size($0) }
        for _ in 0..<4 {
            let before = fillers().map { inode($0) }
            vault.refreshFillers(real: [real])
            #expect(fillers().map { size($0) } == sizes, "no filler changes size while the real file doesn't grow")
            #expect(zip(fillers().map { inode($0) }, before).allSatisfy { $0 != $1 }, "each is rewritten all the same")
        }

        // One that can't be read (an iPhone that has locked) is left exactly as it is.
        let shut = try #require(fillers().first)
        let shutInode = inode(shut)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: shut.path)
        vault.refreshFillers(real: [real])
        #expect(inode(shut) == shutInode)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: shut.path)

        // The real file grows, several times over: the fillers are given sizes again, up to twice the real one's.
        var changed = false
        for length in [200_000, 500_000, 1_200_000] {
            mine.profile.name = String(repeating: "x", count: length)
            try vault.save(mine, with: real)
            vault.refreshFillers(real: [real])
            let largest = try #require(size(vault.dataURLForTests(real)))
            let now = fillers().compactMap { size($0) }
            #expect(now.allSatisfy { $0 >= 65_536 && $0 <= largest * 2 && $0 == Vault.paddedSize($0) })
            if now != sizes.compactMap({ $0 }) { changed = true }
        }
        #expect(changed, "the fillers followed the real file's growth")
        #expect(try vault.load(with: real)?.profile.name.count == 1_200_000)
    }
}

@MainActor
@Suite(.serialized) struct AnnouncementStoreTests {
    private let legacy = [AnnouncementWatch.legacyKeys.settings, AnnouncementWatch.legacyKeys.noticed,
                          AnnouncementWatch.legacyKeys.version, AnnouncementWatch.legacyKeys.shown]

    /// Points the store at a folder and at preferences of its own for one test (the standard preferences are shared
    /// with every other test run on the machine, an older build's included). No test here waits on anything between
    /// this and its last check, so nothing else running on the main actor gets in between.
    private func ownFile(_ body: (URL, UserDefaults) throws -> Void) throws {
        let before = (AnnouncementWatch.file, AnnouncementWatch.legacyDefaults)
        let folder = testDirectory("pulshade-trace-announcements")
        let suite = "pulshade-test-" + UUID().uuidString
        AnnouncementWatch.file = folder.appendingPathComponent("announcements.sealed")
        AnnouncementWatch.legacyDefaults = try #require(UserDefaults(suiteName: suite))
        AnnouncementWatch.reload()
        defer {
            AnnouncementWatch.forget()
            AnnouncementWatch.legacyDefaults.removePersistentDomain(forName: suite)
            (AnnouncementWatch.file, AnnouncementWatch.legacyDefaults) = before
            AnnouncementWatch.reload()
            try? FileManager.default.removeItem(at: folder)
        }
        try body(AnnouncementWatch.file, AnnouncementWatch.legacyDefaults)
    }

    @Test func whatAnOlderBuildKeptInPreferencesMovesIntoTheSealedFile() throws {
        try ownFile { file, defaults in
            let settings = AnnouncementWatch.Settings(notifications: true, content: .full, sound: false, muted: true)
            defaults.set(try JSONEncoder().encode(settings), forKey: AnnouncementWatch.legacyKeys.settings)
            defaults.set(["AAAA-1", "BBBB-2"], forKey: AnnouncementWatch.legacyKeys.noticed)
            defaults.set("version-forty-two", forKey: AnnouncementWatch.legacyKeys.version)
            defaults.set("BBBB-2", forKey: AnnouncementWatch.legacyKeys.shown)

            var kept = AnnouncementWatch.keptForTests
            #expect(kept.settings == settings && kept.noticed == ["AAAA-1", "BBBB-2"])
            #expect(kept.version == "version-forty-two" && kept.shown == "BBBB-2")
            for key in legacy { #expect(defaults.object(forKey: key) == nil, "\(key) is gone from the preferences") }

            // On disk it is sealed, and reads back the same at the next launch.
            let raw = try Data(contentsOf: file)
            for word in ["version-forty-two", "AAAA-1", "notifications", "noticed"] {
                #expect(raw.range(of: Data(word.utf8)) == nil, "\(word) isn't readable in the file")
            }
            #expect(raw.count % 4096 == 28, "padded, plus the seal")
            AnnouncementWatch.reload()
            kept = AnnouncementWatch.keptForTests
            #expect(kept.settings == settings && kept.noticed == ["AAAA-1", "BBBB-2"])
            #expect(kept.version == "version-forty-two" && kept.shown == "BBBB-2")

            // Changes go to the file, never back to the preferences.
            #expect(AnnouncementWatch.notice(["aaaa-1", "cccc-3"]) == ["CCCC-3"])
            var changed = settings
            changed.muted = false
            AnnouncementWatch.mirror(changed)
            AnnouncementWatch.reload()
            kept = AnnouncementWatch.keptForTests
            #expect(kept.settings == changed && kept.noticed == ["AAAA-1", "BBBB-2", "CCCC-3"])
            for key in legacy { #expect(defaults.object(forKey: key) == nil) }

            AnnouncementWatch.forget()
            #expect(!FileManager.default.fileExists(atPath: file.path))
            AnnouncementWatch.reload()
            kept = AnnouncementWatch.keptForTests
            #expect(kept.settings == nil && kept.noticed.isEmpty && kept.version == nil && kept.shown == nil)
        }
    }

    @Test func aFileThatCannotBeOpenedIsNotTakenForTheLastWord() throws {
        try ownFile { file, _ in
            AnnouncementWatch.mirror(.init(notifications: true, content: .hidden, sound: true, muted: false))
            #expect(FileManager.default.fileExists(atPath: file.path))
            // Bytes that don't open (as the file reads before the iPhone's first unlock, or after its key is lost).
            let good = try Data(contentsOf: file)
            try Data.random(good.count).write(to: file)
            AnnouncementWatch.reload()
            #expect(AnnouncementWatch.keptForTests.settings == nil)
            // Readable again: what was kept is back, not an empty store remembered in its place.
            try good.write(to: file)
            #expect(AnnouncementWatch.keptForTests.settings?.content == .hidden)
        }
    }

    /// A change made while the file was there and wouldn't open used to be written over it, and everything it held
    /// (the settings, the announcements already seen) was gone.
    @Test func aChangeWhileTheFileCannotBeOpenedIsNotWrittenOverIt() throws {
        try ownFile { file, _ in
            let settings = AnnouncementWatch.Settings(notifications: true, content: .hidden, sound: true, muted: false)
            AnnouncementWatch.mirror(settings)
            #expect(AnnouncementWatch.notice(["aaaa-1"]) == ["AAAA-1"])
            let good = try Data(contentsOf: file)
            let shut = Data.random(good.count)
            try shut.write(to: file)
            AnnouncementWatch.reload()

            var changed = settings
            changed.sound = false
            AnnouncementWatch.mirror(changed)
            #expect(AnnouncementWatch.notice(["bbbb-2"]) == ["BBBB-2"])
            #expect(try Data(contentsOf: file) == shut, "nothing was written over the file")
            // Held in memory meanwhile.
            #expect(AnnouncementWatch.keptForTests.settings == changed)
            #expect(AnnouncementWatch.notice(["bbbb-2"]).isEmpty)
            #expect(try Data(contentsOf: file) == shut)

            // It opens again: what it held is still there, with the changes on top, and that is what is written.
            try good.write(to: file)
            var kept = AnnouncementWatch.keptForTests
            #expect(kept.settings == changed && kept.noticed == ["AAAA-1", "BBBB-2"])
            AnnouncementWatch.reload()
            kept = AnnouncementWatch.keptForTests
            #expect(kept.settings == changed && kept.noticed == ["AAAA-1", "BBBB-2"])
        }
    }

    @Test func whatAnOlderBuildKeptStaysUntilItHasBeenSealed() throws {
        try ownFile { file, defaults in
            defaults.set(["AAAA-1"], forKey: AnnouncementWatch.legacyKeys.noticed)
            defaults.set("version-seven", forKey: AnnouncementWatch.legacyKeys.version)
            // The folder can't be written to, so the sealed file can't be made.
            let folder = file.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
            #expect(AnnouncementWatch.keptForTests.noticed == ["AAAA-1"], "used from where it is meanwhile")
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(defaults.stringArray(forKey: AnnouncementWatch.legacyKeys.noticed) == ["AAAA-1"], "not removed before it is sealed")
            #expect(defaults.string(forKey: AnnouncementWatch.legacyKeys.version) == "version-seven")

            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            #expect(AnnouncementWatch.keptForTests.version == "version-seven")
            #expect(FileManager.default.fileExists(atPath: file.path))
            for key in legacy { #expect(defaults.object(forKey: key) == nil, "\(key) goes once the file is written") }
            AnnouncementWatch.reload()
            #expect(AnnouncementWatch.keptForTests.noticed == ["AAAA-1"])
        }
    }

    @Test func lockKeepsItAndBurnRemovesIt() async throws {
        let model = try await accountModel("pulshade-trace-announce-burn")
        try ownFile { file, defaults in
            // The standard preferences are shared with other test runs on the machine, so they're compared across
            // the one call rather than expected to be empty.
            let standardBefore = legacy.map { UserDefaults.standard.object(forKey: $0) as? NSObject }
            model.updateSecurity { $0.notificationSound.toggle() }
            #expect(legacy.map { UserDefaults.standard.object(forKey: $0) as? NSObject } == standardBefore, "saving writes nothing to the preferences")
            #expect(FileManager.default.fileExists(atPath: file.path), "saving the account mirrors its settings into the file")
            #expect(AnnouncementWatch.keptForTests.settings?.sound == model.data.security.notificationSound)
            for key in legacy { #expect(defaults.object(forKey: key) == nil) }
            // The watch runs while Pulshade is locked, so a lock keeps what it needs.
            model.lock()
            #expect(FileManager.default.fileExists(atPath: file.path))
            AnnouncementWatch.reload()
            #expect(AnnouncementWatch.keptForTests.settings != nil)
            model.destroyEverything(leavingNoTrace: true)
            #expect(!FileManager.default.fileExists(atPath: file.path), "Burn removes the file")
            AnnouncementWatch.reload()
            #expect(AnnouncementWatch.keptForTests.settings == nil, "and its key")
            for key in legacy { #expect(defaults.object(forKey: key) == nil) }
        }
    }
}

@MainActor
@Suite(.serialized) struct TempSweepTests {
    private func folder() throws -> URL {
        let folder = testDirectory("pulshade-trace-tmp")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func fill(_ folder: URL) throws -> [URL] {
        let clip = folder.appendingPathComponent("story-\(UUID().uuidString).mov")
        let photo = folder.appendingPathComponent("Photo.jpeg")
        let picked = folder.appendingPathComponent(".com.apple.Foundation.NSItemProvider.abc123", isDirectory: true)
        try Data.random(2_000).write(to: clip)
        try Data.random(3_000).write(to: photo)
        try FileManager.default.createDirectory(at: picked, withIntermediateDirectories: true)
        try Data.random(4_000).write(to: picked.appendingPathComponent("IMG_0001.mov"))
        return [clip, photo, picked]
    }

    private func present(_ urls: [URL]) -> [Bool] { urls.map { FileManager.default.fileExists(atPath: $0.path) } }

    @Test func aSweepOfPulshadesOwnFolderTakesEverything() throws {
        let folder = try folder()
        let files = try fill(folder)
        TempFiles.Sweeper(folder: folder, everything: true, waits: true).sweep()
        #expect(present(files) == [false, false, false])
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func aSweepOfASharedFolderTakesOnlyPulshadesNames() throws {
        let folder = try folder()
        let files = try fill(folder)
        TempFiles.Sweeper(folder: folder, everything: false, waits: true).sweepForLock()
        #expect(present(files) == [false, true, true])
    }

    @Test func aLockDuringAHandOverSweepsWhenItEnds() async throws {
        let folder = try folder()
        let files = try fill(folder)
        let sweeper = TempFiles.Sweeper(folder: folder, everything: true, waits: true)
        let share = sweeper.hold(), save = sweeper.hold()
        sweeper.sweepForLock()
        #expect(present(files) == [true, true, true], "nothing is touched while the system may be reading it")
        #expect(sweeper.stateForTests.owed)
        // Unlocked again, and something new is handed over.
        try await Task.sleep(for: .milliseconds(50))
        let newer = folder.appendingPathComponent("Later.jpeg")
        try Data.random(1_000).write(to: newer)
        sweeper.release(share)
        #expect(present(files) == [true, true, true], "another hand-over is still under way")
        sweeper.release(save)
        #expect(present(files) == [false, false, false], "what was there at the lock goes when the last one ends")
        #expect(present([newer]) == [true], "what came after waits for the next lock")
        sweeper.release(save)
        #expect(sweeper.stateForTests == (0, false))
        sweeper.sweepForLock()
        #expect(present([newer]) == [false])
    }

    @Test func aHoldNobodyReleasesEndsByItself() async throws {
        let folder = try folder()
        let files = try fill(folder)
        let sweeper = TempFiles.Sweeper(folder: folder, everything: true, waits: true)
        _ = sweeper.hold(atMost: 0.2)
        sweeper.sweepForLock()
        #expect(present(files) == [true, true, true])
        for _ in 0..<100 where sweeper.stateForTests.holds > 0 || present(files).contains(true) {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(present(files) == [false, false, false])
    }

    /// The leftovers used to be scrubbed in the background after the wipe-due mark was gone, so an app killed in between
    /// never finished and nothing at the next launch knew to. Now the wipe waits for the scrub, and only then drops the mark.
    @Test func aWipeHasScrubbedTheLeftoversByTheTimeItsMarkIsGone() async throws {
        let model = try await accountModel("pulshade-trace-wipe")
        let left = FileManager.default.temporaryDirectory.appendingPathComponent("story-\(UUID().uuidString).mov")
        try Data.random(5_000).write(to: left)
        defer { try? FileManager.default.removeItem(at: left) }
        model.destroyEverything(leavingNoTrace: true)
        // No waiting between the wipe returning and these checks.
        #expect(!FileManager.default.fileExists(atPath: left.path), "scrubbed before the wipe returned")
        #expect(!FileManager.default.fileExists(atPath: AppModel.wipeDueFile(model.burnStore).path))
        #expect(model.phase == .welcome)
    }
}

@MainActor
@Suite(.serialized) struct BurnKeyTests {
    @Test func burningAThrowawayVaultLeavesEveryOtherVaultsKeysAlone() async throws {
        let mine = try await accountModel("pulshade-trace-burn-a")
        let other = try await accountModel("pulshade-trace-burn-b")
        _ = other.startConversation(kind: .channel, title: "Still here", members: [])
        other.lock()
        #expect(!AppModel.holdsEveryFileKey(mine.vault), "only the app's own vault may clear every file key")
        let items = mine.vault.allDataKeysForTests
        #expect(items.count == Vault.dataFileCount && items.allSatisfy { $0.rawForTests != nil })
        mine.destroyEverything(leavingNoTrace: true)
        #expect(items.allSatisfy { $0.rawForTests == nil && !$0.hasSpareForTests }, "its own files' keys are gone")
        #expect(await other.unlock(passcode: "real-pass"))
        #expect(other.data.conversations.map(\.title) == ["Still here"])
        other.lock()
    }
}

@MainActor
@Suite struct HiddenNotificationTests {
    @Test func aHiddenNotificationIsFiledUnderNothingOfItsChat() {
        let notifier = Notifier()
        let chat = UUID(), another = UUID()
        let first = notifier.address(for: chat, hidden: true)
        #expect(first.thread == Notifier.hiddenThread && first.userInfo.isEmpty)
        for field in [first.identifier, first.thread] + Array(first.userInfo.values) {
            #expect(!field.localizedCaseInsensitiveContains(chat.uuidString))
        }
        #expect(UUID(uuidString: first.identifier) == nil)
        // The same name while Pulshade runs, so the chat's banner is replaced, not piled up; another chat gets another.
        #expect(notifier.address(for: chat, hidden: true) == first)
        #expect(notifier.address(for: another, hidden: true).identifier != first.identifier)
        // A tap still opens the chat, and reading it still takes the banner down.
        #expect(notifier.conversation(identifier: first.identifier, attached: nil) == chat)
        #expect(notifier.identifiers(for: chat).contains(first.identifier))
        // After a lock (or once Pulshade has been closed) nothing remembers: the tap just opens the app.
        notifier.clearAll()
        #expect(notifier.conversation(identifier: first.identifier, attached: nil) == nil)
        #expect(notifier.address(for: chat, hidden: true).identifier != first.identifier)
    }

    /// Announcements are checked for while Pulshade is closed, by a process that remembers no random names: the
    /// banner of one that was taken back has to be findable all the same.
    @Test func theAnnouncementsBannerCanBeTakenDownAfterPulshadeWasClosed() {
        let before = Notifier()
        let shown = before.address(for: Conversation.announcementsID, hidden: true)
        #expect(shown.identifier == Notifier.hiddenAnnouncementID)
        #expect(shown.thread == Notifier.hiddenThread && shown.userInfo.isEmpty)
        #expect(!shown.identifier.localizedCaseInsensitiveContains(Conversation.announcementsID.uuidString))
        let after = Notifier()
        #expect(after.identifiers(for: Conversation.announcementsID).contains(shown.identifier))
        #expect(!after.identifiers(for: UUID()).contains(shown.identifier))
    }

    /// An incoming call is posted under an id of its own each time: the names remembered for them must not grow
    /// for as long as Pulshade runs.
    @Test func namesForOneOffNotificationsAreNotKeptForEver() {
        let notifier = Notifier()
        let chat = UUID()
        let banner = notifier.address(for: chat, hidden: true)
        var calls: [String] = []
        for _ in 0..<(Notifier.hiddenLimit + 50) {
            calls.append(notifier.address(for: UUID(), hidden: true).identifier)
            // A chat that keeps getting messages keeps its name.
            #expect(notifier.address(for: chat, hidden: true) == banner)
        }
        #expect(notifier.hiddenCountForTests == Notifier.hiddenLimit)
        #expect(notifier.conversation(identifier: calls[0], attached: nil) == nil, "the oldest are dropped")
        #expect(notifier.conversation(identifier: calls[calls.count - 1], attached: nil) != nil)
        #expect(notifier.conversation(identifier: banner.identifier, attached: nil) == chat)
    }

    @Test func aNotificationThatNamesItsChatKeepsItsGrouping() {
        let notifier = Notifier()
        let chat = UUID()
        let shown = notifier.address(for: chat, hidden: false)
        #expect(shown.identifier == chat.uuidString && shown.thread == chat.uuidString)
        #expect(shown.userInfo == ["conversation": chat.uuidString])
        #expect(notifier.conversation(identifier: shown.identifier, attached: shown.userInfo["conversation"]) == chat)
        #expect(notifier.identifiers(for: chat) == [chat.uuidString])
    }

    @Test func hiddenBannersNoChatIsRememberedForAreTheOnesCleared() {
        let known = ["abc"]
        #expect(Notifier.isOrphan(identifier: "left-from-before", thread: Notifier.hiddenThread, known: known))
        #expect(!Notifier.isOrphan(identifier: "abc", thread: Notifier.hiddenThread, known: known))
        #expect(!Notifier.isOrphan(identifier: Notifier.standInID, thread: Notifier.hiddenThread, known: known))
        #expect(!Notifier.isOrphan(identifier: UUID().uuidString, thread: UUID().uuidString, known: known))
    }
}
