import Foundation
import CryptoKit
import Security

/// The outer key for one sealed file (`identity.lock`, `identity.bio`), kept in the Keychain and replaced
/// every time the file is rewritten. The file itself carries everything else it needs, the Secure Enclave
/// key included (wrapped so only this device can use it, and a wrapped key can't be revoked). So an old copy
/// left behind in the SSD's spare blocks would open again with the old passcode. Once its key is gone
/// from the Keychain, it can't.
///
/// The Keychain holds the current key, plus for a moment the next one: it's added before the file is
/// written and the old one dropped after, so a crash in between never leaves a file nothing opens.
struct FileKeys {
    private static let service = "app.pulshade.filekey"
    let account: String
    /// On macOS (the test build), kept in the data protection Keychain, the one that honours "this device only": the
    /// file-based login Keychain ignores it, and goes along when the machine is moved or restored. For the key that seals
    /// this device's own keys (`device.key`), which must never turn up on another machine.
    private var dataProtection = false

    /// Named by the file's path inside the app's home, not the full path: iOS moves an app's whole folder
    /// to a new place when it's reinstalled or updated, and the name has to survive that.
    init(directory: URL, file: String) {
        var path = directory.standardizedFileURL.path + "/" + file
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path + "/"
        if path.hasPrefix(home) { path.removeFirst(home.count) }
        account = Data(SHA256.hash(data: Data(path.utf8)).prefix(16)).hex
        // Every file's key: an old copy of one must stop opening when its key goes, and the file-based login Keychain
        // neither deletes rows securely nor stays off another machine. (Builds before this one kept the lock file's and the
        // Face ID file's keys there: they're moved over when read.)
        dataProtection = true
    }

    private init(account: String, dataProtection: Bool = false) {
        self.account = account
        self.dataProtection = dataProtection
    }

    /// Every other file's keys in the Keychain. Builds before the name above used the full path, so after
    /// an iOS update a file's key sits under an old name; the sealed file finds it among these.
    func others() -> [FileKeys] {
        Self.accounts().filter { $0 != account }.map { FileKeys(account: $0) }
    }

    /// Tests keep keys in memory, so they don't leave hundreds of items in the login Keychain. Read from parallel
    /// tests and written once by the test harness, so it is guarded; in a shipped build it is only ever read false.
    nonisolated(unsafe) private static var _inMemory = false
    private static let flagLock = NSLock()
    static var inMemory: Bool {
        get { flagLock.withLock { _inMemory } }
        set { flagLock.withLock { _inMemory = newValue } }
    }
    nonisolated(unsafe) private static var memory: [String: Data] = [:]
    /// When each in-memory item was made and last written, kept the way the Keychain keeps them (adding an item sets
    /// both, writing over one moves only the second), so tests can check what the Keychain's dates would give away.
    nonisolated(unsafe) private static var memoryDates: [String: (created: Date, modified: Date)] = [:]
    private static let lock = NSLock()

    /// The keys that may open the file, newest last. Empty if this file has never been sealed here.
    func load() -> [SymmetricKey] {
        guard let raw = Self.read(account, dataProtection: dataProtection), raw.count % 32 == 0 else { return [] }
        return stride(from: 0, to: raw.count, by: 32).map {
            SymmetricKey(data: raw[raw.startIndex + $0 ..< raw.startIndex + $0 + 32])
        }
    }

    /// Keys for this file in either of macOS's Keychains (on iPhone, the same as `load`): one a build that could use the
    /// data protection Keychain left there, or one a build that couldn't left in the login Keychain.
    func loadEverywhere() -> [SymmetricKey] {
        #if os(macOS)
        guard dataProtection, !Self.inMemory else { return load() }
        let raws = [Self.read(account, query: Self.query(account)), Self.read(account, query: Self.query(account, dataProtection: true))]
        return raws.compactMap { $0 }.filter { $0.count % 32 == 0 }.flatMap { raw in
            stride(from: 0, to: raw.count, by: 32).map { SymmetricKey(data: raw[raw.startIndex + $0 ..< raw.startIndex + $0 + 32]) }
        }
        #else
        return load()
        #endif
    }

