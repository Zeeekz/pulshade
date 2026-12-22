import Foundation
import CryptoKit
#if canImport(PulshadeShared)
import PulshadeShared
#endif
#if os(iOS)
import BackgroundTasks
#endif

/// Announcements while Pulshade is locked or closed: iOS wakes the app now
/// and then (Background App Refresh). Announcements are public, so this needs no vault: it asks the relay on a lane of
/// its own with no account attached, checks each one against the admin key, and raises a notification the way the
/// last unlocked account's settings say. They reach the Announcements chat itself at the next unlock, as before.
///
/// What it has to remember between wakes (those settings, which announcements it has already raised, how far it has
/// read) can't live in the vault, which is shut when it runs. It is kept in a small sealed file of its own beside
/// the bridge choice, under a Keychain key of its own, readable once the iPhone has been unlocked after starting up
/// (which is when iOS runs background work at all) and left out of backups. Builds before this kept it in the
/// preferences file, in the clear, where it went into every backup of the device and showed an account had been
/// opened here.
@MainActor
enum AnnouncementWatch {
    /// What the notification may say, copied out of the vault at each save. Nil until an account has been opened
    /// here, and then nothing is shown.
    struct Settings: Codable, Equatable {
        var notifications: Bool
        var content: NotificationContent
        var sound: Bool
        var muted: Bool
    }

    static let taskID = "app.pulshade.ios.announcements"
    /// Where builds before this kept the same four things, in the preferences file. Moved into the sealed file and
    /// removed the first time it is read.
    static let legacyKeys = (settings: "pulshade.announcements.watch", noticed: "pulshade.announcements.noticed",
                             version: "pulshade.announcements.version", shown: "pulshade.announcements.shown")

    /// Everything kept between wakes. Every field is optional or has a default, so a file from before a field was
    /// added still opens.
    private struct Saved: Codable, Equatable {
        var settings: Settings?
        /// Announcements a notification was already raised for, here or in the chat, so none is raised twice.
        var noticed: [String] = []
        /// How far the relay's list has been read.
        var version: String?
        /// The announcement whose banner is up, so it can be taken down if the announcement is taken back.
        var shown: String?
    }

    /// Where it is kept. Tests point it at a throwaway folder.
    static var file = Tor.support.appendingPathComponent("announcements.sealed")
    /// The preferences an older build's copy is looked for in. Tests give it preferences of their own: the standard
    /// ones are shared with every other test run on the machine.
    static var legacyDefaults = UserDefaults.standard
    private static var keys: FileKeys { FileKeys(directory: file.deletingLastPathComponent(), file: file.lastPathComponent) }
    private static var cached: Saved?
    /// Changes made while the file was there but couldn't be opened, oldest first. Memory only: they are made again
    /// on top of what the file holds once it opens, and written then.
    private static var waiting: [(inout Saved) -> Void] = []

    private static var saved: Saved {
        if let cached { return cached }
        var (loaded, settled) = load()
        let before = loaded
        for edit in waiting { edit(&loaded) }
        // Kept in memory only once it is known to be all there is: a file that can't be read just now (an iPhone not
        // unlocked since it started) is read again next time rather than taken for an empty one.
        guard settled else { return loaded }
        cached = loaded
        if !waiting.isEmpty {
            waiting = []
            if loaded != before { try? write(loaded) }
        }
        return loaded
    }

