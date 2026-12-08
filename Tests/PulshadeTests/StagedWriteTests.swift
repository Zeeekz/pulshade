import Testing
import Foundation
import CryptoKit
import os
@testable import Pulshade

/// The vault's files are put in place whole from a staging file beside them, never by way of the temporary folder,
/// which is swept when Pulshade starts and locks. And the sweep itself only ever removes by name, so nothing it does
/// can land in a file that was moved out of the folder a moment before.

private func inode(_ url: URL) -> Int? {
    (try? FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)?.intValue
}

private func size(_ url: URL) -> Int? {
    try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int
}

private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

private func names(_ folder: URL) -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] }

private func dataFiles(_ dir: URL) -> [URL] {
    names(dir).filter { $0.hasPrefix("data-") && $0.hasSuffix(".vault") }.sorted().map { dir.appendingPathComponent($0) }
}

/// A staging file as a write the app died in would leave it.
private func plant(in folder: URL) throws -> URL {
    let url = folder.appendingPathComponent(StagedWrite.mark + Data.random(16).hex)
    try Data.random(65_536).write(to: url)
    return url
}

private func accountVault(_ prefix: String) throws -> (Vault, Identity) {
    let vault = Vault(directory: testDirectory(prefix))
    let real = Identity.generate()
    try vault.create(real, passcode: "real-pass")
    var mine = AppData()
    mine.profile.name = "Kept"
    try vault.save(mine, with: real)
    vault.rebalance(real: [real])
    return (vault, real)
}