    /// Whether this file has ever been sealed with a Keychain key here. Once it has, an unsealed copy
    /// can only be an old one.
    var inUse: Bool { Self.read(account, dataProtection: dataProtection) != nil }

    func store(_ keys: [SymmetricKey]) throws {
        try Self.write(account, keys.reduce(Data()) { $0 + $1.bytes }, dataProtection: dataProtection)
    }

    /// Replaces every key with a fresh one nothing was sealed with, so every copy of the file, old or
    /// current, stops opening. The item stays, so an unsealed copy from before is refused too.
    func revoke() {
        try? store([SymmetricKey(size: .bits256)])
    }

    /// Deletes the item outright, for Burn: nothing in the Keychain says Pulshade held an account here.
    /// Sealed copies stay closed, since their keys go with it.
    func forget() {
        // A copy left by a re-creation that was cut short (`recreate`) holds the same keys: it goes too, or they would
        // outlive the item. The copy first: cut short between the two, a copy left without its item would be taken
        // for a pass to finish, and the item made again from it.
        Self.delete(account + Self.spareMark, dataProtection: dataProtection)
        #if DEBUG
        if Self.cutShort(account, after: 4) { return }
        #endif
        Self.delete(account, dataProtection: dataProtection)
    }

    private static func delete(_ account: String, dataProtection: Bool) {
        if inMemory {
            lock.withLock {
                memory.removeValue(forKey: account)
                memoryDates.removeValue(forKey: account)
            }
            return
        }
        SecItemDelete(query(account) as CFDictionary)
        if dataProtection { SecItemDelete(query(account, dataProtection: true) as CFDictionary) }
    }

    // MARK: Data files' keys

    /// How many keys' worth of bytes a data file's item always holds. A save keeps at most two older keys beside the new
    /// one (`Vault.save`), so three is the most a real file's item ever needs, and every item is filled out to it.
    static let paddedSlots = 3

    /// `store` for a data file's item, real or filler: the list is filled out at the front with random bytes to
    /// `paddedSlots` keys, so every data file's item is the same length whatever it holds (a real file's item held one,
    /// two or three keys, a filler's always one, and the length told them apart). The real keys stay last, where a
    /// reader looks first and where builds from before this keep the two newest; the filling reads as keys that open
    /// nothing, which every build already steps over.
    func storePadded(_ keys: [SymmetricKey]) throws {
        try Self.write(account, Self.padded(keys.reduce(Data()) { $0 + $1.bytes }), dataProtection: dataProtection)
    }

    /// A value filled out at the front to `paddedSlots` keys. One that is already that long or longer, or isn't a
    /// whole number of keys, is handed back as it is: nothing is ever cut from it.
    static func padded(_ raw: Data) -> Data {
        let full = paddedSlots * 32
        guard raw.count % 32 == 0, raw.count < full else { return raw }
        return Data.random(full - raw.count) + raw
    }

