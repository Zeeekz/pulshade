import Foundation
import CryptoKit

/// Whether this phone may connect to the server yet.
///
/// Pulshade connects straight to its server. Up to build 30 it could go through Tor instead, which kept the server from
/// seeing the phone's IP address. Someone who had chosen that is told, and nothing connects until they have agreed: every
/// connection to the server is opened through `RelayClient.configuration`, which asks here first, whether Pulshade is
/// open, locked or woken in the background.
///
/// The answer is needed before the vault is open, so it is kept outside it, in a file of its own sealed with a Keychain
/// key. While that file can't be read (an iPhone not unlocked since it was switched on) the answer is no.
enum Connection {
    private static let gate = Gate { store }

    /// Pulshade's folder in Application Support.
    static var support: URL {
        #if DEBUG
        if let test = ProcessInfo.processInfo.environment["PULSHADE_TEST_DIR"], !test.isEmpty {
            return URL(fileURLWithPath: test, isDirectory: true)
        }
        #endif
        return Vault.standardDirectory
    }

    private static var caches: URL {
        #if DEBUG
        if let test = ProcessInfo.processInfo.environment["PULSHADE_TEST_DIR"], !test.isEmpty {
            return URL(fileURLWithPath: test, isDirectory: true).appendingPathComponent("caches", isDirectory: true)
        }
        #endif
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Pulshade", isDirectory: true)
    }

    private static var store: Store {
        Store(folder: support, caches: caches, usedTorUnasked: { torWasOnByDefault && Vault.standard.exists })
    }

    #if DEBUG
    /// Tests: what `asksFirst` says for one task, leaving everything running beside it alone.
    @TaskLocal static var askingForTests: Bool?
    #endif

    /// Whether connecting waits for a yes.
    static var asksFirst: Bool {
        #if DEBUG
        if let askingForTests { return askingForTests }
        #endif
        return gate.asksFirst
    }

    static var allowed: Bool { !asksFirst }

    /// Keeps the answer: `askFirst` until the person has agreed.
    static func settle(askFirst: Bool) { gate.settle(askFirst: askFirst) }

    /// For a wipe (`Gate.forget`).
    static func forget() { gate.forget() }

    /// Whether the answer isn't written down yet, or what builds with Tor kept is still here.
    static var needsWriting: Bool { store.needsWriting }

    /// Removes what the Tor library kept on the phone.
    static func clearTorFiles() { store.clearTorFiles() }

    /// Whether builds with Tor had it on until someone switched it off: everywhere but against a server on your own network.
    static var torWasOnByDefault: Bool {
        !(URL(string: AppData.defaultRelay)?.host().map { Invite.isLocal($0.lowercased()) } ?? true)
    }

    /// Lanes that only erase what the person has already asked to be erased: a Burn's parts, and the panic passcode's word
    /// to the server. They go whether or not anything else may connect. Neither can wait for an answer: nobody may be there
    /// to give one, and what was to be deleted would stay.
    static let erasing = ["burn", "forget"].map { Lanes.oncePrefix + $0 + "|" }

    static func allows(lane: String) -> Bool {
        allowed || erasing.contains { lane.hasPrefix($0) }
    }

    /// The answer as it stands, read from the disk once.
    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var cached: Bool?
        private let store: () -> Store

        init(store: @escaping () -> Store) { self.store = store }

        var asksFirst: Bool {
            lock.withLock {
                if let cached { return cached }
                guard let known = store().load() else { return true }
                cached = known
                return known
            }
        }

        func settle(askFirst: Bool) {
            lock.withLock { cached = askFirst }
            store().keep(askFirst)
        }