/// One at a time: the hooks these tests set are shared by the whole process (each looks only at its own folder).
@Suite(.serialized) struct StagedWriteTests {
    @Test func everyVaultFileIsStagedBesideItself() throws {
        let dir = testDirectory("pulshade-staged-where")
        let own = dir.lastPathComponent
        let staged = OSAllocatedUnfairLock<[URL]>(initialState: [])
        StagedWrite.stagedForTests = { url in
            if url.path.contains(own) { staged.withLock { $0.append(url) } }
        }
        defer { StagedWrite.stagedForTests = nil }

        let vault = Vault(directory: dir)
        let real = Identity.generate()
        try vault.create(real, passcode: "real-pass")
        try vault.save(AppData(), with: real)
        vault.rebalance(real: [real])
        vault.refreshFillers(real: [real])
        vault.rewriteOthers(than: real)
        vault.rotate()
        let pool = MediaPool(directory: dir)
        let kept = try pool.store(Data(repeating: 7, count: 1_000))
        StagedWrite.stagedForTests = nil

        let seen = staged.withLock { $0 }
        // The lock file twice, the data file, three fillers three times over, and the pool's first sixteen files.
        #expect(seen.count >= 2 + 1 + 9 + MediaPool.smallest)
        for url in seen {
            let folder = url.deletingLastPathComponent()
            #expect(StagedWrite.isStaging(url.lastPathComponent))
            #expect(folder.lastPathComponent == own || (folder.lastPathComponent == "media" && folder.deletingLastPathComponent().lastPathComponent == own),
                    "staged in \(folder.path), not beside the file")
        }
        // Nothing is left of them, and what was written opens.
        #expect(!names(dir).contains(where: StagedWrite.isStaging))
        #expect(!names(pool.mediaDirectory).contains(where: StagedWrite.isStaging))
        #expect(try vault.load(with: real) != nil)
        #expect(try pool.load(kept) == Data(repeating: 7, count: 1_000))
        guard case .identity = try vault.unlock(passcode: "real-pass") else { Issue.record("the lock file didn't open"); return }
    }

    @Test func aStagingFileLeftBehindIsNoDataFileAndIsCleared() throws {
        let (vault, real) = try accountVault("pulshade-staged-left")
        let dir = vault.directory

        // At launch.
        var left = try plant(in: dir)
        #expect(vault.allDataKeysForTests.count == Vault.dataFileCount, "it isn't counted as a data file")
        #expect(!vault.hasUnwrappedDataFiles)
        vault.finishSetAside()
        #expect(!exists(left))

        // By whatever writes next. The passes that list the folder never take it for one of theirs.
        left = try plant(in: dir)
        vault.rewriteOthers(than: real)
        #expect(!exists(left) && dataFiles(dir).count == Vault.dataFileCount)
        left = try plant(in: dir)
        vault.refreshFillers(real: [real])
        #expect(!exists(left) && dataFiles(dir).count == Vault.dataFileCount)
        left = try plant(in: dir)
        vault.rebalance(real: [real])
        #expect(dataFiles(dir).count == Vault.dataFileCount)
        try vault.save(AppData(), with: real)
        #expect(!exists(left))

        // In the media pool it is not one of the pool's files, and goes the next time the pool is used.
        let pool = MediaPool(directory: dir)
        _ = try pool.store(Data(repeating: 1, count: 100))
        let count = pool.fileCount, fillers = pool.fillerCount
        let inPool = try plant(in: pool.mediaDirectory)
        #expect(pool.fileCount == count && pool.fillerCount == fillers)
        _ = try pool.store(Data(repeating: 2, count: 100))
        #expect(!exists(inPool))
        #expect(pool.fileCount == count)

        // A panic and a wipe take it too.
        let landing = Identity.generate()
        try vault.setSlot(2, identity: landing, passcode: "panic-pass", panic: true)
        try vault.save(AppData(), with: landing)
        left = try plant(in: dir)
        try vault.panic(keeping: landing, slot: 2, passcode: "panic-pass")
        #expect(!exists(left))
        left = try plant(in: dir)
        vault.destroy()
        #expect(!exists(left))
    }

    @Test func aWriteThatFailsLeavesTheOldFileAndNothingElse() throws {
        let folder = testDirectory("pulshade-staged-fail")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("kept.sealed")
        try StagedWrite.write(Data("first".utf8), to: file, protection: .completeFileProtectionUnlessOpen)
        let before = inode(file)
        try StagedWrite.write(Data("second".utf8), to: file, protection: .completeFileProtectionUnlessOpen)
        #expect(try Data(contentsOf: file) == Data("second".utf8))
        #expect(inode(file) != before, "a new file took the old one's place")
        #expect((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int) == 0o600)

        // The folder can't be written to: the old file stays as it was.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        #expect(throws: (any Error).self) {
            try StagedWrite.write(Data("third".utf8), to: file, protection: .completeFileProtectionUnlessOpen)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        #expect(try Data(contentsOf: file) == Data("second".utf8))
        #expect(names(folder) == ["kept.sealed"])

        // The staging file was written but can't take its place (a folder is in the way): it is removed again.
        let blocked = folder.appendingPathComponent("blocked")
        try FileManager.default.createDirectory(at: blocked.appendingPathComponent("inside"), withIntermediateDirectories: true)
        #expect(throws: (any Error).self) {
            try StagedWrite.write(Data("fourth".utf8), to: blocked, protection: .completeFileProtectionUnlessOpen)
        }
        #expect(names(folder).sorted() == ["blocked", "kept.sealed"])
    }

    // MARK: The lock file's key

    @Test func aLockFileThatDoesNotOpenAfterwardsKeepsItsOldKey() throws {
        let (vault, _) = try accountVault("pulshade-staged-lock")
        let own = vault.directory.lastPathComponent
        let lock = vault.directory.appendingPathComponent("identity.lock")
        let keys = FileKeys(directory: vault.directory, file: "identity.lock")
        #expect(keys.load().count == 1)
        let good = try Data(contentsOf: lock)

        // What lands on the disk isn't what was written.
        Vault.writtenForTests = { url in
            guard url.lastPathComponent == "identity.lock", url.path.contains(own) else { return }
            try? Data.random(good.count).write(to: url)
        }
        defer { Vault.writtenForTests = nil }
        #expect(throws: (any Error).self) { try vault.updateLockSettings { $0.wipeAfter = 5 } }
        Vault.writtenForTests = nil
        #expect(keys.load().count == 2, "the old key is still there beside the new one")
        // The copy from before still opens, with the key that would have been dropped.
        try good.write(to: lock)
        guard case .identity = try vault.unlock(passcode: "real-pass") else { Issue.record("the old copy didn't open"); return }
    }

    @Test func aLockFileThatCannotBeReadBackYetKeepsItsOldKeyUntilTheNextWrite() throws {
        let (vault, _) = try accountVault("pulshade-staged-lock-shut")
        let own = vault.directory.lastPathComponent
        let lock = vault.directory.appendingPathComponent("identity.lock")
        let keys = FileKeys(directory: vault.directory, file: "identity.lock")

        // An iPhone that has locked: written, but not readable again yet.
        Vault.writtenForTests = { url in
            guard url.lastPathComponent == "identity.lock", url.path.contains(own) else { return }
            try? FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        }
        defer { Vault.writtenForTests = nil }
        try vault.updateLockSettings { $0.wipeAfter = 5 }
        Vault.writtenForTests = nil
        #expect(keys.load().count == 2)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lock.path)
        guard case .identity = try vault.unlock(passcode: "real-pass") else { Issue.record("the new file didn't open"); return }
        #expect(vault.lockSettings?.wipeAfter == 5)
        // Read back this time: only the newest key is left.
        try vault.updateLockSettings { $0.wipeAfter = 7 }
        #expect(keys.load().count == 1)
        guard case .identity = try vault.unlock(passcode: "real-pass") else { Issue.record("the lock file didn't open"); return }
    }

    // MARK: Data files' keys

    /// On an iPhone that has locked the file there can't be read to tell which key opens it. Saves that failed used
    /// to leave their new keys in the list all the same, and the third pushed out the one the file needed.
    @Test func savesThatFailNeverPushOutTheKeyOfTheFileOnTheDisk() throws {
        let (vault, real) = try accountVault("pulshade-staged-fail-save")
        let file = vault.dataURLForTests(real), item = vault.dataKeysForTests(real)
        let own = vault.directory.lastPathComponent, name = file.lastPathComponent
        let held = try #require(item.rawForTests)

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        StagedWrite.failsForTests = { $0.lastPathComponent == name && $0.path.contains(own) }
        defer { StagedWrite.failsForTests = nil }
        var later = AppData()
        later.profile.name = "Never written"
        for _ in 0..<4 {
            #expect(throws: (any Error).self) { try vault.save(later, with: real) }
            #expect(item.rawForTests == held, "the list is as it was before the save that failed")
        }
        StagedWrite.failsForTests = nil
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try vault.load(with: real)?.profile.name == "Kept")

        // A first save that fails leaves no item behind for a file that was never written.
        let other = Identity.generate()
        let otherName = vault.dataURLForTests(other).lastPathComponent
        StagedWrite.failsForTests = { $0.lastPathComponent == otherName && $0.path.contains(own) }
        #expect(throws: (any Error).self) { try vault.save(AppData(), with: other) }
        #expect(vault.dataKeysForTests(other).rawForTests == nil)
    }

    @Test func aSpareLeftBesideAnItemStandsOutAndGoesWithTheNextSave() throws {
        let (vault, real) = try accountVault("pulshade-staged-spare")
        let item = vault.dataKeysForTests(real)
        #expect(!vault.dataKeysStandOut)
        // The pass died after the item was made again, before its spare was removed.
        FileKeys.cutShortForTests(item, after: 3)
        vault.evenOutDataKeys()
        FileKeys.cutShortForTests(item, after: nil)
        #expect(item.hasSpare && item.rawForTests != nil)
        #expect(vault.dataKeysStandOut, "a spare beside an item is something to put right")
        let spare = Set(item.spareKeys.map { $0.withUnsafeBytes { Data($0) } })

        var mine = AppData()
        mine.profile.name = "Later"
        try vault.save(mine, with: real)
        #expect(!item.hasSpare, "the save removed it")
        #expect(!vault.dataKeysStandOut)
        let newest = try #require(item.load().last).withUnsafeBytes { Data($0) }
        #expect(!spare.contains(newest), "nothing the spare held came back over the new key")
        #expect(try vault.load(with: real)?.profile.name == "Later")
    }

    /// The item itself was out of the Keychain when the save came, and its spare held the only copy of the key.
    @Test func aSaveWhileTheItemIsOutPutsItBackFirst() throws {
        let (vault, real) = try accountVault("pulshade-staged-spare-out")
        let file = vault.dataURLForTests(real), item = vault.dataKeysForTests(real)
        let own = vault.directory.lastPathComponent, name = file.lastPathComponent
        FileKeys.cutShortForTests(item, after: 2)
        vault.evenOutDataKeys()
        FileKeys.cutShortForTests(item, after: nil)
        #expect(item.hasSpare && item.rawForTests == nil)

        // The save's write fails: the file there still opens afterwards.
        StagedWrite.failsForTests = { $0.lastPathComponent == name && $0.path.contains(own) }
        defer { StagedWrite.failsForTests = nil }
        #expect(throws: (any Error).self) { try vault.save(AppData(), with: real) }
        StagedWrite.failsForTests = nil
        #expect(try vault.load(with: real)?.profile.name == "Kept")
        var mine = AppData()
        mine.profile.name = "Later"
        try vault.save(mine, with: real)
        #expect(!item.hasSpare)
        #expect(try vault.load(with: real)?.profile.name == "Later")
    }

    /// The spare goes before the item. The other way round, an app killed in between left a spare without its item,
    /// which reads as a pass to finish: the key that was being taken away would have been put back.
    @Test func forgettingAKeyRemovesItsSpareFirst() throws {
        let (vault, real) = try accountVault("pulshade-staged-forget")
        let item = vault.dataKeysForTests(real)
        FileKeys.cutShortForTests(item, after: 1)
        vault.evenOutDataKeys()
        #expect(item.hasSpare && item.rawForTests != nil)

        FileKeys.cutShortForTests(item, after: 4)
        item.forget()
        FileKeys.cutShortForTests(item, after: nil)
        #expect(!item.hasSpare, "the spare is the first to go")
        #expect(item.rawForTests != nil)
        item.forget()
        item.finishRecreation()
        #expect(item.rawForTests == nil && !item.hasSpare, "nothing brings the key back")
    }

    // MARK: A decoy's pass

    @Test func aDataFileThatReadsAtAnOddSizeIsNotWrittenBack() throws {
        let (vault, real) = try accountVault("pulshade-staged-odd")
        let own = vault.dataURLForTests(real).lastPathComponent
        let others = dataFiles(vault.directory).filter { $0.lastPathComponent != own }
        let odd = try #require(others.first), whole = try #require(others.last)
        // Not a size any data file has (a read that came back short would look like this).
        let short = Data.random(1_000)
        try short.write(to: odd)
        let empty = others[1]
        try Data().write(to: empty)
        let before = (inode(odd), inode(empty), inode(whole))

        vault.rewriteOthers(than: real)
        #expect(inode(odd) == before.0, "left exactly as it is")
        #expect(try Data(contentsOf: odd) == short)
        #expect(inode(empty) == before.1 && size(empty) == 0)
        #expect(inode(whole) != before.2, "a whole one is written back as before")
        #expect(size(whole).map { $0 == Vault.paddedSize($0) } == true)
    }
}