    /// When the Keychain says this item was made and last written, or nil if there's none. Both dates are readable
    /// by anyone who can read the Keychain's own records, without any key.
    var dates: (created: Date, modified: Date)? {
        if Self.inMemory { return Self.lock.withLock { Self.memoryDates[account] } }
        var queries = [Self.query(account)]
        if dataProtection, Self.twoKeychains { queries.insert(Self.query(account, dataProtection: true), at: 0) }
        for var query in queries {
            query[kSecReturnAttributes as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let found = result as? [String: Any],
                  let created = found[kSecAttrCreationDate as String] as? Date,
                  let modified = found[kSecAttrModificationDate as String] as? Date else { continue }
            return (created, modified)
        }
        return nil
    }

    /// How many bytes the item holds, or nil if there's none.
    var valueLength: Int? { Self.read(account, dataProtection: dataProtection)?.count }

    /// Writes the item's own value back unchanged, so the date it was last written moves and nothing else does. For a
    /// session that can't give another account's file a new key (a decoy's) but must leave the same dates behind as one
    /// that can. Never makes an item that isn't there: a file whose key was taken away (a panic) must not get it back.
    /// False if there was nothing to write or the Keychain refused.
    @discardableResult
    func touch() -> Bool {
        guard let value = Self.read(account, dataProtection: dataProtection) else { return false }
        if Self.inMemory {
            return Self.lock.withLock {
                guard Self.memory[account] != nil else { return false }
                Self.memoryDates[account]?.modified = Date()
                return true
            }
        }
        let change = [kSecValueData as String: value] as CFDictionary
        if dataProtection, Self.twoKeychains,
           SecItemUpdate(Self.query(account, dataProtection: true) as CFDictionary, change) == errSecSuccess { return true }
        return SecItemUpdate(Self.query(account) as CFDictionary, change) == errSecSuccess
    }

    /// Added to an item's name for the copy `recreate` keeps while the item itself is out of the Keychain. Not a
    /// character a file's own name (hex) can hold.
    private static let spareMark = "+"
    private var spare: FileKeys { FileKeys(account: account + Self.spareMark, dataProtection: dataProtection) }

    /// Whether a spare copy of this item is in the Keychain: a `recreate` was cut short, or its tidying-up failed.
    var hasSpare: Bool { Self.read(spare.account, dataProtection: dataProtection) != nil }

    /// The keys the spare copy holds, if there is one.
    var spareKeys: [SymmetricKey] { spare.load() }

    /// Removes the spare copy once the item itself is there and reads as whole keys. Nothing is read from the spare
    /// and the item is never written: for after a save, whose new key must not be replaced by what a spare held.
    func clearSpare() {
        guard hasSpare, let value = Self.read(account, dataProtection: dataProtection), !value.isEmpty, value.count % 32 == 0 else { return }
        Self.delete(spare.account, dataProtection: dataProtection)
    }

    /// Makes the item anew holding what it holds now (filled out to the fixed length), so the Keychain's creation date
    /// for it becomes now. The Keychain has no way to set that date, only to delete an item and add it again, and for
    /// a moment in between the item isn't there. A key lost then would lock an account out for good, so the value is
    /// first copied to a spare item and read back, and the spare goes only once the new item has been read back too. If
    /// the app dies part-way, `finishRecreation` puts the value back from the spare the next time the file is opened.
    /// If anything fails, the item is left (or put back) exactly as it was. False if it wasn't made anew.
    @discardableResult
    func recreate() -> Bool {
        finishRecreation()
        guard let value = Self.read(account, dataProtection: dataProtection), !value.isEmpty, value.count % 32 == 0 else { return false }
        let spare = self.spare
        guard (try? Self.write(spare.account, value, dataProtection: dataProtection)) != nil,
              Self.read(spare.account, dataProtection: dataProtection) == value else {
            Self.delete(spare.account, dataProtection: dataProtection)
            return false
        }
        #if DEBUG
        if Self.cutShort(account, after: 1) { return false }
        #endif
        Self.delete(account, dataProtection: dataProtection)
        #if DEBUG
        if Self.cutShort(account, after: 2) { return false }
        #endif
        let next = Self.padded(value)
        if (try? Self.write(account, next, dataProtection: dataProtection)) != nil,
           Self.read(account, dataProtection: dataProtection) == next {
            #if DEBUG
            if Self.cutShort(account, after: 3) { return false }
            #endif
            Self.delete(spare.account, dataProtection: dataProtection)
            return true
        }
        // It couldn't be made as wanted: back as it was. If even that can't be read back, the spare stays, and
        // `finishRecreation` tries again later.
        if (try? Self.write(account, value, dataProtection: dataProtection)) != nil,
           Self.read(account, dataProtection: dataProtection) == value {
            Self.delete(spare.account, dataProtection: dataProtection)
        }
        return false
    }

    /// Finishes a `recreate` that was cut short: if the item is gone and its spare is there, the item is made from the
    /// spare, and the spare is removed once the item reads back. An item that is there is never written over (it is
    /// the newer of the two), so then the spare just goes.
    func finishRecreation() {
        let spare = self.spare
        guard let kept = Self.read(spare.account, dataProtection: dataProtection) else { return }
        if Self.read(account, dataProtection: dataProtection) == nil {
            // Added, never written over: if the item is there after all and only couldn't be read just now, the add
            // is refused and both are left as they are.
            guard Self.addOnly(account, kept, dataProtection: dataProtection),
                  Self.read(account, dataProtection: dataProtection) == kept else { return }
        }
        Self.delete(spare.account, dataProtection: dataProtection)
    }

    /// Adds an item only if there is none by that name. False if there is one, or the Keychain refused.
    private static func addOnly(_ account: String, _ value: Data, dataProtection: Bool) -> Bool {
        if inMemory {
            return lock.withLock {
                guard memory[account] == nil else { return false }
                let now = Date()
                memory[account] = value
                memoryDates[account] = (now, now)
                return true
            }
        }
        guard dataProtection, twoKeychains else { return (try? add(account, value, query: query(account))) != nil }
        do {
            try add(account, value, query: query(account, dataProtection: true))
            return true
        } catch VaultError.keychain(errSecMissingEntitlement) {
            return (try? add(account, value, query: query(account))) != nil
        } catch {
            return false
        }
    }

    #if DEBUG
    /// Tests only: `recreate` of this one item stops dead after this step (1: the spare is written, 2: the item is
    /// deleted, 3: the item is added again), as if the app had been killed there. 4: `forget` stops between its two
    /// deletions.
    nonisolated(unsafe) private static var cutShortAt: [String: Int] = [:]
    static func cutShortForTests(_ keys: FileKeys, after step: Int?) { lock.withLock { cutShortAt[keys.account] = step } }
    private static func cutShort(_ account: String, after step: Int) -> Bool { lock.withLock { cutShortAt[account] == step } }
    /// Tests only (keys in memory): moves the item's creation date back, as if it had been made that long ago.
    func backdateForTests(by seconds: TimeInterval) {
        Self.lock.withLock { Self.memoryDates[account]?.created.addTimeInterval(-seconds) }
    }
    /// Tests only: whether a spare copy of this item is in the Keychain.
    var hasSpareForTests: Bool { hasSpare }
    /// Tests only: the item's bytes as they are kept.
    var rawForTests: Data? { Self.read(account, dataProtection: dataProtection) }
    #endif

    /// Every file key and the wrong-passcode count, for a fresh install that finds keys an earlier, deleted install left.
    static func forgetAll() {
        if inMemory { lock.withLock { memory.removeAll(); memoryDates.removeAll() }; return }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrSynchronizable as String: false]
        SecItemDelete(query as CFDictionary)
        #if os(macOS)
        var protected = query
        protected[kSecUseDataProtectionKeychain as String] = true
        SecItemDelete(protected as CFDictionary)
        #endif
    }