        /// Nothing on the disk or in the Keychain says how this phone connected. If nobody had agreed yet, that still holds
        /// until Pulshade is next started: what a wipe tells the server on its way out is no exception, and the first screen
        /// asks whoever goes on from there.
        func forget() {
            let asking = asksFirst
            lock.withLock { cached = asking }
            store().forget()
        }
    }

    /// Where the answer is kept on the disk, and what builds with Tor left there.
    struct Store {
        var folder: URL
        var caches: URL
        var defaults = UserDefaults.standard
        /// Whether an account here went over Tor without anyone having chosen: it was simply on, and nothing was written
        /// down.
        var usedTorUnasked: () -> Bool

        private struct Saved: Codable { var askFirst: Bool }
        /// What builds with Tor kept: only whether it was on matters now. Its bridges are not read, and go with the file.
        private struct Older: Codable { var tor: Bool? }

        var file: URL { folder.appendingPathComponent("connection.sealed") }
        var olderFile: URL { folder.appendingPathComponent("bridges.sealed") }
        private static let olderDefaults = ["pulshade.bridges", "pulshade.bridges.custom", "pulshade.tor"]

        private func keys(_ url: URL) -> FileKeys { FileKeys(directory: folder, file: url.lastPathComponent) }

        /// The answer. Nil while it can't be read: nothing is taken for granted then, and it is looked for again next time.
        func load() -> Bool? {
            let files = FileManager.default
            if files.fileExists(atPath: file.path) { return open(Saved.self, file)?.askFirst }
            if let plain = defaults.object(forKey: "pulshade.tor") as? Bool { return plain }
            if files.fileExists(atPath: olderFile.path) {
                guard (try? Data(contentsOf: olderFile)) != nil else { return nil }
                if let tor = open(Older.self, olderFile)?.tor { return tor }
            }
            return usedTorUnasked()
        }

        /// Writes the answer down, and then overwrites and removes what the builds with Tor kept. Not before: until the new
        /// file is safely there, the older one still says whether to ask.
        func keep(_ askFirst: Bool) {
            guard (try? write(Saved(askFirst: askFirst))) != nil else { return }
            clearOlderChoice()
        }

        var needsWriting: Bool {
            let files = FileManager.default
            return !files.fileExists(atPath: file.path) || files.fileExists(atPath: olderFile.path)
                || Self.olderDefaults.contains { defaults.object(forKey: $0) != nil }
        }

        func forget() {
            Vault.scrub(item: file)
            keys(file).forget()
            clearOlderChoice()
            clearTorFiles()
        }

        /// Which Tor relays the phone used, and Tor's lists of them. Nothing reads them any more. Left for the next launch
        /// while the phone's files can't be written over.
        func clearTorFiles() {
            let files = FileManager.default
            if files.fileExists(atPath: olderFile.path), (try? Data(contentsOf: olderFile)) == nil { return }
            for root in [folder, caches] { Vault.scrub(item: root.appendingPathComponent("tor", isDirectory: true)) }
            if (try? files.contentsOfDirectory(atPath: caches.path))?.isEmpty == true { try? files.removeItem(at: caches) }
        }

        private func clearOlderChoice() {
            Vault.scrub(item: olderFile)
            keys(olderFile).forget()
            for key in Self.olderDefaults { defaults.removeObject(forKey: key) }
        }

        private func open<T: Decodable>(_ type: T.Type, _ url: URL) -> T? {
            guard let raw = try? Data(contentsOf: url), let key = keys(url).load().last,
                  let box = try? AES.GCM.SealedBox(combined: raw), let plain = try? AES.GCM.open(box, using: key) else { return nil }
            return try? JSONDecoder().decode(T.self, from: plain)
        }

        private func write(_ saved: Saved) throws {
            // The folder first: the key's name comes from the file's path, which can read differently until it exists.
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let key: SymmetricKey
            if let existing = keys(file).load().last {
                key = existing
            } else {
                key = SymmetricKey(size: .bits256)
                try keys(file).store([key])
            }
            guard let sealed = try AES.GCM.seal(JSONEncoder().encode(saved), using: key).combined else { throw CocoaError(.fileWriteUnknown) }
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var kept = folder
            try? kept.setResourceValues(values)
            // Read while the phone is locked, after its first unlock: the background check for announcements asks too.
            try StagedWrite.write(sealed, to: file, protection: .completeFileProtectionUntilFirstUserAuthentication)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
    }
}