    /// The file's contents, with anything an older build left in the preferences folded in. `settled` is false when
    /// the file is there but couldn't be opened.
    private static func load() -> (Saved, settled: Bool) {
        var loaded = Saved(), settled = true
        if FileManager.default.fileExists(atPath: file.path) {
            if let raw = try? Data(contentsOf: file), let key = keys.load().last,
               let box = try? AES.GCM.SealedBox(combined: raw), let plain = try? AES.GCM.open(box, using: key),
               let saved = try? JSONDecoder().decode(Saved.self, from: plain) {
                loaded = saved
            } else {
                settled = false
            }
        }
        // The plaintext copy goes once it has been sealed. If it can't be sealed right now (no Keychain yet, or a file
        // that is there and won't open, which is never written over) it stays where it is and is moved the next
        // time: removed first, the settings and the list of announcements already seen were lost for good.
        let defaults = legacyDefaults
        var moved = false
        if let raw = defaults.data(forKey: legacyKeys.settings) {
            if let old = try? JSONDecoder().decode(Settings.self, from: raw) { loaded.settings = old }
            moved = true
        }
        if let old = defaults.stringArray(forKey: legacyKeys.noticed) {
            loaded.noticed = Array((loaded.noticed + old.filter { !loaded.noticed.contains($0) }).suffix(200))
            moved = true
        }
        if let old = defaults.string(forKey: legacyKeys.version) {
            loaded.version = old
            moved = true
        }
        if let old = defaults.string(forKey: legacyKeys.shown) {
            loaded.shown = old
            moved = true
        }
        if moved, settled {
            if (try? write(loaded)) != nil {
                for key in [legacyKeys.settings, legacyKeys.noticed, legacyKeys.version, legacyKeys.shown] { defaults.removeObject(forKey: key) }
            } else {
                settled = false
            }
        }
        return (loaded, settled)
    }

    private static func change(_ edit: @escaping (inout Saved) -> Void) {
        var next = saved
        // The file is there and can't be opened (`saved` kept nothing): the change is held in memory and nothing is
        // written. Written now, it would replace everything the file holds with this one change.
        guard cached != nil else {
            waiting.append(edit)
            if waiting.count > 64 { waiting.removeFirst() }
            return
        }
        edit(&next)
        guard next != cached else { return }
        cached = next
        // Without a Keychain it holds until Pulshade quits, rather than going down unsealed.
        try? write(next)
    }

    private static func write(_ saved: Saved) throws {
        // The folder first: the key's name comes from the file's path, which can read differently until it exists.
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let key: SymmetricKey
        if let existing = keys.load().last {
            key = existing
        } else {
            key = SymmetricKey(size: .bits256)
            try keys.store([key])
        }
        // Filled out with spaces (which JSON ignores) to a multiple of 4 KB, so the file's size says little about
        // what is in it.
        var plain = try JSONEncoder().encode(saved)
        plain.append(Data(repeating: 0x20, count: (4096 - plain.count % 4096) % 4096))
        guard let sealed = try AES.GCM.seal(plain, using: key).combined else { throw VaultError.corrupt }
        // Out of backups, and on iPhone readable from the first unlock after starting up: a background wake comes
        // while the phone is locked. It can be written before any vault exists, so it can't rely on the vault's
        // folder settings.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var folder = file.deletingLastPathComponent()
        try? folder.setResourceValues(values)
        // Staged beside the file, never by way of the temporary folder (`StagedWrite`).
        try StagedWrite.write(sealed, to: file, protection: .completeFileProtectionUntilFirstUserAuthentication)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        // The file itself too: the write puts a new file in place, which doesn't inherit the mark.
        var written = file
        try? written.setResourceValues(values)
    }

    static func mirror(_ settings: Settings) {
        guard settings != saved.settings else { return }
        change { $0.settings = settings }
    }

    /// For Lock's opposite numbers (Detach, Burn, a panic): the file is overwritten and removed, its Keychain key goes,
    /// and so does anything an older build left in the preferences.
    static func forget() {
        cached = Saved()
        waiting = []
        // Overwrite before removing: a plain delete leaves the sealed bytes to be recovered.
        if let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > 0, size <= 1_000_000 {
            try? Data.random(size).write(to: file)
        }
        try? FileManager.default.removeItem(at: file)
        keys.forget()
        for key in [legacyKeys.settings, legacyKeys.noticed, legacyKeys.version, legacyKeys.shown] {
            legacyDefaults.removeObject(forKey: key)
        }
    }

    /// Reads the file again, as the next launch would.
    static func reload() {
        cached = nil
        waiting = []
    }

    private static var settings: Settings? { saved.settings }

    #if DEBUG
    /// Tests only: what is kept, as the next wake would read it.
    static var keptForTests: (settings: Settings?, noticed: [String], version: String?, shown: String?) {
        let kept = saved
        return (kept.settings, kept.noticed, kept.version, kept.shown)
    }
    #endif

    /// Announcements a notification was already raised for, here or in the chat, so none is raised twice.
    private static var noticed: [String] { saved.noticed }