    // MARK: Wrong-passcode count

    /// How many wrong passcodes in a row, kept in the Keychain so quitting and reopening doesn't start the
    /// waiting over. A number and nothing else; Burn and Detach delete it.
    private static let attemptsAccount = "failed-attempts"

    /// Whether the Keychain can say what the count is, none included. It can't before the iPhone's first unlock since it was
    /// switched on.
    static var attemptsReadable: Bool {
        #if os(iOS)
        if inMemory { return true }
        let status = SecItemCopyMatching(query(attemptsAccount) as CFDictionary, nil)
        return status == errSecSuccess || status == errSecItemNotFound
        #else
        return true
        #endif
    }

    static func savedAttempts() -> Int {
        guard let raw = read(attemptsAccount, dataProtection: true), raw.count == 4 else { return 0 }
        return Int(raw.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian)
    }

    static func saveAttempts(_ count: Int) {
        if count <= 0 { forgetAttempts(); return }
        var value = UInt32(clamping: count).littleEndian
        // In the data protection Keychain on macOS, like the file keys, where other software running as the same user
        // can't quietly delete it to start the count again.
        try? write(attemptsAccount, Data(bytes: &value, count: 4), dataProtection: true)
    }

    static func forgetAttempts() {
        if inMemory { lock.withLock { memory.removeValue(forKey: attemptsAccount); memoryDates.removeValue(forKey: attemptsAccount) }; return }
        SecItemDelete(query(attemptsAccount) as CFDictionary)
        #if os(macOS)
        SecItemDelete(query(attemptsAccount, dataProtection: true) as CFDictionary)
        #endif
    }