@MainActor
@Suite(.serialized) struct DisguiseSafetyTests {
    /// A decoy whose keys couldn't be worked out was left out of the list of real accounts, so the pass that gives
    /// the filler files new random bytes took its file for filler.
    @Test func aDecoyWhoseSeedWillNotReadIsNeverTakenForFiller() async throws {
        let model = testModel("pulshade-staged-decoy")
        try await model.create(identity: .generate(), profile: Profile(name: "Real"), passcode: "real-pass")
        try await model.setDecoy(passcode: "decoy-pass")
        model.lock()
        #expect(await model.unlock(passcode: "real-pass"))
        let seed = try #require(model.data.decoySeed)
        let decoyFile = model.vault.dataURLForTests(try Identity(seed: seed))
        // Kept past the lock below, which the real account's data doesn't survive in memory.
        let before = try Data(contentsOf: decoyFile)
        model.data.decoySeed = Data([1, 2, 3])
        model.lock()
        #expect(try Data(contentsOf: decoyFile) == before, "its file was not given filler's bytes")
        #expect(dataFiles(model.vault.directory).count == Vault.dataFileCount)
        #expect(await model.unlock(passcode: "decoy-pass"))
        #expect(!model.isPrimary)
        model.lock()
    }
}

@Suite(.serialized) struct TempSweepSafetyTests {
    private func folder() throws -> URL {
        let folder = testDirectory("pulshade-sweep-safe")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func age(_ url: URL, by seconds: TimeInterval) throws {
        let when = Date().addingTimeInterval(-seconds)
        try FileManager.default.setAttributes([.creationDate: when, .modificationDate: when], ofItemAtPath: url.path)
    }

    @Test func aSweepSparesWhatIsNewEachByItsOwnDates() throws {
        let folder = try folder()
        let staging = folder.appendingPathComponent("TemporaryItems", isDirectory: true)
        let underWay = staging.appendingPathComponent("NSIRD_Pulshade_aaaaaa", isDirectory: true)
        let done = staging.appendingPathComponent("NSIRD_Pulshade_bbbbbb", isDirectory: true)
        for url in [underWay, done] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let fresh = underWay.appendingPathComponent("being-written"), old = done.appendingPathComponent("left-over")
        let photo = folder.appendingPathComponent("Photo.jpeg"), newPhoto = folder.appendingPathComponent("Just now.jpeg")
        for url in [fresh, old, photo, newPhoto] { try Data.random(2_000).write(to: url) }
        // Children first: making a file moves its folder's date.
        for url in [old, done, photo, staging] { try age(url, by: 600) }

        let sweeper = TempFiles.Sweeper(folder: folder, everything: true, sparing: 60, waits: true)
        sweeper.sweepForLock()
        #expect(!exists(old) && !exists(photo), "what has been there a while goes")
        #expect(!exists(done), "and the folder it emptied")
        #expect(exists(fresh) && exists(newPhoto), "what is new is left alone")
        #expect(exists(underWay) && exists(staging), "with the folders it is in, however old those are")
        // The same at launch.
        try age(newPhoto, by: 600)
        sweeper.sweep()
        #expect(!exists(newPhoto) && exists(fresh))
    }

    @Test func whatWasSparedGoesOnceItIsNoLongerNew() async throws {
        let folder = try folder()
        let photo = folder.appendingPathComponent("Photo.jpeg")
        try Data.random(2_000).write(to: photo)
        let sweeper = TempFiles.Sweeper(folder: folder, everything: true, sparing: 0.5, waits: true)
        sweeper.sweepForLock()
        #expect(exists(photo))
        // Made after the lock: belongs to whatever was opened since, and waits for the next one.
        try await Task.sleep(for: .milliseconds(100))
        let newer = folder.appendingPathComponent("Later.jpeg")
        try Data.random(2_000).write(to: newer)
        for _ in 0..<100 where exists(photo) { try await Task.sleep(for: .milliseconds(100)) }
        #expect(!exists(photo), "removed without another lock")
        #expect(exists(newer))
    }

    /// A sweep used to write random bytes over each file before removing it. A file the system had just moved out of
    /// the folder (the last step of an atomic write) took those bytes with it. A second name for the same file
    /// stands in for the move here: whatever is written into the swept file shows under it.
    @Test func aSweepRemovesByNameAndWritesNothing() throws {
        let folder = try folder()
        let elsewhere = try self.folder()
        let nested = folder.appendingPathComponent("TemporaryItems/NSIRD_Pulshade_cccccc", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let bytes = Data.random(70_000)
        var kept: [URL] = []
        for (n, staged) in [folder.appendingPathComponent("story-\(UUID().uuidString).mov"), nested.appendingPathComponent("data.vault")].enumerated() {
            try bytes.write(to: staged)
            let live = elsewhere.appendingPathComponent("live-\(n)")
            try FileManager.default.linkItem(at: staged, to: live)
            kept.append(live)
        }
        TempFiles.Sweeper(folder: folder, everything: true, waits: true).sweep()
        #expect(names(folder).isEmpty)
        for live in kept { #expect(try Data(contentsOf: live) == bytes, "the file itself was never written to") }

        // The same for what Burn, Detach and a panic clear out of the temporary folder.
        let left = FileManager.default.temporaryDirectory.appendingPathComponent("story-\(UUID().uuidString).mov")
        try bytes.write(to: left)
        let live = elsewhere.appendingPathComponent("live-leftover")
        try FileManager.default.linkItem(at: left, to: live)
        Vault.scrubLeftovers(waiting: true)
        #expect(!exists(left))
        #expect(try Data(contentsOf: live) == bytes)
    }

    /// The system's atomic write, acted out in a folder that is being swept all the while with no sparing at all:
    /// a write may fail (its staging file was removed first), but a file that did land is always whole.
    @Test func aFileMovedOutDuringASweepIsNeverDamaged() async throws {
        let folder = try folder()
        let elsewhere = try self.folder()
        let sweeper = TempFiles.Sweeper(folder: folder, everything: true, waits: true)
        let sweeping = Task.detached {
            while !Task.isCancelled { sweeper.sweepForLock() }
        }
        defer { sweeping.cancel() }
        let bytes = Data.random(65_536)
        var landed = 0
        for n in 0..<300 {
            let holder = folder.appendingPathComponent("TemporaryItems/NSIRD_Pulshade_\(n)", isDirectory: true)
            let staged = holder.appendingPathComponent("data.vault"), live = elsewhere.appendingPathComponent("data-\(n).vault")
            guard (try? FileManager.default.createDirectory(at: holder, withIntermediateDirectories: true)) != nil,
                  (try? bytes.write(to: staged)) != nil,
                  (try? FileManager.default.moveItem(at: staged, to: live)) != nil else { continue }
            landed += 1
            #expect(try Data(contentsOf: live) == bytes, "write \(n) landed damaged")
        }
        sweeping.cancel()
        _ = await sweeping.value
        // Read once more now that every sweep has finished.
        for name in names(elsewhere) { #expect(try Data(contentsOf: elsewhere.appendingPathComponent(name)) == bytes) }
        #expect(landed > 0)
    }
}