    /// Records `ids` as noticed and hands back the ones that weren't yet.
    @discardableResult
    static func notice(_ ids: [String]) -> [String] {
        var known = noticed
        var fresh: [String] = []
        // `known` grows as we go, so a list that repeats an id still reports it only once.
        for id in ids.map({ $0.uppercased() }) where !known.contains(id) {
            known.append(id)
            fresh.append(id)
        }
        // Added to what is kept, not put in its place: made again later on top of a file that couldn't be opened
        // just now (`change`), it must not replace the list that file holds.
        if !fresh.isEmpty {
            change { kept in kept.noticed = Array((kept.noticed + fresh.filter { !kept.noticed.contains($0) }).suffix(200)) }
        }
        return fresh
    }

    /// The address the relay is asked at: over Tor or directly, as this phone connects.
    private static var relay: URL? {
        Invite.allowedRelay(AppData.defaultRelay).flatMap { URL(string: Invite.route($0, overTor: Tor.enabled)) }
    }

    /// Asks the relay once. False if it couldn't be reached, so the caller can try again sooner.
    @discardableResult
    static func check() async -> Bool {
        guard let settings, let url = relay else { return true }
        let client = RelayClient(base: url, lane: "announcements-watch")
        let answer: (list: [Announcement], version: String?)?
        do { answer = try await client.announcements(since: saved.version) } catch { return false }
        guard let (listed, version) = answer else { return true }
        let genuine = listed.filter(\.isGenuine)
        // The one last shown was taken back: its banner goes too.
        if let shown = saved.shown, listed.count < 50,
           !genuine.contains(where: { $0.id.uppercased() == shown }) {
            Notifier.shared.clear(Conversation.announcementsID)
            change { $0.shown = nil }
        }
        let fresh = notice(genuine.map(\.id))
        if let newest = genuine.filter({ fresh.contains($0.id.uppercased()) }).max(by: { $0.date < $1.date }),
           settings.notifications, !settings.muted {
            let body = switch settings.content {
            case .full: fresh.count == 1 ? String(newest.text.prefix(200)) : "\(fresh.count) new announcements"
            case .hidden, .name: fresh.count == 1 ? "New announcement" : "\(fresh.count) new announcements"
            }
            Notifier.shared.post((settings.content == .hidden ? "PULSHADE" : "Announcements", body),
                                 conversation: Conversation.announcementsID, sound: settings.sound,
                                 hidden: settings.content == .hidden)
            change { $0.shown = newest.id.uppercased() }
        }
        change { $0.version = version }
        return true
    }

    #if os(iOS)
    /// Called once at launch, before the app finishes launching, as iOS requires.
    nonisolated static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskID, using: nil) { task in
            guard let task = task as? BGAppRefreshTask else { return task.setTaskCompleted(success: false) }
            Task { @MainActor in run(task) }
        }
    }

    /// Asks iOS for the next wake. It decides when: often within the hour, later on a phone that's rarely used.
    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: taskID)
        request.earliestBeginDate = Date().addingTimeInterval(15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// One wake: Tor's port opened again (iOS shut it while suspended), then a check or two in the half minute iOS
    /// allows. A route into the onion service can stall, so a second try gets a fresh one.
    private static func run(_ task: BGAppRefreshTask) {
        // No account has been opened here (a fresh install, or after a Detach or Burn): there is nobody to tell, and
        // nothing connects, Tor least of all, before its owner has chosen how. The next account asks for wakes again.
        guard settings != nil, let url = relay else {
            // Unless it's only that the file can't be opened just now.
            if cached == nil { schedule() }
            return task.setTaskCompleted(success: true)
        }
        schedule()
        // Install the expiration handler before the work starts, so a wake that expires immediately still cancels it.
        let box = TaskBox()
        task.expirationHandler = { box.task?.cancel() }
        box.task = Task { @MainActor in
            // Only where Tor is used: on a direct connection it would show the network a Tor user who isn't one.
            if Tor.uses(url) { await Task.detached { Tor.start(); Tor.wake() }.value }
            RelayClient.closeAll()
            var reached = await check()
            if !reached, !Task.isCancelled { reached = await check() }
            task.setTaskCompleted(success: reached)
        }
    }
    #endif
}

/// Lets the expiration handler be installed before the work it cancels is created.
private final class TaskBox: @unchecked Sendable {
    var task: Task<Void, Never>?
}