    // MARK: Keychain

    private static func query(_ account: String, dataProtection: Bool = false) -> [String: Any] {
        var out: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrService as String: service,
                                  kSecAttrAccount as String: account,
                                  kSecAttrSynchronizable as String: false]
        #if os(macOS)
        if dataProtection { out[kSecUseDataProtectionKeychain as String] = true }
        #endif
        return out
    }

    /// iOS has only the data protection Keychain, so this is about macOS (the test build).
    private static var twoKeychains: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

    private static func accounts() -> [String] {
        if inMemory { return lock.withLock { Array(memory.keys) } }
        // Attributes only: macOS's Keychain won't return every item's data in one call.
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecReturnAttributes as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitAll]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }
    }

    /// `dataProtection`: looked for in the data protection Keychain first. One still in the login Keychain (made before, or
    /// by a macOS build that can't use the other) is moved over when it can be.
    private static func read(_ account: String, dataProtection: Bool) -> Data? {
        if inMemory { return lock.withLock { memory[account] } }
        guard dataProtection, twoKeychains else { return read(account, query: query(account)) }
        if let found = read(account, query: query(account, dataProtection: true)) { return found }
        guard let legacy = read(account, query: query(account)) else { return nil }
        if (try? add(account, legacy, query: query(account, dataProtection: true))) != nil {
            SecItemDelete(query(account) as CFDictionary)
        }
        return legacy
    }

    private static func read(_ account: String) -> Data? { read(account, dataProtection: false) }

    private static func read(_ account: String, query: [String: Any]) -> Data? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    /// `dataProtection`: into the data protection Keychain, and out of the login one. A macOS build without the entitlement
    /// it takes (errSecMissingEntitlement) keeps using the login Keychain, as before, rather than lose the key.
    private static func write(_ account: String, _ value: Data, dataProtection: Bool = false) throws {
        if inMemory {
            lock.withLock {
                let now = Date()
                memoryDates[account] = (memory[account] == nil ? now : memoryDates[account]?.created ?? now, now)
                memory[account] = value
            }
            return
        }
        guard dataProtection, twoKeychains else { return try write(account, value, query: query(account)) }
        do {
            try write(account, value, query: query(account, dataProtection: true))
            SecItemDelete(query(account) as CFDictionary)
        } catch VaultError.keychain(errSecMissingEntitlement) {
            try write(account, value, query: query(account))
        }
    }

    private static func write(_ account: String, _ value: Data, query: [String: Any]) throws {
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: value] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw VaultError.keychain(update) }
        try add(account, value, query: query)
    }

    private static func add(_ account: String, _ value: Data, query: [String: Any]) throws {
        var add = query
        add[kSecValueData as String] = value
        // After first unlock, so locking Pulshade from the background (phone already locked) can still
        // rotate the key. Never synced or restored to another device.
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw VaultError.keychain(status) }
    }
}
