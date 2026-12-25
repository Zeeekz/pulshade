import Foundation
import CryptoKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import SwiftUI
import Network
#if canImport(PulshadeShared)
import PulshadeShared
#endif
#if os(iOS)
import UIKit
#endif

@MainActor
@Observable
final class AppModel {
    enum Phase: Equatable { case welcome, locked, unlocked }
    enum Link: Equatable { case offline, online }

    private(set) var phase: Phase
    private(set) var identity: Identity?
    private(set) var link: Link = .offline
    /// Which passcode slot is open. 0 is the real identity; decoys never see decoy settings.
    private(set) var slot = 0
    var isPrimary: Bool { slot == 0 }
    var data = AppData() { didSet { dataChanges &+= 1 } }
    /// How many times `data` has been written to since the app started, and that count in the newest state handed to
    /// `save`. The same, and there is nothing to save (`hasUnsavedChanges`).
    @ObservationIgnored private var dataChanges = 0
    @ObservationIgnored private var changesSaved = -1
    /// Stories taken back, as "author|id" ("me" for your own) with when. A story that turns up after its removal
    /// (the two arriving out of order, or sent again) is dropped instead of coming back. Kept for three days,
    /// longer than any story lasts. Held in memory only: saving it would change what's saved, and builds that
    /// don't know the change would refuse the data.
    @ObservationIgnored var removedStories: [String: Date] = [:]
    /// A friend's video still arriving: when its last piece (or the story itself) came in. In memory only.
    @ObservationIgnored private var clipActivity: [ClipKey: Date] = [:]
    /// True while a Burn queues its farewells, so they aren't stamped for recall.
    @ObservationIgnored var burning = false
    /// A Burn wiped this phone but the relay still has to be told (see `BurnOrder`): the app keeps trying.
    var burnPending = false
    /// What to tell the person about a Burn, shown over every screen even after the wipe.
    var burnNotice: String?
    /// While `endLinkedDevices` runs, so it runs once at a time.
    @ObservationIgnored var endingLinks = false
    /// While a device left over from linking wipes itself: the files on the relay stay for the device keeping the account.
    @ObservationIgnored var leavingForAnotherDevice = false
    @ObservationIgnored let burnStore: BurnOrderStore
    @ObservationIgnored private var burnTask: Task<Void, Never>?
    /// Moves on when a new Burn takes over what an earlier one still had to do: tries from before then write nothing.
    @ObservationIgnored private var burnRound = 0
    /// How far a file's upload or download has got (0...1), by message. In memory only: a phone keeps no file.
    var fileProgress: [UUID: Double] = [:]
    /// Files that couldn't be sent or fetched, by message, with the reason in words.
    var fileFailed: [UUID: String] = [:]
    /// Something to tell the person about a file they tried to send, before there was a message to hang it on.
    var fileProblem: String?
    @ObservationIgnored private var fileTasks: [UUID: Task<Void, Never>] = [:]
    /// Clips being uploaded to the relay (by story or message id), and who is to be sent a pointer once each is there.
    @ObservationIgnored private var clipUploads: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var clipWaiting: [UUID: [Contact]] = [:]
    /// Photos, voice notes and videos of groups and channels going up now, by message (`uploadForGroup`).
    @ObservationIgnored var groupUploads: [UUID: Task<Void, Never>] = [:]
    /// Those started again because they never got there (`tendGroupUploads`): how often, and when last. Memory only.
    @ObservationIgnored var groupUploadRetries: [UUID: (count: Int, at: Date)] = [:]
    @ObservationIgnored var groupUploadsChecked = Date.distantPast
    /// Group posts being handed to the relay right now: too late to take back.
    @ObservationIgnored var groupPostsGoing: Set<UUID> = []
    /// Messages unsent for everyone while a copy was being handed over: the unsend goes to that person again once it's done,
    /// or a photo slower than the unsend would stay with them. Memory only.
    @ObservationIgnored private var unsentWhileGoing: Set<UUID> = []
    /// Messages from someone else deleted here since the account was opened (`unsend`): a copy of one that was already on its
    /// way again doesn't bring it back.
    @ObservationIgnored private var deletedTheirs: Set<UUID> = []
    /// Clips being fetched from the relay, so a pointer sent twice is only fetched once.
    /// Media being fetched from the relay, by who sent the pointer and what it's for: someone else sending a pointer under
    /// the same id can't hold up the real one.
    @ObservationIgnored private var clipFetching: Set<String> = []
    /// How many of those downloads each sender has running, so one sender can't start any number of them.
    @ObservationIgnored private var clipFetchingBy: [String: Int] = [:]
    /// Handle checks under way, by persona and contact, so a run of profiles starts one lookup, not one each.
    @ObservationIgnored private var handleChecks: Set<String> = []
    /// How often a stalled video has been asked for again, and when last.
    @ObservationIgnored private var clipAsks: [ClipKey: (count: Int, at: Date)] = [:]
    /// When a video was last sent again on someone's asking, as "fingerprint|id", so one asking can't make it
    /// go over and over.
    @ObservationIgnored private var clipResent: [String: Date] = [:]
    /// Requests already opened as a chat this run, by persona, sender and handshake. Memory only.
    @ObservationIgnored private var requestChatsOpened: Set<String> = []
    /// When chats were opened from requests, by persona, in the last hour. Memory only.
    @ObservationIgnored private var requestChatTimes: [String: [Date]] = [:]
    /// How many groups and channels one friend (per account and identity) can put you in a day without asking; past it, the
    /// rest wait for a yes like any other offer (`groupOffers`). Taken back into one you are already in is not counted.
    static let autoJoinsPerDay = 3
    /// When each newcomer to a channel was handed its earlier posts with full media, by channel. Memory only.
    @ObservationIgnored var historyWithMedia: [Conversation.ID: [Date]] = [:]
    /// Whether the Keychain could be asked for the saved count when this started (`recountAttempts`).
    @ObservationIgnored private var attemptsKnown = FileKeys.attemptsReadable
    var failedAttempts = FileKeys.savedAttempts() {
        didSet { if failedAttempts != oldValue { FileKeys.saveAttempts(failedAttempts) } }
    }

    /// Started before the iPhone's first unlock since it was switched on (a call push can do that), the Keychain doesn't
    /// answer yet and the count of wrong guesses looks like none. It is read again once it can be: taken for none, the
    /// waiting and the wipe would start over, and a right passcode would leave the old count behind for the next launch.
    private func recountAttempts() {
        guard !attemptsKnown, FileKeys.attemptsReadable else { return }
        attemptsKnown = true
        failedAttempts = max(failedAttempts, FileKeys.savedAttempts())
    }
    /// The passcode was right but the account's data wouldn't open, so nothing was opened (or touched).
    private(set) var dataUnreadable = false
    /// Why, in a few words, for the lock screen (`dataUnreadable`): never anything from inside the data.
    private(set) var unreadableReason: String?
    /// How many saved pieces this unlock had to set aside (`AppData.setAside`), until the notice is dismissed.
    var setAsideNotice: Int?

    /// A few words on why the account's data didn't open, from the kind of error alone.
    static func unreadableReason(_ error: Error) -> String {
        if let decoding = error as? DecodingError, case let .dataCorrupted(context) = decoding,
           context.debugDescription.contains("newer version") {
            return "It was saved by a newer version of Pulshade. Updating the app opens it."
        }
        if error is CryptoKitError { return "The file couldn't be decrypted." }
        if error is DecodingError { return "Part of it is in a shape this version doesn't know." }
        return "The file couldn't be read."
    }
    /// The format this build saves profiles in. Only tests change it, to stand in for an older or newer version.
    var profileFormat = AppData.currentFormat
    /// Set for a moment when you switch to another persona, so the screen can show the change over.
    var personaFlash: PersonaFlash?
    /// The chat on screen, so incoming messages there don't count as unread.
    var openConversation: Conversation.ID?
    /// Asks a chat to open its search: with `query` already typed, and at one message if `target` is set (a message
    /// picked from the chat list's search). Memory only, and cleared by the chat as it takes it.
    var chatFind: ChatFind?
    /// Contacts whose "compare your Pulse check" prompt was put away this time the app is open. Only in memory: which
    /// contacts you verified is in the vault, and a list of names on disk outside it would say who you talk to.
    var verifyPromptDismissed: Set<String> = []
    /// A chat something outside the app (a notification, a link) asked to show.
    var requestedConversation: Conversation.ID?
    /// A code that arrived as a pulshade:// link, waiting for the scan screen to use it.
    var openedCode: String?
    /// A group's join link that was opened or scanned, for its preview.
    var openedGroupLink: OpenedGroupLink?
    /// A handle from a profile link (`pulshade://u/<handle>`, a "Pulshade" button on a website), waiting for
    /// Contacts to look it up. Nothing is sent until you ask: it only shows the profile and its request button.
    var openedHandle: String?
    /// A short web link opened from outside, waiting for Pulshade to be open to be looked up.
    var openedShort: ShortCode?
    /// Why a link couldn't be opened, to show once.
    var linkProblem: String?
    /// Short links being put up now, by what they're for (`shortKey`). Memory only.
    @ObservationIgnored var preparingShort: Set<String> = []
    /// Each channel's code as handed out while the app is open (`makeInviteCode`). Memory only.
    @ObservationIgnored var channelCodes: [Data: String] = [:]
    /// Long codes whose short link couldn't be put up just now: their long link is shared instead. Memory only.
    var shortLinkFailed: Set<String> = []
    /// Groups' and channels' names `findProfile` found, until whoever searched opens them. Memory only.
    @ObservationIgnored var foundPublicNames: [String: PublicNameCard] = [:]
    /// When public names were last looked after (`tendPublicNamesNow`), and whether that's still going. Memory only.
    @ObservationIgnored var namesTended = Date.distantPast
    @ObservationIgnored var tendingNames = false
    /// The key check that came with `openedHandle`'s link, if any: its profile must be that account's.
    var openedKeyCheck: String?
    /// The call ringing or in progress, if any. One at a time.
    var call: ActiveCall?
    /// Why a call couldn't be made or answered, said once on the main screen.
    var callProblem: String?
    private var callMedia: CallMedia?
    private var callTimeout: Task<Void, Never>?
    /// Off in tests, which have no microphone: calls then carry only what the test sends.
    var callAudio = true
    /// Locking cuts off requests still under way, so nothing of the last account reaches the relay once the next
    /// one opens. Off in tests, where several accounts share one process and one locking mustn't cut off another.
    var cutOffOnLock = true
    /// Random gaps between fetches, receipts and call joins, so the relay can't line up what one person does.
    /// Off in tests, which need things to happen at once.
    var trafficShaping = true
    /// Unlocked, and the relay hasn't answered yet (over Tor, when it's on). The chats are open meanwhile, with
    /// a bar saying so; anything sent waits in the outbox.
    private(set) var connecting = false
    /// The main relay couldn't be reached on the last checks: a strip at the top says so until it can be again.
    private(set) var relayUnreachable = false
    private(set) var retryingRelay = false
    private var relayFailures = 0
    private var lastRelayContact = Date()
    /// For the Network page: when the relay last answered, and when mail last arrived. Memory only.
    private(set) var lastRelayReached: Date?
    private(set) var lastMailReceived: Date?
    /// When Automatic last moved Tor between direct and Snowflake, and how many times since the relay last answered.
    private(set) var bridgeSwitchedAt: Date?
    private var autoSwitches = 0
    private var pathMonitor: NWPathMonitor?
    private var lastPath: String?
    private var unlockedAt = Date()
    /// The Pulshade Admin app's key, built into the app: announcements and the reports mailbox count only if it signed
    /// them.
    static var adminKey: Data? = (Bundle.main.object(forInfoDictionaryKey: "PulshadeAdminKey") as? String)
        .flatMap { Data(base64Encoded: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    private var openAfterUnlock: Conversation.ID?

    /// Conversation → (fingerprint → when they last typed). Memory only.
    private(set) var typing: [Conversation.ID: [String: Date]] = [:]
    /// Receipts waiting for their moment. Memory only.
    private var pendingReceipts: [ReceiptBatch] = []
    /// When a message last reached this device (or came again). Lets a push-woken app know its message has arrived.
    @ObservationIgnored private var lastIncomingAt = Date.distantPast
    private struct ReceiptBatch {
        var fingerprint: String
        var persona: UUID?
        var ids: [UUID]
        var read = false
        var due: Date
    }
    private var lastTypingSent: [Conversation.ID: Date] = [:]
    /// Contact (fingerprint and persona) → when their last "I'm here" reached the relay. Memory only.
    private(set) var online: [String: Date] = [:]
    /// When each contact is next sent "I'm here". Memory only.
    @ObservationIgnored private var presenceDue: [String: Date] = [:]
    private static let presenceLife: TimeInterval = 100

    /// Tests have no front app and no waiting around.
    @ObservationIgnored var presenceAlwaysActive = false
    private func jitter(_ range: ClosedRange<Double>) -> TimeInterval { trafficShaping ? .random(in: range) : 0 }

    private func presenceKey(_ fingerprint: String, _ persona: UUID?) -> String {
        fingerprint + (persona?.uuidString ?? "")
    }

    let vault: Vault
    private var syncTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?
    /// The first-reach loop started at unlock; stopped at lock like the others.
    private var readyTask: Task<Void, Never>?
    /// The sealed backup upload waiting its turn, and how long it waits (seconds, picked at random each time so the
    /// relay can't line an upload up with an edit). Tests shorten the wait.
    @ObservationIgnored private var backupTask: Task<Void, Never>?
    @ObservationIgnored static var backupWait: ClosedRange<Int> = 90...600
    private var lastActivity = Date()
    /// The pending "tell my contacts" for each profile (main or persona), so editing one doesn't cancel another's.
    private var profileTasks: [String: Task<Void, Never>] = [:]

    /// The colour theme isn't secret, so it's mirrored outside the vault to tint the lock screen.
    var theme: Theme {
        Theme.named(phase == .unlocked ? data.theme : UserDefaults.standard.string(forKey: "pulshade.theme") ?? "")
    }

    init(vault: Vault = .standard, watchSystem: Bool = true) {
        self.vault = vault
        burnStore = BurnOrderStore(file: vault.directory.deletingLastPathComponent().appendingPathComponent(vault.directory.lastPathComponent + "-burn-order.sealed"),
                                   service: "app.pulshade.burn-order." + vault.directory.lastPathComponent)
        phase = vault.exists ? .locked : .welcome
        #if os(iOS)
        // iOS keeps Keychain items when an app is deleted. A fresh install with no vault must not inherit keys left
        // by a deleted one (the notification helper's bundle and inbox, sealed files' keys). Only for the app's own
        // vault: a throwaway one (the sample account) is always new, and wiping every key from it would lock the real
        // account out for good.
        if vault.directory.standardizedFileURL == Vault.standard.directory.standardizedFileURL, vault.claimFreshInstall() {
            HelperStore.clear()
            FileKeys.forgetAll()
        }
        #endif
        Ink.source = { [weak self] in self?.theme ?? .dark }
        finishCutShortWipe()
        // Whatever a panic set aside and the app was closed before it had overwritten.
        vault.finishSetAside()
        // A staging file of the burn order's, left by a write the app died in.
        StagedWrite.clear(burnStore.file.deletingLastPathComponent())
        moveLockSettingsIntoVault()
        guard watchSystem else { return }
        #if os(iOS)
        // An earlier build's helper bundle held this account's keys: overwritten at launch, before the vault is opened, so
        // they are gone even if Pulshade is never unlocked again. Mail that helper collected stays for the app.
        HelperStore.forgetOldKeys()
        if !Self.lockedDeliveryAvailable { HelperStore.clearDelivery() }
        #endif
        resumeBurnCleanup()
        #if os(iOS)
        CallRinger.shared.model = self
        // The iPhone locking locks Pulshade too.
        NotificationCenter.default.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            Task { @MainActor in self?.deviceLocked() }
        }
        // The Keychain answers again: lock settings an older build left in preferences can move now.
        NotificationCenter.default.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.moveLockSettingsIntoVault()
                self?.recountAttempts()
            }
        }
        #endif
        // Tor takes a moment to connect: start it now, in the background, so it's ready by the first request.
        let onionOnly = URL(string: AppData.defaultRelay).map(Tor.isOnion) == true && AppData.directRelay == nil
        // With no account here, nothing connects until its owner has chosen between Tor and a direct connection.
        let awaitingChoice = !vault.exists && Tor.needsChoice
        if (Tor.enabled && !awaitingChoice) || onionOnly {
            DispatchQueue.global(qos: .utility).async { Tor.start() }
        } else {
            #if os(iOS)
            DispatchQueue.global(qos: .utility).async { Tor.clearOldBridges() }
            #endif
        }
    }

    // MARK: Phone lifecycle

    private var backgroundedAt: Date?
    /// When the app last came back to the front. Tor's own connections die while it's suspended, and new
    /// ones take up to half a minute on a phone, so failures for a while after are reconnecting, not the relay.
    private var resumedAt: Date?

    /// iPhone: going to the background starts the auto-lock clock (the app can't tick while suspended).
    /// While locked, opens the main lane's way to the relay, so unlocking doesn't then wait for Tor to reach the
    /// onion service. The check says nothing about the account, and it's the lane that account polls on anyway.
    func warmUp() {
        guard phase == .locked, !warming, let url = URL(string: AppData.defaultRelay), Tor.uses(url) else { return }
        warming = true
        Task { [weak self] in
            _ = await Self.reach(RelayClient(base: url, lane: "main"))
            self?.warming = false
        }
    }
    private var warming = false

    /// One health check that doesn't wait on a bad circuit. A new circuit into an onion service usually answers in
    /// a few seconds, but often enough it's one that carries nothing and only times out. So past a few seconds,
    /// a second check races it on a fresh circuit of the same lane, and the first answer counts.
    nonisolated static func reach(_ client: RelayClient, patience: Double = 5) async -> Bool {
        guard Tor.uses(client.base) else {
            // A plain connection that went dead (a network change, say) can sit until its own timeout. A new one
            // joins the first after `patience`, and whichever answers first wins.
            return await withTaskGroup(of: Bool.self) { group in
                group.addTask { await client.health() }
                group.addTask {
                    try? await Task.sleep(for: .seconds(patience))
                    guard !Task.isCancelled else { return false }
                    client.freshCircuit()
                    return await client.health()
                }
                for await reached in group where reached {
                    group.cancelAll()
                    return true
                }
                return false
            }
        }
        // A route into an onion service usually connects in seconds, but now and then one gets stuck for good, and
        // through a bridge or on a slow network that's common. So the first attempt keeps going (it may yet get
        // there) while fresh routes join it: one after 5 seconds on a lane that has worked before; on one that
        // hasn't, where everything is slower, two, further apart. Whichever answers first wins.
        let joins: [Double] = client.isEstablished ? [patience] : [20, 50]
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask { await client.health() }
            for delay in joins {
                group.addTask {
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled else { return false }
                    client.freshCircuit()
                    return await client.health()
                }
            }
            for await reached in group where reached {
                group.cancelAll()
                return true
            }
            return false
        }
    }

    func didEnterBackground() {
        backgroundedAt = Date()
        leftApp()
        if phase == .unlocked, data.security.onlineStatus { sendPresence(false) }
        presenceDue = [:]
        save()
        // iOS may suspend the app before the usual moment passes: what just arrived or queued must be on disk.
        settleSaves()
        refreshDisguises()
        #if os(iOS)
        // With no account here there is nothing to be told, and nothing connects until its owner has chosen how.
        if phase != .welcome { AnnouncementWatch.schedule() }
        tendStoryUpload()
        // Not while a story is going out with iOS's leave to carry on (see `BackgroundUpload`): then the app keeps
        // running, and its connections with it.
        let carryingOn = BackgroundUpload.isWanted
        #else
        let carryingOn = false
        #endif
        // Requests left open would only time out while the app is suspended, and look like the relay failing on
        // the way back. But a message that hasn't left yet goes first (`finishSendingBehind`): closing now would leave
        // it in the outbox until Pulshade was next opened, with its sender sure it had gone.
        if !carryingOn {
            hurryReceipts()
            if owesMail { finishSendingBehind() } else { RelayClient.closeAll() }
        }
    }

    /// Whether anything that matters is still waiting to leave this device: a message, a receipt or a post, or a photo,
    /// voice note, video or file still going up, not a signal (typing, presence), which isn't worth sending late. False
    /// once Pulshade has closed (a full lock): the outbox is shut away with everything else then.
    var owesMail: Bool {
        guard phase == .unlocked else { return false }
        return data.outbox.contains { $0.ephemeral != true } || !pendingReceipts.isEmpty
            || !clipUploads.isEmpty || !fileTasks.isEmpty || !groupUploads.isEmpty
            || data.conversations.contains { !($0.shared?.outbox.isEmpty ?? true) }
    }

    /// How long, at most, Pulshade keeps sending after it is put away. iOS allows about half a minute.
    static let sendBehindFor: TimeInterval = 20
    /// The sending carried on behind the screen, while it lasts (`finishSendingBehind`). Memory only.
    @ObservationIgnored private(set) var sendingBehind: Task<Void, Never>?
    /// Tests: how many times that sending has ended by closing the connections.
    @ObservationIgnored private(set) var sentBehindCount = 0

    /// Put away with something unsent: Pulshade asks iOS for a little time and keeps its connections until the outbox
    /// is empty (or the time is nearly up), then closes them as it would have at once. Over Tor a message takes some
    /// seconds to leave, and a phone put down straight after pressing send used to keep it until the app was opened
    /// again, often only when the answer to something else arrived.
    private func finishSendingBehind() {
        guard sendingBehind == nil else { return }
        #if os(iOS)
        let time = BackgroundTime(named: "sending")
        #endif
        let started = Date()
        sendingBehind = Task { [weak self] in
            while let self, !Task.isCancelled, self.backgroundedAt != nil, self.owesMail,
                  Date().timeIntervalSince(started) < Self.sendBehindFor {
                #if os(iOS)
                if time.isOver { break }
                #endif
                self.sendDueReceipts()
                await self.flush()
                try? await Task.sleep(for: .milliseconds(300))
            }
            #if os(iOS)
            defer { time.end() }
            #endif
            guard let self else { return }
            self.sendingBehind = nil
            // Back in front meanwhile: the connections are in use again, and coming back sorts them out itself.
            guard self.backgroundedAt != nil else { return }
            if self.phase == .unlocked { self.save(); self.settleSaves() }
            self.sentBehindCount += 1
            RelayClient.closeAll()
        }
    }

    #if os(iOS)
    /// A call push woke Pulshade. If it is unlocked, it reconnects and fetches at once, so the caller's name reaches the
    /// call screen while it is still ringing.
    func callPushArrived() {
        if phase == .unlocked { reconnect(urgent: true) } else if phase == .locked { warmUp() }
    }

    /// A message push woke Pulshade. Unlocked, it reconnects and fetches at once, then stays awake until the message
    /// has come in and its delivery receipt has gone out (not for a fixed time: after a spell asleep Tor can take
    /// longer than that to carry anything), so the sender's second tick comes when this phone gets the message.
    /// iOS allows about 30 seconds in all.
    func messagePushArrived() async {
        guard phase == .unlocked else { warmUp(); return }
        let started = Date()
        pushHandlingSince = started
        defer { if pushHandlingSince == started { pushHandlingSince = nil } }
        callPushArrived()
        while true {
            try? await Task.sleep(for: .milliseconds(500))
            let waited = Date().timeIntervalSince(started)
            let arrived = lastIncomingAt >= started
            // Nothing came for this push: no point holding the app awake for it. If Pulshade already put up its own banner
            // for what this push was about (`standInIfNoBanner`), Apple's late one would be a second: it goes.
            if !arrived && waited > 15 {
                if let stoodInAt, Date().timeIntervalSince(stoodInAt) < 600 {
                    self.stoodInAt = nil
                    await Notifier.shared.clearLatePushBanners()
                }
                return
            }
            // The message is in; done once its receipt is sealed and has left the outbox. The receipt waits a random
            // moment first (`queueReceipt`), as long as what's left of iOS's time allows.
            if arrived && pendingReceipts.isEmpty && data.outbox.isEmpty { return }
            if waited > Self.pushWindow - 1 { return }
        }
    }
    #endif

    func willEnterForeground() {
        defer { backgroundedAt = nil }
        resetPresenceSchedule()
        #if os(iOS)
        reconnect()
        #endif
        if phase == .locked { warmUp() }
        refreshPush()
        if phase == .unlocked { resendOverdueMessages(force: true) }
        // A save made while the iPhone was locked can't read the file back, so the key of the copy before it is kept
        // (`Vault.save`). Saving again now, with the files readable, lets go of it.
        if phase == .unlocked { save() }
        #if os(iOS)
        // The wake-up banner has done its job once Pulshade is open.
        Task { await Notifier.shared.clearWakeBanners() }
        #endif
        if lockWhenBack, phase == .unlocked, call == nil {
            lockWhenBack = false
            lock(keepingKeys: true)
        }
        lockWhenBack = false
        guard phase == .unlocked, let since = backgroundedAt else { return }
        let minutes = data.security.autoLockMinutes
        if minutes > 0, Date().timeIntervalSince(since) > Double(minutes) * 60 { lock(keepingKeys: true) } else { lastActivity = Date() }
        markOpenConversationRead()
    }

    /// A message that came in while the app was behind counts as unread, even in the chat left open. Coming back
    /// to the front is when that chat is seen, so its count (and the red mark on the tab) goes now.
    func markOpenConversationRead() {
        guard phase == .unlocked, appActive, let open = openConversation else { return }
        markRead(open)
    }

    /// After a spell in the background, where iOS shuts Tor's port and lets connections die: Tor listens again,
    /// the dead connections go, and the lanes check in again, the main one at once and each of the others at its own
    /// random moment (`staggerLanes`), or within a few seconds when a wake-up push is waiting for its message (`urgent`).
    /// Until then a failure is the background's fault, not the relay's, so the offline strip waits.
    private func reconnect(urgent: Bool = false) {
        relayFailures = 0
        lastRelayContact = Date()
        resumedAt = Date()
        // On a direct connection nothing waits on Tor: the dead connections go and the lanes check in now. Waiting for
        // Tor first (which can take three seconds, and which a phone that once used it still has running) and only then
        // dropping the connections cut off the check that had just begun, some seconds after the app was opened.
        if !overTor {
            if phase == .unlocked, trafficShaping { staggerLanes(urgent: urgent) }
            RelayClient.closeAll()
            if phase == .unlocked, !trafficShaping { Task { await syncOnce() } }
            nextAnnouncementCheck = Date()
            Task.detached(priority: .utility) { Tor.wake() }
            return
        }
        Task.detached(priority: .userInitiated) {
            Tor.wake()
            await MainActor.run {
                if self.phase == .unlocked, self.trafficShaping { self.staggerLanes(urgent: urgent) }
                RelayClient.closeAll()
                // Tests have no lanes running on their own: one full round does it there.
                if self.phase == .unlocked, !self.trafficShaping { Task { await self.syncOnce() } }
                // Anything announced while it was away, now rather than at the next minute.
                self.nextAnnouncementCheck = Date()
            }
        }
    }

    /// Pull down on the chats: what coming back from the background does (Tor woken, stale connections dropped, the main
    /// lane checked at once and the others each at their own moment), and the call waits for the main one, up to a few
    /// seconds, so the spinner has something to show.
    func refresh() async {
        guard phase == .unlocked else { return }
        relayFailures = 0
        lastRelayContact = Date()
        resumedAt = Date()
        nextAnnouncementCheck = Date()
        // The work carries on by itself if it's slow (Tor can take a while); the spinner never waits past six seconds
        // for it. (A task group would: it waits for every child, whichever finished first.)
        var finished = false
        Task {
            await Task.detached(priority: .userInitiated) { Tor.wake() }.value
            guard trafficShaping else {
                RelayClient.closeAll()
                await syncOnce()
                finished = true
                return
            }
            staggerLanes()
            RelayClient.closeAll()
            let main = Lane(relay: nil, name: "main")
            await poll(main, keys: currentLanes()[main] ?? [])
            finished = true
        }
        let deadline = Date().addingTimeInterval(6)
        while !finished, Date() < deadline { try? await Task.sleep(for: .milliseconds(150)) }
        Haptics.tick()
    }

    /// Any touch counts as activity on iPhone.
    func noteActivity() { lastActivity = Date() }

    // MARK: Identity lifecycle

    /// What was chosen before sign-up (Tor or a direct connection) is what this device's account uses, whatever
    /// another device or a backup said.
    private func adoptConnectionChoice(in data: inout AppData, fresh: Bool = false) {
        let on = Tor.enabled
        if fresh {
            data.security.tor = on
            data.security.torSince = on ? Date() : nil
            data.security.torFromStart = on
        } else if data.security.tor != on {
            data.security.tor = on
            data.security.torSince = on ? Date() : nil
            data.security.torFromStart = false
        }
    }

    func create(identity: Identity, profile: Profile, passcode: String) async throws {
        guard passcode.count >= LockStyle.minimumLength else { throw PasscodeSetupError.tooShort }
        let settings = newLockSettings
        var first = AppData()
        first.bornAt = Date()
        first.profile = profile
        // Sign-up no longer stops to show the recovery code: the chats list asks for it to be saved.
        first.recoveryUnsaved = true
        adoptConnectionChoice(in: &first, fresh: true)
        if let chosen = PendingPrivacy.chosen { first.security.adopt(chosen) }
        try await makeVault(for: identity, passcode: passcode, settings: settings, holding: first)
        pendingLockStyle = nil
        openedWithShortDigits = LockStyle.isShortDigits(passcode)
        self.identity = identity
        slot = 0
        data = first
        didUnlock()
    }

    /// Makes the vault of an account new to this device, its data first and the lock file last. The lock file is what
    /// says there is an account here: made first, an app killed before the data was saved opened next time as an empty
    /// account, and its empty backup then went over the good one on the server. Killed between the two now, Pulshade
    /// is still at its first screen, and the data file left behind is one more that nobody can tell from filler: the next
    /// try writes over it, and another account's treats it as filler.
    private func makeVault(for identity: Identity, passcode: String, settings: Vault.LockSettings, holding first: AppData) async throws {
        let vault = vault
        try await Task.detached {
            guard !vault.exists else { throw VaultError.alreadyExists }
            try vault.save(first, with: identity)
            try vault.create(identity, passcode: passcode, settings: settings)
        }.value
    }

    /// Opens the account on this device from its recovery code. With the backup a log out left behind,
    /// it carries on exactly where it stopped; without one, it starts empty.
    func restore(seed: Data, passcode: String, from backup: AppData? = nil) async throws {
        guard passcode.count >= LockStyle.minimumLength else { throw PasscodeSetupError.tooShort }
        let identity = try Identity(seed: seed)
        let stored = backup == nil ? try storedData(identity) : AppData()
        let settings = newLockSettings
        var first: AppData
        if let backup {
            first = backup
            // The passcodes behind these were on the old device only.
            first.decoySeed = nil
            first.panicSeed = nil
            first.relay = data.relay
        } else {
            first = stored
            // A brand-new account (no earlier data on this device) gets what was chosen on the sign-up screen.
            if stored.bornAt == nil, let chosen = PendingPrivacy.chosen { first.security.adopt(chosen) }
        }
        // Recovering is a choice made now, so an order from before it isn't for this account.
        if first.bornAt == nil { first.bornAt = Date() }
        // Whoever got in with the recovery code has it.
        first.recoveryUnsaved = nil
        adoptConnectionChoice(in: &first)
        try await makeVault(for: identity, passcode: passcode, settings: settings, holding: first)
        pendingLockStyle = nil
        openedWithShortDigits = LockStyle.isShortDigits(passcode)
        self.identity = identity
        slot = 0
        data = first
        didUnlock()
        // The keys for each chat in a backup are as they were when it was saved, and chat went on after that: they are
        // behind the ones every contact holds, so neither side could read the other's messages, and nothing said so.
        // So a recovered account opens a fresh session with each of them now, which they accept, and messages go both
        // ways again. What was sent to the old keys while the phone was gone can't be read.
        if backup != nil { startFreshSessions() }
        // Recovered from the sealed backup, with no chats: anyone still holding their side of one is told to clear
        // it, in case the device this came from was wiped (Detach) before it could say so. Contacts stay.
        if backup != nil { clearChatsForContacts() }
        // The stories your friends have up were on the device that was wiped, and no backup holds them: they're asked to
        // send the ones still up again (a friend on an older build ignores it, and you see only what they post next).
        if backup != nil {
            for c in data.contacts where !c.isSelf && !c.hidden && !c.awaitingAcceptance { enqueue(.storiesWanted, to: c) }
        }
        // It's on this device now. It stays on the relay and is saved over as things change, unless backups are off.
        if backup != nil, !data.security.keepBackup { Task { try? await deleteBackup(of: identity) } }
    }

    /// Whether new keys are being set up with this contact and aren't ready yet: nothing can be sent to them until their
    /// app answers, which it does when it's running. For the chat to say so, instead of showing a clock and nothing else.
    func keysPending(with fingerprint: String) -> Bool {
        guard let c = contact(fingerprint, in: activePersona), !c.awaitingAcceptance, !c.devices.isEmpty else { return false }
        // Their messages couldn't be opened and new keys are being asked for: said in the chat, not left as silence.
        if unreadable.values.contains(where: { $0.fingerprint == fingerprint && $0.persona == activePersona }) { return true }
        if c.devices.contains(where: { sparesFetching.contains("\(c.persona?.uuidString ?? "main")|\(c.fingerprint)|\($0.id.hex)") }) { return true }
        let ready = c.devices.contains { $0.session?.canSend == true }
        return !ready && c.devices.contains { $0.handshake != nil || $0.session != nil }
    }

    /// When keys with this contact started being set up and aren't ready, if they still aren't: the oldest ask still
    /// waiting, or since when their messages couldn't be opened. Nil while a spare is only being fetched (seconds) or
    /// nothing is waiting. The chat shows a small "Sending soon" only once this is a few minutes old: messages queue
    /// and go by themselves, so a short wait isn't worth a word.
    func keysPendingSince(_ fingerprint: String) -> Date? {
        guard keysPending(with: fingerprint), let c = contact(fingerprint, in: activePersona) else { return nil }
        let asked = c.devices.compactMap { $0.session?.canSend == true ? nil : $0.handshake?.startedAt }
        let stuck = unreadable.values.filter { $0.fingerprint == fingerprint && $0.persona == activePersona }.map(\.since)
        return (asked + stuck).min()
    }

    /// How long keys may take before the chat says anything.
    static let keysQuietFor: TimeInterval = 180

    /// Opens fresh sessions with every contact. No button for it any more (keys mend themselves); kept for tests.
    func renewChatKeys() {
        guard phase == .unlocked else { return }
        startFreshSessions()
        save()
    }

    /// How long between asks for new keys from a device whose messages can't be opened. Short in tests only.
    nonisolated(unsafe) static var mendWait: TimeInterval = 120

    /// Starts a new session with a device whose messages can't be opened, at most every couple of minutes.
    @ObservationIgnored private var lastMend: [String: Date] = [:]

    /// A device whose messages couldn't be opened, until one can be again: the new keys are asked for again every couple
    /// of minutes meanwhile, not only when another unreadable message happens to arrive.
    struct Unreadable { var fingerprint: String; var persona: UUID?; var device: Data; var since: Date }
    private(set) var unreadable: [String: Unreadable] = [:]
    private func retryUnreadable() {
        guard !unreadable.isEmpty else { return }
        for (key, item) in unreadable {
            guard Date().timeIntervalSince(item.since) < 3600, let i = contactIndex(item.fingerprint, item.persona),
                  let d = data.contacts[i].devices.firstIndex(where: { $0.id == item.device }) else { unreadable[key] = nil; continue }
            if let started = data.contacts[i].devices[d].handshake?.startedAt {
                // Asked and not answered (they weren't running Pulshade): asked again after a while.
                guard Date().timeIntervalSince(started) > Self.mendWait, Date().timeIntervalSince(lastMend[key] ?? .distantPast) > Self.mendWait else { continue }
                lastMend[key] = Date()
                startHandshake(contact: i, device: d)
            } else {
                mendSession(contact: i, device: d)
            }
        }
    }

    private func mendSession(contact i: Int, device d: Int) {
        guard !data.contacts[i].awaitingAcceptance, data.contacts[i].devices[d].handshake == nil,
              data.contacts[i].devices[d].awaitingHello != true else { return }
        let key = sessionKey(contact: i, device: d)
        if sparesFetching.contains(key) { return }
        if let last = lastMend[key], Date().timeIntervalSince(last) < Self.mendWait { return }
        lastMend[key] = Date()
        // Keep the keys this chat was using, in memory only, so a message that was sealed under them and arrives
        // while the new session is being set up can still be read. Dropped at lock with the other recovery keys.
        if let old = data.contacts[i].devices[d].session { keepRecovered(old, key) }
        openKeys(contact: i, device: d)
    }

    /// Opens new keys with a device. On the spare it left for this account (see `SpareSlot`) where there is one, so
    /// the chat goes on at once instead of saying "Setting up new keys" until their app next runs; asked the ordinary
    /// way when there's none, or it can't be fetched (`takeSpares` falls back to asking).
    private func openKeys(contact i: Int, device d: Int) {
        let key = sessionKey(contact: i, device: d)
        if sparesFetching.contains(key) { return }
        if data.contacts[i].devices[d].handshake == nil, let target = spareTarget(contact: i, device: d) {
            // `takeSpares` only answers a spare for a device with no session and nothing asked, so the keys being
            // replaced are set aside while it looks: put back if no spare is waiting, so a repair that wasn't needed
            // doesn't leave the chat with no keys at all. `needsKeys` picks the fetch up again if the app closes
            // before it's done (`resumeKeyFetch`).
            if let old = data.contacts[i].devices[d].session { keptWhileFetching[key] = old }
            data.contacts[i].devices[d].session = nil
            data.contacts[i].devices[d].needsKeys = true
            sparesFetching.insert(key)
            save()
            Task { await takeSpares([target]) }
            return
        }
        startHandshake(contact: i, device: d)
    }

    /// Drops the saved keys of every chat and opens new ones, with each device of each contact. Their messages are
    /// held until the new session is ready, as always. A device that left a spare key for this account (see
    /// `SpareSlot`) is answered on it, so the chat can go on at once; any other is asked, and answers when its app runs.
    private func startFreshSessions() {
        var spareTargets: [SpareTarget] = []
        for i in data.contacts.indices where !data.contacts[i].awaitingAcceptance {
            for d in data.contacts[i].devices.indices {
                // The old keys are kept in memory only, to read what was sent to them while the phone was gone.
                if let old = data.contacts[i].devices[d].session { keepRecovered(old, sessionKey(contact: i, device: d)) }
                data.contacts[i].devices[d].session = nil
                data.contacts[i].devices[d].handshake = nil
                data.contacts[i].devices[d].earlierAsks = nil
                data.contacts[i].devices[d].awaitingHello = nil
                data.contacts[i].devices[d].acceptedHello = nil
                data.contacts[i].devices[d].acceptedHelloAt = nil
                data.contacts[i].devices[d].sessionAskAt = nil
                data.contacts[i].devices[d].needsKeys = true
                if let target = spareTarget(contact: i, device: d) {
                    spareTargets.append(target)
                    sparesFetching.insert(sessionKey(contact: i, device: d))
                } else {
                    startHandshake(contact: i, device: d)
                }
            }
        }
        save()
        guard !spareTargets.isEmpty else { return }
        Task { await takeSpares(spareTargets) }
    }

    /// Devices left with no keys and nothing asked: the app was closed while their spares were being fetched after a
    /// recovery. Fetched again (or asked, where there's no spare), as if the recovery had just happened.
    private func resumeKeyFetch() {
        var spareTargets: [SpareTarget] = []
        for i in data.contacts.indices where !data.contacts[i].awaitingAcceptance {
            for d in data.contacts[i].devices.indices {
                let link = data.contacts[i].devices[d], key = sessionKey(contact: i, device: d)
                guard link.needsKeys == true, !sparesFetching.contains(key) else { continue }
                guard link.session == nil, link.handshake == nil, link.awaitingHello != true else {
                    data.contacts[i].devices[d].needsKeys = nil
                    continue
                }
                if let target = spareTarget(contact: i, device: d) {
                    spareTargets.append(target)
                    sparesFetching.insert(key)
                } else {
                    startHandshake(contact: i, device: d)
                }
            }
        }
        guard !spareTargets.isEmpty else { return }
        Task { await takeSpares(spareTargets) }
    }

    // MARK: Spare keys

    /// A friend's device whose spare key might be waiting: who they are, and its slots' keys, in the order they're
    /// looked in (see `SpareSlot.Slot`).
    struct SpareTarget {
        var fingerprint: String
        var persona: UUID?
        var device: Data
        var relay: String?
        var slots: [(slot: SpareSlot.Slot, keys: SpareSlot.Keys)]
    }

    /// Devices whose spare key is being fetched, by `sessionKey`. Memory only: the chat says keys are on their way.
    @ObservationIgnored private(set) var sparesFetching: Set<String> = []
    /// The keys a chat was on when its friend's spare began to be fetched (`openKeys`), by `sessionKey`: back in place
    /// if there turns out to be no spare. Memory only.
    @ObservationIgnored private var keptWhileFetching: [String: Ratchet] = [:]
    /// When this device next looks after the spares it leaves for friends. One at a time, minutes apart, so the
    /// relay never sees a run of them come from one place together (and a device stays well inside the relay's
    /// allowance of new backup keys an hour).
    @ObservationIgnored private var nextSpareWork = Date().addingTimeInterval(.random(in: 20...120))
    /// How long apart spares are left on the relay, and how long one stays before it's replaced. For the tests.
    static var spareSpacing: ClosedRange<TimeInterval> = 240...720
    static var spareLifetime: ClosedRange<TimeInterval> = 5 * 86_400...10 * 86_400
    /// How long a replaced spare is still honoured, and the oldest one a friend's device will take.
    /// A replaced spare only matters while an answer to it could still arrive, but its secret half is what opens that
    /// session, so it is kept 10 days and no more (docs/protocol.md, section 2): an answer that comes later can't be
    /// opened, and the chat mends by asking again. A friend's device takes none older than a spare is ever up, plus that.
    static let spareGrace: TimeInterval = 10 * 86_400
    static var spareMaxAge: TimeInterval { spareLifetime.upperBound + spareGrace }
    /// How many answers to a last-resort spare are remembered, to refuse one sent again.
    static let spareAnswersKept = 64

    /// Which friends this device leaves spares for: people in your contacts whose app takes them, on the main
    /// identity only (never a decoy, which must not look busy on the relay). Not your own linked devices, whose keys
    /// come back another way, nor people known only from a group.
    private func leavesSpare(for c: Contact) -> Bool {
        isPrimary && !c.isSelf && !c.hidden && !c.awaitingAcceptance && c.devices.contains { $0.takesSpares == true }
    }

    private func spareTarget(contact i: Int, device d: Int) -> SpareTarget? {
        let c = data.contacts[i], link = c.devices[d]
        guard isPrimary, !c.isSelf, !c.hidden, link.takesSpares == true, let me = me(c.persona) else { return nil }
        // Read in this order (see `takeSpares`): the first, then the last-resort one, which is always up where a device
        // leaves more than one, so an empty one there means there's nothing else to look for; then the second.
        // A friend on a build from before has only `first`.
        let order: [SpareSlot.Slot] = [.first, .lastResort, .second]
        let slots = order.compactMap { slot in
            SpareSlot.keys(mine: me.agreementKey, theirs: c.agreementKey, issuer: c.signingKey, device: link.id, slot: slot)
                .map { (slot: slot, keys: $0) }
        }
        guard slots.count == order.count else { return nil }
        return SpareTarget(fingerprint: c.fingerprint, persona: c.persona, device: link.id, relay: c.relay, slots: slots)
    }

    /// The slot this device's spare for contact `i` goes in.
    private func mySpareKeys(contact i: Int, slot: SpareSlot.Slot = .first) -> SpareSlot.Keys? {
        let c = data.contacts[i]
        guard let me = me(c.persona) else { return nil }
        return SpareSlot.keys(mine: me.agreementKey, theirs: c.agreementKey,
                              issuer: me.signingKey.publicKey.rawRepresentation, device: deviceID(for: c.persona), slot: slot)
    }

    /// What was found in a friend's slot.
    private struct FoundSpare {
        var slot: SpareSlot.Slot
        var keys: SpareSlot.Keys
        var card: SpareSlot.Card
        var client: RelayClient
        /// The relay erased it as it handed it over (`takeBackup`), so there is nothing left to erase.
        var taken = false
    }

    /// Fetches each friend's spare and answers it; a device with none waiting (or that can't be reached) is asked
    /// for new keys the ordinary way. A few at a time, each slot on its own connection.
    private func takeSpares(_ targets: [SpareTarget]) async {
        var found: [Int: FoundSpare] = [:]
        // Each slot on its own connection (over Tor, its own circuit), and spread out over a few seconds: the relay
        // must not see one connection, or one moment, read the spares of all your friends.
        let spread = trafficShaping ? Self.spareSpread : 0
        let clients = targets.map { target in target.slots.map { client(target.relay, lane: Self.spareLane($0.keys)) } }
        let taken = answeredSpares, maxAge = Self.spareMaxAge
        await withTaskGroup(of: (Int, FoundSpare?).self) { group in
            var next = 0
            func add() {
                guard next < targets.count else { return }
                let index = next, target = targets[index], slotClients = clients[index]
                next += 1
                group.addTask {
                    if spread > 0 { try? await Task.sleep(for: .seconds(Double.random(in: 0...spread))) }
                    // Slot by slot, so a recovery reads about one slot per friend (the relay allows each caller only
                    // so many reads an hour): the first one; if that's gone, the last-resort one, and if that isn't up
                    // either, there's nothing to take; if it is, the second one-time one is preferred to it. With
                    // traffic shaping a few random seconds pass between one read and the next, so the relay can't
                    // easily tell from the timing which slots belong together.
                    // A one-time spare is taken: the relay hands it over and erases it in one step, so two of your
                    // devices repairing at once can't both start from it. A relay from before that is read as it
                    // always was, and the spare erased afterwards (see `erase` below). The last-resort one is only read.
                    func read(_ n: Int) async -> FoundSpare? {
                        guard n < target.slots.count, let client = slotClients[n] else { return nil }
                        let slot = target.slots[n]
                        if spread > 0, n > 0 { try? await Task.sleep(for: .seconds(Double.random(in: 2...8))) }
                        var blob: Data?, taken = false
                        if !slot.slot.reusable {
                            let (key, sig, ts) = SpareSlot.proof("pulshade.backup.take.v1", slot.keys)
                            switch try? await client.takeBackup(key: key, sig: sig, ts: ts) {
                            case .taken(let data)?: (blob, taken) = (data, true)
                            case .unsupported?: break
                            case .empty?, nil: return nil
                            }
                        }
                        if !taken {
                            let (key, sig, ts) = SpareSlot.proof("pulshade.backup.get.v1", slot.keys)
                            blob = try? await client.backup(key: key, sig: sig, ts: ts)
                        }
                        guard let blob, let card = SpareSlot.open(blob, with: slot.keys) else { return nil }
                        return FoundSpare(slot: slot.slot, keys: slot.keys, card: card, client: client, taken: taken)
                    }
                    // Not too old, and (for a one-time one) not answered already on this run: dead on their side.
                    func usable(_ spare: FoundSpare?) -> FoundSpare? {
                        guard let spare, Date().timeIntervalSince(spare.card.madeAt) < maxAge,
                              spare.slot.reusable || !taken.contains(spare.card.request.ephemeral) else { return nil }
                        return spare
                    }
                    if let first = usable(await read(0)) { return (index, first) }
                    guard let lastResort = await read(1) else { return (index, nil) }
                    if let second = usable(await read(2)) { return (index, second) }
                    return (index, usable(lastResort))
                }
            }
            for _ in 0..<4 { add() }
            while let (index, spare) = await group.next() {
                if let spare { found[index] = spare }
                add()
            }
        }
        // A one-time spare is gone from the relay once it has been taken (the relay erased it as it handed it over), so
        // it can't be taken twice and doesn't sit in the backup store; its maker leaves a new one when their app next
        // runs. One taken and then not used (keys opened another way meanwhile) is gone too, as Signal's one-time keys
        // are: the friend's last-resort spare is still there. From a relay without taking it was only read, and is
        // erased here once it has been dealt with, as before. The last-resort one stays: its maker replaces it.
        func erase(_ index: Int) {
            guard let spare = found[index], !spare.slot.reusable, !spare.taken else { return }
            let (dkey, dsig, dts) = SpareSlot.proof("pulshade.backup.del.v1", spare.keys)
            Task { try? await spare.client.deleteBackup(key: dkey, sig: dsig, ts: dts) }
        }
        for (index, target) in targets.enumerated() {
            // Before looking the contact up: one gone meanwhile (or an account locked) must not leave its mark behind.
            let key = "\(target.persona?.uuidString ?? "main")|\(target.fingerprint)|\(target.device.hex)"
            sparesFetching.remove(key)
            let kept = keptWhileFetching.removeValue(forKey: key)
            guard let i = contactIndex(target.fingerprint, target.persona),
                  let d = data.contacts[i].devices.firstIndex(where: { $0.id == target.device }) else { continue }
            // Something else opened keys with them meanwhile (their own ask arrived): that's kept.
            guard data.contacts[i].devices[d].session == nil, data.contacts[i].devices[d].handshake == nil else {
                data.contacts[i].devices[d].needsKeys = nil
                continue
            }
            erase(index)
            if let spare = found[index], Date().timeIntervalSince(spare.card.madeAt) < Self.spareMaxAge,
               spare.slot.reusable || !answeredSpares.contains(spare.card.request.ephemeral),
               acceptSession(spare.card.request, contact: i, device: d, spare: true, context: .spare) {
                answeredSpares.insert(spare.card.request.ephemeral)
                // A hello of theirs sent before now crossed this answer: it isn't taken (see `.deviceHello`).
                data.contacts[i].devices[d].spareTakenAt = RelayClock.now
            } else {
                // No spare waiting: the keys the chat was on stay while it asks, as a repair always did before spares.
                if let kept { data.contacts[i].devices[d].session = kept }
                startHandshake(contact: i, device: d)
            }
        }
        save()
    }

    /// Each slot has its own connection, so the relay can't tie together the slots one device reads or writes.
    static func spareLane(_ keys: SpareSlot.Keys) -> String { "spare|" + keys.name.prefix(8).hex }
    /// Spares already answered on this run, so the same one-time one is never answered twice (a second repair, say).
    @ObservationIgnored private var answeredSpares: Set<Data> = []
    /// Devices that answered a spare this device no longer had, by `sessionKey`, and when. Memory only.
    @ObservationIgnored private var deadSpareFrom: [String: Date] = [:]
    /// Over how many seconds a recovered device spreads its reads of friends' spares.
    static var spareSpread: Double = 20

    /// Looks after one of one friend's spares, if one needs it: makes one where a slot is empty, offers again one the
    /// relay didn't take, or replaces one that has been up long enough. Then waits a few minutes before the next.
    private func tendSpares() {
        guard isPrimary, phase == .unlocked, Date() >= nextSpareWork else { return }
        nextSpareWork = Date().addingTimeInterval(.random(in: Self.spareSpacing))
        // Replaced spares are honoured for a while, then forgotten.
        let grace = Date().addingTimeInterval(-Self.spareGrace)
        for i in data.contacts.indices where data.contacts[i].oldSpares?.contains(where: { ($0.retiredAt ?? .distantPast) <= grace }) == true {
            data.contacts[i].oldSpares?.removeAll { ($0.retiredAt ?? .distantPast) <= grace }
            if data.contacts[i].oldSpares?.isEmpty == true { data.contacts[i].oldSpares = nil }
        }
        let now = Date()
        // What comes first: a spare signed by keys this device no longer has (`deviceSeed`), then a friend's first spare
        // that isn't up, then their last-resort one that isn't up or is due for replacing (its secret half is kept while
        // it's up, so it must not be put off for refills), then a second one that isn't up, then one-time ones due.
        func rank(_ c: Contact, _ slot: SpareSlot.Slot) -> Int? {
            guard let spare = c.spare(in: slot), spare.publishedAt != nil else {
                return [SpareSlot.Slot.first: 1, .lastResort: 2, .second: 3][slot]
            }
            if let pin = deviceKey(for: c.persona)?.card.pin, spare.handshake.pin != pin { return 0 }
            guard (spare.replaceAt ?? .distantPast) <= now else { return nil }
            return [SpareSlot.Slot.first: 4, .lastResort: 2, .second: 5][slot]
        }
        func due(_ c: Contact) -> (rank: Int, slot: SpareSlot.Slot)? {
            guard leavesSpare(for: c) else { return nil }
            return SpareSlot.Slot.allCases.compactMap { slot in rank(c, slot).map { ($0, slot) } }.min { $0.0 < $1.0 }
        }
        guard let (i, slot) = data.contacts.indices.compactMap({ i in due(data.contacts[i]).map { (i, $0) } })
            .min(by: { $0.1.rank < $1.1.rank }).map({ ($0.0, $0.1.slot) })
        else { return }
        if let old = data.contacts[i].spare(in: slot), old.publishedAt != nil {
            var retired = old
            retired.retiredAt = now
            data.contacts[i].oldSpares = (data.contacts[i].oldSpares ?? []) + [retired]
            data.contacts[i].setSpare(nil, in: slot)
        }
        let persona = data.contacts[i].persona
        guard let me = me(persona), let mine = deviceKey(for: persona) else { return }
        // One made with keys this device no longer has is no use: a new one replaces it.
        if data.contacts[i].spare(in: slot)?.handshake.pin != mine.card.pin { data.contacts[i].setSpare(nil, in: slot) }
        if data.contacts[i].spare(in: slot) == nil { data.contacts[i].setSpare(SpareKey.make(pin: mine.card.pin, slot: slot), in: slot) }
        // Signed by this device's own keys, like any ask for keys.
        let parties = HandshakeParties(from: me.card.signing, to: data.contacts[i].signingKey, device: deviceID(for: persona))
        guard let spare = data.contacts[i].spare(in: slot), var card = spare.card,
              let signed = try? Handshake.signed(card.request, by: mine.key, card: mine.card, parties, context: .spare) else { return }
        card.request = signed
        guard let keys = mySpareKeys(contact: i, slot: slot), let sealed = SpareSlot.seal(card, with: keys),
              let client = client(data.contacts[i].relay, lane: Self.spareLane(keys)) else { return }
        let fp = data.contacts[i].fingerprint, ephemeral = spare.handshake.ephemeral
        save()
        Task { [weak self] in
            let (key, sig, ts) = SpareSlot.proof("pulshade.backup.put.v1", keys, body: sealed)
            guard (try? await client.putBackup(sealed, key: key, sig: sig, ts: ts)) != nil, let self,
                  let i = self.contactIndex(fp, persona), var up = self.data.contacts[i].spare(in: slot),
                  up.handshake.ephemeral == ephemeral else { return }
            up.publishedAt = Date()
            up.replaceAt = Date().addingTimeInterval(.random(in: Self.spareLifetime))
            self.data.contacts[i].setSpare(up, in: slot)
            self.save()
        }
    }

    /// Erases the spares this device left for someone it no longer knows as a friend.
    private func withdrawSpare(for c: Contact) {
        guard c.spare != nil || c.moreSpares != nil || c.oldSpares != nil, let i = contactIndex(c.fingerprint, c.persona) else { return }
        data.contacts[i].spare = nil
        data.contacts[i].moreSpares = nil
        data.contacts[i].oldSpares = nil
        for slot in SpareSlot.Slot.allCases {
            guard let keys = mySpareKeys(contact: i, slot: slot), let client = client(c.relay, lane: Self.spareLane(keys)) else { continue }
            Task {
                let (key, sig, ts) = SpareSlot.proof("pulshade.backup.del.v1", keys)
                try? await client.deleteBackup(key: key, sig: sig, ts: ts)
            }
        }
    }

    /// Tests: look after the next spare now.
    func tendSparesNow() {
        nextSpareWork = .distantPast
        tendSpares()
    }

    /// Keys from before an account was recovered or a session was repaired, by contact and device. Held in memory
    /// only, and dropped at lock.
    @ObservationIgnored private(set) var recoveredSessions: [String: [Ratchet]] = [:]

    /// Keeps keys a device's session is replaced from, a few at a time (a recovery, then new keys straight after, say),
    /// so what was sent under any of them and is still on its way can be read.
    private func keepRecovered(_ session: Ratchet, _ key: String) {
        recoveredSessions[key, default: []].append(session)
        if recoveredSessions[key]!.count > 4 { recoveredSessions[key]!.removeFirst() }
    }

    /// The kept keys that open a message, newest first: which, its state after, and what it said.
    private func openRecovered(_ message: RatchetMessage, _ key: String) -> (Int, Ratchet, Data)? {
        for (n, session) in (recoveredSessions[key] ?? []).enumerated().reversed() {
            var copy = session
            if let opened = try? copy.decrypt(message) { return (n, copy, opened) }
        }
        return nil
    }

    private func sessionKey(contact i: Int, device d: Int) -> String {
        "\(data.contacts[i].persona?.uuidString ?? "main")|\(data.contacts[i].fingerprint)|\(data.contacts[i].devices[d].id.hex)"
    }

    /// Counts a wrong guess (kept across restarts) and, if the person chose "wipe after wrong attempts" and this one
    /// reaches it, wipes this device exactly as Detach does: nothing is sent, and the recovery code brings back what the
    /// sealed backup holds. Every wrong guess is counted the same, whichever slots exist.
    private func noteWrongGuess() {
        failedAttempts += 1
        // The setting may still be waiting to move into the lock file: tried again before it's needed.
        moveLockSettingsIntoVault()
        if WipeAfterFailures.reached(failedAttempts, limit: lockWipeAfter) { wipeNow() }
    }

    #if DEBUG
    /// Tests only: stands in for the vault's unlock, to inject failures that aren't a wrong passcode.
    var unlockHook: (@Sendable (String) throws -> Vault.Opened)?
    #endif

    /// The passcode as the last `openVault` stretched it, for a panic to seal the landing account with (see
    /// `Vault.panic`). Taken, and dropped, straight after.
    @ObservationIgnored private var lastStretch: SymmetricKey?
    /// The slot the last `openVault` opened, if it opened only with the lock file's earlier, lighter stretch: sealed again
    /// at the current cost after the unlock (`bindToDevice`). Taken, and dropped, straight after.
    @ObservationIgnored private var lastLighterSlot: Vault.LighterSlot?

    /// Opens the vault with a passcode off the main thread. Only a thrown `VaultError.wrongPasscode` means the guess was
    /// wrong; any other error (Keychain trouble, a damaged or missing file) says nothing about the guess.
    private func openVault(_ passcode: String) async throws -> Vault.Opened {
        let vault = vault
        lastStretch = nil
        lastLighterSlot = nil
        #if DEBUG
        if let hook = unlockHook { return try await Task.detached { try hook(passcode) }.value }
        #endif
        let (opened, stretched, lighter) = try await Task.detached { try vault.unlockKeepingStretch(passcode: passcode) }.value
        lastStretch = stretched
        lastLighterSlot = lighter
        return opened
    }

    /// The real "wipe after wrong guesses" setting, kept sealed in the lock file (`Vault.LockSettings`), so it is known
    /// while locked but nothing outside Pulshade can read or change it. 0 is off.
    private var lockWipeAfter: Int {
        _ = lockSettingsRevision
        return vault.lockSettings?.wipeAfter ?? unmovedLockSettings?.wipeAfter ?? 0
    }

    /// The settings an older build kept as plain preferences, while the lock file has none yet (`moveLockSettingsIntoVault`
    /// hasn't managed to move them): what the lock screen goes by meanwhile, so an updated account's wipe isn't off, nor
    /// its keypad the wrong one, until then. Never once the lock file has settings, so a preference can't override them.
    private var unmovedLockSettings: Vault.LockSettings? {
        guard vault.exists, (vault.lockSettings ?? Vault.LockSettings()) == Vault.LockSettings() else { return nil }
        let defaults = UserDefaults.standard
        let style = (defaults.string(forKey: LockStyle.key) ?? defaults.string(forKey: LockStyle.legacyKey)).flatMap(LockStyle.init(rawValue:))
        let wipe = defaults.integer(forKey: WipeAfterFailures.key)
        let settings = Vault.LockSettings(style: style?.rawValue, wipeAfter: WipeAfterFailures.choices.contains(wipe) && wipe > 0 ? wipe : nil)
        return settings == Vault.LockSettings() ? nil : settings
    }

    /// Moves on with every change of the settings kept in the lock file, so screens showing them redraw.
    private var lockSettingsRevision = 0

    /// "Wipe after wrong attempts": 0 is off. Only from the real account, so a decoy can't turn it off.
    var wipeAfterAttempts: Int { isPrimary ? lockWipeAfter : facadeWipeAfter ?? lockWipeAfter }

    func setWipeAfterAttempts(_ n: Int) {
        guard WipeAfterFailures.choices.contains(n) else { return }
        // In a decoy the row looks and behaves the same, but the real setting is left alone.
        guard isPrimary else { facadeWipeAfter = n; return }
        try? vault.updateLockSettings { $0.wipeAfter = n }
        lockSettingsRevision += 1
    }

    /// Which keypad the lock screen shows first, kept sealed in the lock file with the setting above. Only a hint about
    /// the keyboard: every secret is tried against every slot whatever it looks like. Chosen before there's an account,
    /// it waits in memory for the lock file the account is made with.
    var lockStyle: LockStyle {
        get {
            _ = lockSettingsRevision
            return vault.lockSettings?.style.flatMap(LockStyle.init(rawValue:)) ?? unmovedLockSettings?.style.flatMap(LockStyle.init(rawValue:))
                ?? pendingLockStyle ?? .passcode
        }
        set {
            defer { lockSettingsRevision += 1 }
            if vault.exists, (try? vault.updateLockSettings({ $0.style = newValue.rawValue })) != nil {
                pendingLockStyle = nil
            } else {
                pendingLockStyle = newValue
            }
        }
    }
    @ObservationIgnored private var pendingLockStyle: LockStyle?

    /// What a lock file made now starts with: the keypad just chosen, and a wipe after 10 wrong guesses.
    private var newLockSettings: Vault.LockSettings {
        Vault.LockSettings(style: pendingLockStyle?.rawValue, wipeAfter: WipeAfterFailures.newAccountDefault)
    }

    /// Builds before these settings were sealed kept them as plain preferences, where anything that could write the
    /// app's preferences could turn the wipe off. They move into the lock file once, and the preferences go. Tried at
    /// launch, when the device's protected data becomes available, before each guess and at each unlock, until it has
    /// worked (the Keychain may not answer yet at launch). Until then the preferences are read (`unmovedLockSettings`).
    func moveLockSettingsIntoVault() {
        guard vault.exists, let settings = vault.lockSettings, settings == Vault.LockSettings() else { return }
        let defaults = UserDefaults.standard
        let style = defaults.string(forKey: LockStyle.key) ?? defaults.string(forKey: LockStyle.legacyKey)
        let wipe = defaults.integer(forKey: WipeAfterFailures.key)
        guard (try? vault.updateLockSettings({
            $0.style = style.flatMap(LockStyle.init(rawValue:))?.rawValue
            $0.wipeAfter = WipeAfterFailures.choices.contains(wipe) ? wipe : 0
        })) != nil else { return }
        lockSettingsRevision += 1
        for key in [LockStyle.key, LockStyle.legacyKey, WipeAfterFailures.key] { defaults.removeObject(forKey: key) }
    }

    /// What a decoy shows for "wipe after wrong guesses" once it has been changed there. Memory only.
    private var facadeWipeAfter: Int?
    /// When a decoy says its backup was last saved (it keeps none). Memory only.
    @ObservationIgnored private var facadeBackupAt: Date?

    /// Whether the lock screen still asks for a 4-digit PIN, shorter than a new one may be, or the account open was opened
    /// with a secret that short: it must be changed before anything else (`RootView`). The same in a decoy, which shares
    /// the keypad: a real account made to change its PIN and a decoy not would differ. The second half catches an account
    /// whose keypad another (a decoy changed first) already moved on.
    var hasShortPIN: Bool { lockStyle == .pin4 || openedWithShortSecret }

    /// The account open was unlocked with a secret shorter than a new one may be. Memory only; cleared by the sheet that
    /// changes it once all of it is done (`ChangePasscodeSheet`), so the sheet stays up until then.
    var openedWithShortSecret = false

    /// The account open was unlocked (or last given its passcode) with digits only, fewer than 8. Memory only.
    var openedWithShortDigits = false

    /// Whether Privacy & Security shows its one-time note suggesting a longer passcode: the keypad is a PIN, or the
    /// passcode is digits only and shorter than 8, and the note hasn't been put away. The same in a decoy, which shares
    /// the keypad and keeps its own settings.
    var showsShortPasscodeNote: Bool {
        (lockStyle.isPIN || openedWithShortDigits) && !data.security.shortPasscodeNoteSeen
    }

    /// Puts the real account behind a new passcode. The current one is checked first, and opens the same account in the
    /// same slot; nothing else about the lock file changes, so a decoy or panic passcode keeps working.
    func changePasscode(current: String, to new: String) async throws {
        // A decoy changes its own passcode the same way, so its settings look no different from a real account's.
        guard phase == .unlocked, let identity else { return }
        guard new.count >= LockStyle.minimumLength else { throw PasscodeSetupError.tooShort }
        let vault = vault, slot = slot
        let opened: Vault.Opened
        do {
            opened = try await openVault(current)
        } catch VaultError.wrongPasscode {
            noteWrongGuess()
            throw PasscodeSetupError.wrongCurrent
        }
        // Any other failure propagates uncounted: it isn't a wrong guess.
        guard case let .identity(who, at) = opened, at == slot, who.fingerprint == identity.fingerprint else {
            noteWrongGuess()
            throw PasscodeSetupError.wrongCurrent
        }
        guard current != new, !(await Task.detached { vault.passcodeInUse(new) }.value) else { throw PasscodeSetupError.inUse }
        try await Task.detached { try vault.setSlot(slot, identity: identity, passcode: new) }.value
        failedAttempts = 0
        openedWithShortDigits = LockStyle.isShortDigits(new)
    }

    /// How long after the passcode is checked an unlock may answer, at the soonest, whatever the passcode opened. What
    /// follows the check differs: the account still covered is only shown again, a real account's data is read, a panic
    /// rewrites the lock file and sets the real account's files aside, a decoy typed over a covered account closes that
    /// one first. Each answers at this moment (or later, if its own work takes longer), so the time a passcode takes
    /// doesn't say which kind it was. Tests set it to nothing.
    @ObservationIgnored var unlockSettle: Duration = .milliseconds(400)

    func unlock(passcode: String) async -> Bool {
        moveLockSettingsIntoVault()
        recountAttempts()
        // Each wrong guess makes the next one wait longer.
        if failedAttempts > 2 {
            try? await Task.sleep(for: .seconds(min(30, 1 << min(failedAttempts - 2, 5))))
        }
        let opened: Vault.Opened
        do {
            opened = try await openVault(passcode)
        } catch VaultError.wrongPasscode {
            noteWrongGuess()
            return false
        } catch {
            // Keychain trouble or a damaged file isn't a wrong guess: no count, no wipe.
            return false
        }
        let settled = ContinuousClock.now + unlockSettle
        let stretched = lastStretch
        let lighter = lastLighterSlot
        lastStretch = nil
        lastLighterSlot = nil
        if covered {
            if case let .identity(who, at) = opened, at == slot, who.fingerprint == identity?.fingerprint {
                try? await Task.sleep(until: settled)
                uncover()
                return true
            }
            // Another passcode than the one this account opens with: a decoy, the panic passcode, or the real one over a
            // decoy left covered. Everything open closes, as a lock you press closes it, and the passcode opens what it
            // opens, as it would from the locked screen. So covering works the same whether or not a decoy or panic
            // passcode is set, and gives neither away.
            covered = false
            lock()
        }
        dataUnreadable = false
        do {
            let vault = vault
            switch opened {
            case let .identity(identity, slot):
                let stored = try storedData(identity)
                try? await Task.sleep(until: settled)
                self.identity = identity
                self.slot = slot
                data = stored
            case let .panic(landing, slot):
                // Looks like a normal unlock. Behind it, everything real is gone, and the landing identity
                // becomes the main one, so nothing about it looks like a disguise afterwards.
                do {
                    try await Task.detached {
                        try vault.panic(keeping: landing, slot: slot, passcode: passcode, stretched: stretched)
                    }.value
                } catch {
                    // The real account couldn't be destroyed. Don't report success or open the landing account
                    // over whatever is still on disk; refusing the unlock is the safe outcome.
                    return false
                }
                Notifier.shared.clearAll()
                // Whatever the real account left in temporary files and caches goes too, as with Burn and Detach.
                Vault.scrubLeftovers()
                // The real account's mail and keys must not outlive it in the shared Keychain either.
                HelperStore.clear()
                helperWritten = nil
                helperKnown = false
                // Nor its notification settings and the announcements it had seen, kept outside the vault.
                AnnouncementWatch.forget()
                // The real account's mailboxes can't be named any more: take this phone's token off the relay instead.
                withdrawPush()
                let stored = try storedData(landing)
                try? await Task.sleep(until: settled)
                self.identity = landing
                self.slot = 0
                data = stored
            }
            failedAttempts = 0
            openedWithShortSecret = passcode.count < LockStyle.minimumLength
            openedWithShortDigits = LockStyle.isShortDigits(passcode)
            didUnlock()
            if data.pendingBackupForget != nil { Task { await forgetPendingBackup() } }
            eraseOwedBackup()
            // A decoy is an empty account: the real one's wake-ups stop until the real one is unlocked again.
            if !isPrimary { withdrawPush() }
            moveLockSettingsIntoVault()
            var raise = lighter
            if case .panic = opened { raise = nil }
            await bindToDevice(passcode: passcode, stretched: stretched, lighter: raise)
            return true
        } catch {
            // Only a passcode that opened nothing is a wrong guess. Unreadable data, Keychain errors and the like aren't.
            return false
        }
    }

    /// The account's data, or a fresh start when it has none yet. A file that's there but won't open stops
    /// the unlock: opening an empty account instead would save over it at the first change.
    private func storedData(_ identity: Identity) throws -> AppData {
        do {
            unreadableReason = nil
            return try vault.load(with: identity) ?? AppData()
        } catch {
            dataUnreadable = true
            unreadableReason = Self.unreadableReason(error)
            throw error
        }
    }

    /// Lock files older than this build's form (PBKDF2, format 4's lighter Argon2id cost, or not yet bound to the Secure
    /// Enclave) are brought up to date on the real account's next unlock: its slot is sealed again with Argon2id at the
    /// current cost and the chip's answer for the passcode. The other slots stay as they are (a decoy or panic passcode may
    /// be in one, whatever this account's saved data says) and keep opening the old way until they are next set, or, for a
    /// lighter stretch, until their passcode is next used (`lighter`, sealed again here with the stretch the unlock already
    /// did). Only when there's something to change: otherwise this would rewrite the file on every unlock for nothing.
    ///
    /// The real account's upgrade stretches the passcode once more. Any other passcode opening a file that wants upgrading
    /// (a decoy) does the same amount of stretching for nothing, so the time an unlock takes stays the same whichever kind
    /// of passcode it was.
    private func bindToDevice(passcode: String, stretched: SymmetricKey?, lighter: Vault.LighterSlot?) async {
        guard let identity else { return }
        let vault = vault, primary = isPrimary
        await Task.detached {
            if let lighter, let stretched { try? vault.raiseSlot(lighter, identity: identity, stretched: stretched) }
            guard vault.needsUpgrade else { return }
            if primary {
                try? vault.create(identity, passcode: passcode, replacing: true)
            } else {
                _ = try? Vault.argon2id(passcode, Vault.matchingStretch())
            }
        }.value
    }

    #if DEBUG
    /// Puts the model straight into an unlocked state with given data. Demo mode only.
    func loadPreview(identity: Identity, data: AppData) {
        self.identity = identity
        self.data = data
        // PULSHADE_DEMO_CONNECTING=1 shows the connecting strip, PULSHADE_DEMO_OFFLINE=1 the server-offline one.
        connecting = ProcessInfo.processInfo.environment["PULSHADE_DEMO_CONNECTING"] != nil
        relayUnreachable = ProcessInfo.processInfo.environment["PULSHADE_DEMO_OFFLINE"] != nil
        phase = .unlocked
    }
    #endif

    private func didUnlock() {
        // Before anything below (expiry, say) drops a message, so its media file is wiped and reused, not left behind.
        if let identity { trackedMedia = (identity.fingerprint, allMediaNames()) }
        rebuildReceivedMedia()
        // Some saved pieces wouldn't read and were set aside: say so once, then keep them quietly.
        if let unseen = data.setAsideUnseen, unseen > 0 {
            setAsideNotice = unseen
            data.setAsideUnseen = nil
            save()
        }
        // Data a build before device keys saved (format 22 or older): its sessions are restarted once, below.
        let fromBeforeDeviceKeys = data.format < 23
        unlockedAt = Date()
        deviceKeyCache = [:]
        // A decoy keeps no backup on the relay, but says it has one like any account with backups on.
        facadeWipeAfter = nil
        facadeBackupAt = isPrimary ? nil : Date().addingTimeInterval(-Double.random(in: 300...3000))
        // A device that was linked, or an account recovered, polled the relay before there was an account. From
        // here on nothing may share a circuit or connection with that pre-account traffic.
        Tor.newRoutes()
        RelayClient.closeAll(finishing: true)
        lastRelayContact = Date()
        moveToOnionRelay()
        forgetUnusableRelays()
        purgeExpired()
        migrateInlineMedia()
        wrapDataFilesTogether()
        pruneHandshakeSecrets()
        data.seenEnvelopes = data.seenEnvelopes.filter { $0.value > Date().addingTimeInterval(-Self.seenRetention) }
        // Unused contact invites die with the relay's 7-day retention.
        data.invites.removeAll { $0.channel == nil && !$0.isPublic && $0.createdAt < Date().addingTimeInterval(-7 * 24 * 3600) }
        data.invites.removeAll { ($0.retiresAt ?? .distantFuture) < Date() }
        UserDefaults.standard.set(data.theme, forKey: "pulshade.theme")
        // Contacts from before post-quantum keys are introduced to them, once.
        introducePQToContacts()
        // Written straight away: a new account must have its file before anything else happens.
        save()
        settleSaves()
        evenOutDataKeys()
        mirrorSecurity()
        lastActivity = Date()
        Notifier.shared.onOpen = { [weak self] id in self?.open(id) }
        if data.security.notifications { Notifier.shared.start() }
        if let pending = openAfterUnlock {
            openAfterUnlock = nil
            requestedConversation = pending
        }
        connecting = true
        withAnimation(.smooth(duration: 0.6)) { phase = .unlocked }
        scheduleBackup()
        // Ask straight away, and again until it answers, so the wait is only as long as Tor needs.
        readyTask?.cancel()
        readyTask = Task { [weak self] in
            while let self, !Task.isCancelled, self.connecting, self.phase == .unlocked, let client = self.client(nil) {
                self.noteRelay(reached: await Self.reach(client))
                if self.connecting { try? await Task.sleep(for: .seconds(1)) }
            }
        }
        startSync()
        startTicking()
        // The relay may have restarted while the app was closed: a request that hasn't been answered goes again.
        restartsHandled = relayRestartTotal()
        resendPendingRequests()
        nextAnnouncementCheck = Date().addingTimeInterval(trafficShaping ? 5 : 0)
        nextCollectibleCheck = Date().addingTimeInterval(trafficShaping ? 20 : 8)
        nextCopiesCheck = [:]
        vault.dropOldCatalog()
        announcementsVersion = nil
        endLinkedDevicesWhenOnline()
        relistStrandedProfiles()
        // Once only: asking the relay about every persona's handles at each unlock would tie them together.
        if !data.handlesTidied {
            data.handlesTidied = true
            Task { await releaseLeftoverHandles() }
        }
        // Once more now that profiles can carry links and wallets, so contacts who had no way to ask get them.
        if data.profileShared < 3 {
            data.profileShared = 3
            for persona in [nil] + data.personas.map(\.id)
            where !(profile(for: persona).bio ?? "").isEmpty || profile(for: persona).handle != nil
                || !ProfileLink.cleaned(profile(for: persona).links).isEmpty {
                for c in contacts(of: persona) { enqueue(profilePayload(persona, for: c.fingerprint), to: c) }
            }
        }
        // And once now that a profile shows every handle in use, not only the main one.
        if data.profileShared < 7 {
            data.profileShared = 7
            for persona in [nil] + data.personas.map(\.id) where !(profile(for: persona).moreHandles ?? []).isEmpty {
                shareProfileSoon(persona)
            }
        }
        recheckClaimedHandles()
        if fromBeforeDeviceKeys { restartSessionsFromBeforeDeviceKeys() }
        // Every unlock brings the saved format up to date, not only the one that restarted sessions: data left at 23 to 25
        // stayed there, and each start then took its shared groups for ones from before format 24 and closed them.
        data.format = AppData.currentFormat
        save()
    }

    /// Once, on the first unlock of data saved by a build before device keys (format 22 or older). Its ratchet sessions
    /// mean something else by their post-quantum fields than this build does, and were opened with no device keys, so
    /// none of the devices behind them is pinned: the first handshake after would pin whatever answered, unannounced.
    /// So every session, with friends and with your own devices, is dropped (not kept to read late mail either) and a
    /// fresh handshake goes to every known device; its keys are pinned by the device that really holds them. What
    /// waits for a device stays waiting and goes on the new keys. Envelopes already sealed for a friend's or your own
    /// device and not sent yet were sealed on the dropped keys, in a form this build's friends refuse: they go, and the
    /// chat messages among them are queued again for the new keys. Spares left on the relay were signed in the old way
    /// too, so new ones replace them.
    private func restartSessionsFromBeforeDeviceKeys() {
        var stale: [Data: (contact: Int, device: Int)] = [:]
        for i in data.contacts.indices {
            data.contacts[i].spare = nil
            data.contacts[i].oldSpares = nil
            data.contacts[i].moreSpares = nil
            for d in data.contacts[i].devices.indices { stale[data.contacts[i].devices[d].sendID] = (i, d) }
        }
        let dropped = data.outbox.filter { stale[$0.sendID] != nil && $0.story == nil && !sendingIDs.contains($0.id) }
        let droppedIDs = Set(dropped.map(\.id))
        data.outbox.removeAll { droppedIDs.contains($0.id) }
        for item in dropped {
            guard let id = item.message, let (i, d) = stale[item.sendID], !data.contacts[i].isSelf,
                  let convo = directConversation(with: data.contacts[i].fingerprint, persona: data.contacts[i].persona),
                  let message = convo.messages.first(where: { $0.id == id && $0.isMine && !$0.isVideo }),
                  !data.contacts[i].devices[d].pending.contains(where: { $0.message == id }) else { continue }
            guard let wire = wireForResend(message, in: convo, for: data.contacts[i]) else { continue }
            data.contacts[i].devices[d].pending.append(PendingPayload(payload: .message(wire), message: id))
        }
        for i in data.contacts.indices where !data.contacts[i].awaitingAcceptance {
            for d in data.contacts[i].devices.indices {
                data.contacts[i].devices[d].session = nil
                data.contacts[i].devices[d].earlierAsks = nil
                data.contacts[i].devices[d].acceptedHello = nil
                data.contacts[i].devices[d].acceptedHelloAt = nil
                data.contacts[i].devices[d].sessionAskAt = nil
                data.contacts[i].devices[d].answeredAt = nil
                data.contacts[i].devices[d].spareTakenAt = nil
                data.contacts[i].devices[d].needsKeys = nil
                // A link still waiting to learn its device's id is an invite not answered yet: its own ask stands.
                guard !data.contacts[i].devices[d].id.isEmpty else { continue }
                data.contacts[i].devices[d].handshake = nil
                data.contacts[i].devices[d].awaitingHello = nil
                startHandshake(contact: i, device: d)
            }
        }
        save()
    }

    /// This build only talks to PULSHADE's own relay, so everyone it can reach collects their mail there. A contact,
    /// invite or waiting envelope that names any other address (an old one, another spelling, a relay from a build
    /// that had more) could never be sent as it is: it sat in the outbox forever and counted as waiting. They use the
    /// built-in relay instead, where those mailboxes really are.
    private func forgetUnusableRelays() {
        guard Invite.officialRelaysOnly else { return }
        func unusable(_ relay: String?) -> Bool { relay != nil && Invite.allowedRelay(relay) == nil }
        for i in data.contacts.indices where unusable(data.contacts[i].relay) { data.contacts[i].relay = nil }
        for i in data.invites.indices where unusable(data.invites[i].relay) { data.invites[i].relay = nil }
        for i in data.outbox.indices where unusable(data.outbox[i].relay) { data.outbox[i].relay = nil }
        if unusable(data.inviteRelay) { data.inviteRelay = nil }
    }

    /// When this build's relay is an onion service, a local relay address is that same relay reached the old way
    /// (a local or Wi-Fi address), which Tor can't reach: switch to the onion address and Tor. The mailboxes
    /// don't change, only the way there. Contacts or messages that named a local address by hand use the default.
    private func moveToOnionRelay() {
        let onion = AppData.defaultRelay
        guard let url = URL(string: onion), Tor.isOnion(url) else { return }
        func local(_ relay: String?) -> Bool {
            relay.flatMap { URL(string: $0)?.host() }.map { Invite.isLocal($0.lowercased()) } ?? false
        }
        if local(data.relay) {
            data.relay = onion
            if !data.security.tor { data.security.torSince = Date() }
            data.security.tor = true
        }
        if data.security.torSince == nil { data.security.torSince = Date() }
        for i in data.contacts.indices where local(data.contacts[i].relay) { data.contacts[i].relay = nil }
        for i in data.invites.indices where local(data.invites[i].relay) { data.invites[i].relay = nil }
        for i in data.outbox.indices where local(data.outbox[i].relay) { data.outbox[i].relay = nil }
        if local(data.inviteRelay) { data.inviteRelay = nil }
    }

    /// Hidden behind the passcode with everything still running underneath (see `SecuritySettings.keepReceivingLocked`).
    private(set) var covered = false
    /// Open and showing chats: unlocked, and not covered.
    var isOpen: Bool { phase == .unlocked && !covered }

    /// Whether an automatic lock may keep the keys loaded: unless "close everything" is chosen (`fullLock`), and not
    /// while burning. The same with or without a decoy or panic passcode, and in a decoy as in the real account: typing
    /// another passcode at a covered screen closes what's open and opens that one (`unlock`), so nothing about locking
    /// gives a decoy away.
    private var canCover: Bool {
        data.security.keepReceivingLocked && !burning && identity != nil
    }

    /// Hides everything but keeps receiving, so messages still arrive and delivery receipts still go out.
    private func cover() {
        dismissBanner()
        VoicePlayer.shared.stop()
        if call != nil { hangUp() }
        typing = [:]
        lastTypingSent = [:]
        presenceDue = [:]
        data.outbox.removeAll { $0.ephemeral == true }
        Notifier.shared.clearAll()
        openConversation = nil
        save()
        // Whatever the system wrote to the temporary folder for a share, a save or a pick while this was open.
        TempFiles.sweepForLock()
        withAnimation(.smooth(duration: 0.5)) { covered = true }
        #if os(iOS)
        // Locked while off the screen: covered whatever the app-switcher switch says (`PrivacyCurtain.lockedAway`).
        PrivacyCurtain.shared.lockedAway(theme: theme)
        #endif
    }

    private func uncover() {
        failedAttempts = 0
        lastActivity = Date()
        withAnimation(.smooth(duration: 0.5)) { covered = false }
        resync()
    }

    /// Locks. `keepingKeys` is for the automatic locks (idle, leaving the app, the iPhone locking): with the setting on
    /// they only cover. A lock you press yourself always closes everything.
    func lock(keepingKeys: Bool = false) {
        guard phase == .unlocked else { return }
        if covered { return }
        if keepingKeys, canCover { cover(); return }
        dismissBanner()
        leaveChatsBehind()
        connecting = false
        relayUnreachable = false
        relayFailures = 0
        if call != nil { hangUp() }
        syncTask?.cancel()
        tickTask?.cancel()
        readyTask?.cancel()
        typing = [:]
        lastTypingSent = [:]
        online = [:]
        presenceDue = [:]
        data.outbox.removeAll { $0.ephemeral == true }
        // Receipts still waiting their moment go into the outbox, saved with it: dropped here, a friend whose message was
        // read just before the lock never saw that it was. They leave the next time Pulshade is opened.
        for i in pendingReceipts.indices { pendingReceipts[i].due = .distantPast }
        sendDueReceipts()
        pendingReceipts = []
        duplicateReceipts = [:]
        laneResumeAt = [:]
        sendLanes.reset()
        Notifier.shared.clearAll()
        // Its mailbox keys must not stay in memory for whoever unlocks next. The relay keeps the registration, so a
        // locked Pulshade is still woken for new mail.
        pushTold = nil
        dropCollectedLane()
        save()
        // Everything is written before the keys leave memory, so locking can't lose the last messages or outbox.
        settleSaves()
        refreshDisguises()
        vault.rotate()
        forgetRoutes()
        slot = 0
        identity = nil
        data = AppData()
        // Who each story is still to go to is saved with it, and picked up again on unlocking.
        storyBacklog = [:]
        storyUploadTotal = [:]
        forgetSession()
        link = .offline
        openConversation = nil
        Platform.setBadge(0)
        // Whatever the system wrote to the temporary folder for a share, a save or a pick while this was open.
        TempFiles.sweepForLock()
        withAnimation(.smooth(duration: 0.5)) { phase = .locked }
        #if os(iOS)
        // Locked while off the screen: covered whatever the app-switcher switch says (`PrivacyCurtain.lockedAway`).
        PrivacyCurtain.shared.lockedAway(theme: theme)
        #endif
        tendStoryUpload()
    }

    /// Wipes this device. `leavingNoTrace` (Burn and Detach) also deletes the Keychain items, the folder, Tor's saved
    /// state and every setting Pulshade keeps outside the vault, bridges and the Tor switch included. Without it (a
    /// device signed out because its account moved to another) those stay, since the device still needs them to reach
    /// the relay.
    func destroyEverything(leavingNoTrace: Bool = false, keepingBurnOrder: Bool = false) {
        // A wipe the app is killed in the middle of is finished at the next launch (`finishCutShortWipe`).
        Self.markWipeDue(burnStore, keepingSettings: !leavingNoTrace)
        leaveChatsBehind()
        if call != nil { hangUp() }
        covered = false
        Notifier.shared.clearAll()
        // The notification helper's keys and contacts go with everything else.
        HelperStore.clear()
        helperKnown = false
        // This account's mailboxes stop waking the phone. Done first, while the account's keys are still known.
        let hadPush = pushTold != nil || data.security.pushWake
        if hadPush, case let keys = pushKeys().union(pushTold?.keys ?? []), !keys.isEmpty {
            let named = Array(keys)
            let token = pushTold?.token
            Task {
                for start in stride(from: 0, to: named.count, by: 256) {
                    try? await client(nil, lane: "push")?.unregisterPush(keys: Array(named[start..<min(start + 256, named.count)]), token: token)
                }
            }
        }
        if hadPush { withdrawPush() }
        eraseAllFilesOnRelayNow()
        syncTask?.cancel()
        tickTask?.cancel()
        // Nothing more goes to the relay from here. The backup already there is what a recovery code brings back.
        backupTask?.cancel()
        backupTask = nil
        discardSaves()
        vault.destroy(leavingNoTrace: leavingNoTrace)
        // A Burn keeps its order so the server side can still be finished; every other wipe leaves nothing behind.
        if !keepingBurnOrder {
            burnStore.delete()
            burnPending = false
        }
        failedAttempts = 0
        AnnouncementWatch.forget()
        // The few display settings kept outside the vault, so the lock screen can look right.
        for key in ["pulshade.theme", "pulshade.menuBar", "pulshade.blockCapture", "pulshade.blur", LockStyle.key, LockStyle.legacyKey] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        if leavingNoTrace {
            Tor.forget()
            // `vault.destroy` removed the Keychain keys of the files it found. One whose file had already gone (a key
            // left under a file's older name, or by a pass cut short) would still say an account was here: every file
            // key goes. The burn order's key and the notification helper's are kept elsewhere and aren't touched.
            // Only for the app's own vault, as at launch: the file keys of every vault share one place in the Keychain,
            // and a throwaway vault's Burn must not take the real account's.
            if Self.holdsEveryFileKey(vault) { FileKeys.forgetAll() }
            for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("pulshade.") {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        Platform.setBadge(0)
        forgetRoutes()
        identity = nil
        data = AppData()
        forgetSession()
        diskWiped = false
        // Whatever the account left in temporary files and caches. Waited for, before the mark goes: started in the
        // background after it, an app killed in between never finished it, and nothing at the next launch knew to.
        Vault.scrubLeftovers(waiting: true)
        // Last of all: until here, a wipe cut short is finished at the next launch.
        try? FileManager.default.removeItem(at: Self.wipeDueFile(burnStore))
        withAnimation(.smooth(duration: 0.6)) { phase = .welcome }
    }

    /// Whether a vault is the app's own, so that every file key in the Keychain is its to remove. A vault anywhere else
    /// (the sample account, a test's) shares the Keychain with it and must leave the rest alone.
    static func holdsEveryFileKey(_ vault: Vault) -> Bool {
        vault.directory.standardizedFileURL == Vault.standardDirectory.standardizedFileURL
    }

    /// Set while a device that is leaving (Detach, Burn) has already wiped its files and finishes its relay work from
    /// memory (`wipeDiskFirst`), until `destroyEverything` ends it. Nothing is written to the disk meanwhile: a save would
    /// make a new vault file. Envelopes don't wait on a save either (`stateIsOnDiskBeforeSending`): there is no state on
    /// the disk any more that could be rolled back and reused.
    @ObservationIgnored private(set) var diskWiped = false

    /// The first half of a wipe that still has relay work to do (telling contacts on Detach, a Burn's erase order): the
    /// vault, the media pool, the notification helper's Keychain items and every file key go now, before anything is
    /// sent, so a phone taken in the seconds the network takes holds nothing that opens. What the relay work needs (the
    /// keys, sessions and outbox) stays in memory only, and the rest of what's there (messages, stories, requests, images)
    /// is dropped from memory too. The wipe-due mark is set first, so a launch after the app dies here finishes the wipe;
    /// `destroyEverything` does the rest (memory, settings, Tor's state) once the relay work is done or has given up.
    func wipeDiskFirst(leavingNoTrace: Bool) {
        Self.markWipeDue(burnStore, keepingSettings: !leavingNoTrace)
        // Nothing more comes in (a fetch would write media to the disk again) and no backup goes out.
        syncTask?.cancel()
        tickTask?.cancel()
        backupTask?.cancel()
        backupTask = nil
        for task in clipUploads.values { task.cancel() }
        clipUploads = [:]
        discardSaves()
        diskWiped = true
        Notifier.shared.clearAll()
        HelperStore.clear()
        helperWritten = nil
        helperKnown = false
        vault.destroy(leavingNoTrace: leavingNoTrace)
        keepOnlyWhatLeavingNeeds()
    }

    /// Drops from memory what a leaving device's relay work doesn't need. The files of yours on the relay are noted first
    /// (`blobWipes`), so `destroyEverything` can still ask for them to be erased once their messages are gone.
    private func keepOnlyWhatLeavingNeeds() {
        var known = Set(data.blobWipes.map(\.id))
        func note(_ a: BlobWipe) { if known.insert(a.id).inserted { data.blobWipes.append(a) } }
        for convo in data.conversations {
            for m in convo.messages where m.isMine { if let a = m.attachment { note(BlobWipe(id: a.id, secret: a.secret, expires: a.expires)) } }
        }
        for story in data.stories where story.author == "me" {
            if let a = story.clipBlob { note(BlobWipe(id: a.id, secret: a.secret, expires: a.expires)) }
        }
        for i in data.conversations.indices {
            data.conversations[i].messages = []
            data.conversations[i].pins = nil
        }
        data.stories = []
        data.requests = []
        data.setAside = nil
        data.setAsideUnseen = nil
        openConversation = nil
        DecodedImages.forget()
        LinkPreviews.forgetLinked()
        StoryImages.forget()
        Self.mediaCache.removeAllObjects()
        Self.mediaMisses = [:]
        Self.forgetThumbnails()
    }

    /// What's held in memory only, for the account that was open: persona keys and the like. Whoever unlocks
    /// next, a decoy included, must not find them.
    private func forgetSession() {
        readyTask?.cancel()
        readyTask = nil
        for task in profileTasks.values { task.cancel() }
        profileTasks = [:]
        // The helper's copy of this account's envelope keys lives in the Keychain so the locked phone can use it;
        // the copy in this process must not outlive the unlock that wrote it.
        helperWritten = nil
        helperKnown = false
        recoveredSessions = [:]
        unreadable = [:]
        identityCache = [:]
        deviceKeyCache = [:]
        DecodedImages.forget()
        LinkPreviews.forgetLinked()
        StoryImages.forget()
        Self.mediaCache.removeAllObjects()
        Self.mediaMisses = [:]
        Self.forgetThumbnails()
        sendHolds = [:]
        refusals = [:]
        unsentMessages = []
        retriedAt = [:]
        keysAnsweredAt = [:]
        // Per-contact state derived from the account that was open, including text typed into requests.
        removedStories = [:]
        clipActivity = [:]
        clipAsks = [:]
        clipResent = [:]
        heldMailNoted = []
        receivedMediaBytes = 0
        mediaRequested = []
        pendingMediaNames = []
        trackedMedia = nil
        mediaReleaseOwed = false
        sentMediaMoved = false
        sentMediaRetryAt = .distantPast
        storageNotice = nil
        mediaLimitNoted = false
        // An upload for the account that was open must not carry on behind the lock for whoever opens next.
        for task in clipUploads.values { task.cancel() }
        clipUploads = [:]
        clipWaiting = [:]
        for task in groupUploads.values { task.cancel() }
        groupUploads = [:]
        groupUploadRetries = [:]
        groupUploadsChecked = .distantPast
        unsentWhileGoing = []
        deletedTheirs = []
        // A spare key still being fetched is looked for again at the next unlock (`resumeKeyFetch`). Left marked as under
        // way, that device was never asked for keys again until Pulshade was closed, and nothing could be sent to it.
        sparesFetching = []
        keptWhileFetching = [:]
        lastMend = [:]
        requestNotes = [:]
        mailboxBackoff = [:]
    }

    /// Detach: wipes this device at once, with no questions and no waiting on the network. Everything is overwritten
    /// and deleted (the vault, Keychain items, Tor's state, settings, caches and temporary files) and Pulshade
    /// starts over as if it had just been installed. Nothing is sent: other devices keep the account, and the relay
    /// is not told.
    func wipeNow() {
        destroyEverything(leavingNoTrace: true)
    }

    /// True while Detach is telling contacts to clear their chats, just before the wipe: the screen is covered.
    var detaching = false

    /// How long Detach waits to tell contacts before it wipes regardless.
    @ObservationIgnored var detachPatience: Duration = .seconds(4)

    /// Detach from the Burn tab. When this is the account's only device and the relay is in reach, everyone with a
    /// chat with you is first told to clear it (they keep you as a contact), so no conversation outlives your side
    /// of it; then the device is wiped as `wipeNow` does. It waits a few seconds at most: with no connection, or if
    /// the messages can't go in time, it wipes anyway, and the chats are cleared when the account is next recovered
    /// (see `restore`). With other devices on the account nothing is sent: they still have the chats.
    ///
    /// The phone's files go before anything is sent (`wipeDiskFirst`): the messages to contacts are sealed first, then the
    /// vault is destroyed, and they go from memory. A phone taken while they're on their way holds nothing that opens.
    func detachNow() async {
        guard !detaching else { return }
        guard identity != nil, phase == .unlocked, link == .online else { wipeNow(); return }
        // Marked before anything goes to the relay: if the app is killed in the few seconds it waits, the next launch
        // wipes this device before anything can open it. Without the mark there's no waiting at all.
        guard Self.markWipeDue(burnStore) else { wipeNow(); return }
        detaching = true
        clearChatsForContacts()
        wipeDiskFirst(leavingNoTrace: true)
        var done = false
        await withCheckedContinuation { (waiting: CheckedContinuation<Void, Never>) in
            func finish() { if !done { done = true; waiting.resume() } }
            Task { @MainActor in try? await self.sendEverything(); finish() }
            Task { @MainActor in try? await Task.sleep(for: self.detachPatience); finish() }
        }
        wipeNow()
        detaching = false
    }

    /// Takes everything of yours back from your contacts, except the contact itself: their one-to-one chat with you,
    /// every story you have up (by name, and as a sweep for any this device no longer remembers), and what you said in
    /// groups and channels. They keep you as a contact. Detach does this before it wipes, and recovering an account does
    /// it again in case the device was wiped before it could.
    /// When each friend last asked for the stories you have up again, so one can't make you send a video over and over.
    @ObservationIgnored private var storiesWantedAt: [String: Date] = [:]
    /// Contacts already told that held mail was discarded, so the note is said once per session.
    @ObservationIgnored private var heldMailNoted: Set<String> = []
    /// Received media in messages and stories, kept in memory only and rebuilt when the account is opened.
    @ObservationIgnored private(set) var receivedMediaBytes = 0
    /// Items the user asked for again, which may use the hard ceiling.
    @ObservationIgnored private var mediaRequested: Set<UUID> = []
    /// Files sealed for a message/story not yet appended; real, never fillers.
    @ObservationIgnored private var pendingMediaNames: Set<String> = []
    /// The media files the open account's data named at its last save (see `releaseDroppedMedia`), and whose account.
    @ObservationIgnored private var trackedMedia: (account: String, names: Set<String>)?
    /// A dropped media file couldn't be overwritten at the last save: tried again at the next beat (`saveIfChanged`).
    @ObservationIgnored private var mediaReleaseOwed = false
    /// None of your own media is left inside the vault, and until when a move that failed isn't tried again
    /// (`tendSentMedia`).
    @ObservationIgnored private var sentMediaMoved = false
    @ObservationIgnored private var sentMediaRetryAt = Date.distantPast
    /// Tests can lower the ceiling and turn eviction off; production uses the 512 MiB pool budget.
    @ObservationIgnored var mediaSoftLimitForTests: Int?
    @ObservationIgnored var mediaHardLimitForTests: Int?
    @ObservationIgnored var evictsForTests = true
    /// Set once per session when the cap made the app remove old media.
    @ObservationIgnored private(set) var storageNotice: String?
    @ObservationIgnored private var mediaLimitNoted = false

    private func clearChatsForContacts() {
        for c in data.contacts where !c.isSelf && !c.hidden && !c.awaitingAcceptance {
            enqueue(.chatDeleted(conversation: nil), to: c)
            enqueue(.storiesCleared, to: c)
        }
        for story in data.stories where story.author == "me" && story.isLive {
            dropUnsent(story: story.id)
            for c in audience(of: story) { enqueue(.storyRemoved(id: story.id), to: c) }
        }
        // What you wrote in groups and channels is theirs to keep only if you stay; you've gone.
        for convo in data.conversations where convo.kind == .group || convo.kind == .channel {
            let mine = convo.messages.filter(\.isMine).map(\.id)
            guard !mine.isEmpty else { continue }
            guard convo.shared != nil else { continue }
            for start in stride(from: 0, to: mine.count, by: 200) {
                postIfGroup(.unsend(ids: Array(mine[start..<min(start + 200, mine.count)])), in: convo.id)
            }
        }
    }

    /// Whoever opens Pulshade next starts on new Tor circuits and new connections, so the relay can't tie two
    /// accounts on this device together by the circuit their requests share.
    private func forgetRoutes() {
        Tor.newRoutes()
        RelayClient.closeAll(finishing: !cutOffOnLock)
    }

    /// The newest state waiting to be written, with the account it belongs to.
    @ObservationIgnored private var unsaved: (data: AppData, identity: Identity)?
    /// How many times a chat's or a group's keys have moved on to seal something since the app started, and how many of
    /// those the newest state handed to `save` has in it. Apart, something sealed isn't in any save yet, and must be before it
    /// leaves (`stateIsOnDiskBeforeSending`): a receipt or a typing signal is sealed with no save of its own.
    @ObservationIgnored var sealsMade = 0
    @ObservationIgnored private var sealsSaved = 0
    /// Bumped for every write that starts and whenever waiting writes are dropped, so a failed write can tell
    /// whether anything newer has been queued before it puts its own copy back.
    @ObservationIgnored private var saveGeneration = 0
    @ObservationIgnored private var saveTimer: Task<Void, Never>?
    /// Writes happen here, one at a time and in order, so the main thread never waits on encrypting the whole vault.
    private static let saveQueue = DispatchQueue(label: "pulshade.save", qos: .userInitiated)

    /// Saves are gathered for a moment and written off the main thread: sending a few messages in a row would
    /// otherwise encrypt and rewrite the whole vault several times each, and freeze the chat while it did.
    func save() {
        // A leaving device's files are already gone (`wipeDiskFirst`): nothing is written again.
        guard !diskWiped, let identity else { return }
        releaseDroppedMedia(account: identity.fingerprint)
        if let pending = unsaved, pending.identity.storageKey.bytes != identity.storageKey.bytes { flushSave() }
        unsaved = (data, identity)
        sealsSaved = sealsMade
        changesSaved = dataChanges
        if saveTimer == nil {
            saveTimer = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                self?.flushSave()
            }
        }
        updateBadge()
        scheduleBackup()
        AnnouncementWatch.mirror(.init(notifications: data.security.notifications, content: data.security.notificationContent,
                                       sound: data.security.notificationSound,
                                       muted: conversation(Conversation.announcementsID)?.muted ?? false))
    }

    /// Whether anything changed since the newest state handed to `save`, or that state didn't reach the disk whole (or
    /// left the key of the file before it behind). Every write to `data` counts, whoever made it, so what changes without a save of its own (housekeeping, most of what sending
    /// notes) is still written at the end of the next `flush`, and an account nothing happens in isn't written at all.
    var hasUnsavedChanges: Bool {
        dataChanges != changesSaved || sealsMade != sealsSaved || saveHealth.lastWriteFailed || saveHealth.oldKeyLeft
    }

    /// Saves only what changed: this runs at every beat of the upkeep, and a save encrypts and writes the whole account.
    private func saveIfChanged() {
        // Media still to be wiped is tried again here; one that goes changes `data`, which saves.
        if mediaReleaseOwed, !diskWiped, let identity { releaseDroppedMedia(account: identity.fingerprint) }
        if hasUnsavedChanges { save() } else { scheduleBackup() }
    }

    /// Whether the last write of the vault failed, set by the save queue itself so a reader on the main actor sees the
    /// outcome of every write that has finished, not only the ones whose follow-up has had its turn. While it's set,
    /// nothing sealed under the ratchet leaves the device (see `flush`).
    private final class SaveHealth: @unchecked Sendable {
        private let lock = NSLock()
        private var failed = false
        private var writing = 0
        var lastWriteFailed: Bool { lock.withLock { failed } }
        /// The last write landed, but the key of the file it replaced couldn't be dropped yet: that file, with whatever was
        /// deleted since, could still be opened from a copy. The next save drops it.
        private var oldKeyKept = false
        var oldKeyLeft: Bool { lock.withLock { oldKeyKept } }
        func record(failed value: Bool, oldKeyLeft left: Bool = false) { lock.withLock { failed = value; oldKeyKept = left } }
        /// Writes handed to the save queue and not finished yet.
        var writesInFlight: Int { lock.withLock { writing } }
        /// How many writes have been handed over, and how many have finished, since the app started. They run one at a
        /// time and in order, so "finished" reaching an earlier "handed over" means every one of those has landed.
        private var begun = 0
        private var ended = 0
        var writesBegun: Int { lock.withLock { begun } }
        var writesEnded: Int { lock.withLock { ended } }
        func started() { lock.withLock { writing += 1; begun += 1 } }
        func finished() { lock.withLock { writing -= 1; ended += 1 } }
    }
    @ObservationIgnored private let saveHealth = SaveHealth()

    /// Tests: writes handed to the save queue that haven't finished.
    var saveWritesInFlight: Int { saveHealth.writesInFlight }

    /// Tests: writes handed to the save queue so far, and how many of them have finished.
    var saveWritesBegun: Int { saveHealth.writesBegun }
    var saveWritesEnded: Int { saveHealth.writesEnded }

    /// Tests: how long each write on the save queue is held before it starts, to catch a send that doesn't wait for it.
    @ObservationIgnored var saveDelayForTesting: TimeInterval = 0

    /// Tests: whether a write has failed and nothing since has landed.
    var lastSaveFailed: Bool { saveHealth.lastWriteFailed }

    /// Tests: make the next writes fail or succeed.
    @ObservationIgnored var failSavesForTesting = false
    /// Tests: the next writes land without the old file's key going.
    @ObservationIgnored var keepOldKeyForTesting = false

    /// Starts writing whatever is waiting, in the background.
    private func flushSave() {
        saveTimer?.cancel()
        saveTimer = nil
        guard !diskWiped else { unsaved = nil; return }
        guard let (data, identity) = unsaved else { return }
        unsaved = nil
        saveGeneration += 1
        let generation = saveGeneration
        let vault = vault
        let health = saveHealth
        let failing = failSavesForTesting, keeping = keepOldKeyForTesting
        let delay = saveDelayForTesting
        health.started()
        Self.saveQueue.async { [weak self] in
            defer { health.finished() }
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            do {
                if failing { throw VaultError.corrupt }
                let dropped = try vault.save(data, with: identity)
                health.record(failed: false, oldKeyLeft: !dropped || keeping)
            } catch {
                health.record(failed: true)
                // A failed write keeps the waiting copy so a later save retries it, rather than losing every
                // change since the last successful write — unless something newer is already queued, or the
                // vault was wiped in the meantime.
                Task { @MainActor in
                    // Only while this account is still the open one. After a lock (or a wipe) the identity has
                    // left memory on purpose, and putting it back here would keep every key and message alive.
                    guard let self, self.phase == .unlocked, self.identity?.fingerprint == identity.fingerprint,
                          self.unsaved == nil, self.saveGeneration == generation else { return }
                    self.unsaved = (data, identity)
                }
            }
        }
    }

    /// Writes whatever is waiting and returns once it's on disk: before locking, quitting, going to the background,
    /// and before anything else touches the vault's files.
    func settleSaves() {
        flushSave()
        Self.saveQueue.sync {}
    }

    /// The same, for a caller that can wait without holding the main actor: the encrypting stays on the save queue
    /// and this returns once the write that was waiting has landed. Used before acknowledging mail, so receiving
    /// stays durable without stalling the interface.
    func settleSavesAsync() async {
        flushSave()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Self.saveQueue.async { continuation.resume() }
        }
    }

    /// Drops a waiting write and lets any under way finish, so nothing lands after the vault's files are wiped.
    private func discardSaves() {
        saveHealth.record(failed: false)
        saveTimer?.cancel()
        saveTimer = nil
        unsaved = nil
        changesSaved = -1
        saveGeneration += 1
        Self.saveQueue.sync {}
    }

    private func updateBadge() {
        Platform.setBadge(unreadTotal)
    }

    var unreadTotal: Int {
        data.conversations.filter { !$0.muted }.reduce(0) { $0 + $1.unread }
    }

    /// Unread messages in the chats the list shows: the active persona's, the burners' and the announcements. The
    /// Chats tab counts only these, so its red mark can always be cleared by opening what is in front of you; other
    /// personas' unread shows on the account picture instead.
    var unreadInView: Int {
        data.conversations
            .filter { !$0.muted && ($0.persona == activePersona || isBurner($0.persona) || $0.isAnnouncements) }
            .reduce(0) { $0 + $1.unread }
    }

    /// Brings Pulshade forward on a chat. If it's locked, the chat opens right after unlocking.
    func open(_ id: Conversation.ID) {
        if phase == .unlocked { requestedConversation = id } else { openAfterUnlock = id }
    }

    /// Whether Pulshade is the front app. False when there's no app at all, as in tests.
    private var appActive: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Platform.isActive
    }

    private func notify(_ message: Message, at i: Int) {
        let convo = data.conversations[i]
        // Being @-mentioned gets through a muted chat: that's someone asking for you in particular.
        guard data.security.notifications, !convo.muted || message.mentionsMe else { return }
        if appActive && openConversation == convo.id { return }
        // From someone not in your contacts: said plainly, without their words.
        if convo.isRequest == true {
            Notifier.shared.post(("PULSHADE", "New message request"), conversation: convo.id, sound: data.security.notificationSound, hidden: data.security.notificationContent == .hidden)
            return
        }
        #if os(iOS)
        // Behind the screen with push set up for this account, Apple's banner is the notification: Pulshade's own
        // beside it would be a second one, and one that could name the sender. (Mail for another persona isn't
        // pushed, so that still gets Pulshade's own.)
        // Apple's banner can come minutes late, or not at all, while this phone already has the message: then
        // Pulshade puts the same words up itself (`standInIfNoBanner`).
        if !appActive, convo.persona == nil, pushTold != nil { standInIfNoBanner(); return }
        #endif
        let content = Notifier.content(for: message, in: convo, sender: displayName(message.sender),
                                       style: data.security.notificationContent)
        #if os(iOS)
        // On the phone, a message that lands while Pulshade is open gets Pulshade's own banner at the top of the
        // screen, not a system one (which would be a second banner after the wake-up one from the lock screen).
        if appActive {
            // On the chats tab the list already shows the new message, so no banner.
            if onChatsTab { return }
            // The banner only shows while Pulshade is open, so once it's unlocked it says who wrote and what,
            // whatever the lock-screen setting is. Locked, it follows that setting.
            let style: NotificationContent = isOpen ? .full : data.security.notificationContent
            let content = Notifier.content(for: message, in: convo, sender: displayName(message.sender), style: style)
            let named = style != .hidden
            showBanner(InAppBanner(conversation: convo.id, title: content.title, body: content.body,
                                   avatar: named ? (convo.kind == .direct ? contact(message.sender, in: convo.persona)?.avatar : convo.avatar) : nil,
                                   seed: convo.kind == .direct ? message.sender : convo.id.uuidString, showsAvatar: named))
            return
        }
        #endif
        Notifier.shared.post(content, conversation: convo.id, sound: data.security.notificationSound, tone: data.security.messageTone, hidden: data.security.notificationContent == .hidden)
    }

    /// How long Apple's banner is given to show before Pulshade puts up its own: the relay holds a wake-up for up to
    /// 12 seconds before it leaves (`SHARED_WAIT`), and Apple needs a moment after that.
    static let standInAfter: TimeInterval = 15
    /// Whether Pulshade's own banner is due: the message has been here for `standInAfter`, Pulshade still isn't in
    /// front, and none of Apple's banners came in that time.
    nonisolated static func standInDue(waited: TimeInterval, inFront: Bool, appleBannerCame: Bool) -> Bool {
        waited >= standInAfter && !inFront && !appleBannerCame
    }
    /// When a message last came in behind the screen with no banner of Pulshade's own, and whether the wait for Apple's
    /// is already running. Memory only.
    @ObservationIgnored private var bannerOwedSince: Date?
    /// When Pulshade last put up its own banner in place of Apple's. Memory only.
    @ObservationIgnored private var stoodInAt: Date?

    #if os(iOS)
    private func standInIfNoBanner() {
        guard bannerOwedSince == nil else { return }
        let since = Date()
        bannerOwedSince = since
        let sound = data.security.notificationSound, tone = data.security.messageTone
        Task { [weak self] in
            // iOS would otherwise stop the app before the wait is over.
            let time = BackgroundTime(named: "banner")
            defer { time.end() }
            try? await Task.sleep(for: .seconds(Self.standInAfter))
            guard let self else { return }
            self.bannerOwedSince = nil
            // A little before, for clocks and for a banner that landed just ahead of the message.
            let came = await Notifier.shared.wakeBannerArrived(since: since.addingTimeInterval(-20))
            guard self.phase == .unlocked, self.data.security.notifications,
                  Self.standInDue(waited: Date().timeIntervalSince(since), inFront: self.appActive, appleBannerCame: came) else { return }
            Notifier.shared.postStandIn(sound: sound, tone: tone)
            self.stoodInAt = Date()
        }
    }
    #endif

    /// The banner showing at the top of the screen, if any. See `InAppBanner`.
    var inAppBanner: InAppBanner?
    /// Whether the phone's tab bar is on Chats, where a banner isn't needed.
    @ObservationIgnored var onChatsTab = true
    @ObservationIgnored private var bannerTask: Task<Void, Never>?

    /// Shows a banner for a few seconds; a newer one takes its place.
    func showBanner(_ banner: InAppBanner) {
        bannerTask?.cancel()
        inAppBanner = banner
        Haptics.tick()
        bannerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4.5))
            guard !Task.isCancelled else { return }
            self?.inAppBanner = nil
        }
    }

    func dismissBanner() {
        bannerTask?.cancel()
        inAppBanner = nil
    }

    // MARK: Contacts & invites

    /// A fresh one-time invite for the active persona. Channel invites belong to the channel's persona
    /// and are reused, so the link you share stays the same.
    func makeInviteCode(channel: UUID? = nil, persona: UUID?? = nil) -> String {
        let owner = channel.flatMap { conversation($0) }.map(\.persona) ?? persona ?? activePersona
        guard let me = me(owner) else { return "" }
        let receiveKey: Data
        if let channel, let existing = data.invites.first(where: { $0.channel == channel }) {
            receiveKey = existing.receiveKey
        } else {
            receiveKey = Mailbox.make().receiveKey
            data.invites.append(OpenInvite(receiveKey: receiveKey, channel: channel, persona: owner, relay: Invite.allowedRelay(data.inviteRelay)))
            save()
        }
        let relay = data.invites.first { $0.receiveKey == receiveKey }?.relay
        // A channel's code is asked for each time its screen is drawn. Its signature comes out different every time it's
        // made, so the same code is handed back while the app is open: a screen (and its short link) keyed on the text
        // would otherwise see a new code at every redraw.
        if channel != nil, let kept = channelCodes[receiveKey] { return kept }
        let code = (try? Invite(kind: channel == nil ? .contact : .channel, identity: me,
                                sendID: Mailbox.sendID(for: receiveKey), relay: relay,
                                channel: channel.flatMap { conversation($0) }.map(\.wireID)).code) ?? ""
        if channel != nil, !code.isEmpty { channelCodes[receiveKey] = code }
        return code
    }

    /// Accepts someone's invite: opens a mailbox for them and says hello.
    @discardableResult
    func addContact(code: String, nickname: String, persona: UUID?? = nil) -> Contact? {
        let owner = persona ?? activePersona
        guard identity != nil, let invite = Invite(code: code), !myFingerprints.contains(invite.fingerprint) else { return nil }
        let known = contact(invite.fingerprint, in: owner)
        if let known, !known.hidden, invite.kind == .contact { return known }
        // Keys already pinned for this signing key must be the ones the invite commits to: they come from the same seed.
        if let pinned = known?.pq, pinned.commitment != invite.pqHash { return nil }
        // A friend's channel code used again within a few days sends nothing more: their phone already has the hello, and
        // each one keeps an ask on every one of their devices (see below), which would push out real ones.
        // Only the same code: another of their channels' codes is followed as usual.
        let followKey = Self.followKey(invite.fingerprint, owner)
        let followedLately = known.map { !$0.hidden } == true && invite.kind == .channel
            && data.followsAsked[followKey]?.contains { $0.tag == invite.codeTag && Date().timeIntervalSince($0.at) < 3 * 86_400 } == true
        if invite.kind == .channel { noteFollowAsked(invite.fingerprint, persona: owner, tag: invite.codeTag, channel: invite.channel) }
        if followedLately, let known { save(); return known }
        // Another of their channels before they've answered the first: the hello would have to go classical again, and
        // their app turns that away once it has read the first. It goes once their keys are known (`sendFollowsLater`).
        if let known, known.hidden, known.pq == nil, invite.kind == .channel, !known.devices.isEmpty, known.receiveKey != nil,
           let i = contactIndex(known.fingerprint, owner) {
            let held = (data.contacts[i].followLater ?? []).filter { $0 != invite.code }
            data.contacts[i].followLater = Array((held + [invite.code]).suffix(4))
            save()
            return data.contacts[i]
        }
        // A friend's own channel, or another channel of someone whose code you already followed: they stay exactly as they
        // are (devices, sessions, mailboxes, nickname). The hello goes to the channel's code mailbox and names the mailbox
        // they already write to, so their phone only lets this account into the channel and changes nothing else. Starting
        // over instead would leave the first channel's invite sealed to keys and a mailbox given up here.
        if let known, invite.kind == .channel, !known.hidden || (!known.devices.isEmpty && known.receiveKey != nil) {
            guard let i = contactIndex(known.fingerprint, owner), !known.devices.isEmpty, let receiveKey = known.receiveKey,
                  let (pending, request) = signedHandshake(persona: owner, to: invite.signingKey, context: .hello),
                  let meCard = card(sendID: Mailbox.sendID(for: receiveKey), persona: owner) else { return nil }
            // Their app from before this answers such a hello with new keys for the chat, from whichever of their devices
            // read the code: the ask is kept on each, so that answer completes here instead of leaving the two sides on
            // different keys. A newer app doesn't answer, and the ask is let go with the other old ones.
            for d in data.contacts[i].devices.indices { keepEarlierAsk(pending, contact: i, device: d) }
            seal(.hello(meCard, request), contact: i, device: 0, toSendID: invite.sendID, toRelay: .some(invite.relay))
            save()
            return known
        }

        let mailbox = Mailbox.make()
        var contact = known ?? Contact(fingerprint: invite.fingerprint, signingKey: invite.signingKey,
                                       agreementKey: invite.agreementKey, sendID: invite.sendID)
        contact.persona = owner
        contact.pqCommit = invite.pqHash
        contact.relay = invite.relay
        // Someone whose code you used yourself is never let go as a stranger who said hello on yours.
        contact.viaCode = nil
        contact.nickname = nickname
        contact.receiveKey = mailbox.receiveKey
        // Following a channel doesn't make its owner one of your contacts.
        contact.hidden = invite.kind == .channel ? (known?.hidden ?? true) : false
        if !contact.hidden { Self.takeBack(&contact) }
        guard let (handshake, request) = signedHandshake(persona: owner, to: invite.signingKey, context: .hello) else { return nil }
        // The invite names one of their devices' mailboxes; its id arrives with their answer.
        var link = DeviceLink(sendID: invite.sendID)
        link.handshake = handshake
        contact.devices = [link]
        guard let meCard = card(sendID: mailbox.sendID, persona: owner) else { return nil }
        upsert(contact)
        seal(.hello(meCard, request), to: contact.fingerprint, persona: owner)
        shareStories(with: contact)
        save()
        return contact
    }

    /// `persona`: whose record of them it is. Two of your personas can know the same person, each under a name of its own.
    func rename(_ fingerprint: String, to nickname: String, persona: UUID?) {
        guard let i = contactIndex(fingerprint, persona) else { return }
        data.contacts[i].nickname = nickname
        refreshDirectTitle(fingerprint)
        save()
    }

    /// For showing someone: their record under the active persona if there is one, otherwise any.
    func contact(_ fingerprint: String) -> Contact? {
        contact(fingerprint, in: activePersona) ?? data.contacts.first { $0.fingerprint == fingerprint }
    }

    /// For talking to someone: the record that belongs to one particular persona of yours.
    func contact(_ fingerprint: String, in persona: UUID?) -> Contact? {
        contactIndex(fingerprint, persona).map { data.contacts[$0] }
    }

    func contactIndex(_ fingerprint: String, _ persona: UUID?) -> Int? {
        data.contacts.firstIndex { $0.fingerprint == fingerprint && $0.persona == persona }
    }

    var visibleContacts: [Contact] {
        data.contacts.filter { !$0.hidden && !$0.awaitingAcceptance && $0.persona == activePersona }
    }

    /// Someone the active persona knows by `profile`'s handle who isn't the account listing it now: the name
    /// changed hands, and a lookup shouldn't pass the new owner off as them.
    func earlierOwner(of profile: DirectoryProfile) -> Contact? {
        data.contacts.first { $0.persona == activePersona && !$0.isSelf && $0.handle == profile.handle && $0.signingKey != profile.signingKey }
    }

    private func contacts(of persona: UUID?) -> [Contact] {
        data.contacts.filter { !$0.hidden && $0.persona == persona }
    }

    func displayName(_ fingerprint: String) -> String {
        if fingerprint == Announcement.handle { return "PULSHADE" }
        return fingerprint == "me" ? activeProfile.displayName : contact(fingerprint)?.displayName ?? "Unknown"
    }

    func upsert(_ contact: Contact) {
        if let i = contactIndex(contact.fingerprint, contact.persona) {
            data.contacts[i] = contact
        } else {
            withAnimation(.snappy) { data.contacts.append(contact) }
        }
    }

    private func card(sendID: Data, persona: UUID?) -> PeerCard? {
        // A persona whose stored seed is damaged has no keys; don't force-unwrap and crash the app.
        guard let keys = me(persona) else { return nil }
        let profile = profile(for: persona)
        return PeerCard(name: profile.name, avatar: profile.avatar, color: profile.color,
                        signingKey: keys.card.signing, agreementKey: keys.card.agreement, sendID: sendID, device: deviceID(for: persona),
                        pq: keys.pqCard)
    }

    /// The notes of a profile that one contact is sent: the ones for everyone and the ones chosen for them, checked
    /// again, none if there are none. With no contact (the public listing), only the notes for everyone.
    static func sharedNotes(_ profile: Profile, for fingerprint: String? = nil) -> [ProfileNote]? {
        ProfileNote.notes(profile.notes, sentTo: fingerprint)
    }

    /// The note a note card in a chat stands for: one of your own profiles' notes when you sent it, otherwise the copy
    /// that came with the sender's profile. The chat can belong to any persona, not only the one open now, so every
    /// record of the sender is looked at (the open persona's first), and every one of your profiles for your own.
    func note(for card: NoteCard, sentBy sender: String, mine: Bool) -> ProfileNote? {
        if mine {
            let profiles = [activeProfile, data.profile] + data.personas.map(\.profile)
            return profiles.lazy.compactMap { $0.notes?.first { $0.id == card.id } }.first
        }
        let records = [contact(sender, in: activePersona)].compactMap { $0 } + data.contacts.filter { $0.fingerprint == sender }
        return records.lazy.compactMap { $0.notes?.first { $0.id == card.id } }.first
    }

    /// The links and wallets of a profile that are worth sending: checked again, none if there are none.
    static func sharedLinks(_ profile: Profile) -> [ProfileLink]? {
        let links = ProfileLink.cleaned(profile.links)
        return links.isEmpty ? nil : links
    }


    /// Whether this contact gets only your name and picture: someone who isn't in your contacts and whose chat (if any)
    /// you haven't taken in, such as a message request or someone you only share a group with.
    func profileWithheld(contact i: Int) -> Bool {
        let c = data.contacts[i]
        guard c.hidden, c.viaCode == nil, !c.isSelf else { return false }
        guard let chat = directConversation(with: c.fingerprint, persona: c.persona) else { return true }
        return chat.isRequest == true
    }

    private func profilePayload(_ persona: UUID?, for contact: String, nameOnly: Bool = false) -> Payload {
        let profile = profile(for: persona)
        // For someone who isn't a contact yet: who this is, and nothing else.
        if nameOnly {
            return .profile(name: profile.name, avatar: profile.avatar, color: profile.color, banner: nil, bio: nil, handle: nil,
                            links: nil, notes: nil, showcase: nil, stamp: nextProfileStamp())
        }
        return .profile(name: profile.name, avatar: profile.avatar, color: profile.color, banner: profile.banner,
                        bio: profile.bio.flatMap { $0.isEmpty ? nil : $0 }, handle: profile.handle,
                        links: Self.sharedLinks(profile), notes: Self.sharedNotes(profile, for: contact),
                        showcase: sharedShowcase(persona), stamp: nextProfileStamp(),
                        handles: profile.handle == nil || profile.shownExtras.isEmpty ? nil : profile.shownExtras)
    }

    /// The last profile stamp this device used. Kept in memory: after a restart the clock is ahead of it anyway.
    @ObservationIgnored private var lastProfileStamp: UInt64 = 0

    /// Now in milliseconds, but always above the last stamp, so profiles sent one after another are ordered even if the
    /// clock steps back.
    func nextProfileStamp(now: Date = Date()) -> UInt64 {
        let ms = UInt64(max(0, now.timeIntervalSince1970 * 1000))
        lastProfileStamp = max(ms, lastProfileStamp + 1)
        return lastProfileStamp
    }

    /// Someone's signature colour: what they chose, or one picked from their fingerprint.
    func signature(_ fingerprint: String) -> Color {
        let chosen = fingerprint == "me" ? activeProfile.color : contact(fingerprint)?.color
        let seed = fingerprint == "me" ? self.fingerprint : fingerprint
        return Signature.color(chosen, seed: seed)
    }

    func setVerified(_ fingerprint: String, _ verified: Bool, persona: UUID?) {
        guard let i = contactIndex(fingerprint, persona) else { return }
        withAnimation(.snappy) { data.contacts[i].verified = verified }
        save()
    }

    private func refreshDirectTitle(_ fingerprint: String) {
        for i in data.conversations.indices where data.conversations[i].kind == .direct
            && data.conversations[i].members == [fingerprint] {
            data.conversations[i].title = contact(fingerprint, in: data.conversations[i].persona)?.displayName ?? displayName(fingerprint)
        }
    }

    // MARK: Conversations

    func startConversation(kind: ConversationKind, title: String, members: [String], avatar: Data? = nil,
                           persona: UUID?? = nil) -> Conversation {
        let owner = persona ?? activePersona
        if kind == .direct, let member = members.first, let existing = directConversation(with: member, persona: owner) {
            return existing
        }
        let name = kind == .direct ? (contact(members.first ?? "", in: owner)?.displayName ?? displayName(members.first ?? "")) : title
        // Groups and channels always share one mailbox (a channel keeps its followers out of its settings, see GroupRoster).
        // Whoever's app can't take part is refused before this is called (see `membersNeedingUpdate`), never put in an older format.
        if kind == .group || kind == .channel,
           let shared = startGroup(title: name, members: members, avatar: avatar, persona: owner, kind: kind) {
            return shared
        }
        // No account to make a group with: nothing is made, and what comes back isn't kept anywhere.
        var convo = Conversation(kind: kind, title: name, avatar: avatar, members: kind == .group || kind == .channel ? [] : members)
        convo.persona = owner
        guard kind == .direct || kind == .broadcast else { return convo }
        withAnimation(.snappy) { data.conversations.insert(convo, at: 0) }
        save()
        return convo
    }

    private func directConversation(with fingerprint: String, persona: UUID?) -> Conversation? {
        data.conversations.first { $0.kind == .direct && $0.members == [fingerprint] && $0.persona == persona }
    }

    @discardableResult
    func send(_ text: String, image: Data? = nil, voice: VoiceNote? = nil, replyTo: Message? = nil,
              quote: ReplyRef? = nil, preview: LinkPreview? = nil, note: NoteCard? = nil,
              mentioning picks: [(fingerprint: String, name: String)] = [], forwarded: Bool = false,
              poll: PollCard? = nil, in id: Conversation.ID) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || image != nil || voice != nil || note != nil, let i = index(of: id) else { return false }
        // A forwarded voice note comes with its sound: where the first copy is kept is that copy's alone, and never sent.
        var voice = voice
        voice?.audioFile = nil
        let convo = data.conversations[i]
        guard canPost(in: convo) else { return false }

        let now = Date()
        // Replying to a photo carries a small copy of it, so the quote shows what was answered.
        let reply = replyTo.map { ReplyRef(id: $0.id, author: $0.sender, snippet: Self.snippet(of: $0), picture: Self.quotePicture(imageData(for: $0))) } ?? quote
        // Replying to a message request takes it into your chats.
        takeRequest(at: i)
        var message = Message(sender: "me", text: trimmed, image: image, voice: voice, date: now,
                              expiresAt: convo.disappearAfter.map { now.addingTimeInterval($0) }, reply: reply,
                              preview: preview)
        message.note = note
        message.noForward = noForwardFlag(for: convo)
        message.forwarded = forwarded ? true : nil
        // A poll's words are its question and options (`PollCard.fallbackText`); the card itself rides beside them.
        message.poll = poll.map { Poll(card: $0) }
        // Only people of this group that are your contacts can be mentioned.
        let allowed = Set(mentionable(in: convo).map(\.fingerprint))
        message.mentions = Mention.locate(picks.filter { allowed.contains($0.fingerprint) }, in: trimmed)
        message = keptInPool(message)
        withAnimation(.chatMove) { data.conversations[i].messages.append(message) }

        var wire = WireMessage(id: message.id, conversation: sharedID(convo), kind: convo.kind == .broadcast ? .direct : convo.kind,
                               text: trimmed, image: image, voice: voice, date: RelayClock.relay(now), expiresIn: convo.disappearAfter,
                               reply: reply.map { ReplyRef(id: $0.id, author: $0.author == "me" ? (myFingerprint(in: convo) ?? "") : $0.author,
                                                           snippet: $0.snippet, picture: $0.picture) },
                               preview: preview, note: note,
                               mentions: message.mentions.isEmpty ? nil : message.mentions)
        wire.noForward = message.noForward
        wire.forwarded = message.forwarded
        wire.poll = poll
        // A big photo or voice note in a group that shares one mailbox goes to the relay once, not into the mailbox,
        // where the relay would hold it in memory for as long as the group's mail lives.
        if convo.shared != nil, relayClipsEnabled, let light = lightened(wire) {
            postLightened(light, full: wire, in: id, message: message.id)
            lastTypingSent[id] = nil
            save()
            return true
        }
        if postIfGroup(.message(wire), in: id, message: message.id) {
            lastTypingSent[id] = nil
            save()
            return true
        }
        let recipients = audience(convo)
        // A big photo or voice note goes to the relay once for everyone whose app takes it that way; the others get it
        // inside the message, as before.
        let light = lightened(wire)
        for member in recipients {
            if let light, readsMediaBlobs(member) {
                enqueue(.message(light.wire), to: member, message: message.id)
                deliverClip(light.bytes, id: message.id, to: member, known: nil, kind: light.kind)
            } else {
                enqueue(.message(wire), to: member, message: message.id)
            }
        }
        if recipients.isEmpty { setStatus(.sent, for: [message.id]) }
        lastTypingSent[id] = nil
        save()
        return true
    }

    // MARK: Forwarding

    /// What goes on a message of yours about forwarding: nil unless you've said no in Privacy & Security.
    /// Whether what you send in `convo` asks others' apps not to offer Copy and Forward: a channel by its own switch
    /// (`Conversation.protectPosts`), anything else by your account's "Allow forwarding".
    func noForwardFlag(for convo: Conversation) -> Bool? {
        if convo.kind == .channel { return convo.protectPosts == true ? true : nil }
        return data.security.allowForwarding ? nil : true
    }

    /// Whether a message can be forwarded from its chat. Not one its sender asked to keep where it is, not in a chat
    /// with a timer (a copy would outlive it), and not what only means something from its sender (a note of their
    /// profile) or a file kept on the relay that its sender can erase.
    func canForward(_ message: Message, in convo: Conversation) -> Bool {
        guard !message.isSystem, convo.disappearAfter == nil, !message.hasTimer,
              message.note == nil else { return false }
        if !message.isMine, message.noForward == true { return false }
        if message.isVideo { return hasVideo(for: message) }
        guard message.awaiting == nil, message.attachment == nil || message.attachment?.kind == .photo
                || message.attachment?.kind == .voice else { return false }
        return !message.text.isEmpty || imageData(for: message) != nil || message.voice != nil
    }

    /// Whether Copy is offered on a message: not on someone's who asked that their messages aren't forwarded.
    func canCopy(_ message: Message) -> Bool {
        message.isMine || message.noForward != true
    }

    /// Chats a message from `source` can be forwarded to: this persona's, where you can write. Never another persona's,
    /// which would tie the two together.
    func forwardTargets(from source: Conversation.ID) -> [Conversation] {
        guard let from = conversation(source) else { return [] }
        return data.conversations.filter {
            $0.persona == from.persona && !$0.isAnnouncements && canPost(in: $0)
        }
    }

    /// Sends a copy of a message to another chat, as yours, marked only as forwarded: who wrote it first and where it
    /// came from go nowhere. Quotes and mentions stay behind.
    func forward(_ message: Message, from source: Conversation.ID, to target: Conversation.ID) {
        guard let from = conversation(source), canForward(message, in: from),
              forwardTargets(from: source).contains(where: { $0.id == target }) else { return }
        if message.isVideo, let clip = videoData(for: message), !clip.isEmpty {
            sendVideo(clip, poster: imageData(for: message), seconds: message.clipSeconds ?? 0, caption: message.text, forwarded: true, in: target)
        } else {
            var voice = message.voice
            if let audio = voiceAudio(for: message), voice?.audio.isEmpty != false { voice?.audio = audio }
            send(message.text, image: imageData(for: message), voice: voice, preview: message.preview, forwarded: true, in: target)
        }
    }

    // MARK: Video clips kept on the relay

    /// Whether every device of a contact reads files kept on the relay.
    private func readsAttachments(_ contact: Contact) -> Bool {
        relayClipsEnabled && !contact.devices.isEmpty && contact.devices.allSatisfy { $0.readsAttachments == true }
    }

    /// Whether every device of a contact takes photos, voice notes and photo stories as a pointer to a copy on the relay.
    private func readsMediaBlobs(_ contact: Contact) -> Bool {
        relayClipsEnabled && !contact.devices.isEmpty && contact.devices.allSatisfy { $0.readsMediaBlobs == true }
    }

    /// A photo or voice note bigger than this goes to the relay once, for people whose app takes it that way, instead of
    /// riding inside each copy of the message. Anything smaller costs less in the message than a trip to the relay.
    static let mediaInline = 48_000
    /// The biggest photo or voice note taken from the relay or in pieces.
    static let maxMediaBytes = 8_000_000
    /// The retained received-media budget. Older media is removed from whoever holds the most when it is reached.
    static let mediaPoolLimit = 512 * 1024 * 1024
    static let receivedMediaSoftLimit = mediaPoolLimit
    static let receivedMediaHardLimit = mediaPoolLimit

    /// What one item in the sealed pool takes on disk: its padded, sealed size (at least 64 KiB), not its own length,
    /// so the budget bounds the pool's real disk use however small the items a contact sends.
    static func poolBytes(_ ref: MediaFileRef?) -> Int {
        ref.map { MediaPool.sealedSize(ofPlain: $0.size) } ?? 0
    }

    /// The bytes in a received message that count against the media limit.
    static func mediaBytes(_ message: Message) -> Int {
        (message.image?.count ?? 0) + poolBytes(message.imageFile)
            + (message.video?.count ?? 0) + poolBytes(message.videoFile)
            + (message.voice?.audio.count ?? 0) + poolBytes(message.voice?.audioFile)
            + (message.preview?.image?.count ?? 0) + (message.reply?.picture?.count ?? 0)
    }

    static func mediaBytes(_ style: StoryStyle) -> Int {
        switch style {
        case .text: 0
        case let .image(data, _), let .video(data, _): data.count
        }
    }

    static func mediaBytes(_ story: Story) -> Int {
        mediaBytes(story.style) + poolBytes(story.mediaFile)
    }

    /// A story's style with its media removed but its words and palette kept.
    static func withoutMedia(_ style: StoryStyle) -> StoryStyle {
        switch style {
        case .text: style
        case let .image(_, caption): .image(Data(), caption: caption)
        case let .video(_, caption): .video(Data(), caption: caption)
        }
    }
    /// The most bytes one story's clip (or a chat video's pieces) may hold while it is still arriving.
    static func storyClipFits(_ parts: [Int: Data]) -> Bool {
        parts.values.reduce(0) { $0 + $1.count } <= maxMediaBytes
    }
    /// A story may say only so much: its words and caption are short, whatever a payload claims.
    static func cleanedStoryStyle(_ style: StoryStyle) -> StoryStyle {
        switch style {
        case let .text(text, palette): .text(StoryText.clipped(text), palette: palette)
        case let .image(data, caption): .image(data, caption: StoryText.clipped(caption))
        case let .video(data, caption): .video(data, caption: StoryText.clipped(caption))
        }
    }
    /// The most stories one sender's account may have live here at once, for one persona.
    static let maxStoriesPerAuthor = 100

    /// What goes to people whose app takes a message's photo or voice note on its own: the message with a tiny preview
    /// of the photo, or the voice note without its sound, and the bytes that follow. Nil when nothing in it is worth it.
    func lightened(_ wire: WireMessage) -> (wire: WireMessage, bytes: Data, kind: Attachment.Kind)? {
        guard wire.clip == nil, wire.attachment == nil, wire.mediaFollows == nil else { return nil }
        var light = wire
        if let image = wire.image, wire.voice == nil, image.count > Self.mediaInline, image.count <= Self.maxMediaBytes {
            light.image = Self.thumbnail(image, side: 48)
            light.mediaFollows = .photo
            return (light, image, .photo)
        }
        if let voice = wire.voice, wire.image == nil, voice.audio.count > Self.mediaInline, voice.audio.count <= Self.maxMediaBytes {
            light.voice = VoiceNote(audio: Data(), duration: voice.duration, levels: voice.levels)
            light.mediaFollows = .voice
            return (light, voice.audio, .voice)
        }
        return nil
    }

    /// Whether clips go to the relay and people get a pointer. Only tests switch it off, to follow the piece-by-piece
    /// way that apps from before files still use.
    @ObservationIgnored var relayClipsEnabled = true

    /// Shared groups whose outbox is being posted right now.
    @ObservationIgnored var groupFlushing: Set<UUID> = []
    /// Group mailboxes (by send id) that said they were full, and until when nothing more is sent to them. Memory only.
    @ObservationIgnored var groupBoxFull: [Data: Date] = [:]
    /// How long a group mailbox that said it was full is left before it is tried again.
    static var fullMailboxPause: TimeInterval = 900
    /// Group settings bigger than this go through the blob store (`SettingsRef.inlineLimit`; tests make it smaller).
    @ObservationIgnored var settingsInlineLimit = SettingsRef.inlineLimit
    /// Settings uploads and fetches running now: uploads, invites and admissions by blob id, mailbox fetches by
    /// conversation (one at a time per group). Memory only.
    @ObservationIgnored var settingsUploading: Set<String> = []
    @ObservationIgnored var settingsFetching: Set<UUID> = []
    @ObservationIgnored var inviteFetching: Set<String> = []
    @ObservationIgnored var admissionFetching: Set<String> = []
    /// Settings copies already fetched (or tried) per group, by blob id and by poster and version. Memory only.
    @ObservationIgnored var settingsFetchSeen: [UUID: Set<String>] = [:]
    /// `flushPartingPosts` is running.
    @ObservationIgnored var partingFlushing = false
    @ObservationIgnored var backupDeleting = false
    @ObservationIgnored var nameAuditing = false
    /// The first check comes some minutes after unlocking, then about once a day.
    @ObservationIgnored var nextNameAudit = Date().addingTimeInterval(.random(in: 120...900))
    /// Names that answered under a different key than before, since Pulshade was opened.
    private(set) var changedNames: Set<String> = []
    /// Names whose answer the relay's record didn't back, since Pulshade was opened.
    private(set) var unbackedNames: Set<String> = []
    /// Names that changed owner in the last few days, by the record, with the day.
    private(set) var recentNames: [String: Date] = [:]
    /// Usernames this device has asked the relay to let go of since Pulshade was opened: their leaving the record is its own doing.
    @ObservationIgnored var lettingGo: Set<String> = []
    /// When each identity next fetches the head it tells its friends, by persona id. Memory only.
    @ObservationIgnored var nextNameReport: [String: Date] = [:]
    @ObservationIgnored var nameReporting = false
    /// The head last told to each friend, so it isn't sent over and over.
    @ObservationIgnored var headTold: [String: UInt64] = [:]
    @ObservationIgnored var backupDeleteTried = Date.distantPast
    /// When each group mailbox was last read to the end in this run, by group and epoch: a post that hasn't come back is
    /// only posted again once its mailbox has been read since it was sent.
    @ObservationIgnored var groupFetchedAt: [String: Date] = [:]
    /// When an admin's device last turned a group's earlier messages back on (`GroupSettings.history`). Memory only.
    @ObservationIgnored var historyRestoreTried: [UUID: Date] = [:]
    /// Answers with missed settings given in the last hour, by group and the member answered (`answerSettingsWanted`):
    /// each member has a budget of their own, so one asking over and over can't use up anyone else's.
    @ObservationIgnored var settingsAnswered: [String: [Date]] = [:]
    static let settingsAnswersPerHour = 3
    /// About how many bytes of settings one answer carries.
    static let settingsAnswerBytes = 256 * 1024
    /// Answers to asks for missed settings this device waits to give, because another device's turn to answer came first
    /// (`settingsAnswerTurn`), by group. Given once the wait is over if nobody answered meanwhile. Memory only.
    @ObservationIgnored var settingsAnswersDue: [UUID: [SettingsAnswerDue]] = [:]
    /// Answers with missed settings read in each group's mailboxes, by group: the version they start after, and when.
    /// An ask that one of them already answers isn't answered again. Memory only.
    @ObservationIgnored var settingsChainsSeen: [UUID: [(since: Int, at: Date)]] = [:]
    /// How long each device after the first in line waits before answering an ask for missed settings itself.
    @ObservationIgnored var settingsAnswerStepIn: TimeInterval = 90
    /// Versions of a group's settings read in its mailbox that couldn't be taken yet because versions before them were
    /// missed, by group: tried again once the missing ones come (`adoptChain`), as if they had arrived then. Memory only.
    @ObservationIgnored var settingsAhead: [UUID: [GroupSettings]] = [:]
    /// Versions this device signed in each group before it had read the group to the end since it came back
    /// (`rejoinBranch`). Memory only.
    @ObservationIgnored var signedUnread: [UUID: Set<Int>] = [:]
    /// Settings posts given up whose settings this device may still hold, by group (`rollBackIfGivenUp`). Memory only.
    @ObservationIgnored var settingsGivenUp: [UUID: SettingsRef] = [:]
    /// The version of each group this device last signed again as its owner (`resignIfOwner`). Memory only.
    @ObservationIgnored var resignTried: [UUID: Int] = [:]
#if DEBUG
    /// Tests: versions of the settings this device never gets from the mailbox, as if they never arrived.
    @ObservationIgnored var missesSettingsForTests: Set<Int> = []
    /// Tests: group mail fetched is passed over unread, as if the relay had let go of it before this device came.
    @ObservationIgnored var ignoresGroupMailForTests = false
    /// Tests: every settings upload is given up at once, as if the relay never took it.
    @ObservationIgnored var failsSettingsUploadsForTests = false
#endif
    /// When a member's catch-up request was last answered, and the answers given in the last hour per group.
    @ObservationIgnored var catchUpAnswered: [String: Date] = [:]
    @ObservationIgnored var catchUpWindow: [UUID: [Date]] = [:]
    /// What this device posted again for each group in the last day, so nobody can use up the relay's room for a mailbox.
    @ObservationIgnored var catchUpSent: [UUID: [(at: Date, bytes: Int)]] = [:]
    static let catchUpAnswersPerHour = 6
    static let catchUpMaxPosts = 100
    /// At most this much is posted again for one request, and this much for one group in a day, by one device.
    static let catchUpBytesPerAnswer = 128 * 1024
    static let catchUpBytesPerDay = 512 * 1024
    /// When a removal that didn't stick was last tried again, by group.
    @ObservationIgnored var lastGroupRetry: [UUID: Date] = [:]
    @ObservationIgnored var groupRetries: [UUID: Int] = [:]
    /// When join and answer mailboxes were last read, whether a read is under way, and asks being sent.
    @ObservationIgnored var lastJoinPoll = Date.distantPast
    @ObservationIgnored var joinPolling: Set<String> = []
    @ObservationIgnored var joinSending: Set<UUID> = []
    /// Join requests already opened, by the hash of the sealed request, with when they were sealed, so a waiting one isn't
    /// opened again at every look.
    @ObservationIgnored var joinOpened: [String: (request: JoinRequest, at: Date)] = [:]
    /// When a request through someone else's link was first seen, for stepping in if their phone is away.
    @ObservationIgnored var joinFirstSeen: [String: Date] = [:]
    /// Held boxes (`JoinHeldBox`) this device has posted to since it started (a first post to one carries a proof of work).
    @ObservationIgnored var joinBoxesStarted: Set<Data> = []
    /// As the owner: links without a second secret (`LinkSecrets.pq`) that this device tried to give one since it
    /// started and couldn't post (a hash of the links and their keys).
    @ObservationIgnored var secondSecretsFailed: Set<Data> = []
    /// When each requester was last answered, and when admins were last told of a waiting request, by group.
    @ObservationIgnored var joinAnswered: [String: Date] = [:]
    @ObservationIgnored var joinNotified: [UUID: Date] = [:]
    /// When each link let someone in on its own lately, for its hourly limit.
    @ObservationIgnored var joinAdmits: [UUID: [Date]] = [:]
    /// As an admin: when a missed key was last sent again to each member (by member key, hex).
    @ObservationIgnored var keyResent: [String: Date] = [:]
    /// When this device last tried to move each group to keys made with the current group secret.
    @ObservationIgnored var groupRenewTried: [UUID: Date] = [:]
    /// When a follower of a channel was last sent the current key because they asked (by channel and key), so a flood of asks is answered once.
    @ObservationIgnored var channelKeyAnswered: [String: Date] = [:]
    /// When each follower's ask for a staff device's chain was last answered (by channel, follower and chain), a minute apart.
    @ObservationIgnored var followerChainAnswered: [String: Date] = [:]
    /// Groups with posts just held for want of a chain: asked for together, in one direct post, once a fetch is read.
    @ObservationIgnored var chainAsksDue: Set<UUID> = []
    /// When the envelope being handled was sent (as its sender signed it), for the few payloads that mustn't act on a stale copy.
    @ObservationIgnored var handlingSentAt: Date?
    /// When each channel let someone in through its code lately, for its hourly limit.
    @ObservationIgnored var channelAdmits: [UUID: [Date]] = [:]
    /// People from groups this device has asked to be friends this session, so the button says so.
    var friendAsked: Set<String> = []

    /// Gets a clip to one contact: as a pointer to the one sealed copy on the relay if their app reads those, otherwise in
    /// pieces as before. The clip is uploaded once, however many people are waiting for it. `known` is the copy already
    /// there, if any.
    /// How long a photo, video or file in a one-to-one chat stays on the relay for a phone that hasn't fetched it: as long
    /// as the message naming it can wait (30 days), so the message doesn't arrive to a file that is already gone. Group
    /// files keep the group's own week.
    static let chatFileLife: TimeInterval = 30 * 86_400
    /// How long a phone waits before fetching a photo or clip whose pointer just arrived (one opened by hand isn't held).
    static let blobFetchDelay: ClosedRange<Double> = 2...20

    func deliverClip(_ clip: Data, id: UUID, to contact: Contact, known: Attachment?, lifetime: TimeInterval = AppModel.chatFileLife,
                             only wanted: [Int]? = nil, kind: Attachment.Kind = .video) {
        guard kind == .video ? readsAttachments(contact) : readsMediaBlobs(contact) else {
            sendClip(clip, id: id, to: contact, only: wanted)
            return
        }
        if let known, known.expires > RelayClock.now { enqueue(.clipBlob(id: id, clip: known), to: contact); return }
        clipWaiting[id, default: []].append(contact)
        guard clipUploads[id] == nil else { return }
        guard let relay = blobClient(),
              let prepared = try? BlobTransfer.prepare(data: clip, kind: kind, lifetime: min(max(lifetime, 3600) + 3600, Self.chatFileLife)) else {
            clipUploaded(id, clip: clip, nil)
            return
        }
        clipUploads[id] = Task { [weak self] in
            defer { RelayClient.retire(lane: relay.lane) }
            var done: Attachment?
            do {
                try await BlobTransfer.upload(prepared, to: relay) { _ in }
                done = prepared.attachment
            } catch {}
            await MainActor.run { self?.clipUploaded(id, clip: clip, done) }
        }
    }

    /// The upload finished (or failed): whoever was waiting gets a pointer, or, if it failed, the clip in pieces.
    private func clipUploaded(_ id: UUID, clip: Data, _ a: Attachment?) {
        clipUploads[id] = nil
        let waiting = clipWaiting.removeValue(forKey: id) ?? []
        // Unsent, deleted or run out while it went up: nobody gets it, and what reached the relay is erased.
        let stillWanted = data.stories.contains { $0.id == id && $0.author == "me" }
            || data.conversations.contains { $0.messages.contains { $0.id == id && $0.isMine } }
        guard stillWanted else {
            if let a, !data.blobWipes.contains(where: { $0.id == a.id }) {
                data.blobWipes.append(BlobWipe(id: a.id, secret: a.secret, expires: a.expires))
                save()
                runBlobWipes()
            }
            return
        }
        guard let a else {
            for contact in waiting { sendClip(clip, id: id, to: contact) }
            // The fallback pieces are copies of the story too, so they keep it uploading.
            trackUpload(of: id)
            return
        }
        // Kept with the story or message, so it can be erased when that goes.
        if let s = data.stories.firstIndex(where: { $0.id == id && $0.author == "me" }) {
            // A story's clip stays until its timer runs out: everyone is sent the same pointer.
            data.stories[s].clipBlob = a
            for contact in waiting { enqueue(.clipBlob(id: id, clip: a), to: contact) }
            save()
            // The clip is on the relay now: let the progress catch up, and let more people be queued for.
            trackUpload(of: id)
            drainStoryBacklog()
            return
        }
        for c in data.conversations.indices {
            // In a group that shares one mailbox the message keeps the group's own copy, which everyone else reads: one
            // sent again to one person (a newcomer's earlier posts, say) neither replaces it nor erases it.
            if data.conversations[c].shared != nil { continue }
            if let m = data.conversations[c].messages.lastIndex(where: { $0.id == id && $0.isMine }) {
                // An earlier upload of this video (sent again because someone asked) is erased now, so no copy is left
                // that a later delete wouldn't know about.
                if let old = data.conversations[c].messages[m].attachment, old.id != a.id,
                   !data.blobWipes.contains(where: { $0.id == old.id }) {
                    data.blobWipes.append(BlobWipe(id: old.id, secret: old.secret, expires: old.expires))
                    runBlobWipes()
                }
                data.conversations[c].messages[m].attachment = a
            }
        }
        save()
        // A chat video is erased from the relay once everyone it went to has it: each person gets a pointer with their own token.
        Task { [weak self] in
            guard let self else { return }
            let tokens = await self.registerReaders(for: waiting, of: a)
            await MainActor.run {
                for contact in waiting {
                    var pointer = a
                    pointer.token = tokens?[Self.personKey(contact)]
                    self.enqueue(.clipBlob(id: id, clip: pointer), to: contact)
                }
            }
        }
    }

    private static func personKey(_ contact: Contact) -> String { "\(contact.fingerprint)|\(contact.persona?.uuidString ?? "")" }

    /// Makes one token for each person a file goes to and tells the relay who is to collect it, so it can erase the file
    /// when they all have. Nil if the relay couldn't be told: the file then goes without tokens and stays until it is
    /// deleted or expires. The list has a fixed shape (`BlobReaders`), so the relay can't count the people or their
    /// devices: entries nobody reads, and uses nobody's device will spend, are spent by this phone later (`BlobSpend`).
    private func registerReaders(for contacts: [Contact], of a: Attachment) async -> [String: Data]? {
        var tokens: [String: Data] = [:]
        var devices: [(token: Data, count: Int)] = []
        for contact in contacts where tokens[Self.personKey(contact)] == nil {
            let token = Data.random(32)
            tokens[Self.personKey(contact)] = token
            devices.append((token, max(1, contact.devices.count)))
        }
        let plan = Self.readerPlan(devices, size: a.storedSize)
        guard !devices.isEmpty, plan.records.count <= 1024, let relay = blobClient() else { return nil }
        defer { RelayClient.retire(lane: relay.lane) }
        do { try await relay.blobReaders(a.id, secret: a.secret, readers: plan.records) } catch { return nil }
        let now = Date()
        for spend in plan.spends {
            data.blobSpends.append(BlobSpend(id: a.id, token: spend.token, uses: spend.uses,
                                             due: now.addingTimeInterval(trafficShaping ? .random(in: Self.blobSpendDelay) : 0),
                                             expires: a.expires))
        }
        if !plan.spends.isEmpty { save() }
        return tokens
    }

    /// When this phone spends the uses of a file's reader list that nobody else will: at a random moment between ten
    /// minutes and six hours after sending, each on a connection of its own.
    static let blobSpendDelay: ClosedRange<Double> = 600...21_600

    /// The reader list for people with these tokens and numbers of devices (`BlobReaders`), in random order, and the uses
    /// this phone has to spend itself: all of each made-up entry's, and those of each real one beyond its devices.
    static func readerPlan(_ readers: [(token: Data, count: Int)], size: Int)
        -> (records: [(hash: Data, uses: Int)], spends: [(token: Data, uses: Int)]) {
        let shape = BlobReaders.shape(devices: readers.map(\.count), size: size)
        var records: [(hash: Data, uses: Int)] = []
        var spends: [(token: Data, uses: Int)] = []
        for reader in readers {
            records.append((Data(SHA256.hash(data: reader.token)), shape.uses))
            let extra = shape.uses - min(reader.count, shape.uses)
            if extra > 0 { spends.append((reader.token, extra)) }
        }
        for _ in readers.count..<max(readers.count, shape.count) {
            let token = Data.random(32)
            records.append((Data(SHA256.hash(data: token)), shape.uses))
            spends.append((token, shape.uses))
        }
        return (records.shuffled(), spends)
    }

    // MARK: Mailboxes that move

    /// How long this device reads a contact on one mailbox before it moves to a fresh one.
    static let mailboxLife: TimeInterval = 7 * 86_400
    /// How long a mailbox moved from is still read once every device of theirs writes to the new one: as long as the relay
    /// keeps mail (`TTL`, 30 days), for what they sent there before they heard.
    static let formerMailboxLife: TimeInterval = 30 * 86_400

    /// Every mailbox this device reads a contact on: the one it reads now, and those it moved from that may still get mail.
    static func mailboxes(of c: Contact) -> [Data] {
        (c.receiveKey.map { [$0] } ?? []) + (c.formerMailboxes ?? []).map(\.key).filter { $0 != c.receiveKey }
    }

    /// Moves each friend's mailbox once a week (MD-001): a fresh one, which this device tells each of their devices about
    /// inside its session (`Payload.mailbox`). The old one is still read until every device of theirs has written to the new
    /// one, and then for as long as mail can wait. A friend whose app doesn't move (a build before 22) keeps writing to the
    /// old one, which is then read for as long as they do, and this device doesn't move again until they have: so nothing
    /// sent to an old mailbox is ever missed. Each friend's week starts at its own random moment, so moves don't line up.
    ///
    /// The relay is asked first (`RelayClient.moveMailbox`): the fresh mailbox takes over the old one's standing there, so a
    /// friend's mail to it waits the full month like any mail, not the two days the relay gives a mailbox nobody has collected
    /// from. Only once it has said yes does this device move and tell them; until then (an older relay, say) it stays put.
    /// Returns the moves started, for whoever wants to wait for them (the tests).
    @discardableResult
    func tendMailboxes(now: Date = Date()) -> [Task<Void, Never>] {
        var changed = false
        var started: [Task<Void, Never>] = []
        for i in data.contacts.indices {
            let c = data.contacts[i]
            if let formers = c.formerMailboxes, formers.contains(where: { ($0.until ?? .distantFuture) < now }) {
                let left = formers.filter { ($0.until ?? .distantFuture) >= now }
                data.contacts[i].formerMailboxes = left.isEmpty ? nil : left
                changed = true
            }
            guard c.receiveKey != nil, !c.isSelf, !c.hidden, !c.awaitingAcceptance, c.departing == nil, !c.devices.isEmpty,
                  c.devices.allSatisfy({ !$0.id.isEmpty && $0.session?.canSend == true }) else { continue }
            guard let since = c.mailboxSince else {
                data.contacts[i].mailboxSince = now.addingTimeInterval(-(trafficShaping ? .random(in: 0..<Self.mailboxLife) : 0))
                changed = true
                continue
            }
            guard now.timeIntervalSince(since) >= Self.mailboxLife,
                  (data.contacts[i].formerMailboxes ?? []).allSatisfy({ $0.until != nil }) else { continue }
            if let move = startMailboxMove(contact: i, now: now) { started.append(move) }
        }
        if changed { save() }
        return started
    }

    /// Moves being asked of the relay, by contact, so housekeeping doesn't start a second one. Memory only.
    @ObservationIgnored private var mailboxMoving: Set<String> = []
    /// When a move the relay didn't make may be asked for again, by contact. Memory only.
    @ObservationIgnored private var mailboxMoveRetry: [String: Date] = [:]
    /// How long after a move the relay didn't make (unreachable, an older relay, too many at once) it is asked again.
    static let mailboxMoveRetryAfter: TimeInterval = 6 * 3600

    /// Asks the relay to move contact `i`'s mailbox to a fresh one, on the lane the old one is read on (so the relay learns
    /// nothing it doesn't see already: both are read there from now on), and moves once it has.
    private func startMailboxMove(contact i: Int, now: Date) -> Task<Void, Never>? {
        let c = data.contacts[i]
        let key = sessionKeyPrefix(c)
        guard let old = c.receiveKey, !mailboxMoving.contains(key), (mailboxMoveRetry[key] ?? .distantPast) <= now else { return nil }
        let fresh = Mailbox.make().receiveKey
        let lane = currentLanes().first { $0.value.contains(old) }?.key
        guard let relay = client(lane?.relay, lane: lane?.name ?? "main") else { return nil }
        mailboxMoving.insert(key)
        let (fingerprint, persona) = (c.fingerprint, c.persona)
        return Task { [weak self] in
            let moved = await relay.moveMailbox(from: old, to: fresh)
            guard let self else { return }
            self.mailboxMoving.remove(key)
            guard let j = self.contactIndex(fingerprint, persona), self.data.contacts[j].receiveKey == old else { return }
            guard moved else {
                self.mailboxMoveRetry[key] = Date().addingTimeInterval(Self.mailboxMoveRetryAfter)
                return
            }
            self.mailboxMoveRetry[key] = nil
            self.moveMailbox(contact: j, to: fresh, now: now)
            self.save()
        }
    }

    private func sessionKeyPrefix(_ c: Contact) -> String { "\(c.persona?.uuidString ?? "main")|\(c.fingerprint)" }

    /// Moves this device to `fresh` (which the relay has already given the old one's standing) for contact `i`, and tells
    /// each of their devices.
    private func moveMailbox(contact i: Int, to fresh: Data, now: Date = Date()) {
        guard let old = data.contacts[i].receiveKey else { return }
        data.contacts[i].formerMailboxes = (data.contacts[i].formerMailboxes ?? []) + [FormerMailbox(key: old, until: nil)]
        data.contacts[i].receiveKey = fresh
        data.contacts[i].mailboxSince = now
        data.contacts[i].movedHeard = []
        enqueue(.mailbox(sendID: Mailbox.sendID(for: fresh)), to: data.contacts[i])
    }

    /// A message from device `d` of contact `i` came on `mailbox`. On the one read now, after a move: once every device of
    /// theirs has written there, the mailboxes before it are kept only as long as mail can wait.
    private func noteMailboxHeard(_ mailbox: Data, contact i: Int, device d: Int) {
        let c = data.contacts[i]
        guard mailbox == c.receiveKey, let formers = c.formerMailboxes, formers.contains(where: { $0.until == nil }) else { return }
        let id = c.devices[d].id
        var heard = c.movedHeard ?? []
        if !id.isEmpty, !heard.contains(id) { heard.append(id) }
        data.contacts[i].movedHeard = heard
        guard awaitedOnNewMailbox(contact: i).isEmpty else { return }
        settleMailboxMove(contact: i)
    }

    /// How long after a move a device of theirs not yet heard on the new mailbox is told about it again, and again after
    /// as long each time: the first `Payload.mailbox` can be lost (sealed to a session they had already replaced, say).
    static let mailboxRetell: TimeInterval = 3 * 86_400

    /// The ids of contact `i`'s devices still to be heard from on the mailbox read now before the ones before it are let
    /// go of. Not a device left out of sending (`isDormant`: silent a month while another of theirs talks): it was never
    /// told of the move, and waiting for it would stop this friend's mailbox from ever moving again. If it comes back
    /// within 30 days of that it still finds the old mailbox read; later than that, what it sends there is lost, as is
    /// anything it was sent while it was left out.
    func awaitedOnNewMailbox(contact i: Int) -> [Data] {
        let heard = data.contacts[i].movedHeard ?? []
        let counted = data.contacts[i].devices.indices.filter { !data.contacts[i].devices[$0].id.isEmpty && !isDormant(contact: i, device: $0) }
        // Nobody left to count (no device with an id) is not "everyone heard": the mailboxes before are kept.
        guard !counted.isEmpty else { return [Data()] }
        return counted.map { data.contacts[i].devices[$0].id }.filter { !heard.contains($0) }
    }

    /// Every device that counts has written to the mailbox read now: those before it are read only as long as mail can wait.
    private func settleMailboxMove(contact i: Int, now: Date = Date()) {
        let until = now.addingTimeInterval(Self.formerMailboxLife)
        data.contacts[i].formerMailboxes = data.contacts[i].formerMailboxes?.map { FormerMailbox(key: $0.key, until: $0.until ?? until) }
    }

    /// Keeps a move from being stuck (`tendMailboxes` moves no further while a mailbox before still waits for every device
    /// of theirs): one waiting only on devices that have gone dormant since is settled, and a device not heard on the new
    /// mailbox `mailboxRetell` after the move is told it again. Part of the upkeep, next to `tendMailboxes`.
    func tendMailboxMoves(now: Date = Date()) {
        var changed = false
        for i in data.contacts.indices {
            guard let formers = data.contacts[i].formerMailboxes, formers.contains(where: { $0.until == nil }),
                  let key = data.contacts[i].receiveKey else { continue }
            let awaited = awaitedOnNewMailbox(contact: i)
            if awaited.isEmpty {
                settleMailboxMove(contact: i, now: now)
                changed = true
                continue
            }
            let last = ([data.contacts[i].mailboxSince] + formers.filter { $0.until == nil }.map(\.retold)).compactMap { $0 }.max()
            guard let last, now.timeIntervalSince(last) >= Self.mailboxRetell else { continue }
            let retell = Payload.mailbox(sendID: Mailbox.sendID(for: key))
            for d in data.contacts[i].devices.indices where awaited.contains(data.contacts[i].devices[d].id) {
                // Only the newest word of a move is any use: one still waiting to go is replaced, not doubled.
                data.contacts[i].devices[d].pending.removeAll { if case .mailbox = $0.payload { return true } else { return false } }
                data.contacts[i].devices[d].pending.append(PendingPayload(payload: retell))
            }
            data.contacts[i].formerMailboxes = formers.map {
                var former = $0
                if former.until == nil { former.retold = now }
                return former
            }
            sendPending(contact: i)
            changed = true
        }
        if changed { save() }
    }

    /// Spends what's due of `blobSpends`, each token on a connection of its own, its uses a few seconds apart. One whose
    /// file has expired is dropped: the relay has forgotten it anyway.
    private func tendBlobSpends() {
        let now = Date()
        if data.blobSpends.contains(where: { $0.expires < now }) { data.blobSpends.removeAll { $0.expires < now } }
        let due = data.blobSpends.filter { $0.due <= now && !blobSpending.contains($0.token) }
        for spend in due {
            guard let relay = blobClient() else { return }
            blobSpending.insert(spend.token)
            let shaping = trafficShaping
            Task { [weak self] in
                defer { RelayClient.retire(lane: relay.lane) }
                var spent = 0
                for _ in 0..<spend.uses {
                    guard (try? await relay.blobDone(spend.id, token: spend.token)) != nil else { break }
                    spent += 1
                    if shaping { try? await Task.sleep(for: .seconds(Double.random(in: 1...6))) }
                }
                guard let self else { return }
                self.blobSpending.remove(spend.token)
                guard let i = self.data.blobSpends.firstIndex(where: { $0.token == spend.token && $0.id == spend.id }) else { return }
                if spent >= self.data.blobSpends[i].uses {
                    self.data.blobSpends.remove(at: i)
                } else {
                    // Tried again later for what's left.
                    self.data.blobSpends[i].uses -= spent
                    self.data.blobSpends[i].due = Date().addingTimeInterval(shaping ? .random(in: 300...1800) : 0)
                }
                self.save()
            }
        }
    }
    /// Tokens being spent right now. Memory only.
    @ObservationIgnored private var blobSpending: Set<Data> = []

    /// A connection for one file transfer (or one erase, or one token), used for nothing else (`Lanes.once`): the relay
    /// can't link two files, or a file and a persona's mail, by the circuit they came on. Let go of when done
    /// (`RelayClient.retire(lane:)`).
    func blobClient() -> RelayClient? { client(nil, lane: Lanes.once("blob")) }

    /// Tells the relay this phone has the whole file, so it can be erased once everyone has it. Tried a few times.
    private func spendToken(of a: Attachment) {
        guard let token = a.token, let relay = blobClient() else { return }
        Task.detached {
            defer { RelayClient.retire(lane: relay.lane) }
            for delay in [0.0, 5, 30, 120] {
                try? await Task.sleep(for: .seconds(delay))
                if (try? await relay.blobDone(a.id, token: token)) != nil { return }
            }
        }
    }

    /// A pointer to a clip arrived: fetch it from the relay into memory and put it where its pieces would have gone.
    private func receiveClipBlob(_ id: UUID, _ a: Attachment, from sender: Contact, persona: UUID?) {
        let fp = sender.fingerprint
        let key = ClipKey(id, persona)
        let fetching = "\(fp)|\(key.stored)"
        guard removedStories["\(fp)|\(id)"] == nil, !clipFetching.contains(fetching) else { return }
        if data.stories.contains(where: { $0.id == id && $0.author == fp && $0.persona == persona && $0.isReady }) { return }
        if let at = mediaMessage(id, persona: .some(persona), author: fp), data.conversations[at.convo].persona == persona,
           !Self.isPending(data.conversations[at.convo].messages[at.message]) { return }
        guard clipFetchingBy[fp, default: 0] < Self.maxClipsPerSender, let relay = blobClient() else { return }
        clipFetching.insert(fetching)
        clipFetchingBy[fp, default: 0] += 1
        clipActivity[key] = Date()
        // Not the moment the pointer arrives: a download straight after a fetch would pair this phone's mailbox with the
        // file, and with whoever uploaded it, on the relay.
        let wait = trafficShaping ? Double.random(in: Self.blobFetchDelay) : 0
        Task { [weak self] in
            defer { RelayClient.retire(lane: relay.lane) }
            try? await Task.sleep(for: .seconds(wait))
            let clip = try? await BlobTransfer.download(a, from: relay) { _ in }
            await MainActor.run {
                guard let self else { return }
                self.clipFetching.remove(fetching)
                self.clipFetchingBy[fp] = self.clipFetchingBy[fp].flatMap { $0 > 1 ? $0 - 1 : nil }
                if let clip, self.finishClip(id, clip, author: fp, persona: persona) { self.spendToken(of: a) }
            }
        }
    }

    /// Puts a clip that came from the relay where its message or story is waiting for it.
    @discardableResult
    private func finishClip(_ id: UUID, _ clip: Data, author: String, persona: UUID?) -> Bool {
        let key = ClipKey(id, persona)
        if let at = mediaMessage(id, persona: .some(persona), author: author) {
            let message = data.conversations[at.convo].messages[at.message]
            let theirs = message.sender == author
            let mine = message.isMine && contact(author, in: persona)?.isSelf == true
            // An earlier post handed to this newcomer: the admin who let them in fills in its media, but only with what its
            // author's signed pointer names (`historyMedia`).
            guard historyMedia(at, clip, from: author) ?? (theirs || mine), data.conversations[at.convo].persona == persona,
                  fillMessage(at, with: clip) else { return false }
            data.clipParts[key.stored] = nil
            clipActivity[key] = nil
            clipAsks[key] = nil
            save()
            return true
        }
        guard let i = data.stories.firstIndex(where: { $0.id == id && $0.author == author && $0.persona == persona }),
              fillStory(i, with: clip) else { return false }
        data.clipParts[key.stored] = nil
        clipActivity[key] = nil
        clipAsks[key] = nil
        acknowledgeStory(id, author: author, persona: persona)
        save()
        return true
    }

    /// Tells the relay to erase the clips of these stories of yours.
    private func eraseClips(of stories: [Story]) {
        for story in stories where story.author == "me" {
            guard let a = story.clipBlob, !data.blobWipes.contains(where: { $0.id == a.id }) else { continue }
            data.blobWipes.append(BlobWipe(id: a.id, secret: a.secret, expires: a.expires))
        }
        runBlobWipes()
    }

    // MARK: Files kept on the relay

    /// Sends a file: sealed on this phone piece by piece, uploaded once to the relay, and named in an ordinary
    /// end-to-end encrypted message that holds the key. The message goes out once the upload is complete. See
    /// docs/blob-store.md.
    /// A picture goes without its hidden details (where it was taken, the camera, when), and any file goes under a
    /// neutral name ("photo.jpg", "document.pdf") unless `keepName` (see `FileScrub`).
    func sendFile(_ url: URL, keepName: Bool = false, replyTo: Message? = nil, in id: Conversation.ID) {
        guard let i = index(of: id), canPost(in: data.conversations[i]) else { return }
        let lifetime = data.conversations[i].kind == .direct ? Self.chatFileLife : 7 * 86_400
        Task { [weak self] in
            do {
                let prepared = try await Task.detached { try BlobTransfer.prepareForSending(url, keepName: keepName, lifetime: lifetime) }.value
                self?.beginSending(prepared, replyTo: replyTo, in: id)
            } catch let error as BlobError {
                self?.fileProblem = error.words
            } catch {
                self?.fileProblem = BlobError.unreadable.words
            }
        }
    }

    private func beginSending(_ prepared: BlobTransfer.Prepared, replyTo: Message?, in id: Conversation.ID) {
        guard let i = index(of: id) else { return }
        let convo = data.conversations[i]
        let now = Date()
        let a = prepared.attachment
        let reply = replyTo.map { ReplyRef(id: $0.id, author: $0.sender, snippet: Self.snippet(of: $0), picture: Self.quotePicture(imageData(for: $0))) }
        // Replying to a message request takes it into your chats.
        takeRequest(at: i)
        var message = Message(sender: "me", text: "", date: now, expiresAt: convo.disappearAfter.map { now.addingTimeInterval($0) }, reply: reply)
        message.attachment = a
        message.noForward = noForwardFlag(for: convo)
        message.fileUploaded = false
        withAnimation(.chatMove) { data.conversations[i].messages.append(message) }
        fileProgress[message.id] = 0
        fileFailed[message.id] = nil
        save()
        startUpload(prepared, message: message.id, in: id)
    }

    /// What to do about a file that didn't go up: the prepared file is gone, so it has to be picked again.
    private static let removeAndResend = "Tap to remove it, then send the file again."

    /// (Re)starts an upload for a message of yours whose file is still where it was.
    private func startUpload(_ prepared: BlobTransfer.Prepared, message messageID: UUID, in id: Conversation.ID) {
        guard let client = blobClient() else { fileFailed[messageID] = "No connection. " + Self.removeAndResend; return }
        fileFailed[messageID] = nil
        fileTasks[messageID]?.cancel()
        let report: @Sendable (Double) -> Void = { [weak self] value in
            Task { @MainActor in self?.fileProgress[messageID] = value }
        }
        fileTasks[messageID] = Task { [weak self] in
            defer { RelayClient.retire(lane: client.lane) }
            do {
                try await BlobTransfer.upload(prepared, to: client, progress: report)
                await MainActor.run { self?.finishUpload(messageID, in: id) }
            } catch is CancellationError {
            } catch {
                await MainActor.run {
                    self?.fileProgress[messageID] = nil
                    self?.fileFailed[messageID] = ((error as? BlobError)?.words ?? "Couldn't upload the file.") + " " + Self.removeAndResend
                }
            }
            await MainActor.run { self?.fileTasks[messageID] = nil }
        }
    }

    /// The file is on the relay: now the message that names it goes to everyone in the chat. Apps that can't read files
    /// show the words in `text` instead.
    private func finishUpload(_ messageID: UUID, in id: Conversation.ID) {
        fileProgress[messageID] = nil
        guard let i = index(of: id), let m = data.conversations[i].messages.firstIndex(where: { $0.id == messageID }),
              let a = data.conversations[i].messages[m].attachment else { return }
        let convo = data.conversations[i]
        let message = convo.messages[m]
        let fallback = "📎 \(a.shownName) (a file: update Pulshade to open it)"
        let wire = WireMessage(id: message.id, conversation: sharedID(convo), kind: convo.kind == .broadcast ? .direct : convo.kind,
                               text: fallback, image: nil, voice: nil, date: RelayClock.relay(message.date),
                               expiresIn: message.expiresAt.map { max(1, $0.timeIntervalSince(message.date)) },
                               reply: message.reply.map { ReplyRef(id: $0.id, author: $0.author == "me" ? (myFingerprint(in: convo) ?? "") : $0.author,
                                                                   snippet: $0.snippet, picture: $0.picture) },
                               preview: nil, attachment: a, noForward: message.noForward)
        // A shared group gets one pointer, without tokens: the file stays until it's deleted or runs out.
        data.conversations[i].messages[m].fileUploaded = true
        // Kept at once: if the app is closed while the readers are registered, the file still counts as up.
        save()
        if postIfGroup(.message(wire), in: id, message: message.id) { save(); return }
        let recipients = audience(convo)
        if recipients.isEmpty { setStatus(.sent, for: [message.id]); save(); return }
        // The file is erased from the relay once everyone it goes to has it: each person gets a pointer with a token
        // of their own.
        Task { [weak self] in
            guard let self else { return }
            let tokens = await self.registerReaders(for: recipients, of: a)
            await MainActor.run {
                // Unsent or deleted while the readers were registered: nothing goes.
                guard let (c, n) = self.messagePlace(message.id), self.data.conversations[c].messages[n].isMine else { return }
                self.data.conversations[c].messages[n].readerTokens = tokens
                for member in recipients {
                    var mine = wire
                    mine.attachment?.token = tokens?[Self.personKey(member)]
                    self.enqueue(.message(mine), to: member, message: message.id)
                }
                self.save()
            }
        }
    }

    /// Fetches a file into memory and opens it there. Nothing is written to disk. The caller shows it, or saves it to
    /// Files if the person asks.
    func openFile(of message: Message) async throws -> Data {
        guard let a = message.attachment else { throw BlobError.gone }
        // Opened when the person asks, so not tied to when its message arrived; on a connection of its own all the same.
        guard let client = blobClient() else { throw BlobError.gone }
        defer { RelayClient.retire(lane: client.lane) }
        let id = message.id
        fileProgress[id] = 0
        fileFailed[id] = nil
        defer { fileProgress[id] = nil }
        do {
            let file = try await BlobTransfer.download(a, from: client) { value in
                Task { @MainActor [weak self] in if self?.fileProgress[id] != nil { self?.fileProgress[id] = value } }
            }
            // The whole file is here: the relay is told, and erases it once everyone it went to has it. This phone doesn't
            // keep it, so from now on the card says so.
            if a.token != nil {
                spendToken(of: a)
                for c in data.conversations.indices {
                    if let m = data.conversations[c].messages.firstIndex(where: { $0.id == id && !$0.isMine }) {
                        data.conversations[c].messages[m].attachment?.collected = true
                        data.conversations[c].messages[m].attachment?.token = nil
                    }
                }
                save()
            }
            return file
        } catch {
            fileFailed[id] = (error as? BlobError)?.words ?? "Couldn't fetch the file. Check your connection and try again."
            throw error
        }
    }

    /// Where a message is: its chat's index and its own.
    func messagePlace(_ id: UUID) -> (Int, Int)? {
        for c in data.conversations.indices {
            if let m = data.conversations[c].messages.firstIndex(where: { $0.id == id }) { return (c, m) }
        }
        return nil
    }

    /// The chat a message is in.
    func conversationID(of message: UUID) -> Conversation.ID? {
        data.conversations.first { $0.messages.contains { $0.id == message } }?.id
    }

    /// Stops a file that is on its way up, and tells the relay to forget what has gone.
    func cancelFile(_ messageID: UUID, in id: Conversation.ID) {
        // Any pointer still waiting to go is taken back too, so nobody is sent a file that is about to be erased.
        _ = withdrawOutgoing(messageID)
        fileTasks[messageID]?.cancel()
        fileTasks[messageID] = nil
        fileProgress[messageID] = nil
        fileFailed[messageID] = nil
        guard let i = index(of: id) else { return }
        eraseFiles(in: data.conversations[i].messages.filter { $0.id == messageID })
        withAnimation(.easeOut(duration: 0.3)) { data.conversations[i].messages.removeAll { $0.id == messageID } }
        forgetPins(at: i)
        save()
    }

    /// Tells the relay to erase the files of yours that these messages name. If it can't be reached the erase is remembered
    /// and tried again; a file the relay still holds expires on its own after at most a week.
    private func eraseFiles(in messages: [Message]) {
        let mine = messages.filter(\.isMine).compactMap(\.attachment)
        guard !mine.isEmpty else { return }
        for a in mine where !data.blobWipes.contains(where: { $0.id == a.id }) {
            data.blobWipes.append(BlobWipe(id: a.id, secret: a.secret, expires: a.expires))
        }
        runBlobWipes()
    }

    /// A wipe (Detach, the panic passcode, Burn) tells the relay to erase every file and clip of yours it holds, in the same
    /// moment and without waiting for an answer, so the wipe stays instant: the requests are on their way before the
    /// secrets that allow them are gone. Only when this is the account's one device: with others, they still show those
    /// files, so nothing is erased. Offline, the files expire within 7 days.
    private func eraseAllFilesOnRelayNow() {
        guard isPrimary, !leavingForAnotherDevice else { return }
        var wipes = data.blobWipes
        for convo in data.conversations {
            for m in convo.messages where m.isMine { if let a = m.attachment { wipes.append(BlobWipe(id: a.id, secret: a.secret, expires: a.expires)) } }
        }
        for story in data.stories where story.author == "me" {
            if let a = story.clipBlob { wipes.append(BlobWipe(id: a.id, secret: a.secret, expires: a.expires)) }
        }
        // Copies of groups' settings this device put on the blob store.
        for convo in data.conversations {
            for u in convo.shared?.settingsUploads ?? [] { wipes.append(BlobWipe(id: u.ref.id, secret: u.secret, expires: u.ref.expires)) }
        }
        // All at once, so the wipe stays instant, but each on a connection of its own, so the relay isn't handed every
        // file of the account (every persona's) together in its last moments.
        guard !wipes.isEmpty else { return }
        for wipe in wipes {
            guard let relay = blobClient() else { return }
            Task.detached {
                _ = try? await relay.blobDelete(wipe.id, secret: wipe.secret)
                RelayClient.retire(lane: relay.lane)
            }
        }
    }

    /// Works through the files waiting to be erased on the relay.
    @discardableResult
    func runBlobWipes() -> Task<Void, Never> {
        let now = RelayClock.now
        data.blobWipes.removeAll { $0.expires < now.addingTimeInterval(-86_400) }
        guard !data.blobWipes.isEmpty, reachable(nil) != nil else { return Task {} }
        let list = data.blobWipes
        return Task { [weak self] in
            for wipe in list {
                // Each on a connection of its own, as it was uploaded.
                guard let client = await self?.blobClient() else { return }
                defer { RelayClient.retire(lane: client.lane) }
                if (try? await client.blobDelete(wipe.id, secret: wipe.secret)) != nil {
                    await MainActor.run {
                        self?.data.blobWipes.removeAll { $0.id == wipe.id }
                        self?.save()
                    }
                }
            }
        }
    }

    /// Sends a video (already made ready by `ChatVideo.prepare`). The message goes first, with a still from the clip,
    /// and the clip follows in pieces under the message's id, the way a video story's does. An app from before chat
    /// videos shows the still as a photo.
    func sendVideo(_ clip: Data, poster: Data?, seconds: Double, caption: String = "", replyTo: Message? = nil, forwarded: Bool = false,
                   in id: Conversation.ID) {
        guard !clip.isEmpty, clip.count <= ChatVideo.maxBytes + 500_000, let i = index(of: id) else { return }
        let convo = data.conversations[i]
        guard canPost(in: convo) else { return }
        let now = Date()
        let words = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        let reply = replyTo.map { ReplyRef(id: $0.id, author: $0.sender, snippet: Self.snippet(of: $0), picture: Self.quotePicture(imageData(for: $0))) }
        // Replying to a message request takes it into your chats.
        takeRequest(at: i)
        var message = Message(sender: "me", text: words, image: poster, date: now,
                              expiresAt: convo.disappearAfter.map { now.addingTimeInterval($0) }, reply: reply)
        message.video = clip
        message.clipSeconds = seconds
        message.noForward = noForwardFlag(for: convo)
        message.forwarded = forwarded ? true : nil
        message = keptInPool(message)
        withAnimation(.chatMove) { data.conversations[i].messages.append(message) }
        var wire = WireMessage(id: message.id, conversation: sharedID(convo), kind: convo.kind == .broadcast ? .direct : convo.kind,
                               text: words, image: poster, voice: nil, date: RelayClock.relay(now), expiresIn: convo.disappearAfter,
                               reply: reply.map { ReplyRef(id: $0.id, author: $0.author == "me" ? (myFingerprint(in: convo) ?? "") : $0.author,
                                                           snippet: $0.snippet, picture: $0.picture) },
                               preview: nil, clip: ClipInfo(seconds: seconds))
        wire.noForward = message.noForward
        wire.forwarded = message.forwarded
        if postIfGroup(.message(wire), in: id, message: message.id) {
            sendGroupClip(clip, id: message.id, in: id)
            lastTypingSent[id] = nil
            save()
            return
        }
        let recipients = audience(convo)
        for member in recipients {
            enqueue(.message(wire), to: member, message: message.id)
            deliverClip(clip, id: message.id, to: member, known: nil)
        }
        if recipients.isEmpty { setStatus(.sent, for: [message.id]) }
        lastTypingSent[id] = nil
        save()
    }

    /// A clip in pieces, to one contact, cut the way their app takes them. `only` sends just those pieces.
    private func sendClip(_ clip: Data, id: UUID, to contact: Contact, only wanted: [Int]? = nil) {
        let pieces = StoryClipPieces.split(clip, framed: readsFrames(contact))
        let fits = wanted.map { $0.allSatisfy(pieces.indices.contains) } ?? true
        let indices = fits ? wanted.map { Set($0).sorted() } ?? Array(pieces.indices) : Array(pieces.indices)
        for i in indices { enqueue(.storyPart(id: id, index: i, of: pieces.count, bytes: pieces[i]), to: contact) }
    }

    /// The message a clip, photo or voice note that travels on its own belongs to: a chat video, or a message with a
    /// photo or voice note. Where it is.
    /// `author`: who the media is from, when known. Ids are picked by their senders, so someone else's message under the
    /// same id mustn't be taken for theirs: one of theirs is looked for first.
    private func mediaMessage(_ id: UUID, persona: UUID?? = nil, author: String? = nil) -> (convo: Int, message: Int)? {
        if let author {
            let isSelf = data.contacts.contains { $0.fingerprint == author && $0.isSelf }
            for c in data.conversations.indices where persona.map({ data.conversations[c].persona == $0 }) ?? true {
                if let m = data.conversations[c].messages.lastIndex(where: {
                    $0.id == id && ($0.sender == author || (isSelf && $0.isMine)) && Self.carriesMedia($0)
                }) { return (c, m) }
            }
        }
        // One device can hold the same group message twice (two personas in one group): the persona says which.
        for c in data.conversations.indices where persona.map({ data.conversations[c].persona == $0 }) ?? true {
            if let m = data.conversations[c].messages.lastIndex(where: {
                $0.id == id && Self.carriesMedia($0)
            }) { return (c, m) }
        }
        return nil
    }

    /// Whether a message is one a clip, photo or voice note on its own can belong to, or that yours can be asked for again.
    private static func carriesMedia(_ message: Message) -> Bool {
        message.isVideo || message.awaiting != nil || message.image != nil || message.voice != nil
            || (message.isMine && message.imageFile != nil)
    }

    /// A message whose video, photo or voice note hasn't arrived yet.
    static func isPending(_ message: Message) -> Bool {
        message.video?.isEmpty == true || message.awaiting != nil
    }

    /// The bytes of yours that someone can ask for again: a video's clip, a photo, a voice note's sound.
    /// Nil when there are none, or their sealed file can't be read now.
    private func sentMedia(_ message: Message) -> (bytes: Data, kind: Attachment.Kind)? {
        if message.isVideo { return videoData(for: message).map { ($0, .video) } }
        let hasImage = message.image != nil || message.imageFile != nil
        if message.voice == nil { return imageData(for: message).map { ($0, .photo) } }
        return hasImage ? nil : voiceAudio(for: message).map { ($0, .voice) }
    }

    /// Whether what a message carries is here to send: false when its sealed file is named and can't be read, on an iPhone
    /// that has locked, say. Sent then, it would reach them as an empty bubble.
    func mediaIsReadable(_ message: Message) -> Bool {
        (message.imageFile == nil || imageData(for: message) != nil)
            && (message.voice?.audioFile == nil || voiceAudio(for: message) != nil)
    }

    func mediaIsReadable(_ story: Story) -> Bool { story.mediaFile == nil || storyData(for: story) != nil }

    /// A story of yours with its picture or clip in hand, to send. Nil when its sealed file can't be read now.
    private func inHand(_ story: Story) -> Story? {
        guard story.mediaFile != nil else { return story }
        guard let bytes = storyData(for: story) else { return nil }
        var story = story
        switch story.style {
        case let .image(_, caption): story.style = .image(bytes, caption: caption)
        case let .video(_, caption): story.style = .video(bytes, caption: caption)
        case .text: break
        }
        return story
    }

    /// What is stored right now, counted from the data rather than trusted from an old total, so deletions of
    /// messages, stories or whole chats are reflected the moment the next item is considered.
    private func receivedMediaNow() -> Int {
        var total = 0
        for convo in data.conversations {
            for message in convo.messages where !message.isMine && !message.isSystem {
                total += Self.mediaBytes(message)
            }
        }
        for story in data.stories where story.author != "me" {
            total += Self.mediaBytes(story)
        }
        return total
    }

    // MARK: Sealed media pool

    @ObservationIgnored private static let mediaCache = NSCache<NSString, NSData>()

    private func allMediaNames() -> Set<String> {
        // Items sealed for a message that has not been appended yet are still real, not fillers.
        pendingMediaNames.union(mediaNamesInData())
    }

    /// The pool files the account's messages and stories name.
    private func mediaNamesInData() -> Set<String> {
        var names: Set<String> = []
        for convo in data.conversations {
            for message in convo.messages {
                if let ref = message.imageFile { names.insert(ref.name) }
                if let ref = message.videoFile { names.insert(ref.name) }
                if let ref = message.voice?.audioFile { names.insert(ref.name) }
            }
        }
        for story in data.stories {
            if let ref = story.mediaFile { names.insert(ref.name) }
        }
        for ref in (data.collectiblePictures ?? [:]).values { names.insert(ref.name) }
        return names
    }

    private func mediaPool() -> MediaPool {
        var sizes: [Int] = []
        for convo in data.conversations {
            for message in convo.messages {
                for ref in [message.imageFile, message.videoFile, message.voice?.audioFile].compactMap({ $0 }) {
                    sizes.append(MediaPool.sealedSize(ofPlain: ref.size))
                }
            }
        }
        for story in data.stories { if let ref = story.mediaFile { sizes.append(MediaPool.sealedSize(ofPlain: ref.size)) } }
        for ref in (data.collectiblePictures ?? [:]).values { sizes.append(MediaPool.sealedSize(ofPlain: ref.size)) }
        return MediaPool(directory: vault.directory, realNames: allMediaNames(), ownFillers: Set(data.mediaFillers ?? []),
                         realSizes: sizes)
    }

    /// Every way a received message or story can go (unsent, expired, evicted, a contact or persona removed, a story
    /// replaced) ends here at the next save: a file the account's data named before and doesn't now is overwritten and
    /// kept as this account's filler, so no real media is left behind unclaimed until Burn. Runs on the main actor
    /// with the change that dropped it, before the data is written, so a sealed-but-not-yet-added item can't be caught.
    private func releaseDroppedMedia(account: String) {
        let now = mediaNamesInData()
        let pending = pendingMediaNames
        // A file that couldn't be overwritten (an iPhone locked, say) stays tracked and is tried again next save.
        var failed: Set<String> = []
        defer {
            trackedMedia = (account, now.union(failed))
            pendingMediaNames = []
            mediaReleaseOwed = !failed.isEmpty
        }
        guard let tracked = trackedMedia, tracked.account == account else { return }
        let own = Set(data.mediaFillers ?? [])
        let dropped = tracked.names.union(pending).subtracting(now).subtracting(own)
        guard !dropped.isEmpty else { return }
        let pool = mediaPool()
        for name in dropped {
            Self.mediaCache.removeObject(forKey: name as NSString)
            do { try pool.release(name) } catch { failed.insert(name) }
        }
        keepFillers(of: pool)
    }

    /// Keeps the filler files this account made, so it can reuse them and nothing else (see `MediaPool`).
    private func keepFillers(of pool: MediaPool) {
        let fillers = pool.ownFillers.sorted()
        // Only when they changed: any write to the data has it saved.
        if fillers != data.mediaFillers ?? [] { data.mediaFillers = fillers.isEmpty ? nil : fillers }
    }

    /// Items that couldn't be read a moment ago. A screen that redraws asks again for each one on every pass, and a
    /// missing file would be looked for on disk each time; this lets it ask again only after a few seconds.
    @ObservationIgnored private static var mediaMisses: [String: Date] = [:]

    func loadMedia(_ ref: MediaFileRef?) -> Data? {
        guard let ref else { return nil }
        let key = ref.name as NSString
        if let hit = Self.mediaCache.object(forKey: key) { return hit as Data }
        if let missed = Self.mediaMisses[ref.name], Date().timeIntervalSince(missed) < 5 { return nil }
        // Reading an item needs only the pool's folder, not the list of everything in it (which walks every message).
        guard let plain = try? MediaPool(directory: vault.directory).load(ref) else {
            Self.mediaMisses[ref.name] = Date()
            return nil
        }
        Self.mediaMisses[ref.name] = nil
        Self.mediaCache.setObject(plain as NSData, forKey: key, cost: plain.count)
        return plain
    }

    /// Whether an item's sealed file is there, without opening it: for a play button or "Media unavailable", which
    /// mustn't cost reading and unsealing a whole video each time a chat redraws.
    func hasMedia(_ ref: MediaFileRef?) -> Bool {
        guard let ref else { return false }
        if Self.mediaCache.object(forKey: ref.name as NSString) != nil { return true }
        guard ref.key.count == 32, MediaPool.isValidName(ref.name) else { return false }
        let file = MediaPool(directory: vault.directory).mediaDirectory.appendingPathComponent(ref.name)
        return FileManager.default.fileExists(atPath: file.path)
    }

    /// Whether a video message has its video here to play.
    func hasVideo(for message: Message) -> Bool {
        if let video = message.video, !video.isEmpty { return true }
        return hasMedia(message.videoFile)
    }

    func storeReceivedMedia(_ plain: Data) -> MediaFileRef? {
        // Never once a leaving device's files are gone: a new pool would be left behind.
        guard !plain.isEmpty, !diskWiped else { return nil }
        let pool = mediaPool()
        guard let ref = try? pool.store(plain, growLater: true) else {
            // It may have made a filler before it failed (an iPhone that has locked): kept as this account's all the same,
            // or nothing would ever use it again. Only added to the list, never taken from it.
            let made = pool.ownFillers.subtracting(data.mediaFillers ?? [])
            if !made.isEmpty { data.mediaFillers = Set(data.mediaFillers ?? []).union(made).sorted() }
            return nil
        }
        keepFillers(of: pool)
        if pool.wantsGrowth { growMediaSoon(after: ref) }
        pendingMediaNames.insert(ref.name)
        Self.mediaCache.setObject(plain as NSData, forKey: ref.name as NSString, cost: plain.count)
        return ref
    }

    /// A media pool grown in the background: anyone can send a photo, and doubling a big pool on the main thread froze
    /// the app (and on iPhone risked it being stopped). The new filler is this account's once it's made, if the account
    /// is still the one open; one wiped meanwhile stops the growth (`MediaPool.grow`).
    @ObservationIgnored private var growingMedia = false
    /// After a growth that failed (a full phone, most likely) it isn't tried again for an hour: each try writes a lot.
    @ObservationIgnored private var noMediaGrowthBefore = Date.distantPast
    private func growMediaSoon(after stored: MediaFileRef) {
        guard !growingMedia, Date() >= noMediaGrowthBefore, let identity else { return }
        growingMedia = true
        let pool = mediaPool()
        let directory = pool.directory, real = pool.realNames.union([stored.name]), own = pool.ownFillers
        let sizes = pool.realSizes, account = identity.fingerprint
        // Counted now, not when the task gets to run: a Burn in between must stop it.
        let wipes = pool.wipes
        Task.detached(priority: .utility) { [weak self] in
            let worker = MediaPool(directory: directory, realNames: real, ownFillers: own, realSizes: sizes)
            let grown = try? worker.topUp(since: wipes)
            await MainActor.run {
                guard let self else { return }
                self.growingMedia = false
                if grown == nil { self.noMediaGrowthBefore = Date().addingTimeInterval(3600) }
                guard let made = grown, !made.isEmpty else { return }
                // Locked meanwhile, or another account open: nobody can note these down as theirs, so they don't stay.
                guard self.phase == .unlocked, self.identity?.fingerprint == account else { return worker.discard(made) }
                self.data.mediaFillers = Set(self.data.mediaFillers ?? []).union(made).sorted()
                self.save()
            }
        }
    }

    private func deleteStoredMedia(_ ref: MediaFileRef?) {
        guard let ref else { return }
        pendingMediaNames.remove(ref.name)
        Self.mediaCache.removeObject(forKey: ref.name as NSString)
        let pool = mediaPool()
        try? pool.delete(ref)
        keepFillers(of: pool)
    }

    private func deleteStoredMedia(in messages: [Message]) {
        for message in messages {
            deleteStoredMedia(message.imageFile)
            deleteStoredMedia(message.videoFile)
            deleteStoredMedia(message.voice?.audioFile)
        }
    }

    private func deleteStoredMedia(in story: Story) {
        deleteStoredMedia(story.mediaFile)
    }

    /// Moves received media already inside an old vault into the sealed pool. All of it goes, or none: the candidate
    /// copy is assigned only after every item is sealed and written, so a failure leaves the old inline data intact.
    /// If the app is killed partway, the vault still holds the inline media and the files already written are fillers.
    func migrateInlineMedia() {
        var candidate = data
        // One pool for the whole run, so the filler it makes or reuses is counted once.
        let pool = mediaPool()
        var changed = false
        var sealedNow: [MediaFileRef] = []
        func seal(_ bytes: Data) -> MediaFileRef? {
            guard !bytes.isEmpty else { return nil }
            guard let ref = try? pool.store(bytes) else { return nil }
            sealedNow.append(ref)
            Self.mediaCache.setObject(bytes as NSData, forKey: ref.name as NSString, cost: bytes.count)
            return ref
        }
        // A failure partway keeps the old inline data; what was written this run is wiped back into this account's
        // filler (and the filler it grew is kept as its own), so nothing written here is left unclaimed.
        func giveUp() {
            for ref in sealedNow {
                Self.mediaCache.removeObject(forKey: ref.name as NSString)
                try? pool.delete(ref)
            }
            if Set(data.mediaFillers ?? []) != pool.ownFillers {
                keepFillers(of: pool)
                save()
            }
        }
        for ci in candidate.conversations.indices {
            for mi in candidate.conversations[ci].messages.indices {
                var message = candidate.conversations[ci].messages[mi]
                guard !message.isMine, !message.isSystem else { continue }
                if let image = message.image, !image.isEmpty, message.imageFile == nil {
                    guard let ref = seal(image) else { return giveUp() }
                    message.image = nil
                    message.imageFile = ref
                    changed = true
                }
                if let video = message.video, !video.isEmpty, message.videoFile == nil {
                    guard let ref = seal(video) else { return giveUp() }
                    message.video = nil
                    message.videoFile = ref
                    changed = true
                }
                if let voice = message.voice, !voice.audio.isEmpty, voice.audioFile == nil {
                    guard let ref = seal(voice.audio) else { return giveUp() }
                    message.voice?.audio = Data()
                    message.voice?.audioFile = ref
                    changed = true
                }
                candidate.conversations[ci].messages[mi] = message
            }
        }
        for si in candidate.stories.indices {
            let story = candidate.stories[si]
            guard story.author != "me", story.mediaFile == nil else { continue }
            guard Self.mediaBytes(story.style) > 0 else { continue }
            switch story.style {
            case let .image(data, caption):
                guard let ref = seal(data) else { return giveUp() }
                candidate.stories[si].style = .image(Data(), caption: caption)
                candidate.stories[si].mediaFile = ref
                changed = true
            case let .video(data, caption):
                guard let ref = seal(data) else { return giveUp() }
                candidate.stories[si].style = .video(Data(), caption: caption)
                candidate.stories[si].mediaFile = ref
                changed = true
            case .text:
                break
            }
        }
        guard changed else { return }
        data = candidate
        keepFillers(of: pool)
        rebuildReceivedMedia()
        save()
    }

    // MARK: Your own photos, clips and voice notes

    /// The bytes of your own media still inside a message or a story, rather than in the pool.
    private static func inlineBytes(_ message: Message) -> Int {
        guard message.isMine, message.awaiting == nil else { return 0 }
        return (message.image?.count ?? 0) + (message.video?.count ?? 0) + (message.voice?.audio.count ?? 0)
    }
    private static func inlineBytes(_ story: Story) -> Int { story.author == "me" ? mediaBytes(story.style) : 0 }

    /// A message of yours as it is kept: its photo, clip and voice note in the sealed media pool like received ones, so
    /// saving the account doesn't encrypt and write them all again each time. What can't be put there now (an iPhone that
    /// has just locked) stays inside the encrypted vault and is moved later (`tendSentMedia`), never to the disk in the
    /// clear. Bytes still inside always get a file of their own, even beside a reference: a voice note forwarded by a build
    /// before 30 names the file of the message it was copied from.
    private func keptInPool(_ message: Message) -> Message {
        var message = message
        if let image = message.image, !image.isEmpty, let ref = storeReceivedMedia(image) {
            message.image = nil
            message.imageFile = ref
        }
        if let video = message.video, !video.isEmpty, let ref = storeReceivedMedia(video) {
            message.video = nil
            message.videoFile = ref
        }
        if let voice = message.voice, !voice.audio.isEmpty, let ref = storeReceivedMedia(voice.audio) {
            message.voice?.audio = Data()
            message.voice?.audioFile = ref
        }
        if Self.inlineBytes(message) > 0 { leftInVault() }
        return message
    }

    private func keptInPool(_ story: Story) -> Story {
        var story = story
        switch story.style {
        case let .image(data, caption):
            guard !data.isEmpty, let ref = storeReceivedMedia(data) else { break }
            story.style = .image(Data(), caption: caption)
            story.mediaFile = ref
        case let .video(data, caption):
            guard !data.isEmpty, let ref = storeReceivedMedia(data) else { break }
            story.style = .video(Data(), caption: caption)
            story.mediaFile = ref
        case .text: break
        }
        if Self.inlineBytes(story) > 0 { leftInVault() }
        return story
    }

    private func leftInVault() {
        sentMediaMoved = false
        sentMediaRetryAt = Date().addingTimeInterval(60)
    }

    /// About how much of your own media is moved out of the vault at one beat of the upkeep.
    static let sentMediaPerBeat = 2_000_000

    /// Moves your own media still inside the vault (sent with a build before 30, or when the pool couldn't be written) into
    /// the pool. A little at each beat, not all at the unlock: a long history would hold up the app while it was sealed,
    /// and the pool grows as it fills. Each item is moved on its own and stays whole in the vault until the save that names
    /// its file, so closing the app at any moment loses nothing.
    func tendSentMedia(now: Date = Date()) {
        guard phase == .unlocked, !diskWiped, !sentMediaMoved, now >= sentMediaRetryAt else { return }
        var room = Self.sentMediaPerBeat
        var moved = false
        defer { if moved { save() } }
        for c in data.conversations.indices {
            for m in data.conversations[c].messages.indices {
                let bytes = Self.inlineBytes(data.conversations[c].messages[m])
                guard bytes > 0 else { continue }
                guard room > 0 else { return }
                let kept = keptInPool(data.conversations[c].messages[m])
                for ref in [kept.imageFile, kept.videoFile, kept.voice?.audioFile] { forgetCached(ref) }
                let left = Self.inlineBytes(kept)
                if left < bytes {
                    data.conversations[c].messages[m] = kept
                    moved = true
                }
                guard left == 0 else { return }
                room -= bytes
            }
        }
        for s in data.stories.indices {
            let bytes = Self.inlineBytes(data.stories[s])
            guard bytes > 0 else { continue }
            guard room > 0 else { return }
            let kept = keptInPool(data.stories[s])
            forgetCached(kept.mediaFile)
            guard Self.inlineBytes(kept) == 0 else { return }
            data.stories[s] = kept
            moved = true
            room -= bytes
        }
        sentMediaMoved = true
    }

    /// Old media being moved isn't on screen: it isn't held in memory as if it had just been looked at.
    private func forgetCached(_ ref: MediaFileRef?) {
        if let ref { Self.mediaCache.removeObject(forKey: ref.name as NSString) }
    }

    /// A photo's bytes, inline (old vaults) or from the sealed pool.
    func imageData(for message: Message) -> Data? {
        if let image = message.image, !image.isEmpty { return image }
        return loadMedia(message.imageFile)
    }

    func videoData(for message: Message) -> Data? {
        if let video = message.video, !video.isEmpty { return video }
        return loadMedia(message.videoFile)
    }

    func voiceAudio(for message: Message) -> Data? {
        if let audio = message.voice?.audio, !audio.isEmpty { return audio }
        return loadMedia(message.voice?.audioFile)
    }

    func storyData(for story: Story) -> Data? {
        if case let .image(data, _) = story.style, !data.isEmpty { return data }
        if case let .video(data, _) = story.style, !data.isEmpty { return data }
        return loadMedia(story.mediaFile)
    }

    struct MediaUsage: Identifiable {
        var id: String
        var name: String
        var bytes: Int
    }

    /// What received media is stored, by chat or by a contact's stories, biggest first.
    func mediaUsage() -> [MediaUsage] {
        var found: [String: (name: String, bytes: Int)] = [:]
        for convo in data.conversations {
            let bytes = convo.messages.reduce(0) { $0 + ($1.isMine || $1.isSystem ? 0 : Self.mediaBytes($1)) }
            guard bytes > 0 else { continue }
            let name: String
            switch convo.kind {
            case .direct: name = convo.members.first.map { displayName($0) } ?? convo.title
            case .group, .channel, .broadcast: name = convo.title
            }
            found["c:\(convo.id.uuidString)"] = (name, bytes)
        }
        for story in data.stories where story.author != "me" {
            let bytes = Self.mediaBytes(story)
            guard bytes > 0 else { continue }
            let key = "s:\(story.author)|\(story.persona?.uuidString ?? "main")"
            let name = "\(displayName(story.author)) · Stories"
            found[key] = (name, (found[key]?.bytes ?? 0) + bytes)
        }
        return found.map { MediaUsage(id: $0.key, name: $0.value.name, bytes: $0.value.bytes) }
            .sorted { $0.bytes > $1.bytes }
    }

    /// Removes received media from one chat or one contact's stories. Text, times and reactions stay.
    func clearMedia(scopeID: String) {
        if scopeID.hasPrefix("c:"), let id = UUID(uuidString: String(scopeID.dropFirst(2))),
           let ci = index(of: id) {
            for mi in data.conversations[ci].messages.indices {
                var message = data.conversations[ci].messages[mi]
                guard !message.isMine, !message.isSystem else { continue }
                let hadMedia = Self.mediaBytes(message) > 0 || message.awaiting != nil
                deleteStoredMedia(message.imageFile)
                deleteStoredMedia(message.videoFile)
                deleteStoredMedia(message.voice?.audioFile)
                message.image = nil
                message.imageFile = nil
                message.video = nil
                message.videoFile = nil
                message.voice?.audio = Data()
                message.voice?.audioFile = nil
                message.preview?.image = nil
                message.reply?.picture = nil
                if hadMedia {
                    message.mediaDropped = true
                    message.mediaGone = true
                }
                message.awaiting = nil
                data.conversations[ci].messages[mi] = message
            }
        } else if scopeID.hasPrefix("s:"), let bar = scopeID.firstIndex(of: "|") {
            let author = String(scopeID[scopeID.index(scopeID.startIndex, offsetBy: 2)..<bar])
            let personaText = String(scopeID[scopeID.index(after: bar)...])
            let persona = personaText == "main" ? nil : UUID(uuidString: personaText)
            for si in data.stories.indices where data.stories[si].author == author && data.stories[si].persona == persona {
                deleteStoredMedia(data.stories[si].mediaFile)
                data.stories[si].mediaFile = nil
                data.stories[si].style = Self.withoutMedia(data.stories[si].style)
                data.stories[si].mediaDropped = true
                data.stories[si].mediaGone = true
            }
        }
        rebuildReceivedMedia()
        save()
    }

    /// Rebuilds the memory-only count of received media from what is stored. Own and synced items never count.
    func rebuildReceivedMedia() {
        receivedMediaBytes = receivedMediaNow()
    }

    /// Whether another item fits. At the cap, the contact or group holding the most loses its oldest media first.
    /// Counts afresh, so media removed by any path is no longer counted against it.
    private func fitsReceivedMedia(_ bytes: Int, force: Bool = false) -> Bool {
        receivedMediaBytes = receivedMediaNow()
        let limit = force ? (mediaHardLimitForTests ?? Self.receivedMediaHardLimit)
                          : (mediaSoftLimitForTests ?? Self.receivedMediaSoftLimit)
        if evictsForTests, receivedMediaBytes + bytes > limit {
            makeRoomForReceivedMedia(bytes, limit: limit)
            receivedMediaBytes = receivedMediaNow()
        }
        return receivedMediaBytes + bytes <= limit
    }

    /// Removes the oldest media from the conversation or story scope holding the most until the item fits.
    private func makeRoomForReceivedMedia(_ incoming: Int, limit: Int) {
        while receivedMediaNow() + incoming > limit {
            guard evictOldestFromBiggestScope() else { break }
        }
    }

    private func evictOldestFromBiggestScope() -> Bool {
        struct Item { var bytes: Int; var date: Date; var ci: Int?; var mi: Int?; var si: Int? }
        var scopes: [String: [Item]] = [:]
        for ci in data.conversations.indices {
            for mi in data.conversations[ci].messages.indices {
                let message = data.conversations[ci].messages[mi]
                guard !message.isMine, !message.isSystem else { continue }
                let bytes = Self.mediaBytes(message)
                guard bytes > 0 else { continue }
                scopes["c:\(data.conversations[ci].id.uuidString)", default: []]
                    .append(Item(bytes: bytes, date: message.date, ci: ci, mi: mi, si: nil))
            }
        }
        for si in data.stories.indices {
            let story = data.stories[si]
            guard story.author != "me" else { continue }
            let bytes = Self.mediaBytes(story)
            guard bytes > 0 else { continue }
            scopes["s:\(story.author)|\(story.persona?.uuidString ?? "main")", default: []]
                .append(Item(bytes: bytes, date: story.date, ci: nil, mi: nil, si: si))
        }
        guard let biggest = scopes.max(by: { a, b in
            a.value.reduce(0) { $0 + $1.bytes } < b.value.reduce(0) { $0 + $1.bytes }
        }), let oldest = biggest.value.min(by: { $0.date < $1.date }) else { return false }

        if let ci = oldest.ci, let mi = oldest.mi {
            var message = data.conversations[ci].messages[mi]
            deleteStoredMedia(message.imageFile)
            deleteStoredMedia(message.videoFile)
            deleteStoredMedia(message.voice?.audioFile)
            message.image = nil
            message.imageFile = nil
            message.video = nil
            message.videoFile = nil
            message.voice?.audio = Data()
            message.voice?.audioFile = nil
            message.preview?.image = nil
            message.reply?.picture = nil
            message.mediaDropped = true
            message.mediaGone = true
            data.conversations[ci].messages[mi] = message
        } else if let si = oldest.si {
            var story = data.stories[si]
            deleteStoredMedia(story.mediaFile)
            story.mediaFile = nil
            story.style = Self.withoutMedia(story.style)
            story.mediaDropped = true
            story.mediaGone = true
            data.stories[si] = story
        } else {
            return false
        }

        if !mediaLimitNoted {
            mediaLimitNoted = true
            storageNotice = "Storage: removed old media to stay within the limit."
            if let ci = oldest.ci {
                data.conversations[ci].messages.append(Message(sender: "system", text: storageNotice!, date: Date()))
            }
        }
        return true
    }

    /// Puts a video, photo or voice note that came on its own into the message waiting for it.
    private func fillMessage(_ at: (convo: Int, message: Int), with bytes: Data) -> Bool {
        var message = data.conversations[at.convo].messages[at.message]
        guard !bytes.isEmpty else { return false }
        let kind: Attachment.Kind
        if message.video?.isEmpty == true {
            kind = .video
        } else if let awaiting = message.awaiting {
            kind = awaiting
        } else {
            return false
        }
        guard kind == .video || kind == .photo || kind == .voice else { return false }
        if kind == .voice, message.voice == nil { return false }
        if kind == .video {
            guard bytes.count <= ChatVideo.maxBytes + 500_000 else { return false }
        } else {
            guard bytes.count <= Self.maxMediaBytes else { return false }
        }
        if kind == .photo, PlatformImage.checked(bytes) == nil { return false }

        let forced = mediaRequested.contains(message.id)
        guard fitsReceivedMedia(bytes.count, force: forced) else {
            mediaRequested.remove(message.id)
            message.mediaDropped = true
            message.mediaGone = forced ? true : nil
            message.awaiting = nil
            if kind == .video { message.video = nil }
            withAnimation(.snappy) { data.conversations[at.convo].messages[at.message] = message }
            clipActivity[ClipKey(message.id, data.conversations[at.convo].persona)] = nil
            return true
        }

        if let ref = storeReceivedMedia(bytes) {
            switch kind {
            case .video:
                message.video = nil
                message.videoFile = ref
            case .photo:
                message.image = nil
                message.imageFile = ref
                message.awaiting = nil
            case .voice:
                message.voice?.audio = Data()
                message.voice?.audioFile = ref
                message.awaiting = nil
            default:
                return false
            }
        } else {
            switch kind {
            case .video:
                message.video = bytes
            case .photo:
                message.image = bytes
                message.awaiting = nil
            case .voice:
                message.voice?.audio = bytes
                message.awaiting = nil
            default:
                return false
            }
        }
        message.mediaDropped = nil
        message.mediaGone = nil
        mediaRequested.remove(message.id)
        withAnimation(.snappy) { data.conversations[at.convo].messages[at.message] = message }
        receivedMediaBytes = receivedMediaNow()
        return true
    }

    /// Puts a clip or photo that came on its own into the story waiting for it.
    private func fillStory(_ i: Int, with bytes: Data) -> Bool {
        guard !bytes.isEmpty else { return false }
        let story = data.stories[i]
        let forced = mediaRequested.contains(story.id)
        switch story.style {
        case let .video(have, caption) where have.isEmpty:
            guard bytes.count <= Self.maxMediaBytes else { return false }
            guard fitsReceivedMedia(bytes.count, force: forced) else {
                mediaRequested.remove(story.id)
                withAnimation(.snappy) {
                    data.stories[i].style = .video(Data(), caption: caption)
                    data.stories[i].mediaDropped = true
                    data.stories[i].mediaGone = forced ? true : nil
                }
                clipActivity[ClipKey(story.id, story.persona)] = nil
                return true
            }
            if let ref = storeReceivedMedia(bytes) {
                withAnimation(.snappy) {
                    data.stories[i].style = .video(Data(), caption: caption)
                    data.stories[i].mediaFile = ref
                    data.stories[i].mediaDropped = nil
                    data.stories[i].mediaGone = nil
                }
            } else {
                withAnimation(.snappy) {
                    data.stories[i].style = .video(bytes, caption: caption)
                    data.stories[i].mediaDropped = nil
                    data.stories[i].mediaGone = nil
                }
            }
        case let .image(have, caption) where have.isEmpty:
            guard bytes.count <= Self.maxMediaBytes, PlatformImage.checked(bytes) != nil else { return false }
            guard fitsReceivedMedia(bytes.count, force: forced) else {
                mediaRequested.remove(story.id)
                withAnimation(.snappy) {
                    data.stories[i].style = .image(Data(), caption: caption)
                    data.stories[i].mediaDropped = true
                    data.stories[i].mediaGone = forced ? true : nil
                }
                clipActivity[ClipKey(story.id, story.persona)] = nil
                return true
            }
            if let ref = storeReceivedMedia(bytes) {
                withAnimation(.snappy) {
                    data.stories[i].style = .image(Data(), caption: caption)
                    data.stories[i].mediaFile = ref
                    data.stories[i].mediaDropped = nil
                    data.stories[i].mediaGone = nil
                }
            } else {
                withAnimation(.snappy) {
                    data.stories[i].style = .image(bytes, caption: caption)
                    data.stories[i].mediaDropped = nil
                    data.stories[i].mediaGone = nil
                }
            }
        default:
            return false
        }
        mediaRequested.remove(story.id)
        receivedMediaBytes = receivedMediaNow()
        return true
    }

    /// Answers a friend's story in your chat with them: a like, or words. It arrives as an ordinary message
    /// quoting the story, so the relay sees nothing new and older builds show it too. False when nothing was sent.
    @discardableResult
    func answerStory(_ story: Story, like: Bool = false, text: String = "") async -> Bool {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard story.author != "me", like || !words.isEmpty, contact(story.author, in: story.persona) != nil else { return false }
        let picture = await storyPicture(story)
        let convo = startConversation(kind: .direct, title: "", members: [story.author], persona: .some(story.persona))
        let quote = ReplyRef(id: story.id, author: story.author, snippet: Self.snippet(of: story), picture: picture)
        send(like ? "❤️ Liked your story" : words, quote: quote, in: convo.id)
        if like, let i = data.stories.firstIndex(where: { $0.id == story.id && $0.persona == story.persona }) {
            data.stories[i].liked = true
            save()
        }
        return true
    }

    /// A link preview's title or site name from someone else: one line, with no hidden or direction-changing marks.
    static func previewLine(_ raw: String, max: Int) -> String? {
        let line = String(ProfileText.strip(String(raw.prefix(max * 2))).map { $0.isNewline || $0 == "\t" ? " " : $0 })
        let text = String(line.trimmingCharacters(in: .whitespaces).prefix(max))
        return text.isEmpty ? nil : text
    }

    /// The picture above a received reply to a story, drawn from this device's copy of the story (never the sender's).
    func fillStoryQuote(_ messageID: UUID, from story: Story) {
        Task { [weak self] in
            guard let self, let picture = await self.storyPicture(story) else { return }
            for c in self.data.conversations.indices {
                guard let m = self.data.conversations[c].messages.firstIndex(where: { $0.id == messageID }),
                      self.data.conversations[c].messages[m].reply?.id == story.id else { continue }
                self.data.conversations[c].messages[m].reply?.picture = picture
                self.save()
                return
            }
        }
    }

    /// A photo shrunk for the quote above a reply to it. Nil when there's no photo, or it can't be made small enough.
    static func quotePicture(_ photo: Data?) -> Data? {
        guard let photo, let small = thumbnail(photo, side: 160), small.count <= ReplyRef.maxPicture,
              PlatformImage(data: small) != nil else { return nil }
        return small
    }

    /// A small picture of a story for the quote above a like or a reply: the photo shrunk, a video's first
    /// frame, or the text card drawn small.
    func storyPicture(_ story: Story) async -> Data? {
        let side: CGFloat = 200
        let image: PlatformImage?
        switch story.style {
        case .image:
            // A story comes from a contact: a tiny file can claim an enormous picture. Cap it before decoding.
            image = storyData(for: story).flatMap { PlatformImage.checked($0) }
        case .video:
            guard let clip = storyData(for: story), !clip.isEmpty else { return nil }
            image = await StoryVideo.poster(of: MemoryClip(clip)).map { PlatformImage.from(cgImage: $0) }
        case .text:
            let renderer = ImageRenderer(content: StoryFace(story: story, compact: true).frame(width: 90, height: 160))
            renderer.scale = 2
            image = renderer.cgImage.map { PlatformImage.from(cgImage: $0) }
        }
        guard let image, let jpeg = cleanJPEG(image, maxSide: side), jpeg.count <= ReplyRef.maxPicture else { return nil }
        return jpeg
    }

    /// The soft bell for something you've just sent, when sounds are on and no call is using the audio.
    @ObservationIgnored var sendSounds = true

    func playSendSound() {
        guard sendSounds, data.security.notificationSound, call == nil else { return }
        SendSound.play()
    }

    /// A short line describing a story, for the quote above a like or a reply.
    static func snippet(of story: Story) -> String {
        let words: String
        switch story.style {
        case let .text(text, _): words = text
        case let .image(_, caption), let .video(_, caption): words = caption
        }
        let kind: String
        switch story.style {
        case .text: kind = "Story"
        case .image: kind = "Photo story"
        case .video: kind = "Video story"
        }
        let trimmed = words.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? kind : "\(kind): \(trimmed.prefix(100))"
    }

    /// A short line describing a message, for quotes and previews.
    static func snippet(of message: Message) -> String {
        if let poll = message.poll { return poll.card.summary }
        if !message.text.isEmpty { return String(message.text.prefix(120)) }
        if message.voice != nil { return "Voice message" }
        if let a = message.attachment, a.kind == .file { return "📎 " + a.shownName }
        if message.isVideo { return "Video" }
        if message.image != nil || message.imageFile != nil { return "Photo" }
        return "Message"
    }

    /// Groups and channels share an id across devices; direct chats and broadcasts don't.
    private func sharedID(_ convo: Conversation) -> UUID? {
        convo.kind == .group || convo.kind == .channel ? convo.wireID : nil
    }

    /// Who receives conversation-level signals (reactions, unsends, timers) one by one: the other person in a direct chat, or
    /// the people on a broadcast list. A group or channel has one mailbox for everyone and sends nothing to its members one by one.
    private func audience(_ convo: Conversation) -> [Contact] {
        guard convo.kind == .direct || convo.kind == .broadcast else { return [] }
        return convo.members.compactMap { contact($0, in: convo.persona) }
    }

    /// Who you can @-mention in a chat: members of a group that are your own contacts, by name. Someone in the
    /// group you haven't added isn't offered, so a group can't be used to reach people you don't know.
    func mentionable(in convo: Conversation) -> [Contact] {
        guard convo.kind == .group else { return [] }
        return convo.members.compactMap { contact($0, in: convo.persona) }
            .filter { !$0.hidden && !$0.awaitingAcceptance && !$0.isSelf }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    // MARK: Unsend, reactions, typing, timers

    func unsend(_ messageID: UUID, in id: Conversation.ID) {
        guard let i = index(of: id) else { return }
        let convo = data.conversations[i]
        guard let message = convo.messages.first(where: { $0.id == messageID }), canDelete(message, in: convo) else { return }
        guard message.isMine else {
            deletedTheirs.insert(messageID)
            // A file of theirs nobody has collected goes from the server too: in a direct chat both hold what erases it.
            if let a = message.attachment, a.collected != true, !data.blobWipes.contains(where: { $0.id == a.id }) {
                data.blobWipes.append(BlobWipe(id: a.id, secret: a.secret, expires: a.expires))
                runBlobWipes()
            }
            removeReceived([message], at: i)
            for member in audience(convo) { enqueue(.unsend(ids: [messageID]), to: member) }
            save()
            return
        }
        giftMessageRemoved(messageID)
        // Whatever of it hasn't left yet (copies waiting to go, a file or photo still uploading) is stopped first.
        let stopped = withdrawOutgoing(messageID)
        let neverLeft = stopped && message.status == .queued && convo.shared == nil
        if !stopped, convo.shared == nil { unsentWhileGoing.insert(messageID) }
        eraseFiles(in: [message])
        withAnimation(.easeOut(duration: 0.38)) { data.conversations[i].messages.removeAll { $0.id == messageID } }
        forgetPins(at: i)
        blankQuotes(of: [messageID], at: i, saying: "Message deleted")
        // Nobody has it, so there's nothing to take back: an unsend would only tell them there was something.
        if !neverLeft, !postIfGroup(.unsend(ids: [messageID]), in: id) {
            for member in audience(convo) { enqueue(.unsend(ids: [messageID]), to: member) }
        }
        save()
    }

    /// Whether a message can be deleted for everyone: your own anywhere, and in a direct chat the other person's too, as
    /// either of you can already delete the whole chat for both. Not in a message request, which says nothing to them until
    /// it's answered, and not a gift to you, which would go with its message.
    func canDelete(_ message: Message, in convo: Conversation) -> Bool {
        guard !message.isSystem else { return false }
        return message.isMine || (convo.kind == .direct && convo.isRequest != true && message.gift == nil)
    }

    /// A reply quoting a message that's gone keeps no copy of it: the quote stays only as a marker that it's gone.
    func blankQuotes(of gone: Set<UUID>, at i: Int, saying words: String) {
        for m in data.conversations[i].messages.indices where data.conversations[i].messages[m].reply.map({ gone.contains($0.id) }) == true {
            data.conversations[i].messages[m].reply?.snippet = words
            data.conversations[i].messages[m].reply?.picture = nil
        }
    }

    /// Stops everything of one of your messages that hasn't left this phone: its copies waiting in the queues, and a
    /// file, photo, voice note or video still uploading (whose pointer would otherwise still go out when it's done).
    /// True when nothing of it was already on its way.
    @discardableResult
    func withdrawOutgoing(_ messageID: UUID) -> Bool {
        fileTasks[messageID]?.cancel()
        fileTasks[messageID] = nil
        fileProgress[messageID] = nil
        fileFailed[messageID] = nil
        clipUploads[messageID]?.cancel()
        clipUploads[messageID] = nil
        clipWaiting[messageID] = nil
        // A group's: what reached the relay of it is erased once the upload has stopped (`uploadForGroup`).
        groupUploads[messageID]?.cancel()
        groupUploads[messageID] = nil
        unsentMessages.remove(messageID)
        let carries: (Payload) -> Bool = { payload in
            if payload.storyID == messageID { return true }
            if case let .clipBlob(id, _) = payload { return id == messageID }
            return false
        }
        var onItsWay = data.outbox.contains { ($0.message == messageID || $0.resendOf == messageID || $0.story == messageID) && sendingIDs.contains($0.id) }
        data.outbox.removeAll { ($0.message == messageID || $0.story == messageID) && !sendingIDs.contains($0.id) }
        dropCopies { $0 == messageID }
        for c in data.contacts.indices {
            for d in data.contacts[c].devices.indices
            where data.contacts[c].devices[d].pending.contains(where: { $0.message == messageID || $0.resendOf == messageID || carries($0.payload) }) {
                data.contacts[c].devices[d].pending.removeAll { $0.message == messageID || $0.resendOf == messageID || carries($0.payload) }
            }
        }
        // A group post already handed over can't be called back; one still waiting is just dropped.
        if dropGroupPosts(about: [messageID]) { onItsWay = true }
        return !onItsWay
    }

    /// Takes messages, and copies of them going again (`Outgoing.resendOf`), out of the outbox, except one being handed over
    /// right now. Copies go last (`newFirst`) and photos on a lane of their own, so one left there would reach them after
    /// the unsend and stay for good.
    private func dropCopies(of gone: (UUID) -> Bool) {
        let going = data.outbox.filter { ($0.resendOf ?? $0.message).map(gone) == true && !sendingIDs.contains($0.id) }
        guard !going.isEmpty else { return }
        let ids = Set(going.map(\.id))
        data.outbox.removeAll { ids.contains($0.id) }
        // One of them carried this account's post-quantum keys: the next thing to them carries those instead.
        for copy in going where copy.introduces == true {
            for c in data.contacts.indices where data.contacts[c].devices.contains(where: { $0.sendID == copy.sendID }) {
                data.contacts[c].pqCardSent = nil
            }
        }
    }

    /// Messages that are going from this phone (their chat was deleted, or their timer ran out) leave nothing behind in
    /// the queues: no copy still waiting for a device's keys, no envelope not yet handed to the relay, and no note of
    /// when they were sent. An envelope being handed over right now can't be called back.
    func dropQueued(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for id in ids where fileTasks[id] != nil || clipUploads[id] != nil || groupUploads[id] != nil { withdrawOutgoing(id) }
        dropGroupPosts(about: ids)
        unsentMessages.subtract(ids)
        let waiting: (Outgoing) -> Bool = { item in item.message.map(ids.contains) == true && !self.sendingIDs.contains(item.id) }
        if data.outbox.contains(where: waiting) { data.outbox.removeAll(where: waiting) }
        dropCopies(of: ids.contains)
        let queued: (PendingPayload) -> Bool = { item in
            if item.message.map(ids.contains) == true || item.resendOf.map(ids.contains) == true { return true }
            if case let .clipBlob(id, _) = item.payload { return ids.contains(id) }
            return false
        }
        for c in data.contacts.indices {
            for d in data.contacts[c].devices.indices where data.contacts[c].devices[d].pending.contains(where: queued) {
                data.contacts[c].devices[d].pending.removeAll(where: queued)
            }
        }
        if data.sentDigests.contains(where: { ids.contains($0.value.message) }) {
            data.sentDigests = data.sentDigests.filter { !ids.contains($0.value.message) }
        }
        if let watch = data.collectWatch, watch.contains(where: { ids.contains($0.value.message) }) {
            let rest = watch.filter { !ids.contains($0.value.message) }
            data.collectWatch = rest.isEmpty ? nil : rest
        }
    }

    /// Tapping the same emoji again removes it.
    func react(_ emoji: String, to messageID: UUID, in id: Conversation.ID) {
        guard let i = index(of: id), let m = data.conversations[i].messages.firstIndex(where: { $0.id == messageID }) else { return }
        let next: String? = data.conversations[i].messages[m].reactions["me"] == emoji ? nil : emoji
        withAnimation(.snappy) { data.conversations[i].messages[m].reactions["me"] = next }
        let convo = data.conversations[i]
        if convo.kind != .broadcast {
            if !postIfGroup(.reaction(message: messageID, emoji: next), in: id) {
                for member in audience(convo) { enqueue(.reaction(message: messageID, emoji: next), to: member) }
            }
        }
        save()
    }

    /// How often a member posts typing in a group's mailbox at most, in seconds.
    static let groupTypingGap: TimeInterval = 30

    /// Typing signals are throttled to one every few seconds (every `groupTypingGap` in a group's mailbox) and never stored.
    func noteTyping(in id: Conversation.ID) {
        // Whether or not typing is shown to them: the message being written will need its connection.
        readySendLane(for: id)
        guard data.security.typingIndicators, let convo = conversation(id), convo.kind == .direct || convo.kind == .group,
              convo.isRequest != true else { return }
        // In a group typing stays in the mailbox for the epoch's life like everything else (a shorter one would mark it
        // out to the relay), so each member posts it far less often there, and it takes little of the mailbox's room.
        let gap = convo.shared != nil ? Self.groupTypingGap : 3
        if let last = lastTypingSent[id], Date().timeIntervalSince(last) < gap { return }
        lastTypingSent[id] = Date()
        if postIfGroup(.typing(conversation: sharedID(convo)), in: id) { return }
        for member in audience(convo) { enqueue(.typing(conversation: sharedID(convo)), to: member) }
    }

    /// Whether a contact has Pulshade open right now. Always false with the setting off, since you see theirs only
    /// if you show yours.
    func isOnline(_ fingerprint: String) -> Bool {
        guard data.security.onlineStatus, !data.blocked.contains(fingerprint),
              let seen = online[presenceKey(fingerprint, activePersona)] else { return false }
        return seen > Date().addingTimeInterval(-Self.presenceLife)
    }

    /// Online status is for the people you've accepted: not blocked, not known only from a group, not your own
    /// devices, and never for or from a burner.
    private func sharesPresence(with c: Contact) -> Bool {
        !c.hidden && !c.awaitingAcceptance && !c.isSelf && !data.blocked.contains(c.fingerprint) && burner(c.persona) == nil
    }

    /// Queues something for a contact on the devices that can send it now, so nothing waits on a handshake or
    /// piles up behind one. False if no device could.
    @discardableResult
    private func sendIfReady(_ payload: Payload, contact i: Int) -> Bool {
        var sent = false
        for d in data.contacts[i].devices.indices where data.contacts[i].devices[d].session?.canSend == true
            && !isDormant(contact: i, device: d)
            && !(payload.isPassing && !data.contacts[i].isSelf && data.contacts[i].devices[d].unconfirmed == true) {
            data.contacts[i].devices[d].pending.append(PendingPayload(payload: payload, message: nil))
            sent = true
        }
        if sent { sendPending(contact: i) }
        return sent
    }

    /// Tells the active persona's contacts who asked for it that you've arrived or gone.
    private func sendPresence(_ here: Bool) {
        for i in data.contacts.indices where data.contacts[i].persona == activePersona
            && data.contacts[i].wantsMyPresence == true && sharesPresence(with: data.contacts[i]) {
            sendIfReady(.presence(online: here), contact: i)
        }
    }

    /// Spreads the next "I'm here" over the next few seconds, a contact at a time, so they don't leave in a burst.
    private func resetPresenceSchedule() {
        presenceDue = [:]
        for c in data.contacts where c.persona == activePersona {
            presenceDue[presenceKey(c.fingerprint, c.persona)] = Date().addingTimeInterval(jitter(0...10))
        }
    }

    /// Once a second: tells contacts whether you want their status, and sends each one "I'm here" on its own
    /// clock. Someone who's here gets it every minute or so; someone who isn't, only now and then, so a contact
    /// who stays away doesn't fill their mailbox on the relay. A contact arriving is answered at once instead.
    private func tickPresence() {
        let want = data.security.onlineStatus
        for i in data.contacts.indices where data.contacts[i].persona == activePersona && sharesPresence(with: data.contacts[i]) {
            let told = data.contacts[i].toldPresence ?? false
            if told != want, sendIfReady(.wantsPresence(want), contact: i) { data.contacts[i].toldPresence = want }
        }
        guard want, appActive || presenceAlwaysActive else { return }
        let now = Date()
        for i in data.contacts.indices where data.contacts[i].persona == activePersona
            && data.contacts[i].wantsMyPresence == true && sharesPresence(with: data.contacts[i]) {
            let key = presenceKey(data.contacts[i].fingerprint, data.contacts[i].persona)
            guard let due = presenceDue[key] else {
                presenceDue[key] = now.addingTimeInterval(jitter(0...10))
                continue
            }
            guard now >= due else { continue }
            let here = (online[key] ?? .distantPast) > now.addingTimeInterval(-Self.presenceLife)
            presenceDue[key] = now.addingTimeInterval(here ? jitter(45...75) : jitter(1500...2100))
            sendIfReady(.presence(online: true), contact: i)
        }
    }

    /// Who's typing in a conversation right now.
    func typers(in id: Conversation.ID) -> [String] {
        let cutoff = Date().addingTimeInterval(-5)
        return (typing[id] ?? [:]).filter { $0.value > cutoff }.map(\.key).sorted()
    }

    func setDisappearing(_ seconds: TimeInterval?, in id: Conversation.ID) {
        guard let i = index(of: id), !data.conversations[i].isOldFormat, data.conversations[i].disappearAfter != seconds else { return }
        if data.conversations[i].shared != nil {
            // In a shared group the timer is part of its settings, which only admins change.
            guard data.conversations[i].amAdmin else { return }
            applyTimer(seconds, at: i)
            publishGroupChange(i)
            save()
            return
        }
        applyTimer(seconds, at: i)
        let convo = data.conversations[i]
        if convo.kind == .direct {
            // Later than any change seen in this chat, theirs included, so a change made after seeing theirs wins.
            let held = convo.timerStamp ?? 0
            let stamp = max(nextProfileStamp(), held == .max ? held : held + 1)
            data.conversations[i].timerStamp = stamp
            data.conversations[i].timerBy = myFingerprint(in: convo)
            for member in audience(convo) { enqueue(.disappearing(conversation: nil, seconds: seconds, stamp: stamp), to: member) }
        }
        save()
    }

    /// Whether a timer change from someone in a direct chat beats the one in force. The later stamp wins, and the same
    /// stamp goes to the larger fingerprint, so when two changes cross, both phones keep the same one. A change with no
    /// stamp (an app from before build 26) counts as the newest, as it always did.
    func timerChangeWins(_ stamp: UInt64?, by fingerprint: String, at i: Int) -> Bool {
        guard let stamp, let held = data.conversations[i].timerStamp else { return true }
        if stamp != held { return stamp > held }
        return fingerprint > (data.conversations[i].timerBy ?? "")
    }

    /// The highest timer stamp taken from someone else: a day past this phone's clock.
    static func latestTimerStamp(now: Date = Date()) -> UInt64 {
        UInt64(max(0, now.timeIntervalSince1970 * 1000)) + 86_400_000
    }

    func applyTimer(_ seconds: TimeInterval?, at i: Int) {
        data.conversations[i].disappearAfter = seconds
        let note = Message(sender: "system", text: "⏱ " + (seconds.flatMap(Disappear.init(rawValue:)).map { "Messages disappear after \($0.label)" } ?? "Disappearing messages off"), status: .delivered)
        withAnimation(.snappy) { data.conversations[i].messages.append(note) }
    }

    /// Removes anything whose timer ran out, on this device. Each device does the same for itself.
    private func purgeExpired() {
        let now = Date()
        var changed = false
        for i in data.conversations.indices where data.conversations[i].messages.contains(where: { ($0.expiresAt ?? .distantFuture) <= now }) {
            let going = data.conversations[i].messages.filter { ($0.expiresAt ?? .distantFuture) <= now }
            dropQueued(Set(going.filter(\.isMine).map(\.id)))
            // Its banner may still show the words (with full notifications on): gone with it.
            if going.contains(where: { !$0.isMine }) { Notifier.shared.clear(data.conversations[i].id) }
            eraseFiles(in: going)
            deleteStoredMedia(in: going)
            withAnimation(.smooth) { data.conversations[i].messages.removeAll { ($0.expiresAt ?? .distantFuture) <= now } }
            forgetPins(at: i)
            blankQuotes(of: Set(going.map(\.id)), at: i, saying: "Message disappeared")
            clampUnread(i)
            changed = true
        }
        // Stories past their time go from the vault too, not just from view, and so do old removal notes.
        if data.stories.contains(where: { !$0.isLive }) {
            for story in data.stories where !story.isLive && story.author == "me" { dropUnsent(story: story.id) }
            for story in data.stories where !story.isLive { deleteStoredMedia(in: story) }
            eraseClips(of: data.stories.filter { !$0.isLive })
            withAnimation(.smooth) { data.stories.removeAll { !$0.isLive } }
            changed = true
        }
        let stale = now.addingTimeInterval(-3 * 24 * 3600)
        if removedStories.values.contains(where: { $0 < stale }) {
            removedStories = removedStories.filter { $0.value >= stale }
            changed = true
        }
        if changed {
            rebuildReceivedMedia()
            save()
        }
    }

    /// One-to-one chats (and burners) in the current list, which "Clear all chats" removes.
    var clearableChats: [Conversation] { sortedConversations.filter { $0.kind == .direct } }

    /// Deletes every one-to-one chat in view, for both sides. Groups, channels and lists stay.
    func clearAllChats() {
        let ids = clearableChats.map(\.id)
        for id in ids { delete(id) }
    }

    func togglePin(_ id: Conversation.ID) {
        guard let i = index(of: id) else { return }
        withAnimation(.snappy) { data.conversations[i].pinned.toggle() }
        save()
    }

    /// Gives one chat a look of its own, or (nil) puts it back to the app's chat background.
    func setBackdrop(_ style: ChatBackground.Style?, in id: Conversation.ID) {
        guard let i = index(of: id), data.conversations[i].backdrop != style else { return }
        withAnimation(.smooth(duration: 0.35)) {
            data.conversations[i].backdrop = style.flatMap { ChatBackground.Style.builtIn.contains($0) ? $0 : nil }
        }
        save()
    }

    func toggleMute(_ id: Conversation.ID) {
        guard let i = index(of: id) else { return }
        data.conversations[i].muted.toggle()
        save()
    }

    /// Pins, or unpins, several chats at once.
    func setPinned(_ ids: [Conversation.ID], _ on: Bool) {
        withAnimation(.snappy) { for id in ids { if let i = index(of: id) { data.conversations[i].pinned = on } } }
        save()
    }

    func setMuted(_ ids: [Conversation.ID], _ on: Bool) {
        for id in ids { if let i = index(of: id) { data.conversations[i].muted = on } }
        Platform.setBadge(unreadTotal)
        save()
    }

    /// Moves chats to Archived, or back. An archived chat keeps its place in search and comes back to the list with
    /// its next message, unless it's muted.
    func setArchived(_ ids: [Conversation.ID], _ on: Bool) {
        withAnimation(.snappy) { for id in ids { if let i = index(of: id) { data.conversations[i].archived = on } } }
        save()
    }

    func markRead(_ ids: [Conversation.ID]) { for id in ids { markRead(id) } }

    func delete(_ ids: [Conversation.ID]) { for id in ids { delete(id) } }

    /// The active persona's archived chats, newest first.
    var archivedConversations: [Conversation] { sortedConversations.filter(\.archived) }

    /// Deleting a chat deletes it for everyone in it. Followers deleting a channel just unfollow;
    /// broadcast lists are your own send list, so they only go here.
    func delete(_ id: Conversation.ID) {
        guard let convo = conversation(id) else { return }
        // A message request goes from this phone only: the stranger isn't told it was seen, or when.
        if convo.isRequest == true {
            declineMessageRequest(id)
            return
        }
        switch convo.kind {
        case .broadcast:
            break
        case .direct:
            for member in audience(convo) {
                // What was read here first, so their phone doesn't take it for a message still on its way and send it again.
                sendReceiptsNow(to: member)
                enqueue(.chatDeleted(conversation: nil), to: member)
            }
        case .group, .channel:
            let signal: Payload = convo.amOwner ? .chatDeleted(conversation: convo.wireID) : .left(conversation: convo.wireID)
            if isFollower(convo) {
                // A follower says nothing in the channel; the staff member who invited them is told over that chat, so
                // they are taken out and the next key isn't sent to them.
                _ = noticeToInviter(.channelLeave(group: convo.wireID), of: convo)
            // The chat is about to go from this device, outbox and all, so what it still has to say is kept apart and sent
            // with retries until it's on the relay (`partingPosts`). A group in the older format has no mailbox to tell: it
            // is only removed from this device.
            } else if convo.shared != nil, let i = index(of: id) {
                post(signal, at: i)
                if let shared = data.conversations[i].shared {
                    let parting = shared.outbox.filter { !$0.ephemeral }.map {
                        PartingPost(post: $0, persona: convo.persona, known: shared.postedTo.contains($0.sendID.hex))
                    }
                    data.partingPosts = Array((data.partingPosts + parting).suffix(Self.partingPostsKept))
                }
            }
        }
        // Its public name goes too (let go of on the relay in the background, tried until it's done).
        dropPublicName(of: id)
        removeLocally(id)
        save()
        if !data.partingPosts.isEmpty { kick() }
        if !data.namesToRelease.isEmpty { Task { await releasePendingNames() } }
    }

    /// How many posts of gone groups are kept waiting at most, and for how long.
    static let partingPostsKept = 200
    static let partingPostsKeepFor: TimeInterval = 7 * 86_400

    /// Posts what deleted or left groups still have to say (`AppData.partingPosts`), oldest first, of what this pass may send
    /// (`ready`). A mailbox that refuses one (it's full, say) holds up only its own; with the relay out of reach the rest
    /// wait for the next pass. Past a week they're dropped.
    func flushPartingPosts(_ ready: Set<UUID>) async {
        guard !partingFlushing else { return }
        partingFlushing = true
        defer { partingFlushing = false }
        let cutoff = Date().addingTimeInterval(-Self.partingPostsKeepFor)
        if data.partingPosts.contains(where: { $0.post.queued < cutoff }) { data.partingPosts.removeAll { $0.post.queued < cutoff } }
        var stuck = Set<Data>()
        while let next = data.partingPosts.first(where: {
            ready.contains($0.post.id) && !stuck.contains($0.post.sendID) && (groupBoxFull[$0.post.sendID] ?? .distantPast) <= Date()
        }) {
            // Each on a lane of its own, used once: a group's last word says nothing about the persona's other groups.
            let lane = Lanes.once("parting")
            guard let client = client(nil, lane: lane) else { break }
            defer { RelayClient.retire(lane: lane) }
            let post = next.post
            groupPostsGoing.insert(post.id)
            defer { groupPostsGoing.remove(post.id) }
            do {
                do {
                    try await client.depositGroup(post.blob, to: post.sendID, days: post.days, wake: post.wake, prove: !next.known)
                } catch let refused as RelayRefused where refused.status == 429 && next.known {
                    // The mailbox may have run out on the relay (or it lost it): starting it again needs the proof.
                    try await client.depositGroup(post.blob, to: post.sendID, days: post.days, wake: post.wake, prove: true)
                }
            } catch is RelayTooLarge {
                // Never going to fit: dropped.
            } catch is RelayMailboxFull {
                groupBoxFull[post.sendID] = Date().addingTimeInterval(Self.fullMailboxPause)
                stuck.insert(post.sendID)
                continue
            } catch let refused as RelayRefused where (400..<500).contains(refused.status) && refused.status != 429 {
                stuck.insert(post.sendID)
                continue
            } catch {
                break
            }
            data.partingPosts.removeAll { $0.post.id == post.id }
            save()
        }
    }

    func removeLocally(_ id: Conversation.ID) {
        if let convo = conversation(id) {
            dropQueued(Set(convo.messages.filter(\.isMine).map(\.id)))
            eraseFiles(in: convo.messages)
            deleteStoredMedia(in: convo.messages)
        }
        // What was written to go out in it later has nowhere to go, and mustn't sit in the vault until its time.
        if data.scheduled?.contains(where: { $0.conversation == id }) == true {
            data.scheduled?.removeAll { $0.conversation == id }
            if data.scheduled?.isEmpty == true { data.scheduled = nil }
        }
        if openConversation == id { openConversation = nil }
        typing[id] = nil
        Notifier.shared.clear(id)
        withAnimation(.snappy) { data.conversations.removeAll { $0.id == id } }
    }

    /// They cleared the chat (deleted it, detached, or got their account back on a new phone): it goes here too, except
    /// what you wrote that hasn't reached them yet. That isn't part of what they cleared, and once gone from this phone
    /// nothing could send it again; it stays until it arrives, like any other message on its way. So does what you set to go
    /// out later (`ScheduledMessage`), and the chat with it: gone with the chat, it was never sent and nothing said so.
    private func clearForThem(_ id: Conversation.ID) {
        guard let i = index(of: id) else { return }
        let cutoff = Date().addingTimeInterval(-Self.resendWindow)
        let unreached: (Message) -> Bool = { $0.isMine && ($0.status == .queued || ($0.status == .sent && $0.date > cutoff)) }
        let staying = data.conversations[i].messages.filter(unreached)
        guard !staying.isEmpty || !scheduled(in: id).isEmpty else { return removeLocally(id) }
        let going = data.conversations[i].messages.filter { !unreached($0) }
        dropQueued(Set(going.filter(\.isMine).map(\.id)))
        eraseFiles(in: going)
        deleteStoredMedia(in: going)
        typing[id] = nil
        Notifier.shared.clear(id)
        withAnimation(.snappy) {
            data.conversations[i].messages = staying
            data.conversations[i].pins = nil
            data.conversations[i].unread = 0
        }
        // A reply of yours that stays keeps no copy of what it quoted.
        blankQuotes(of: Set(going.map(\.id)), at: i, saying: "Message deleted")
    }

    /// Starts the timer of each received message in a chat that hasn't started yet: called when the chat is seen.
    /// True when any did.
    @discardableResult
    func startTimers(at i: Int) -> Bool {
        guard data.conversations[i].messages.contains(where: { $0.expiresAfter != nil }) else { return false }
        let now = Date()
        for m in data.conversations[i].messages.indices {
            guard let life = data.conversations[i].messages[m].expiresAfter else { continue }
            data.conversations[i].messages[m].expiresAt = now.addingTimeInterval(life)
            data.conversations[i].messages[m].expiresAfter = nil
        }
        return true
    }

    func markRead(_ id: Conversation.ID) {
        Notifier.shared.clear(id)
        if let i = index(of: id), startTimers(at: i), data.conversations[i].unread == 0 { save() }
        guard let i = index(of: id), data.conversations[i].unread > 0 else { return }
        let convo = data.conversations[i]
        if sendsReadReceipts(convo), let sender = contact(convo.members.first ?? "", in: convo.persona) {
            for message in convo.messages.filter({ !$0.isMine && !$0.isSystem }).suffix(convo.unread) { queueReceipt(message.id, to: sender, read: true) }
        }
        data.conversations[i].unread = 0
        save()
    }

    func conversation(_ id: Conversation.ID?) -> Conversation? {
        guard let id else { return nil }
        return data.conversations.first { $0.id == id }
    }

    /// The active persona's chats, plus every burner chat (they're short-lived, so always in view).
    var sortedConversations: [Conversation] {
        allConversationsSorted.filter { $0.persona == activePersona || isBurner($0.persona) || $0.isAnnouncements }
    }

    private var allConversationsSorted: [Conversation] {
        data.conversations.sorted {
            if $0.pinned != $1.pinned { return $0.pinned }
            return $0.lastActivity > $1.lastActivity
        }
    }

    func index(of id: Conversation.ID) -> Int? {
        data.conversations.firstIndex { $0.id == id }
    }

    /// This device's copy of a group, for one persona, by the group's own id.
    func groupIndex(_ group: UUID, persona: UUID?) -> Int? {
        data.conversations.firstIndex { $0.wireID == group && $0.persona == persona && $0.kind != .direct }
    }

    /// Where a new copy of a group is kept for a persona: under the group's own id, unless another persona of this
    /// device already has it there.
    func newGroupPlace(_ group: UUID, persona: UUID?) -> (id: UUID, groupID: UUID?) {
        index(of: group) == nil ? (group, nil) : (Conversation.localID(group: group, persona: persona), group)
    }

    func setStatus(_ status: MessageStatus, for list: [UUID]) {
        let ids = Set(list)
        for c in data.conversations.indices {
            for m in data.conversations[c].messages.indices
                where data.conversations[c].messages[m].isMine && ids.contains(data.conversations[c].messages[m].id) {
                data.conversations[c].messages[m].advance(to: status)
            }
        }
    }

    // MARK: Stories

    private func choiceKey(_ persona: UUID?) -> String { persona?.uuidString ?? "main" }

    /// The audience and lifetime offered for the next story: whatever was chosen last.
    var storyChoice: StoryChoice { data.storyChoices[choiceKey(activePersona)] ?? StoryChoice() }

    /// The contacts one of your stories goes to.
    private func audience(of story: Story) -> [Contact] {
        contacts(of: story.persona).filter { !$0.awaitingAcceptance && story.shownTo.includes($0.fingerprint) }
    }

    private func storyPayload(_ story: Story) -> Payload {
        .story(id: story.id, style: story.style, date: RelayClock.relay(story.date), lasts: story.lifetime, loops: story.loops)
    }

    /// Whether every device of a contact reads framed messages, so a clip can go to them in fewer, fuller pieces.
    private func readsFrames(_ contact: Contact) -> Bool {
        !contact.devices.isEmpty && contact.devices.allSatisfy { $0.readsFrames == true }
    }

    /// A big photo story, to someone whose app takes it on its own: the story without its picture, then a pointer to the
    /// one copy on the relay (or, if that can't be had, the picture in pieces). False when it goes the ordinary way.
    private func sendStoryPhotoApart(_ story: Story, to contact: Contact, withPhoto: Bool, only wanted: [Int]? = nil) -> Bool {
        guard case let .image(photo, caption) = story.style, photo.count > Self.mediaInline, photo.count <= Self.maxMediaBytes,
              readsMediaBlobs(contact) else { return false }
        enqueue(.story(id: story.id, style: .image(Data(), caption: caption), date: RelayClock.relay(story.date),
                       lasts: story.lifetime, loops: story.loops), to: contact)
        if withPhoto {
            deliverClip(photo, id: story.id, to: contact, known: story.clipBlob, lifetime: story.lifetime ?? StoryLifetime.day.rawValue,
                        only: wanted, kind: .photo)
        }
        return true
    }

    /// Sends a story to one contact. A video goes as the story with an empty clip, then (for people who don't
    /// have the clip yet) the clip in pieces that each fit one relay message.
    private func sendStory(_ story: Story, to contact: Contact, withClip: Bool) {
        // Read from the pool, except for a video whose clip doesn't go along.
        let wordsOnly = if case .video = story.style { !withClip } else { false }
        guard let story = wordsOnly ? story : inHand(story) else { return }
        if sendStoryPhotoApart(story, to: contact, withPhoto: withClip) { return }
        guard case let .video(clip, caption) = story.style else { enqueue(storyPayload(story), to: contact); return }
        enqueue(.story(id: story.id, style: .video(Data(), caption: caption), date: RelayClock.relay(story.date),
                       lasts: story.lifetime, loops: story.loops), to: contact)
        guard withClip else { return }
        if readsAttachments(contact) {
            deliverClip(clip, id: story.id, to: contact, known: story.clipBlob, lifetime: story.lifetime ?? StoryLifetime.day.rawValue)
            return
        }
        let pieces = StoryClipPieces.split(clip, framed: readsFrames(contact))
        for (i, bytes) in pieces.enumerated() {
            enqueue(.storyPart(id: story.id, index: i, of: pieces.count, bytes: bytes), to: contact)
        }
    }

    /// Sends a story again to someone whose copy stalled: the story itself (in case that was what went
    /// missing), then the pieces of its clip they asked for, or all of them.
    private func resendStory(_ story: Story, to contact: Contact, pieces wanted: [Int]?) {
        guard let story = inHand(story) else { return }
        if sendStoryPhotoApart(story, to: contact, withPhoto: true, only: wanted) { return }
        guard case let .video(clip, caption) = story.style, !clip.isEmpty else { enqueue(storyPayload(story), to: contact); return }
        enqueue(.story(id: story.id, style: .video(Data(), caption: caption), date: RelayClock.relay(story.date),
                       lasts: story.lifetime, loops: story.loops), to: contact)
        if readsAttachments(contact) {
            deliverClip(clip, id: story.id, to: contact, known: story.clipBlob, lifetime: story.lifetime ?? StoryLifetime.day.rawValue)
            return
        }
        // Cut the way this person's app takes them now. If that changed since they got some (they updated), the
        // pieces they asked for by number are from the old cut, so all of the new one goes.
        let pieces = StoryClipPieces.split(clip, framed: readsFrames(contact))
        let fits = wanted.map { $0.allSatisfy(pieces.indices.contains) } ?? true
        let indices = fits ? wanted.map { Set($0).sorted() } ?? Array(pieces.indices) : Array(pieces.indices)
        for i in indices {
            enqueue(.storyPart(id: story.id, index: i, of: pieces.count, bytes: pieces[i]), to: contact)
        }
    }

    /// Pieces saved by an older build carry no id and sit under the bare story id, where two personas' copies of one
    /// story collided. Each is filed under its own persona now, and any clip that is already whole is put together
    /// (its last piece came before there was a story to join it to, or went to the wrong copy).
    private func refileOldClipParts() {
        for (key, old) in data.clipParts where old.id == nil {
            var entry = old
            entry.id = key
            data.clipParts[key] = nil
            let home = ClipKey(key, entry.persona).stored
            if data.clipParts[home] == nil { data.clipParts[home] = entry }
        }
        for entry in data.clipParts.values where entry.isComplete {
            if let id = entry.id { assembleClip(id, persona: entry.persona) }
        }
    }

    /// A video that has stopped arriving part-way: with nothing new for a while, whoever posted it is asked for
    /// what's missing. A few times at most, further apart each time, while the story is still up.
    private func askForStalledClips() {
        let now = Date()
        // Keyed by story and persona: two of your personas can be sent the same story by one friend.
        var stalled = Set(data.clipParts.values.compactMap { p in p.id.map { ClipKey($0, p.persona) } })
        for story in data.stories where story.author != "me" && story.isLive && !story.isReady && story.mediaDropped != true {
            stalled.insert(ClipKey(story.id, story.persona))
        }
        // Chat videos whose message has come but whose pieces haven't all.
        stalled.formUnion(clipActivity.keys)
        for key in stalled {
            let id = key.id
            let story = data.stories.first { $0.id == id && $0.persona == key.persona && $0.author != "me" }
            let parts = data.clipParts[key.stored]
            if story == nil, let at = mediaMessage(id, persona: .some(key.persona)), data.conversations[at.convo].persona == key.persona {
                // A chat video, photo or voice note: asked of whoever sent it, in that chat's persona, while it's still unfinished.
                let message = data.conversations[at.convo].messages[at.message]
                guard Self.isPending(message), !message.isMine, message.mediaDropped != true else { clipActivity[key] = nil; continue }
                guard let last = clipActivity[key] else { clipActivity[key] = now; continue }
                let asked = clipAsks[key], tries = asked?.count ?? 0
                guard tries < Self.clipAskLimit, now.timeIntervalSince(last) >= clipQuiet,
                      now.timeIntervalSince(asked?.at ?? .distantPast) >= clipQuiet * Double(1 << tries),
                      let contact = contact(message.sender, in: data.conversations[at.convo].persona) else { continue }
                clipAsks[key] = (tries + 1, now)
                enqueue(.storyWant(id: id, parts: parts.map { p in (0..<p.of).filter { p.parts[$0] == nil } }), to: contact)
                continue
            }
            guard let author = story?.author ?? parts?.author, author != "me",
                  story?.mediaDropped != true, removedStories["\(author)|\(id)"] == nil else { continue }
            if story.map({ $0.isLive && !$0.isReady }) == false { continue }
            // Seen for the first time since launch: the wait starts now.
            guard let last = clipActivity[key] else { clipActivity[key] = now; continue }
            let asked = clipAsks[key]
            let tries = asked?.count ?? 0
            guard tries < Self.clipAskLimit, now.timeIntervalSince(last) >= clipQuiet,
                  now.timeIntervalSince(asked?.at ?? .distantPast) >= clipQuiet * Double(1 << tries),
                  let contact = contact(author, in: story?.persona ?? parts?.persona) else { continue }
            let missing = parts.map { p in (0..<p.of).filter { p.parts[$0] == nil } }
            clipAsks[key] = (tries + 1, now)
            enqueue(.storyWant(id: id, parts: missing), to: contact)
        }
    }

    /// How long a video has to go without a new piece before it's asked for again, and how many times it is.
    @ObservationIgnored var clipQuiet: TimeInterval = 90
    static let clipAskLimit = 4

    /// Joins a clip's pieces into its story once the story and every piece are here.
    /// How much of a video that's still arriving is here: pieces in, out of how many. Nil before the first lands.
    func clipProgress(of id: Story.ID, persona: UUID?) -> (have: Int, of: Int)? {
        data.clipParts[ClipKey(id, persona).stored].map { ($0.parts.count, $0.of) }
    }

    /// For a friend's video story that hasn't arrived: who it's from, and whether it has been asked for yet.
    func clipWait(of story: Story) -> (name: String, asked: Bool)? {
        guard story.author != "me", let from = contact(story.author, in: story.persona) else { return nil }
        return (from.displayName, clipAsks[ClipKey(story.id, story.persona)] != nil)
    }

    /// Asks the author for a video again now, instead of waiting for the next automatic ask. Not more than once
    /// every few seconds, and it doesn't use up the automatic asks.
    func askAgain(for story: Story) {
        let key = ClipKey(story.id, story.persona)
        guard story.author != "me", !story.isReady, let author = contact(story.author, in: story.persona),
              removedStories["\(story.author)|\(story.id)"] == nil else { return }
        if let at = clipAsks[key]?.at, Date().timeIntervalSince(at) < 15 { return }
        clipAsks[key] = (clipAsks[key]?.count ?? 0, Date())
        clipActivity[key] = Date()
        let parts = data.clipParts[key.stored]
        enqueue(.storyWant(id: story.id, parts: parts.map { p in (0..<p.of).filter { p.parts[$0] == nil } }), to: author)
    }

    /// The user asked for one received item that was not saved. Ask its sender once through the existing resend path;
    /// it is stored only if the hard ceiling has room when it arrives.
    func getMediaAnyway(messageID: UUID, in conversationID: UUID) {
        guard let ci = index(of: conversationID),
              let mi = data.conversations[ci].messages.firstIndex(where: { $0.id == messageID }) else { return }
        var message = data.conversations[ci].messages[mi]
        guard !message.isMine, !message.isSystem, message.mediaDropped == true else { return }
        guard fitsReceivedMedia(0, force: true),
              let from = contact(message.sender, in: data.conversations[ci].persona) else {
            message.mediaGone = true
            data.conversations[ci].messages[mi] = message
            save()
            return
        }
        let kind: Attachment.Kind
        if message.clipSeconds != nil || message.video != nil {
            kind = .video
        } else if message.voice != nil {
            kind = .voice
        } else {
            kind = .photo
        }
        mediaRequested.insert(message.id)
        switch kind {
        case .video: message.video = Data()
        case .voice: message.awaiting = .voice
        case .photo: message.awaiting = .photo
        default: break
        }
        message.mediaGone = nil
        data.conversations[ci].messages[mi] = message
        enqueue(.storyWant(id: message.id, parts: nil), to: from)
        save()
    }

    /// The same for a story. If it has expired or there is no longer room, the UI says it is no longer available.
    func getStoryAnyway(_ story: Story) {
        guard let i = data.stories.firstIndex(where: { $0.id == story.id && $0.persona == story.persona }) else { return }
        var saved = data.stories[i]
        guard saved.author != "me", saved.mediaDropped == true else { return }
        guard saved.isLive, fitsReceivedMedia(0, force: true),
              let from = contact(saved.author, in: saved.persona) else {
            saved.mediaGone = true
            data.stories[i] = saved
            save()
            return
        }
        mediaRequested.insert(saved.id)
        saved.mediaGone = nil
        data.stories[i] = saved
        enqueue(.storyWant(id: saved.id, parts: nil), to: from)
        save()
    }

    /// The same for a video in a chat: it is in the persona that chat belongs to.
    func clipProgress(ofMessage id: UUID) -> (have: Int, of: Int)? {
        guard let at = mediaMessage(id) else { return nil }
        return clipProgress(of: id, persona: data.conversations[at.convo].persona)
    }

    private func assembleClip(_ id: UUID, persona: UUID?) {
        let key = ClipKey(id, persona)
        guard let pending = data.clipParts[key.stored], pending.isComplete else { return }
        // A video in a chat: from whoever wrote the message (or, for one of your own, from another of your devices).
        if let at = mediaMessage(id, persona: .some(pending.persona), author: pending.author) {
            let message = data.conversations[at.convo].messages[at.message]
            let theirs = message.sender == pending.author
            let mine = message.isMine && contact(pending.author, in: pending.persona)?.isSelf == true
            guard Self.isPending(message), data.conversations[at.convo].persona == pending.persona else { return }
            let joined = (0..<pending.of).reduce(into: Data()) { $0.append(pending.parts[$1] ?? Data()) }
            guard historyMedia(at, joined, from: pending.author) ?? (theirs || mine) else { return }
            data.clipParts[key.stored] = nil
            clipActivity[key] = nil
            clipAsks[key] = nil
            _ = fillMessage(at, with: joined)
            return
        }
        guard let i = data.stories.firstIndex(where: { $0.id == id && $0.author == pending.author && $0.persona == pending.persona }),
              !data.stories[i].isReady else { return }
        let joined = (0..<pending.of).reduce(into: Data()) { $0.append(pending.parts[$1] ?? Data()) }
        data.clipParts[key.stored] = nil
        clipActivity[key] = nil
        clipAsks[key] = nil
        guard fillStory(i, with: joined) else { return }
        acknowledgeStory(id, author: pending.author, persona: pending.persona)
    }

    /// Tells the author a story reached this device whole (a video: with its clip), so their app stops sending it
    /// again.
    private func acknowledgeStory(_ id: UUID, author: String, persona: UUID?) {
        guard let story = data.stories.first(where: { $0.id == id && $0.author == author && $0.persona == persona }) else { return }
        guard story.isReady, let c = contact(author, in: persona), !c.hidden, !c.isSelf else { return }
        enqueue(.storyReceived(id: id), to: c)
    }

    /// How long after a story was last sent to send it again to anyone who hasn't said they have it. A message lost
    /// on the way (a relay restart empties what it holds) would otherwise stay lost. Four tries, then it's left.
    private static let storyRetry: [TimeInterval] = [2 * 60, 15 * 60, 3600, 6 * 3600]
    @ObservationIgnored var lastResendCheck = Date.distantPast

    private func resendUnconfirmedStories() {
        let now = Date()
        guard now.timeIntervalSince(lastResendCheck) > 30 else { return }
        lastResendCheck = now
        for i in data.stories.indices {
            let story = data.stories[i]
            guard story.author == "me", story.isLive, var delivery = story.delivery, delivery.resends < Self.storyRetry.count,
                  now.timeIntervalSince(delivery.last ?? story.date) >= Self.storyRetry[delivery.resends] else { continue }
            // Still going out for the first time (or again): sending it again would only double the load.
            guard outboxCopies(of: story.id) == 0, storyBacklog[story.id] == nil else { continue }
            // Not a try used up while its picture or clip can't be read.
            guard mediaIsReadable(story) else { continue }
            let waiting = audience(of: story).filter { !delivery.confirmed.contains($0.fingerprint) }
            delivery.last = now
            // Everyone has it: nothing left to do for this one.
            delivery.resends = waiting.isEmpty ? Self.storyRetry.count : delivery.resends + 1
            data.stories[i].delivery = delivery
            // A video's clip is heavy: it goes again only the first couple of times.
            fanOut(story, to: waiting.map { ($0, delivery.resends <= 2) })
        }
    }

    /// `loops` makes a video story play again from the start when it ends, for you and for everyone who sees it.
    func postStory(_ style: StoryStyle, audience: StoryAudience = .everyone, lifetime: TimeInterval = StoryLifetime.day.rawValue,
                   loops: Bool = false) {
        var story = Story(author: "me", style: style)
        story.persona = activePersona
        story.audience = audience
        story.lifetime = lifetime
        if case .video = style, loops { story.loops = true }
        story.delivery = StoryDelivery()
        data.storyChoices[choiceKey(activePersona)] = StoryChoice(audience: audience, lifetime: lifetime)
        story = keptInPool(story)
        withAnimation(.snappy) { data.stories.insert(story, at: 0) }
        fanOut(story, to: self.audience(of: story).map { ($0, true) })
        trackUpload(of: story.id)
        save()
    }

    /// Remembers a story was taken back, keeping only the newest thousand: a contact can send as many removals as
    /// they like.
    private func noteRemoved(_ key: String) {
        removedStories[key] = Date()
        if removedStories.count > 1000 {
            for old in removedStories.sorted(by: { $0.value < $1.value }).prefix(removedStories.count - 1000) { removedStories[old.key] = nil }
        }
    }

    /// Sends the stories you still have up to someone who has just become a contact, if they're in each one's
    /// audience. Otherwise they'd only ever see stories posted after they arrived.
    private func shareStories(with contact: Contact) {
        guard !contact.isSelf, !contact.hidden else { return }
        for story in data.stories where story.author == "me" && story.isLive && story.persona == contact.persona
            && story.shownTo.includes(contact.fingerprint) {
            sendStory(story, to: contact, withClip: true)
        }
    }

    /// Changes a story you posted: its words, who sees it and how long it lasts (from when it was posted). A photo
    /// or clip stays the same one. People taken out of the audience lose it, and everyone in it gets the new version.
    func editStory(_ id: Story.ID, style: StoryStyle, audience: StoryAudience, lifetime: TimeInterval, loops: Bool = false) {
        guard let i = data.stories.firstIndex(where: { $0.id == id && $0.author == "me" }) else { return }
        let before = self.audience(of: data.stories[i])
        if case .video = data.stories[i].style { data.stories[i].loops = loops ? true : nil }
        switch (data.stories[i].style, style) {
        case let (.image(photo, _), .image(_, caption)): data.stories[i].style = .image(photo, caption: caption)
        case let (.video(clip, _), .video(_, caption)): data.stories[i].style = .video(clip, caption: caption)
        case (.text, .text): data.stories[i].style = style
        default: break
        }
        data.stories[i].audience = audience
        data.stories[i].lifetime = lifetime
        data.storyChoices[choiceKey(data.stories[i].persona)] = StoryChoice(audience: audience, lifetime: lifetime)
        if data.stories[i].delivery != nil { data.stories[i].delivery = StoryDelivery() }
        let story = data.stories[i]
        let after = self.audience(of: story)
        for c in before where !after.contains(where: { $0.fingerprint == c.fingerprint }) { enqueue(.storyRemoved(id: id), to: c) }
        storyBacklog[id] = nil
        fanOut(story, to: after.map { c in (c, !before.contains { $0.fingerprint == c.fingerprint }) })
        trackUpload(of: id)
        save()
    }

    func deleteStory(_ id: Story.ID) {
        guard let story = data.stories.first(where: { $0.id == id && $0.author == "me" }) else { return }
        eraseClips(of: [story])
        withAnimation(.snappy) { data.stories.removeAll { $0.id == id } }
        dropUnsent(story: id)
        noteRemoved("me|\(id)")
        for c in audience(of: story) { enqueue(.storyRemoved(id: id), to: c) }
        save()
    }

    /// The first time you see someone's story, they're told (never from a one-time chat).
    /// The receipt is tried again until their app confirms it reached them.
    func markSeen(_ id: Story.ID, persona: UUID?) {
        guard let i = data.stories.firstIndex(where: { $0.id == id && $0.persona == persona }), !data.stories[i].seen else { return }
        data.stories[i].seen = true
        if data.stories[i].author != "me", canReportView(of: data.stories[i]) {
            data.stories[i].viewReport = StoryViewReport(last: Date())
            sendViewReport(id, author: data.stories[i].author, persona: data.stories[i].persona)
        }
        save()
    }

    /// Whether a view of this story can be reported: never with read receipts off, from a one-time chat, or to a hidden contact.
    private func canReportView(of story: Story) -> Bool {
        // A view is a read receipt for a story: with those off, none is sent.
        guard data.security.readReceipts else { return false }
        guard data.personas.first(where: { $0.id == story.persona })?.oneTimeChat != true else { return false }
        return contact(story.author, in: story.persona).map { !$0.hidden } ?? false
    }

    private func sendViewReport(_ id: UUID, author: String, persona: UUID?) {
        guard let c = contact(author, in: persona) else { return }
        enqueue(.storyViewed(id: id), to: c)
    }

    /// How long after a view receipt was last sent to try again. A lost one (a relay restart empties what it holds)
    /// would otherwise leave the author's list wrong for good. Six tries, then it's left; the story runs out anyway.
    private static let viewRetry: [TimeInterval] = [60, 2 * 60, 5 * 60, 15 * 60, 3600, 3 * 3600]
    @ObservationIgnored private var lastViewRetryCheck = Date.distantPast

    private func resendUnconfirmedViews() {
        let now = Date()
        guard now.timeIntervalSince(lastViewRetryCheck) > 30 else { return }
        lastViewRetryCheck = now
        for i in data.stories.indices {
            let story = data.stories[i]
            guard story.author != "me", story.isLive, var report = story.viewReport, !report.confirmed,
                  report.resends < Self.viewRetry.count,
                  now.timeIntervalSince(report.last ?? story.date) >= Self.viewRetry[report.resends],
                  !storyViewQueued(story.id) else { continue }
            // The chat can't carry one now (the contact was hidden, say): nothing more to send.
            guard canReportView(of: story) else {
                data.stories[i].viewReport = nil
                continue
            }
            report.resends += 1
            report.last = now
            data.stories[i].viewReport = report
            sendViewReport(story.id, author: story.author, persona: story.persona)
        }
    }

    /// Whether a view receipt for this story is still waiting to go out somewhere.
    private func storyViewQueued(_ id: Story.ID) -> Bool {
        let waiting = data.contacts.contains { $0.devices.contains { $0.pending.contains { $0.payload.storyViewID == id } } }
        return waiting || data.outbox.contains { $0.viewReport == id }
    }

    /// How many copies of a story were waiting to go out when it was posted or last changed.
    private var storyUploadTotal: [Story.ID: Int] = [:]

    /// The people a story hasn't been queued for yet, and about how many copies each takes.
    private struct StoryBacklog { var targets: [StoryTarget]; var perContact = 1 }
    /// Sealing a story for everyone at once piles hundreds of megabytes into the outbox, and every save then wrote all
    /// of it out again, which starved the rest of the app. So it is queued for a few people at a time, as the earlier
    /// copies go. Who is left is saved with the story (`StoryDelivery.left`), so closing the app part-way loses nobody.
    @ObservationIgnored private var storyBacklog: [Story.ID: StoryBacklog] = [:]
    /// Copies of one story to hold in the outbox before queueing it for more people.
    private static let storyOutboxLimit = 12

    private func fanOut(_ story: Story, to targets: [(Contact, Bool)]) {
        storyBacklog[story.id] = StoryBacklog(targets: targets.map {
            StoryTarget(fingerprint: $0.0.fingerprint, persona: $0.0.persona, withClip: $0.1)
        })
        let queued = drainStoryBacklog(story.id)
        if queued > 0 { storyBacklog[story.id]?.perContact = max(1, unsentCopies(of: story.id) / queued) }
        noteBacklog(story.id)
    }

    /// Writes who a story is still to be queued for into the story itself, where it's saved.
    private func noteBacklog(_ id: Story.ID) {
        guard let i = data.stories.firstIndex(where: { $0.id == id }), data.stories[i].delivery != nil else { return }
        let left = storyBacklog[id].map(\.targets)
        if data.stories[i].delivery?.left != left { data.stories[i].delivery?.left = left }
    }

    /// Stories that were still going out when Pulshade was last closed carry on from where they stopped.
    private func resumeStoryUploads() {
        for story in data.stories where story.author == "me" && storyBacklog[story.id] == nil {
            guard let left = story.delivery?.left, !left.isEmpty else { continue }
            guard story.isLive else { noteBacklog(story.id); continue }
            storyBacklog[story.id] = StoryBacklog(targets: left)
            let queued = drainStoryBacklog(story.id)
            if queued > 0 { storyBacklog[story.id]?.perContact = max(1, unsentCopies(of: story.id) / queued) }
            noteBacklog(story.id)
            trackUpload(of: story.id)
        }
        // And those with nobody left to queue for, whose last copies were still waiting to be sent.
        for story in data.stories where story.author == "me" && storyUploadTotal[story.id] == nil && isUploading(story.id) {
            trackUpload(of: story.id)
        }
    }

    /// How far the stories going out now have got, all of them together, 0...1. Nil when none is.
    private var storyUploadProgress: Double? {
        var (total, left) = (0, 0)
        for (id, n) in storyUploadTotal where isUploading(id) {
            let waiting = unsentCopies(of: id) + backlogCopies(of: id)
            total += max(n, waiting)
            left += waiting
        }
        return total > 0 && left > 0 ? 1 - Double(left) / Double(total) : nil
    }

    /// While a story is going out, an iPhone doesn't sleep with Pulshade in front, and iOS is asked to let the upload
    /// carry on if you leave. Called whenever an upload starts, and on every beat after.
    private func tendStoryUpload() {
        #if os(iOS)
        let progress = phase == .unlocked ? storyUploadProgress : nil
        let inFront = backgroundedAt == nil
        let awake = progress != nil && inFront
        if UIApplication.shared.isIdleTimerDisabled != awake { UIApplication.shared.isIdleTimerDisabled = awake }
        guard let progress else {
            if BackgroundUpload.isWanted {
                BackgroundUpload.finish()
                // Nothing more to send, and nobody looking: as when the app leaves the screen with nothing going out.
                if !inFront { RelayClient.closeAll() }
            }
            return
        }
        if inFront, !BackgroundUpload.isWanted {
            BackgroundUpload.onEnded = { [weak self] in
                guard let self, self.backgroundedAt != nil else { return }
                self.save()
                RelayClient.closeAll()
            }
            // What iOS shows outside the app says no more than a notification would.
            let hidden = data.security.notificationContent == .hidden
            BackgroundUpload.begin(title: hidden ? "Uploading" : "Posting your story", subtitle: hidden ? "In progress" : "Sending it to your friends")
        }
        BackgroundUpload.report(progress)
        #endif
    }

    /// Queues stories for more people while there's room. Returns how many people it queued for.
    @discardableResult
    private func drainStoryBacklog(_ only: Story.ID? = nil) -> Int {
        var queued = 0
        for id in Array(storyBacklog.keys) where only == nil || only == id {
            guard var entry = storyBacklog[id], let story = data.stories.first(where: { $0.id == id }) else {
                storyBacklog[id] = nil
                continue
            }
            // Its picture or clip is here but can't be read now (an iPhone that has locked): nobody is passed over for it.
            if !mediaIsReadable(story), hasMedia(story.mediaFile) { continue }
            while let target = entry.targets.first, outboxCopies(of: id) < Self.storyOutboxLimit {
                entry.targets.removeFirst()
                guard let i = contactIndex(target.fingerprint, target.persona) else { continue }
                sendStory(story, to: data.contacts[i], withClip: target.withClip)
                queued += 1
            }
            storyBacklog[id] = entry.targets.isEmpty ? nil : entry
            noteBacklog(id)
        }
        return queued
    }

    /// Copies still to be queued, counted in copies.
    private func backlogCopies(of id: Story.ID) -> Int {
        guard let entry = storyBacklog[id] else { return 0 }
        return entry.targets.count * entry.perContact
    }

    /// Copies of a story not yet handed to the relay: still waiting for a session, or sealed and queued.
    private func unsentCopies(of id: Story.ID) -> Int {
        let waiting = data.contacts.reduce(0) { n, c in
            n + c.devices.reduce(0) { $0 + $1.pending.filter { $0.payload.storyID == id }.count }
        }
        // A video's clip can be uploading to the relay while the small story copies have already gone. It is
        // part of the upload, and counting it keeps the progress (and iOS's background permission) alive.
        return waiting + data.outbox.filter { $0.story == id }.count + (clipUploads[id] == nil ? 0 : 1)
    }

    /// A story that's over (its time ran out, or you deleted it) stops going out: the copies still waiting to be
    /// sent, sealed or not, are let go rather than uploaded for nobody to watch. One that's part-way up the wire
    /// finishes; whoever gets it drops it as expired or removed.
    private func dropUnsent(story id: Story.ID) {
        storyBacklog[id] = nil
        noteBacklog(id)
        storyUploadTotal[id] = nil
        // A clip still going up for a story that's over is of no use to anyone.
        clipUploads[id]?.cancel()
        clipUploads[id] = nil
        clipWaiting[id] = nil
        if data.outbox.contains(where: { $0.story == id && !sendingIDs.contains($0.id) }) {
            data.outbox.removeAll { $0.story == id && !sendingIDs.contains($0.id) }
        }
        for c in data.contacts.indices {
            for d in data.contacts[c].devices.indices where data.contacts[c].devices[d].pending.contains(where: { $0.payload.storyID == id }) {
                data.contacts[c].devices[d].pending.removeAll { $0.payload.storyID == id }
            }
        }
    }

    private func trackUpload(of id: Story.ID) {
        let n = unsentCopies(of: id) + backlogCopies(of: id)
        if n > 0 { storyUploadTotal[id] = n } else { storyUploadTotal[id] = nil }
        markUploadedIfDone(id)
        tendStoryUpload()
    }

    /// Copies of a story sealed and waiting in the outbox. Not those still waiting for a session with someone: they
    /// can't go until that person is reachable, which isn't up to the upload.
    private func outboxCopies(of id: Story.ID) -> Int { data.outbox.filter { $0.story == id }.count }

    /// Once nothing of a story is left in the outbox, its upload is over for good. The sends that come later, to
    /// people who never confirmed, happen quietly.
    private func markUploadedIfDone(_ id: Story.ID) {
        guard outboxCopies(of: id) == 0, storyBacklog[id] == nil,
              clipUploads[id] == nil, (clipWaiting[id] ?? []).isEmpty,
              let i = data.stories.firstIndex(where: { $0.id == id }),
              data.stories[i].delivery != nil, data.stories[i].delivery?.uploaded != true else { return }
        data.stories[i].delivery?.uploaded = true
        storyUploadTotal[id] = nil
    }

    /// Whether copies of a story are still waiting to go out. Unlike the progress, this holds after a restart.
    func isUploading(_ id: Story.ID) -> Bool {
        guard let story = data.stories.first(where: { $0.id == id }), story.author == "me",
              story.delivery != nil, story.delivery?.uploaded != true else { return false }
        return outboxCopies(of: id) > 0 || storyBacklog[id] != nil
            || clipUploads[id] != nil || !(clipWaiting[id] ?? []).isEmpty
    }

    /// How far a story you posted has got to its audience, 0...1, or nil once it's all gone (or never needed to).
    func uploadProgress(of id: Story.ID) -> Double? {
        guard let total = storyUploadTotal[id], data.stories.first(where: { $0.id == id })?.delivery?.uploaded != true else { return nil }
        let left = unsentCopies(of: id) + backlogCopies(of: id)
        guard left > 0 else { return nil }
        return 1 - Double(left) / Double(max(total, left))
    }

    /// Your stories on screen: any still going out, and whether any has yet to be viewed by anyone.
    var storyUpload: Double? {
        let all = myStories.compactMap { uploadProgress(of: $0.id) }
        return all.isEmpty ? nil : all.reduce(0, +) / Double(all.count)
    }

    var hasUnviewedStory: Bool {
        myStories.contains { ($0.viewers ?? [:]).isEmpty && !audience(of: $0).isEmpty }
    }

    /// A story audience in a few words: "All contacts", "3 people", "All except 2".
    func summary(of audience: StoryAudience) -> String {
        let known = Set(visibleContacts.map(\.fingerprint))
        let count = audience.people.filter(known.contains).count
        switch audience {
        case .everyone: return "All contacts"
        case .only: return count == 1 ? "1 person" : "\(count) people"
        case .except: return count == 0 ? "All contacts" : "All except \(count)"
        }
    }

    /// Who viewed one of your stories, most recent first.
    func viewers(of id: Story.ID) -> [(fingerprint: String, at: Date)] {
        guard let story = data.stories.first(where: { $0.id == id && $0.author == "me" }) else { return [] }
        return (story.viewers ?? [:]).map { ($0.key, $0.value) }.sorted { $0.at > $1.at }
    }

    /// Someone's stories, from the first one you haven't watched, if there's any you haven't: what tapping their
    /// glowing picture plays. Nil when they have none live or you've watched them all.
    func unwatchedReel(of author: String) -> StoryReel? {
        guard !author.isEmpty, author != "me", data.stories.contains(where: { $0.author == author && !$0.seen }) else { return nil }
        let live = data.stories.filter { $0.author == author && $0.isLive && $0.persona == activePersona && isFriend(author, $0.persona) }
            .sorted { $0.date < $1.date }
        guard let first = live.firstIndex(where: { !$0.seen }) else { return nil }
        return StoryReel(stories: live, start: first)
    }

    /// Set to play someone's story from anywhere in the app. `MainView` shows it.
    var storyToOpen: StoryReel?

    /// Oldest first, the order they play in.
    var myStories: [Story] { data.stories.filter { $0.author == "me" && $0.isLive && $0.isReady && $0.persona == activePersona }.sorted { $0.date < $1.date } }

    /// Whether stories from someone are shown: only a friend's, never from someone you only share a group with.
    private func isFriend(_ fingerprint: String, _ persona: UUID?) -> Bool {
        contact(fingerprint, in: persona).map { !$0.hidden && !$0.awaitingAcceptance } ?? false
    }

    /// Other people's live stories, newest author first.
    var friendStories: [(author: String, stories: [Story])] {
        // A video still arriving is listed too, shown as loading, so a stalled one doesn't just look missing.
        let live = data.stories.filter { $0.author != "me" && $0.isLive && $0.persona == activePersona && isFriend($0.author, $0.persona) }
        let grouped = Dictionary(grouping: live, by: \.author)
        return grouped.map { ($0.key, $0.value.sorted { $0.date < $1.date }) }
            .sorted { ($0.stories.last?.date ?? .distantPast) > ($1.stories.last?.date ?? .distantPast) }
    }

    // MARK: Personas

    var activePersona: UUID? { data.activePersona }
    private var identityCache: [UUID: Identity] = [:]

    /// The keys for one of your personas. Nil is your main identity.
    /// This device's own keys and their card signed by the account, by persona ("main" for the main identity). Memory only.
    @ObservationIgnored private var deviceKeyCache: [String: (key: DeviceKey, card: DeviceKeyCard)] = [:]

    /// The seed of this device's own keys. A new one where the data file has none, or none this device's Keychain opens
    /// (a file brought from another device, or one restored from the backup): to everyone, that's a new device.
    private func deviceSeed() -> Data? {
        if let sealed = data.deviceKey, let seed = vault.openDeviceSeed(sealed) { return seed }
        let seed = Data.random(32)
        guard let sealed = try? vault.sealDeviceSeed(seed) else { return nil }
        data.deviceKey = sealed
        deviceKeyCache = [:]
        // Spares left on the relay were signed by the keys this replaces: none may be finished in their name from here
        // (this data may have been copied from another device). They're erased, and new ones made with the new keys.
        for c in data.contacts where c.spare != nil || c.moreSpares != nil || c.oldSpares != nil { withdrawSpare(for: c) }
        save()
        return seed
    }

    /// This device's own keys as one persona uses them, and their card, signed by that persona for this device's id.
    func deviceKey(for persona: UUID?) -> (key: DeviceKey, card: DeviceKeyCard)? {
        let tag = persona?.uuidString ?? "main"
        if let cached = deviceKeyCache[tag] { return cached }
        guard let me = me(persona), let seed = deviceSeed(), let key = try? DeviceKey(seed: seed, persona: persona),
              let card = try? key.card(account: me, device: deviceID(for: persona)) else { return nil }
        deviceKeyCache[tag] = (key, card)
        return (key, card)
    }

    /// A new ask for keys from `persona` to the account with signing key `to`, signed by this device's own keys.
    private func signedHandshake(persona: UUID?, to: Data, context: HandshakeContext) -> (PendingHandshake, SessionInit)? {
        guard let me = me(persona), var (pending, request) = try? Handshake.start(),
              let mine = deviceKey(for: persona), let signed = signedAsk(request, persona: persona, to: to, context: context)
        else { return nil }
        pending.pin = mine.card.pin
        return (pending, signed)
    }

    /// An ask for keys signed by this device's own keys, for the way in it's sent by.
    private func signedAsk(_ request: SessionInit, persona: UUID?, to: Data, context: HandshakeContext) -> SessionInit? {
        guard let me = me(persona), let mine = deviceKey(for: persona) else { return nil }
        let parties = HandshakeParties(from: me.card.signing, to: to, device: deviceID(for: persona))
        return try? Handshake.signed(request, by: mine.key, card: mine.card, parties, context: context)
    }

    /// Who a handshake signed by contact `i`'s device `device` is between.
    private func theirParties(contact i: Int, device: Data) -> HandshakeParties? {
        guard let me = me(data.contacts[i].persona) else { return nil }
        return HandshakeParties(from: data.contacts[i].signingKey, to: me.card.signing, device: device)
    }

    /// The post-quantum keys that sign contact `i`'s devices: theirs as pinned, or your own account's.
    private func accountPQ(contact i: Int) -> PQPin? {
        data.contacts[i].pq ?? (data.contacts[i].isSelf ? me(data.contacts[i].persona)?.pq.pin : nil)
    }

    /// The pin of the keys contact `i`'s device `device` signed an ask with, if they check out. Nil: not taken.
    private func askerPin(_ request: SessionInit, contact i: Int, device: Data, context: HandshakeContext) -> Data? {
        guard let pq = accountPQ(contact: i), let parties = theirParties(contact: i, device: device) else { return nil }
        return Handshake.devicePin(of: request, parties, accountPQ: pq, context: context)
    }

    /// The pin of the keys contact `i`'s device `device` signed its answer to `pending` with, if they check out.
    private func answererPin(_ answer: SessionAccept, to pending: PendingHandshake, contact i: Int, device: Data) -> Data? {
        guard let pq = accountPQ(contact: i), let parties = theirParties(contact: i, device: device),
              let kem = pending.publicKem, let mine = pending.pin else { return nil }
        return Handshake.devicePin(of: answer, parties, accountPQ: pq, askKem: kem, askerPin: mine)
    }

    /// Pins the keys a device of contact `i` proved in a handshake. Keys other than the ones pinned make it a new device,
    /// whatever its id: a friend's is said in the chat and held when you ask before new devices; one of your own is listed
    /// as one to check, as when a device you didn't approve introduces itself.
    /// A first pin where a session was already running is announced too: the keys that session was opened with were never
    /// pinned, so nothing says these belong to the same device.
    private func pinDeviceKey(_ pin: Data, contact i: Int, device d: Int) {
        let old = data.contacts[i].devices[d].keyPin
        guard old != pin else { return }
        let replacing = old == nil && data.contacts[i].devices[d].session != nil
        data.contacts[i].devices[d].keyPin = pin
        let isSelf = data.contacts[i].isSelf
        if old != nil || replacing {
            if isSelf {
                data.contacts[i].devices[d].unconfirmed = true
            } else {
                let hold = holdsNewDevices(contact: i, vouched: vouchedPins.contains(vouchKey(contact: i, pin: pin)))
                if hold { data.contacts[i].devices[d].unconfirmed = true }
                noteNewDevice(of: data.contacts[i], held: hold)
            }
        }
        // Your other devices pin it too.
    }

    func me(_ persona: UUID?) -> Identity? {
        guard let persona else { return identity }
        if let cached = identityCache[persona] { return cached }
        guard let seed = data.personas.first(where: { $0.id == persona })?.seed,
              let made = try? Identity(seed: seed) else { return nil }
        identityCache[persona] = made
        return made
    }

    func profile(for persona: UUID?) -> Profile {
        guard let persona else { return data.profile }
        return data.personas.first { $0.id == persona }?.profile ?? Profile()
    }

    func setProfile(_ profile: Profile, for persona: UUID?) {
        var profile = profile
        profile.format = profileFormat
        if let persona {
            guard let i = data.personas.firstIndex(where: { $0.id == persona }) else { return }
            data.personas[i].profile = profile
        } else {
            data.profile = profile
        }
    }

    var activeProfile: Profile { profile(for: activePersona) }

    /// Everyday personas. Burners live with their chats instead.
    var personas: [Persona] { data.personas.filter { !$0.isBurner } }

    /// How many everyday personas an account can make, besides the main identity. Burners don't count.
    static let personaLimit = 4

    var canAddPersona: Bool { personas.count < Self.personaLimit }

    var myFingerprints: Set<String> {
        Set(([identity] + data.personas.map { me($0.id) }).compactMap { $0?.fingerprint })
    }

    /// True for your own account or one of your personas, on any of your linked devices.
    func isMine(_ fingerprint: String) -> Bool { myFingerprints.contains(fingerprint) }

    func isBurner(_ persona: UUID?) -> Bool { burner(persona) != nil }

    func burner(_ persona: UUID?) -> Persona? {
        guard let persona else { return nil }
        return data.personas.first { $0.id == persona && $0.isBurner }
    }

    func switchPersona(_ id: UUID?) {
        guard id == nil || data.personas.contains(where: { $0.id == id }) else { return }
        if data.security.onlineStatus, id != data.activePersona { sendPresence(false) }
        presenceDue = [:]
        openConversation = nil
        let changed = id != data.activePersona
        withAnimation(.smooth(duration: 0.4)) { data.activePersona = id }
        if changed {
            let profile = profile(for: id)
            personaFlash = PersonaFlash(name: profile.displayName, avatar: profile.avatar,
                                        seed: me(id)?.fingerprint ?? "", isMain: id == nil)
        }
        save()
    }

    /// Before a chat is shown: switches to the persona it belongs to, so the screen never shows one identity while the
    /// chat sends as another (a notification or a link can open any persona's chat).
    func becomeOwner(of id: Conversation.ID) {
        guard let convo = conversation(id), !belongsHere(convo) else { return }
        switchPersona(convo.persona)
    }

    /// Whether a chat may be shown while the active persona is in use: its own chats, and the ones every persona lists
    /// (burners', which carry their own name and timer, and Announcements).
    func belongsHere(_ convo: Conversation) -> Bool {
        convo.persona == data.activePersona || isBurner(convo.persona) || convo.isAnnouncements
    }

    /// Moves to the next everyday persona, going round through your main account. Does nothing with only one account.
    func switchToNextPersona() {
        let order: [UUID?] = [nil] + personas.map { $0.id }
        guard order.count > 1 else { return }
        let here = order.firstIndex { $0 == data.activePersona } ?? -1
        switchPersona(order[(here + 1) % order.count])
    }

    @discardableResult
    func createPersona(name: String) -> Persona? {
        guard canAddPersona else { return nil }
        let persona = Persona(seed: Identity.generate().seed,
                              profile: Profile(name: name, color: Int.random(in: 0..<Signature.colors.count)))
        withAnimation(.snappy) { data.personas.append(persona) }
        save()
        return persona
    }

    /// Removes a persona and everything that belongs to it.
    func deletePersona(_ id: UUID) {
        if data.activePersona == id { data.activePersona = nil }
        if let open = openConversation, conversation(open)?.persona == id { openConversation = nil }
        // Its files and video clips on the relay are erased too.
        for convo in data.conversations where convo.persona == id { eraseFiles(in: convo.messages) }
        eraseClips(of: data.stories.filter { $0.persona == id })
        withAnimation(.snappy) {
            data.conversations.removeAll { $0.persona == id }
            data.contacts.removeAll { $0.persona == id }
            data.invites.removeAll { $0.persona == id }
            data.stories.removeAll { $0.persona == id }
            data.personas.removeAll { $0.id == id }
        }
        identityCache[id] = nil
        save()
    }

    // MARK: Public profiles & requests

    /// `publicName`: the name is a group's or channel's (`PublicNameCard`), checked and kept for `openFoundPublicName`.
    enum DirectoryError: Error { case invalidHandle, taken, reserved, held, full, unreachable, invalid, publicName }

    /// Requests waiting for the active persona.
    var requests: [FriendRequest] { data.requests.filter { $0.persona == activePersona } }
    /// Invites to be friends from people you share a group with, for the persona in use.
    var groupFriendInvites: [GroupFriendInvite] { data.friendInvites.filter { $0.persona == activePersona } }

    /// Requests you've sent that haven't been answered yet.
    var sentRequests: [Contact] { data.contacts.filter { $0.awaitingAcceptance && $0.persona == activePersona } }

    /// The reusable mailbox behind a persona's public profile: the same on every device with the account, since it's
    /// worked out from the account itself. One it replaces (another handle's, or a random one from before) is still
    /// read for a week, for requests already on their way.
    private func publicInvite(for persona: UUID?, handle: String, me: Identity) -> OpenInvite {
        let key = me.publicInboxKey(handle: handle)
        // Every handle in use keeps its request mailbox; only ones no longer in use are wound down.
        let inUse = Set(profile(for: persona).activeHandles.map { me.publicInboxKey(handle: $0) } + [key])
        retirePublicInvites(of: persona, except: inUse)
        if let i = data.invites.firstIndex(where: { $0.receiveKey == key }) {
            data.invites[i].retiresAt = nil
            return data.invites[i]
        }
        let invite = OpenInvite(receiveKey: key, persona: persona, isPublic: true)
        data.invites.append(invite)
        return invite
    }

    private func retirePublicInvites(of persona: UUID?, except keys: Set<Data>) {
        for i in data.invites.indices where data.invites[i].isPublic && data.invites[i].persona == persona
            && !keys.contains(data.invites[i].receiveKey) && data.invites[i].retiresAt == nil {
            data.invites[i].retiresAt = Date().addingTimeInterval(7 * 24 * 3600)
        }
    }

    /// Lists a profile again if its listing still points at a mailbox from before they were worked out from the
    /// account, which another copy of it (one recovered elsewhere, say) may have left nobody reading. Once per
    /// persona, each after its own random wait, so the relay doesn't see them all arrive together.
    private func relistStrandedProfiles() {
        for persona in [nil] + data.personas.filter({ !$0.isBurner }).map(\.id) {
            guard let handle = profile(for: persona).handle, let me = me(persona),
                  !data.invites.contains(where: { $0.receiveKey == me.publicInboxKey(handle: handle) }) else { continue }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(persona == nil ? Double.random(in: 5...30) : Double.random(in: 60...900)))
                guard let self, self.phase == .unlocked else { return }
                await self.republish(persona)
                self.save()
            }
        }
    }

    func signedEntry(handle: String, persona: UUID?) throws -> RelayClient.DirectoryEntry {
        guard let me = me(persona) else { throw DirectoryError.invalid }
        let invite = publicInvite(for: persona, handle: handle, me: me)
        let profile = profile(for: persona)
        var card = DirectoryProfile(handle: handle, name: profile.name, bio: profile.bio ?? "", avatar: profile.avatar,
                                    banner: profile.banner, color: profile.color, signingKey: me.card.signing, agreementKey: me.card.agreement,
                                    sendID: Mailbox.sendID(for: invite.receiveKey), relay: invite.relay)
        card.links = Self.sharedLinks(profile)
        card.notes = Self.sharedNotes(profile)
        // Every handle in use shows the others too, but for the ones kept off the profile: those are named nowhere,
        // and name nothing themselves.
        let quiet = profile.quietHandles ?? []
        let others = quiet.contains(handle) ? [] : profile.activeHandles.filter { $0 != handle && !quiet.contains($0) }
        card.moreHandles = others.isEmpty ? nil : others
        let blob = try JSONEncoder.pulshade.encode(card)
        let updated = directoryStamp(handle)
        let message = Data("pulshade.dir.v1".utf8) + Data(handle.utf8) + withUnsafeBytes(of: updated.bigEndian) { Data($0) } + blob
        let sig = try me.signingKey.signature(for: message)
        return .init(key: me.card.signing.base64EncodedString(), blob: blob.base64EncodedString(),
                     sig: sig.base64EncodedString(), updated: updated)
    }

    /// The time a directory entry says it was made, in the milliseconds the relay counts in: the relay's clock (not this
    /// device's, which can say where in the world it is set, or how far off it runs), rounded up to the whole minute, so
    /// anyone who looks a handle up learns only the minute it last changed. One made within the same minute as the last
    /// (for any handle: handles are listed newest first) counts a minute on, so each is still newer than the one before.
    func directoryStamp(_ handle: String, now: Date = RelayClock.now) -> UInt64 {
        let minute: UInt64 = 60_000
        let ms = UInt64(max(0, now.timeIntervalSince1970) * 1000)
        var stamp = (ms + minute - 1) / minute * minute
        if stamp <= lastDirectoryStamp { stamp = lastDirectoryStamp + minute }
        lastDirectoryStamp = stamp
        return stamp
    }
    /// The last stamp given to a directory entry. Memory only.
    @ObservationIgnored private var lastDirectoryStamp: UInt64 = 0

    /// Lists the active persona under @handle so anyone who knows it can send a request. The first handle becomes
    /// the main one; a second or third is in use alongside it (up to `maxHandles`, counting any kept for you).
    func publishProfile(handle raw: String) async throws {
        guard let handle = DirectoryProfile.validHandle(raw) else { throw DirectoryError.invalidHandle }
        guard let client = client(nil, lane: Self.directoryLane(activePersona)) else { throw DirectoryError.unreachable }
        let persona = activePersona
        do {
            try await claimOwn(handle, persona: persona, on: client)
        } catch RelayClient.DirectoryError.taken {
            throw DirectoryError.taken
        } catch RelayClient.DirectoryError.reserved {
            throw DirectoryError.reserved
        } catch RelayClient.DirectoryError.held {
            throw DirectoryError.held
        } catch RelayClient.DirectoryError.full {
            throw DirectoryError.full
        } catch RelayClient.DirectoryError.unreachable {
            throw DirectoryError.unreachable
        } catch RelayClient.DirectoryError.invalid {
            // Anything else the relay said no with, a rate limit among them.
            throw DirectoryError.invalid
        }
        // Read after the wait, so nothing that changed the profile meanwhile is written over.
        var profile = profile(for: persona)
        if profile.handle == nil {
            profile.handle = handle
        } else if !profile.activeHandles.contains(handle) {
            profile.moreHandles = Array(((profile.moreHandles ?? []) + [handle]).prefix(Self.maxHandles - 1))
        }
        profile.updatedAt = Date()
        setProfile(profile, for: persona)
        save()
        // Contacts and the other handles' listings learn of it.
        shareProfileSoon(persona)
    }

    /// Makes one of the active persona's handles in use the main one, shown on its profile. The others stay in use.
    func makeMainHandle(_ handle: String) {
        let persona = activePersona
        var profile = profile(for: persona)
        guard profile.activeHandles.contains(handle), profile.handle != handle else { return }
        profile.moreHandles = profile.activeHandles.filter { $0 != handle }
        profile.handle = handle
        // The main one is the one a profile shows.
        profile.quietHandles = Self.quiet(profile.quietHandles, among: profile.moreHandles)
        profile.updatedAt = Date()
        setProfile(profile, for: persona)
        save()
        shareProfileSoon(persona)
    }

    /// The quiet handles that are still extra handles in use, or nil when there are none.
    private static func quiet(_ quiet: [String]?, among extras: [String]?) -> [String]? {
        let kept = (quiet ?? []).filter { (extras ?? []).contains($0) }
        return kept.isEmpty ? nil : kept
    }

    /// Shows one of the active persona's other handles on its profile, or keeps it off it. Kept off, contacts are no
    /// longer told of it and the other handles' listings stop naming it; its own listing names none of them. It still
    /// leads to the same profile for whoever knows it. The main handle is always shown.
    func showOnProfile(_ handle: String, _ shown: Bool) {
        let persona = activePersona
        var profile = profile(for: persona)
        guard (profile.moreHandles ?? []).contains(handle), handle != profile.handle else { return }
        let quiet = (profile.quietHandles ?? []).filter { $0 != handle } + (shown ? [] : [handle])
        guard Self.quiet(quiet, among: profile.moreHandles) != profile.quietHandles else { return }
        profile.quietHandles = Self.quiet(quiet, among: profile.moreHandles)
        profile.updatedAt = Date()
        setProfile(profile, for: persona)
        save()
        shareProfileSoon(persona)
    }

    /// Stops using one handle: it leaves the directory and is kept for this identity for three months (see
    /// `heldHandles`), and its request mailbox winds down. If it was the main one, the next in use takes over.
    func stopUsingHandle(_ handle: String) async {
        let persona = activePersona
        guard profile(for: persona).activeHandles.contains(handle) else { return }
        await release(handle, persona: persona)
        var profile = profile(for: persona)
        let left = profile.activeHandles.filter { $0 != handle }
        profile.handle = left.first
        profile.moreHandles = left.count > 1 ? Array(left.dropFirst()) : nil
        profile.quietHandles = Self.quiet(profile.quietHandles, among: profile.moreHandles)
        profile.updatedAt = Date()
        setProfile(profile, for: persona)
        if let me = me(persona) {
            if left.isEmpty {
                data.invites.removeAll { $0.isPublic && $0.persona == persona }
            } else {
                retirePublicInvites(of: persona, except: Set(left.map { me.publicInboxKey(handle: $0) }))
            }
        }
        save()
        shareProfileSoon(persona)
    }

    /// Takes the active persona out of the directory and stops reading its request mailbox.
    func unpublishProfile() async {
        let persona = activePersona
        guard profile(for: persona).handle != nil else { return }
        await releaseHandles(persona: persona, keeping: nil)
        data.invites.removeAll { $0.isPublic && $0.persona == persona }
        // Read after the wait, so nothing that changed the profile meanwhile is written over.
        var profile = profile(for: persona)
        profile.handle = nil
        profile.moreHandles = nil
        profile.quietHandles = nil
        profile.updatedAt = Date()
        setProfile(profile, for: persona)
        save()
        shareProfileSoon(persona)
    }

    private func release(_ handle: String, persona: UUID?) async {
        guard let me = me(persona), let client = client(nil, lane: Self.directoryLane(persona)) else { return }
        let ts = UInt64(RelayClock.now.timeIntervalSince1970)
        let message = Data("pulshade.dir.del.v1".utf8) + Data(handle.utf8) + withUnsafeBytes(of: ts.bigEndian) { Data($0) }
        guard let sig = try? me.signingKey.signature(for: message) else { return }
        // Letting go and listing again each count as a change of owner in the relay's record: the count is learned afresh.
        data.ownNameVersions?[Self.nameTag(handle)] = nil
        lettingGo.insert(handle)
        // Remembered for a month, by short hash: the record says the name was let go up to two days from now, and this
        // iPhone may read that much later, after taking the name back.
        var let_go = (data.nameLetGo ?? [:]).filter { Date().timeIntervalSince($0.value) < 30 * 86_400 }
        let_go[Self.nameTag(handle)] = Date()
        data.nameLetGo = let_go
        save()
        try? await client.release(handle, sig: sig.base64EncodedString(), ts: ts)
    }

    /// Burning: every handle the identity lists or holds stays unclaimable for a while, with nothing left on
    /// the relay to say whose it was.
    private func retireHandles(persona: UUID?) async {
        guard let me = me(persona), let client = client(nil, lane: Self.directoryLane(persona)) else { return }
        let ts = UInt64(RelayClock.now.timeIntervalSince1970)
        let key = me.card.signing
        let message = Data("pulshade.dir.retire.v1".utf8) + key + withUnsafeBytes(of: ts.bigEndian) { Data($0) }
        guard let sig = try? me.signingKey.signature(for: message) else { return }
        try? await client.retire(key: key.base64EncodedString(), sig: sig.base64EncodedString(), ts: ts)
    }

    /// Keeps a listed profile in step with name, picture and bio changes.
    private func republish(_ persona: UUID?) async {
        guard let client = client(nil, lane: Self.directoryLane(persona)) else { return }
        // Every handle in use shows the same profile.
        for handle in profile(for: persona).activeHandles {
            try? await claimOwn(handle, persona: persona, on: client)
        }
    }

    /// Lists `handle` for `persona`. Entries are stamped to the minute (`directoryStamp`), so one made on another of the
    /// account's devices (or before a restore) in the same minute can be as new as this one, which the relay turns away
    /// as stale: then this goes once more, stamped after the one the relay holds, if that one is this persona's own.
    private func claimOwn(_ handle: String, persona: UUID?, on client: RelayClient) async throws {
        let entry = try signedEntry(handle: handle, persona: persona)
        do {
            try await client.claim(handle, entry)
        } catch RelayClient.DirectoryError.taken {
            guard let held = try? await client.lookup(handle), held.key == entry.key, held.updated >= entry.updated else {
                throw RelayClient.DirectoryError.taken
            }
            lastDirectoryStamp = max(lastDirectoryStamp, held.updated)
            try await client.claim(handle, try signedEntry(handle: handle, persona: persona))
        }
    }

    /// Looks up exactly one handle and checks its signature. Nil if nobody has it. Searches go on the open persona's
    /// own lookup lane, so the relay doesn't see two personas' searches on one connection; `lane` picks another.
    func findProfile(_ raw: String, lane: String? = nil) async throws -> DirectoryProfile? {
        guard let handle = DirectoryProfile.validHandle(raw) else { throw DirectoryError.invalidHandle }
        // A search you make goes on a connection of its own, used once: the relay can't tell that two names were looked
        // up by the same person. A caller that names a lane (a contact's handle being checked) keeps it.
        let own = lane == nil ? Lanes.once("lookup") : nil
        defer { if let own { RelayClient.retire(lane: own) } }
        guard let client = client(nil, lane: lane ?? own ?? "lookup") else { throw DirectoryError.unreachable }
        let found: RelayClient.DirectoryEntry?
        let proof: NameProof?
        do { (found, proof) = try await client.lookupProved(handle) } catch { throw DirectoryError.unreachable }
        let backed = await nameBacked(handle, key: found.flatMap { Data(base64Encoded: $0.key) }, proof: proof, heads: recordHeads)
        // Only an answer the record contradicts is pointed out. One that couldn't be checked this time (no signal, a
        // relay that was restarting) changes nothing here and is checked again at the next lookup.
        if backed.ok == true { unbackedNames.remove(handle) } else if backed.ok == false { unbackedNames.insert(handle) }
        guard let entry = found else { return nil }
        if let profile = verified(entry, handle: handle), own != nil { noteSeen(profile) }
        guard let profile = verified(entry, handle: handle) else {
            // A group's or channel's public name, from the same pool of names.
            // Nothing is opened here: this runs in the background too (a contact's handle being checked), and only
            // someone who searched for it should see its screen (`openFoundPublicName`).
            if let card = PublicNameCard.verified(entry, handle: handle) {
                foundPublicNames[handle] = card
                throw DirectoryError.publicName
            }
            throw DirectoryError.invalid
        }
        return profile
    }

    // MARK: Watching names

    /// The relay hands out the key behind a username, and could hand out another. Two checks need nothing from it:
    /// a name you looked up before that now answers under a different key is pointed out, and this device asks for its
    /// own names now and then, on a connection of its own like any stranger would, and says so if the key isn't its own.
    static func nameTag(_ handle: String) -> String {
        Data(SHA256.hash(data: Data("pulshade.seen-name.v1|\(handle.lowercased())".utf8))).prefix(8).hex
    }
    static let seenNamesKept = 500

    /// Remembers who answered for a name you searched, and notes when that isn't who answered last time.
    func noteSeen(_ profile: DirectoryProfile) {
        let tag = Self.nameTag(profile.handle)
        var seen = data.seenNames ?? [:]
        if let before = seen[tag], before != profile.fingerprint { changedNames.insert(profile.handle) }
        guard seen[tag] != profile.fingerprint else { return }
        if seen.count >= Self.seenNamesKept, seen[tag] == nil, let any = seen.keys.randomElement() { seen[any] = nil }
        seen[tag] = profile.fingerprint
        data.seenNames = seen
        save()
    }

    /// Whether this name answered under a different key than the last time you looked it up (since Pulshade was opened).
    func nameChanged(_ profile: DirectoryProfile) -> Bool { changedNames.contains(profile.handle) }

    /// Asks the relay for each of this account's usernames, as a stranger would, and keeps a note of any that came back
    /// signed by another key. A name that isn't listed is left alone: it may have been let go, held or taken down.
    func auditOwnNames() {
        guard phase == .unlocked, isPrimary, !nameAuditing, Date() >= nextNameAudit else { return }
        nextNameAudit = Date().addingTimeInterval(.random(in: 20 * 3600...28 * 3600))
        var mine: [(handle: String, key: Data)] = []
        for persona in [nil] + data.personas.filter({ !$0.isBurner }).map(\.id) {
            guard let me = me(persona) else { continue }
            for handle in profile(for: persona).activeHandles { mine.append((handle, me.card.signing)) }
        }
        guard !mine.isEmpty else { return }
        nameAuditing = true
        Task { [weak self] in
            var wrong: [String] = [], right: [String] = []
            for (handle, key) in mine.shuffled() {
                try? await Task.sleep(for: .seconds(self?.trafficShaping == false ? 0 : Double.random(in: 5...90)))
                let lane = Lanes.once("lookup")
                defer { RelayClient.retire(lane: lane) }
                guard let self, let client = self.client(nil, lane: lane),
                      let looked = try? await client.lookupProved(handle), let entry = looked.entry,
                      let found = self.verified(entry, handle: handle) else { continue }
                guard found.signingKey == key else { wrong.append(handle); continue }
                right.append(handle)
                let backed = await self.nameBacked(handle, key: key, proof: looked.proof, heads: self.recordHeads)
                if let version = backed.version { self.noteOwnVersion(version, of: handle) }
            }
            guard let self else { return }
            self.nameAuditing = false
            self.settleNameAudit(wrong: wrong, right: right)
        }
    }

    func settleNameAudit(wrong: [String], right: [String]) {
        var alerts = Set(data.nameAlerts ?? [])
        alerts.formUnion(wrong)
        alerts.subtract(right)
        let next = alerts.isEmpty ? nil : alerts.sorted()
        guard next != data.nameAlerts else { return }
        data.nameAlerts = next
        save()
    }

    // MARK: The name record

    /// Fetches one page of the record's heads (`NameRecord.page`); nil when the relay can't be reached.
    typealias HeadsSource = (_ page: UInt64) async -> [NameEntry]?

    /// From the relay, on a connection of its own used once. Pages are the same for everyone, so asking for one says
    /// only roughly how long ago this device last looked, and nothing ties it to any of the device's identities.
    var recordHeads: HeadsSource {
        { [weak self] page in
            let lane = Lanes.once("lookup")
            defer { RelayClient.retire(lane: lane) }
            return try? await self?.client(nil, lane: lane)?.nameHeads(page: page)
        }
    }

    /// `unknown`: the relay didn't show how the head follows, or answered with an old one. `later`: this device is far
    /// behind and is catching up in the background. Neither is a pass.
    enum HeadCheck { case follows, broken, unknown, later }
    @ObservationIgnored private var headCatchingUp = false

    /// Takes a head the relay just gave, if it follows from the last one this device checked: every head in between is
    /// fetched and each has to name the one before. `.broken`, with a note kept for the person, when it doesn't;
    /// `.unknown` when the heads in between couldn't be fetched, which is never counted as a pass.
    @discardableResult
    func adoptHead(_ head: NameHead, heads: @escaping HeadsSource, again: Int = 0, patient: Bool = false) async -> HeadCheck {
        // Every head the relay hands out is signed with the record's key, which this app has built in.
        guard let new = head.seen, new.signed else { noteNameTrouble(.unproved); return .broken }
        guard let chain = data.nameChain, let mine = chain.last else {
            data.nameChain = [SeenHead(seq: new.seq, hash: new.hash, at: Date(), sig: new.sig)]
            save()
            return .follows
        }
        if new.seq == mine.seq {
            guard new.hash == mine.hash else {
                noteNameTrouble(.rewritten, mine: mine, theirs: new)
                return .broken
            }
            // Still the newest: noted, so a friend who stays ahead for days can be told from one who just got there first.
            data.nameChain?[chain.count - 1].at = Date()
            return .follows
        }
        if new.seq < mine.seq {
            // An older head than this device has. Two answers can cross on the way, so one it already holds is not
            // proof of anything wrong, but it is never a pass either: an old head could carry an old owner.
            if let had = chain.first(where: { $0.seq == new.seq }), had.hash != new.hash {
                noteNameTrouble(.rewritten)
                return .broken
            }
            return .unknown
        }
        // The relay keeps every head, so there is always a way from this device's to the newest. A gap no time away
        // explains is not followed.
        let (from, to) = (NameRecord.page(of: mine.seq), NameRecord.page(of: new.seq))
        guard to - from <= NameRecord.farPages else { noteNameTrouble(.unproved); return .broken }
        if !patient, to - from >= NameRecord.patientPages {
            if !headCatchingUp {
                headCatchingUp = true
                Task { [weak self] in
                    let caught = await self?.adoptHead(head, heads: heads, patient: true)
                    self?.headCatchingUp = false
                    // A newer head the relay signed and won't show the way to, time after time, is told like any other.
                    if caught == .unknown { self?.noteUnchecked() }
                }
            }
            return .later
        }
        // A page at a time, each checked and kept before the next is asked for: a long way is not held in memory, and
        // is not gone over again if it is cut short.
        var at = mine
        var anchor: NameEntry?
        for page in from...to {
            var part: [NameEntry]?
            for _ in 0..<3 where part == nil { part = await heads(page) }
            guard let part else { return .unknown }
            var run = part.filter { $0.head.seq >= at.seq && $0.head.seq <= new.seq }
            if let anchor, run.first?.head.seq == at.seq + 1 { run.insert(anchor, at: 0) }
            // The page this device's head ends: nothing on it to follow, only the head itself, which the next page starts from.
            if run.count == 1, page < to, let only = run.first, only.head.seq == at.seq {
                guard only.head.hash == at.hash else { noteNameTrouble(.rewritten); return .broken }
                anchor = only
                continue
            }
            // Short of the newest, a page is followed to its end. One the relay cut short shows nothing either way.
            guard let end = (page == to ? new : run.last?.head.seen), page == to || end.seq == (page + 1) * NameRecord.page else { return .unknown }
            guard NameRecord.joins(run, from: at, to: end) else { noteNameTrouble(.rewritten); return .broken }
            // Another check moved this device on, or the person dismissed a warning, while the page was on its way.
            guard let kept = data.nameChain, kept.last?.same(as: at) == true else {
                return again < 3 ? await adoptHead(head, heads: heads, again: again + 1, patient: patient) : .later
            }
            var next = kept + run.dropFirst().compactMap(\.head.seen)
            next[next.count - 1] = SeenHead(seq: end.seq, hash: end.hash, at: Date(), sig: end.sig)
            // Every change on the way has been checked to be exactly what its head says. Any of them that moved one of
            // this account's names to someone else is told to the person, however briefly it lasted.
            noteOwnChanges(in: Array(run.dropFirst()))
            // Friends' heads that were ahead are compared against every head just passed, before the older ones are let go.
            settleWaitingHeads(against: next)
            data.nameChain = Array(next.suffix(NameRecord.kept))
            save()
            (at, anchor) = (end, run.last)
        }
        return .follows
    }

    /// Checks a lookup's answer against the record: `key` is the key the listing came with, nil when nobody has the
    /// name. `ok` is true when the record backs the answer, false when it doesn't, nil when that couldn't be checked
    /// this time. Only true is a pass. `version` is the name's count of owners so far.
    func nameBacked(_ handle: String, key: Data?, proof: NameProof?, heads: @escaping HeadsSource) async -> (ok: Bool?, version: UInt64?) {
        // Every answer about a name comes with its path in the record. One without is not a relay from before: the
        // relay has kept the record since before this version of the app.
        guard let proof, let standing = proof.check(handle) else { noteNameTrouble(.unproved); return (false, nil) }
        switch await adoptHead(proof.head, heads: heads) {
        case .broken: return (false, nil)
        case .later: return (nil, nil)
        case .unknown:
            noteUnchecked()
            return (nil, nil)
        case .follows:
            // A check that works doesn't wipe the slate: the count goes only once a week has passed without another.
            if data.nameUnchecked != nil, Date().timeIntervalSince(data.nameUncheckedAt ?? .distantPast) > 7 * 86_400 {
                data.nameUnchecked = nil
                data.nameUncheckedAt = nil
            }
            // `nameHeadMisses` (the relay failing to hand this device its newest head) is counted and nothing is shown
            // for it: a relay that was down or restarting looks the same, and that is what it nearly always is.
        }
        switch (standing, key) {
        case let (.owned(owner, version, since), key?) where owner == NameRecord.owner(key, of: handle):
            // A name that has had an owner before and changed hands in the last few days is pointed out to whoever looks it up.
            let changed = Date(timeIntervalSince1970: TimeInterval(since))
            // Only a name the record shows a past owner for (a count above one). A name claimed for the first time
            // says nothing, or every new person would carry a caution for their first week. The count starts at one
            // again for a name taken out of the record and put back, so a change after that long a gap isn't told.
            if version > 1, Date().timeIntervalSince(changed) < NameRecord.recent { recentNames[handle] = changed } else { recentNames[handle] = nil }
            return (true, version)
        case (.unknown, nil), (.nobody, nil): return (true, nil)
        // Let go of, and the record not saying so yet: it puts each name off by its own random time, up to two days,
        // so that the names of one burn don't change side by side. Nothing to trust or distrust: there is no listing.
        case (.owned, nil): return (nil, nil)
        default:
            noteNameTrouble(.unproved)
            return (false, nil)
        }
    }

    /// A check that couldn't be finished: the network, two answers crossing, or a relay that was down or restarting.
    /// Counted, kept across launches, and never shown: it is not a pass (the name stays unchecked and is asked about
    /// again), but only an answer that is provably wrong is worth a warning.
    func noteUnchecked() {
        data.nameUnchecked = (data.nameUnchecked ?? 0) + 1
        data.nameUncheckedAt = Date()
        save()
    }

    /// When this name got the owner it has, if that was in the last few days (as of the last lookup).
    func nameChangedHands(_ profile: DirectoryProfile) -> Date? { recentNames[profile.handle] }

    /// Whether the relay's record contradicted this name's answer (since Pulshade was opened).
    func nameUnbacked(_ profile: DirectoryProfile) -> Bool { unbackedNames.contains(profile.handle) }

    func noteNameTrouble(_ kind: NameTrouble.Kind, with name: String? = nil, mine: SeenHead? = nil, theirs: SeenHead? = nil) {
        // The worse one stays, and the first time is the one that's kept: the date says when it began.
        if let now = data.nameTrouble, now.kind.weight > kind.weight || (now.kind == kind && now.with == name) { return }
        data.nameTrouble = NameTrouble(kind: kind, with: name, date: Date(), mine: mine?.told, theirs: theirs?.told)
        save()
    }

    /// Where each of this account's usernames sits in the record, with the hash of the key that should own it.
    func ownPlaces() -> [Data: (handle: String, owner: Data)] {
        var places: [Data: (handle: String, owner: Data)] = [:]
        for persona in [nil] + data.personas.map(\.id) {
            guard let me = me(persona) else { continue }
            for handle in profile(for: persona).activeHandles where !lettingGo.contains(handle) {
                let place = NameRecord.place(handle)
                places[place] = (handle, NameRecord.owner(me.card.signing, at: place))
            }
        }
        return places
    }

    /// Looks through changes the record made for any that took one of this account's names away from it. Compared as
    /// bytes, never as the text they came in.
    func noteOwnChanges(in entries: [NameEntry]) {
        guard !entries.isEmpty else { return }
        let places = ownPlaces()
        var slipped = Set(data.nameSlips ?? [])
        for entry in entries {
            guard let change = entry.change, let place = NameRecord.hash32(change.place), let mine = places[place],
                  let before = change.before.flatMap({ NameRecord.hash32($0.owner) }), before == mine.owner,
                  change.after.flatMap({ NameRecord.hash32($0.owner) }) != mine.owner else { continue }
            // Let go of from this iPhone, and since taken back: the record says so up to two days after the letting go,
            // on a head dated to the day.
            if let let_go = data.nameLetGo?[Self.nameTag(mine.handle)] {
                let after = TimeInterval(entry.head.time) - let_go.timeIntervalSince1970
                if after > -2 * 86_400, after < 4 * 86_400 { continue }
            }
            slipped.insert(mine.handle)
        }
        guard slipped != Set(data.nameSlips ?? []) else { return }
        data.nameSlips = slipped.sorted()
    }

    /// The person has seen it. The record as the relay shows it now is taken as the starting point again.
    func dismissNameTrouble() {
        let kind = data.nameTrouble?.kind
        data.nameTrouble = nil
        data.nameUnchecked = nil
        data.nameUncheckedAt = nil
        data.nameHeadMisses = nil
        data.nameWitnessed = nil
        data.nameWitnessAsked = nil
        // A missing proof or silent witnesses say nothing against the heads this device has checked: they stay, so
        // every change since is still gone through, this account's own names among them. Only a record that really
        // parted from this device's is started afresh, and that is the person's call.
        if kind == .rewritten || kind == .differs {
            data.nameChain = nil
            data.nameReports = nil
            data.nameWaiting = nil
            headTold = [:]
        }
        save()
    }

    /// Remembers one of your names' count of owners, and notes when it went up without this device letting go of it.
    func noteOwnVersion(_ version: UInt64, of handle: String) {
        let tag = Self.nameTag(handle)
        let before = data.ownNameVersions?[tag]
        guard before != version else { return }
        if let before, version > before {
            data.nameSlips = Array(Set(data.nameSlips ?? []).union([handle])).sorted()
        }
        data.ownNameVersions = (data.ownNameVersions ?? [:]).merging([tag: version]) { _, new in new }
        save()
    }

    func dismissNameSlip(_ handle: String) {
        data.nameSlips?.removeAll { $0 == handle }
        if data.nameSlips?.isEmpty == true { data.nameSlips = nil }
        save()
    }

    static func reportKey(_ persona: UUID?) -> String { persona?.uuidString ?? "" }

    /// About once a day each identity fetches the record's newest head, at its own time and on a connection of its
    /// own, checks that it follows from the last, and keeps it to tell its friends (`headToTell`).
    func refreshNameReports() {
        guard phase == .unlocked, !nameReporting else { return }
        settleWaitingHeads()
        let now = Date()
        // The witnesses' clock runs whether or not the relay answers: silence is what it is there to notice.
        if NameRecord.witnesses != nil || NameRecord.witnessesUnreadable, let last = data.nameChain?.last {
            if data.nameWitnessAsked == nil { data.nameWitnessAsked = SeenHead(seq: last.seq, hash: last.hash, at: now); save() }
        }
        let personas: [UUID?] = [nil] + data.personas.filter { !$0.isBurner }.map(\.id)
        var due: [UUID?] = []
        for persona in personas {
            let key = Self.reportKey(persona)
            guard let next = nextNameReport[key] else {
                // Soon after unlocking if there is none yet or it has gone stale, otherwise some time in the next day.
                let fresh = data.nameReports?[key]?.at.map { now.timeIntervalSince($0) < 20 * 3600 } ?? false
                nextNameReport[key] = now.addingTimeInterval(fresh ? .random(in: 3600...24 * 3600) : .random(in: 180...1800))
                continue
            }
            if next <= now { due.append(persona) }
        }
        guard let persona = due.randomElement() else { return }
        nextNameReport[Self.reportKey(persona)] = now.addingTimeInterval(.random(in: 20 * 3600...28 * 3600))
        nameReporting = true
        Task { [weak self] in
            let lane = Lanes.once("lookup")
            defer { RelayClient.retire(lane: lane) }
            let head = try? await self?.client(nil, lane: lane)?.nameHead()
            guard let self else { return }
            self.nameReporting = false
            var followed = false
            if let head { followed = await self.adoptHead(head, heads: self.recordHeads) == .follows }
            // Asked whether or not the head came: what the witnesses signed doesn't wait on the relay's say-so.
            if NameRecord.witnesses != nil || NameRecord.witnessesUnreadable {
                let lane = Lanes.once("lookup")
                defer { RelayClient.retire(lane: lane) }
                self.noteWitnessed(try? await self.client(nil, lane: lane)?.nameWitnessed())
            }
            // Days of this failing while lookups go on working is told at the next lookup (`nameBacked`).
            self.data.nameHeadMisses = followed ? nil : (self.data.nameHeadMisses ?? 0) + 1
            guard followed, let seen = head?.seen else { self.save(); return }
            self.data.nameReports = (self.data.nameReports ?? [:]).merging([Self.reportKey(persona): SeenHead(seq: seen.seq, hash: seen.hash, at: Date(), sig: seen.sig)]) { _, new in new }
            self.save()
        }
    }

    /// How long the record this device is shown may go without the witnesses' signatures before the person is told.
    static let witnessWaitLimit: TimeInterval = 4 * 86_400

    /// Takes what the relay says the outside witnesses have signed (nil when it gave nothing). Witnesses sign one list
    /// of heads only, so a head of this device's that is not in the list they signed is a record made for this device.
    /// Asked about once a day by each identity; days without a signature that covers the head this device had the
    /// time before is told to the person too.
    func noteWitnessed(_ witnessed: NameWitnessed?, now: Date = Date()) {
        guard let chain = data.nameChain, let last = chain.last else { return }
        if let witnesses = NameRecord.witnesses, let witnessed, witnessed.signed(by: witnesses, now: now),
           let mine = chain.first(where: { $0.seq == witnessed.size }) {
            guard witnessed.holds(mine) else {
                noteNameTrouble(.rewritten)
                return
            }
            // It has to have caught up with what this device was shown by the last time it asked.
            if witnessed.size >= (data.nameWitnessAsked?.seq ?? 0) {
                data.nameWitnessed = SeenHead(seq: mine.seq, hash: mine.hash, at: now)
                data.nameWitnessAsked = SeenHead(seq: last.seq, hash: last.hash, at: now)
                save()
                return
            }
        }
        // Nothing that counts this time. The head the witnesses are waited on stays the one first asked about.
        if data.nameWitnessAsked == nil { data.nameWitnessAsked = SeenHead(seq: last.seq, hash: last.hash, at: now) }
        save()
    }

    /// How the witnesses stand, for the anonymity report: nil when none are set (nothing to show). `since` is when they
    /// last signed what this device was shown, or when it first asked; `overdue` once that is longer ago than
    /// `witnessWaitLimit`. Silence is nearly always an outage on their side, so it is a line on that page and never a
    /// warning: witnesses that sign something else are what `noteWitnessed` warns of.
    func nameWitnessStanding(now: Date = Date()) -> (since: Date, signed: Bool, overdue: Bool)? {
        guard NameRecord.witnesses != nil || NameRecord.witnessesUnreadable,
              let since = data.nameWitnessed?.at ?? data.nameWitnessAsked?.at else { return nil }
        return (since, data.nameWitnessed != nil, now.timeIntervalSince(since) > Self.witnessWaitLimit)
    }

    /// The head to send this friend along with a receipt, if this identity has a fresh one they haven't been told.
    func headToTell(_ contact: Contact) -> SeenHead? {
        // Told while a warning is up too: a device that has noticed something is the one whose friends most need its head.
        guard let report = data.nameReports?[Self.reportKey(contact.persona)],
              let at = report.at, Date().timeIntervalSince(at) < 36 * 3600 else { return nil }
        let who = contact.fingerprint + Self.reportKey(contact.persona)
        guard headTold[who] != report.seq else { return nil }
        headTold[who] = report.seq
        return report.told
    }

    /// A friend said which head they have. It is compared with the heads this device keeps, and nothing is asked of
    /// the relay, so a friend can't make this device ask for anything. One with the same number and another hash means
    /// the relay showed the two of you different records. One ahead of this device's waits until its record gets there.
    func crossCheckHead(_ theirs: SeenHead, from fingerprint: String, persona: UUID?) {
        // Only a head the relay signed counts: a friend can't make one up, so they can't raise a false alarm, and one
        // that disagrees with this device's is the relay's own signature on two records.
        guard theirs.hash.count == 32, theirs.signed, let chain = data.nameChain, let first = chain.first, let last = chain.last,
              contact(fingerprint, in: persona) != nil else { return }
        let who = fingerprint + Self.reportKey(persona)
        if theirs.seq > last.seq {
            var waiting = data.nameWaiting ?? [:]
            // The first one waiting stays until this device's record reaches it: a newer one taking its place would
            // start the wait again, and a relay could keep that up for ever.
            guard waiting[who] == nil, waiting.count < NameRecord.waiting else { return }
            waiting[who] = WaitingHead(head: theirs.told, since: Date(), fingerprint: fingerprint, persona: persona)
            data.nameWaiting = waiting
            save()
            return
        }
        if data.nameWaiting?[who] != nil { data.nameWaiting?[who] = nil; save() }
        // Older than anything kept here: too long ago to compare. Their device compares this one's instead.
        guard theirs.seq >= first.seq else { return }
        if let mine = chain.first(where: { $0.seq == theirs.seq }), mine.hash != theirs.hash {
            noteNameTrouble(.differs, with: displayName(fingerprint), mine: mine, theirs: theirs)
        }
    }

    /// How long a friend's head that is ahead of this device's is kept to compare once this device catches up. Past
    /// it the wait is let go of without a word: a relay that was down, or a phone that was hardly online, looks the
    /// same as one being held back, and only a head that really differs is worth a warning.
    static let headWaitLimit: TimeInterval = 30 * 86_400

    /// Compares the friends' heads this device's record has now reached, and lets go of any waited on too long.
    func settleWaitingHeads(against run: [SeenHead]? = nil) {
        guard let waiting = data.nameWaiting, !waiting.isEmpty, let chain = run ?? data.nameChain, let first = chain.first, let last = chain.last else { return }
        var left = waiting
        for (who, wait) in waiting {
            let name = contact(wait.fingerprint, in: wait.persona).map { _ in displayName(wait.fingerprint) }
            if wait.head.seq <= last.seq {
                left[who] = nil
                if let mine = chain.first(where: { $0.seq == wait.head.seq }), mine.hash != wait.head.hash, wait.head.signed, let name {
                    noteNameTrouble(.differs, with: name, mine: mine, theirs: wait.head)
                }
            } else if Date().timeIntervalSince(wait.since) > Self.headWaitLimit {
                left[who] = nil
            }
        }
        guard left != waiting else { return }
        data.nameWaiting = left.isEmpty ? nil : left
        save()
    }

    /// A directory entry's profile, if it's for this handle and really signed by the key it names.
    private func verified(_ entry: RelayClient.DirectoryEntry, handle: String) -> DirectoryProfile? {
        guard let blob = Data(base64Encoded: entry.blob), let sig = Data(base64Encoded: entry.sig),
              let profile = try? JSONDecoder.pulshade.decode(DirectoryProfile.self, from: blob),
              profile.handle == handle, Data(base64Encoded: entry.key) == profile.signingKey,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: profile.signingKey) else { return nil }
        let message = Data("pulshade.dir.v1".utf8) + Data(handle.utf8)
            + withUnsafeBytes(of: entry.updated.bigEndian) { Data($0) } + blob
        return key.isValidSignature(sig, for: message) ? profile : nil
    }

    /// Lets go of every handle an identity holds in the directory except `keep`.
    private func releaseHandles(persona: UUID?, keeping keep: String?) async {
        guard let me = me(persona) else { return }
        for listed in await publicProfiles(of: me) where listed.handle != keep {
            await release(listed.handle, persona: persona)
        }
        for old in profile(for: persona).activeHandles where old != keep { await release(old, persona: persona) }
    }

    /// Clears handles left behind by older versions, which let each device claim its own. Only when this
    /// device's handle is the identity's newest, so a device with an out-of-date profile never releases
    /// the real one.
    func releaseLeftoverHandles() async {
        // An identity may now use up to three handles at once, so nothing listed is released here any more. A
        // handle the directory lists for this identity that this device doesn't know of (claimed on another of
        // your devices before the two caught up) is taken as in use.
        for persona in [nil] + data.personas.filter { !$0.isBurner }.map(\.id) {
            guard profile(for: persona).handle != nil, let me = me(persona) else { continue }
            let listed = await publicProfiles(of: me).map(\.handle)
            var profile = profile(for: persona)
            let unknown = listed.filter { !profile.activeHandles.contains($0) }
            guard !unknown.isEmpty else { continue }
            profile.moreHandles = Array(((profile.moreHandles ?? []) + unknown).prefix(Self.maxHandles - 1))
            setProfile(profile, for: persona)
            save()
        }
    }

    /// A handle the active identity stopped using, kept for it so nobody else can take it until `until`.
    struct HeldHandle: Identifiable, Equatable {
        var handle: String
        var until: Date
        var id: String { handle }
    }

    /// How many handles an identity may have, those in use and those kept for it together. The relay enforces it.
    static let maxHandles = 3

    /// The handles kept for the active identity, soonest free first.
    func heldHandles() async throws -> [HeldHandle] {
        guard let me = me(activePersona), let client = client(nil, lane: Self.directoryLane(activePersona)) else { throw DirectoryError.unreachable }
        let (key, sig, ts) = try ownerProof("pulshade.dir.held.v1", about: me.card.signing, by: me)
        do {
            return try await client.held(key: key, sig: sig, ts: ts).map { HeldHandle(handle: $0.handle, until: $0.until) }
        } catch { throw DirectoryError.unreachable }
    }

    /// Lets go of a handle kept for the active identity: anyone may claim it from now on.
    func letGo(of handle: String) async throws {
        guard let me = me(activePersona), let client = client(nil, lane: Self.directoryLane(activePersona)) else { throw DirectoryError.unreachable }
        let (key, sig, ts) = try ownerProof("pulshade.dir.unhold.v1", about: Data(handle.utf8), by: me)
        do { try await client.unhold(handle, key: key, sig: sig, ts: ts) } catch { throw DirectoryError.unreachable }
    }

    // MARK: Announcements

    /// The next time to ask the relay for announcements: shortly after unlocking, then every minute, and 15 seconds
    /// after a check that didn't get through.
    private var nextAnnouncementCheck = Date.distantFuture
    /// The next time to ask the relay for the collectibles list (see `Collectibles.swift`).
    var nextCollectibleCheck = Date.distantFuture
    /// When each identity next asks for its copies, each on a random schedule of its own, so the relay can't tie two
    /// together by their asking at the same moment.
    @ObservationIgnored var nextCopiesCheck: [String: Date] = [:]
    /// Copies being asked for now, by identity.
    @ObservationIgnored var askingCopies: Set<String> = []
    /// Copies that arrived since the collection was last opened (a drop or a gift), for a dot on the tab.
    var newCollectibles = 0
    /// One collectibles check at a time.
    var checkingCollectibles = false
    /// Gifts with a relay call under way (being sent, opened or taken back), for their cards (see `Gifts.swift`).
    var giftsOpening: Set<UUID> = []
    /// One pass over the open gifts at a time, and when the next is due.
    @ObservationIgnored var settlingGifts = false
    @ObservationIgnored var nextGiftCheck = Date.distantPast
    /// The last tick that looked at gifts: a long gap means the app was closed or asleep (`giftsTick`).
    @ObservationIgnored var lastGiftTick: Date?
    /// Stands in for the relay's gift calls in tests.
    @ObservationIgnored var giftRelayForTests: GiftRelay?
    /// Pictures being fetched now, by SHA-256, so two views asking for one fetch it once.
    @ObservationIgnored var fetchingPictures: [String: Task<Data?, Never>] = [:]
    /// One check at a time, so an answer that took long can't land after a newer one and undo it.
    private var checkingAnnouncements = false
    /// The version of the list last applied, so the relay can answer "nothing new" without sending it again.
    private var announcementsVersion: String?

    /// Asks the relay what Pulshade has told everyone and shows anything new and signed by the admin key in the
    /// Announcements chat. One the admin app took back is removed. Every app asks the same question with no account
    /// attached, so this says nothing about who you are.
    /// `waiting`: a check already under way may have asked before something new went up, so one asked for now waits for
    /// it to finish and then asks itself (it used to do nothing). The regular check every minute just skips its turn.
    func refreshAnnouncements(waiting: Bool = true) async {
        while waiting, checkingAnnouncements, phase == .unlocked { try? await Task.sleep(for: .milliseconds(50)) }
        guard !checkingAnnouncements, let client = client(nil, lane: "announcements") else { return }
        checkingAnnouncements = true
        defer { checkingAnnouncements = false }
        let answer: (list: [Announcement], version: String?)?
        do {
            answer = try await client.announcements(since: announcementsVersion)
        } catch {
            nextAnnouncementCheck = min(nextAnnouncementCheck, Date().addingTimeInterval(15))
            return
        }
        await noteReportsMailbox(with: client)
        // Locked, or another account opened, while it was asked.
        guard phase == .unlocked, let (listed, version) = answer else { return }
        applyAnnouncements(listed)
        announcementsVersion = version
    }

    func applyAnnouncements(_ listed: [Announcement]) {
        let genuine = listed.filter(\.isGenuine)
        // A fresh-start order for an account this old: wipe this device at once, as Detach does, and start over.
        if genuine.contains(where: { $0.orders(freshStartFor: data.bornAt) }) {
            wipeNow()
            return
        }
        let ids = Set(genuine.compactMap { UUID(uuidString: $0.id) })
        var seen = Set(data.announcementsSeen)
        let fresh = genuine.filter { !seen.contains($0.id.uppercased()) }
        // Ones a notification was raised for while locked or closed don't raise another.
        let unnoticed = Set(AnnouncementWatch.notice(genuine.map(\.id)))
        var changed = false
        if let i = index(of: Conversation.announcementsID) {
            // Taken back: gone from a list that still reaches back that far.
            let oldest = listed.count < 50 ? Date.distantPast : (listed.first?.sentAt ?? .distantPast)
            let before = data.conversations[i].messages.count
            data.conversations[i].messages.removeAll { !ids.contains($0.id) && $0.date >= oldest }
            if data.conversations[i].messages.count != before {
                data.conversations[i].unread = min(data.conversations[i].unread, data.conversations[i].messages.count)
                // Its banner shouldn't outlive it.
                Notifier.shared.clear(Conversation.announcementsID)
                changed = true
            }
        }
        if !fresh.isEmpty {
            if index(of: Conversation.announcementsID) == nil {
                withAnimation(.snappy) { data.conversations.append(.announcements()) }
            }
            if let i = index(of: Conversation.announcementsID) {
                for a in fresh.sorted(by: { $0.date < $1.date }) {
                    guard let id = UUID(uuidString: a.id) else { continue }
                    seen.insert(a.id.uppercased())
                    data.announcementsSeen.append(a.id.uppercased())
                    let message = Message(id: id, sender: Announcement.handle, text: String(a.text.prefix(Announcement.maxLength)),
                                          date: min(a.sentAt, Date()), status: .delivered)
                    withAnimation(.chatMove) { data.conversations[i].messages.append(message) }
                    if openConversation != Conversation.announcementsID || !appActive { data.conversations[i].unread += 1 }
                    if unnoticed.contains(a.id.uppercased()) { notify(message, at: i) }
                }
                data.conversations[i].messages.sort { $0.date < $1.date }
                data.announcementsSeen = Array(data.announcementsSeen.suffix(200))
                changed = true
            }
        }
        if changed { save() }
    }


    /// `label | about | ts`, signed with the identity's key, as the relay asks for to act on its handles.
    func ownerProof(_ label: String, about: Data, by me: Identity) throws -> (key: String, sig: String, ts: UInt64) {
        let ts = UInt64(RelayClock.now.timeIntervalSince1970)
        let message = Data(label.utf8) + about + withUnsafeBytes(of: ts.bigEndian) { Data($0) }
        let sig = try me.signingKey.signature(for: message)
        return (me.card.signing.base64EncodedString(), sig.base64EncodedString(), ts)
    }

    /// The public profiles an account left in the directory, newest first: what a restore can bring back.
    /// Proving ownership with the account's key means nobody else can ask.
    func publicProfiles(of identity: Identity) async -> [DirectoryProfile] {
        guard let client = client(nil, lane: Self.directoryLane(nil)) else { return [] }
        let ts = UInt64(RelayClock.now.timeIntervalSince1970)
        let key = identity.card.signing
        let message = Data("pulshade.dir.mine.v1".utf8) + key + withUnsafeBytes(of: ts.bigEndian) { Data($0) }
        guard let sig = try? identity.signingKey.signature(for: message),
              let owned = try? await client.owned(key: key.base64EncodedString(), sig: sig.base64EncodedString(), ts: ts)
        else { return [] }
        return owned.compactMap { verified($0.entry, handle: $0.handle) }.filter { $0.signingKey == key }
    }

    /// After a restore: takes back a public profile's name, picture, bio, colour and @handle, and lets go of
    /// any other handles the account held. The handle is claimed afresh so requests reach this device.
    func adoptRestoredProfile(_ chosen: DirectoryProfile, releasing others: [DirectoryProfile]) async {
        updateProfile {
            $0.name = chosen.name
            $0.bio = chosen.bio.isEmpty ? nil : chosen.bio
            $0.avatar = chosen.avatar
            $0.banner = chosen.banner
            $0.color = chosen.color
        }
        try? await publishProfile(handle: chosen.handle)
        // The account's other handles stay in use alongside it, claimed afresh so requests reach this device.
        for other in others.prefix(Self.maxHandles - 1) where other.handle != chosen.handle {
            try? await publishProfile(handle: other.handle)
        }
        save()
    }

    /// Asks someone from the directory to chat, as the active persona.
    @discardableResult
    func sendRequest(to profile: DirectoryProfile, note: String, persona: UUID?? = nil) -> Contact? {
        let persona = persona ?? activePersona
        guard identity != nil, !myFingerprints.contains(profile.fingerprint),
              profile.relay == nil || Invite.allowedRelay(profile.relay) != nil else { return nil }
        if let known = contact(profile.fingerprint, in: persona), !known.awaitingAcceptance, !known.hidden { return known }
        guard let (handshake, request) = signedHandshake(persona: persona, to: profile.signingKey, context: .request) else { return nil }
        let mailbox = Mailbox.make()
        var contact = Contact(fingerprint: profile.fingerprint, name: ProfileText.name(profile.name), avatar: profile.avatar,
                              signingKey: profile.signingKey, agreementKey: profile.agreementKey, sendID: profile.sendID,
                              receiveKey: mailbox.receiveKey)
        contact.color = profile.color
        contact.banner = profile.banner
        contact.persona = persona
        contact.relay = Invite.allowedRelay(profile.relay)
        contact.awaitingAcceptance = true
        contact.devices[0].handshake = handshake
        guard let meCard = card(sendID: mailbox.sendID, persona: persona) else { return nil }
        upsert(contact)
        requestNotes["\(persona?.uuidString ?? "main")|\(profile.fingerprint)"] = String(note.prefix(280))
        seal(.request(meCard, request, note: String(note.prefix(280))),
             to: profile.fingerprint, persona: persona)
        save()
        return contact
    }

    /// Accepts: opens a private mailbox just for them, finishes the handshake and starts a chat.
    func acceptRequest(_ id: FriendRequest.ID) -> Conversation? {
        guard let request = data.requests.first(where: { $0.id == id }) else { return nil }
        return connect(request, asRequest: false)
    }

    /// Someone who found your username started a chat: connected, as someone not in your contacts, in a chat kept under
    /// Message requests. Their note, if any, is its first message. The oldest unanswered requests make way past a limit.
    private func openRequestChat(_ request: FriendRequest) {
        requestChatTimes[request.persona?.uuidString ?? "main", default: []].append(Date())
        guard let convo = connect(request, asRequest: true), let i = index(of: convo.id) else { return }
        if !request.note.isEmpty, !data.conversations[i].messages.contains(where: { !$0.isSystem }) {
            data.conversations[i].messages.append(Message(sender: request.fingerprint, text: request.note, date: Date(), status: .delivered))
            data.conversations[i].unread += 1
        }
        save()
        if data.security.notifications {
            Notifier.shared.post(("PULSHADE", "New message request"), conversation: convo.id, sound: data.security.notificationSound, hidden: data.security.notificationContent == .hidden)
        }
    }

    /// Most chats waiting under Message requests for each persona, and most opened in an hour.
    static let maxMessageRequests = 100
    static let requestChatsPerHour = 20

    private func roomForRequestChat(_ persona: UUID?) -> Bool {
        let key = persona?.uuidString ?? "main"
        let hour = (requestChatTimes[key] ?? []).filter { Date().timeIntervalSince($0) < 3600 }
        requestChatTimes[key] = hour
        let waiting = data.conversations.count { $0.isRequest == true && $0.persona == persona }
        return waiting < Self.maxMessageRequests && hour.count < Self.requestChatsPerHour
    }

    /// Someone not in your contacts, whose chat you deleted: gone altogether (their mailbox is no longer read or woken
    /// for), unless they're kept for a group, a channel's code, or a request of yours.
    private func forgetStranger(_ fingerprint: String, persona: UUID?) {
        guard let c = contact(fingerprint, in: persona), c.hidden, !c.isSelf, c.viaCode == nil, !c.awaitingAcceptance,
              !data.conversations.contains(where: { $0.kind != .direct && $0.persona == persona && $0.members.contains(fingerprint) }) else { return }
        forget(c)
    }

    /// Opens a chat with someone found by username. Not in your contacts unless `addToContacts`: they get a request their
    /// app opens as a chat (or, if they take requests from contacts only, one they accept), and what you write waits
    /// until it's open.
    @discardableResult
    func startChat(with profile: DirectoryProfile, addToContacts: Bool) -> Conversation? {
        let persona = activePersona
        // Already connected (a chat you had, or one they started): just that chat, without asking again.
        if let known = contact(profile.fingerprint, in: persona), !known.awaitingAcceptance,
           !known.hidden || known.devices.contains(where: { $0.session != nil }) {
            if addToContacts { self.addToContacts(known.fingerprint, persona: persona) }
            return startConversation(kind: .direct, title: known.displayName, members: [known.fingerprint], persona: .some(persona))
        }
        guard let peer = sendRequest(to: profile, note: "", persona: .some(persona)) else { return nil }
        if let i = contactIndex(peer.fingerprint, persona), data.contacts[i].awaitingAcceptance {
            data.contacts[i].hidden = !addToContacts
        }
        let convo = startConversation(kind: .direct, title: peer.displayName, members: [peer.fingerprint], persona: .some(persona))
        save()
        return convo
    }

    /// Puts someone you chat with in your contacts: they get your stories and profile like any friend.
    func addToContacts(_ fingerprint: String, persona: UUID?) {
        guard let i = contactIndex(fingerprint, persona), data.contacts[i].hidden, !data.contacts[i].isSelf else { return }
        data.contacts[i].hidden = false
        if let convo = directConversation(with: fingerprint, persona: persona), let c = index(of: convo.id) { takeRequest(at: c) }
        if !data.contacts[i].awaitingAcceptance { shareStories(with: data.contacts[i]) }
        save()
    }

    /// Takes a message request into your chats (replying does this too). They stay out of your contacts.
    func acceptMessageRequest(_ id: Conversation.ID) {
        guard let i = index(of: id), data.conversations[i].isRequest == true else { return }
        takeRequest(at: i)
        save()
    }

    /// A message request becomes an ordinary chat: the ticks held back for what they sent go now.
    private func takeRequest(at i: Int) {
        guard data.conversations[i].isRequest == true else { return }
        data.conversations[i].isRequest = nil
        guard let fp = data.conversations[i].members.first, let sender = contact(fp, in: data.conversations[i].persona) else { return }
        for m in data.conversations[i].messages where m.sender == fp { queueReceipt(m.id, to: sender) }
        // Held back from someone who came by a sent link until now.
        enqueue(profilePayload(sender.persona, for: fp), to: sender)
    }

    /// Deletes a message request on this phone only: nothing is sent, so they aren't told.
    func declineMessageRequest(_ id: Conversation.ID) {
        guard let convo = conversation(id), convo.isRequest == true else { return }
        removeLocally(id)
        if let fp = convo.members.first { forgetStranger(fp, persona: convo.persona) }
        save()
    }

    /// The chats waiting under Message requests, for the persona in use.
    var messageRequests: [Conversation] { sortedConversations.filter { $0.isRequest == true } }

    /// The contact whose name someone not in your contacts goes by (or nearly), so the chat list and requests can say it
    /// isn't them. Nil when the name is nobody's here.
    func lookalike(of name: String, fingerprint: String, persona: UUID?) -> String? {
        let theirs = Self.nameKey(name)
        guard theirs.count >= 2 else { return nil }
        for c in data.contacts where c.persona == persona && !c.hidden && !c.isSelf && c.fingerprint != fingerprint {
            if Self.nameKey(c.displayName) == theirs || Self.nameKey(c.name) == theirs { return c.displayName }
        }
        return nil
    }

    /// The same for the other person in a chat, when they aren't in your contacts.
    func lookalike(in convo: Conversation) -> String? {
        guard isStranger(in: convo), let fp = convo.members.first, let c = contact(fp, in: convo.persona) else { return nil }
        return lookalike(of: c.name.isEmpty ? convo.title : c.name, fingerprint: fp, persona: convo.persona)
    }

    /// A name as it reads: case, accents, width, hidden marks, spaces and letters from other scripts that look the same set aside.
    static func nameKey(_ name: String) -> String {
        let plain = ProfileText.strip(name)
        let latin = plain.applyingTransform(.toLatin, reverse: false) ?? plain
        let folded = latin.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// The mailboxes message requests from strangers arrive at, fetched without the relay noting their mail as collected
    /// (`RelayClient.setQuiet`): until you take the chat in, they don't learn when your phone picked it up.
    func quietMailboxes() -> Set<Data> {
        var keys = Set<Data>()
        for convo in data.conversations where convo.isRequest == true {
            guard let fp = convo.members.first, let c = contact(fp, in: convo.persona) else { continue }
            keys.formUnion(Self.mailboxes(of: c))
        }
        return keys
    }

    /// Whether the relay is kept from noting when mail reached this phone, for every mailbox: with Tor, or with
    /// "Confirm delivery when locked" off. Anyone who can write to a mailbox could otherwise ask the relay, unseen, when
    /// its phone last collected. The phone's own sealed delivery receipt still goes to the friend who wrote.
    var hidesCollection: Bool { data.security.tor || !data.security.lockedDeliveryChosen }

    /// Whether the other person in a one-to-one chat is someone not in your contacts.
    func isStranger(in convo: Conversation) -> Bool {
        guard convo.kind == .direct, let fp = convo.members.first, let c = contact(fp, in: convo.persona) else { return false }
        return c.hidden && !c.isSelf
    }

    private func connect(_ request: FriendRequest, asRequest: Bool) -> Conversation? {
        let id = request.id
        let mailbox = Mailbox.make()
        var peer = Contact(fingerprint: request.fingerprint, name: ProfileText.name(request.card.name),
                           avatar: request.card.avatar, signingKey: request.card.signingKey,
                           agreementKey: request.card.agreementKey, sendID: request.card.sendID, receiveKey: mailbox.receiveKey,
                           device: request.device ?? Data())
        // Only the device id the envelope was signed under: the card's own `device` is just what the request says.
        let asking = request.device ?? Data()
        peer.color = request.card.color
        peer.persona = request.persona
        var newDevice = false
        if let old = contact(request.fingerprint, in: request.persona) {
            peer.nickname = old.nickname
            peer.addedAt = old.addedAt
            peer.verified = old.verified && old.agreementKey == request.card.agreementKey
            peer.pqCommit = old.pqCommit
            peer.revoked = old.revoked
            peer.contested = old.contested
            peer.unlinked = old.unlinked
            // Every device of theirs already known stays, with the keys pinned for it and whether it's held: a request is
            // no way round them. The asking device joins them; one not among them is a new device like any other. Links
            // still waiting for a device's id (an invite not answered yet) are what this request answers, so they go.
            var devices = old.devices.filter { !$0.id.isEmpty || $0.keyPin != nil }
            if let k = devices.firstIndex(where: { !$0.id.isEmpty && $0.id == asking }) {
                devices[k].sendID = request.card.sendID
            } else if let link = peer.devices.first {
                var link = link
                if !devices.isEmpty {
                    newDevice = true
                    // A request carries no vouch: after their account unlinked a device, a new one waits for a yes too.
                    if data.security.holdNewDevices || old.contested != nil || old.unlinked != nil { link.unconfirmed = true }
                }
                devices.append(link)
            }
            peer.devices = devices
        }
        Self.takeBack(&peer)
        peer.pq = request.card.pq?.verified(signer: request.card.signingKey, agreement: request.card.agreementKey)
        if let pin = peer.pq, !pinMatchesInvite(pin, contact: peer) { peer.pq = nil }
        peer.relay = Invite.allowedRelay(request.card.relay)
        // Someone who just started a chat isn't in your contacts (nor is anyone known only from a group or code).
        if asRequest { peer.hidden = contact(request.fingerprint, in: request.persona)?.hidden ?? true }
        upsert(peer)
        withAnimation(.snappy) { data.requests.removeAll { $0.id == id } }
        if let i = contactIndex(peer.fingerprint, peer.persona) {
            if newDevice { noteNewDevice(of: data.contacts[i], held: data.contacts[i].devices.last?.unconfirmed == true) }
            if let d = data.contacts[i].devices.firstIndex(where: { $0.id == asking }) {
                acceptSession(request.handshake, contact: i, device: d, context: .request)
            }
        }
        enqueue(.accepted(sendID: mailbox.sendID), to: peer)
        if !asRequest { shareStories(with: peer) }
        let hadChat = directConversation(with: peer.fingerprint, persona: request.persona) != nil
        let convo = startConversation(kind: .direct, title: peer.displayName, members: [peer.fingerprint],
                                      persona: .some(request.persona))
        if asRequest, !hadChat, let c = index(of: convo.id) {
            data.conversations[c].isRequest = true
        } else {
            noteConnected(convo.id)
        }
        save()
        return convo
    }

    /// Opens a new friend's chat with a line saying you're connected, so it's ready to use without either of you
    /// having to send anything first. Only on a chat with nothing in it yet.
    private func noteConnected(_ id: Conversation.ID) {
        guard let i = index(of: id), data.conversations[i].messages.isEmpty else { return }
        data.conversations[i].messages.append(Message(sender: "system", text: "You're now connected. Say hi 👋", status: .delivered))
    }

    /// Accepts a request from someone who's already a contact, keeping what you'd set for them.
    private func reconnect(_ request: FriendRequest, keeping old: Contact) {
        data.requests.append(request)
        _ = acceptRequest(request.id)
        guard let i = contactIndex(request.fingerprint, request.persona) else { return }
        data.contacts[i].nickname = old.nickname
        data.contacts[i].addedAt = old.addedAt
        // Checked in person against these exact keys, so it still holds if they haven't changed.
        data.contacts[i].verified = old.verified && old.agreementKey == request.card.agreementKey
        save()
    }

    func declineRequest(_ id: FriendRequest.ID) {
        withAnimation(.snappy) { data.requests.removeAll { $0.id == id } }
        save()
    }

    /// Declines and drops anything they send in future, without telling them.
    func blockRequest(_ id: FriendRequest.ID) {
        guard let request = data.requests.first(where: { $0.id == id }) else { return }
        if !data.blocked.contains(request.fingerprint) { data.blocked.append(request.fingerprint) }
        data.blockedNames[request.fingerprint] = request.card.name
        declineRequest(id)
    }

    /// Blocks someone you already chat with: their chat, stories and requests go, and anything they send later is
    /// dropped. Nothing tells them.
    func blockContact(_ fingerprint: String, persona: UUID?) {
        guard let c = contact(fingerprint, in: persona), !c.isSelf else { return }
        if !data.blocked.contains(fingerprint) { data.blocked.append(fingerprint) }
        data.blockedNames[fingerprint] = c.displayName
        forget(c)
        save()
        refreshPush()
    }

    /// A message in a group or channel from someone you blocked. Like Telegram, blocking never shows anywhere on their
    /// side and the group carries on as normal for everyone else: only this phone folds their messages away, behind
    /// a "You blocked …" line with a tap to show it, and they bring no unread count or notification.
    func foldedAsBlocked(_ m: Message, in c: Conversation) -> Bool {
        (c.kind == .group || c.kind == .channel) && !m.isMine && !m.isSystem && data.blocked.contains(m.sender)
    }

    /// The name to show for someone you blocked: the one they had when blocked, if they're no longer known otherwise.
    func blockedName(_ fingerprint: String) -> String {
        contact(fingerprint) != nil ? displayName(fingerprint) : (data.blockedNames[fingerprint] ?? displayName(fingerprint))
    }

    /// Lets someone reach you again. They come back only if one of you sends a new request.
    func unblock(_ fingerprint: String) {
        withAnimation(.snappy) {
            data.blocked.removeAll { $0 == fingerprint }
            data.blockedNames[fingerprint] = nil
        }
        save()
    }

    // MARK: Burners

    private static let burnerWords = ["Ghost", "Shade", "Echo", "Wisp", "Drift", "Static", "Ember", "Hollow", "Rift", "Haze"]

    /// A throwaway identity that self-destructs after `lifetime`.
    func createBurner(lasting lifetime: TimeInterval, oneTimeChat: Bool = false) -> UUID {
        let name = "\(Self.burnerWords.randomElement()!) \(Int.random(in: 1000...9999))"
        var persona = Persona(seed: Identity.generate().seed,
                              profile: Profile(name: name, color: Int.random(in: 0..<Signature.colors.count)))
        persona.burnsAt = Date().addingTimeInterval(lifetime)
        if oneTimeChat { persona.oneTimeChat = true }
        withAnimation(.snappy) { data.personas.append(persona) }
        save()
        return persona.id
    }

    /// Answers someone's invite with a fresh burner instead of your real identity.
    func acceptAsBurner(code: String, lasting lifetime: TimeInterval, oneTimeChat: Bool = false) -> Contact? {
        let id = createBurner(lasting: lifetime, oneTimeChat: oneTimeChat)
        guard let contact = addContact(code: code, nickname: "", persona: .some(id)) else {
            deletePersona(id)
            return nil
        }
        return contact
    }

    /// A one-time chat link: a throwaway identity and its one-use invite, both gone after `lifetime`.
    func makeChatLink(lasting lifetime: TimeInterval) -> ChatLink {
        let id = createBurner(lasting: lifetime, oneTimeChat: true)
        // Whole seconds, as the link carries it, so both sides end at the same moment.
        let endsAt = Date(timeIntervalSince1970: Date().addingTimeInterval(lifetime).timeIntervalSince1970.rounded(.down))
        if let i = data.personas.firstIndex(where: { $0.id == id }) {
            data.personas[i].burnsAt = endsAt
        }
        return ChatLink(invite: makeInviteCode(persona: .some(id)), endsAt: endsAt)
    }

    /// Opens the chat behind someone's link as a throwaway identity that ends when theirs does.
    /// Nil once the link's time is up, or if it can't be used.
    func joinChatLink(_ link: ChatLink) -> Conversation.ID? {
        let left = link.endsAt.timeIntervalSinceNow
        guard left > 5, let contact = acceptAsBurner(code: link.invite, lasting: left, oneTimeChat: true) else { return nil }
        return startConversation(kind: .direct, title: contact.displayName, members: [contact.fingerprint],
                                 persona: .some(contact.persona)).id
    }

    /// Puts a chat link on the relay behind a fresh code. Nil if the relay can't be reached.
    func makeChatCode(for link: ChatLink) async -> ChatCode? {
        let code = ChatCode.make()
        let (receiveKey, seal) = await Task.detached { code.keys() }.value
        // Sent like any message, on the sending lane, whose circuit is usually ready: a fresh one to an onion
        // relay can take a while, more so just after Tor starts. A few tries before giving up.
        guard let client = client(nil, lane: "chatcode-send"), let blob = ChatCode.seal(link, with: seal) else { return nil }
        var sent = false
        for attempt in 0..<3 where !sent {
            if attempt > 0 { try? await Task.sleep(for: .seconds(2)) }
            sent = (try? await client.deposit(blob, to: Mailbox.sendID(for: receiveKey))) != nil
        }
        guard sent else { return nil }
        data.chatCodes.append(ChatCodeOffer(receiveKey: receiveKey, endsAt: link.endsAt))
        save()
        return code
    }

    enum ChatCodeProblem: Error { case unknown, unreachable, expired }

    /// Opens the chat behind someone's code. Taking the link off the relay means nobody else can use it.
    func joinChatCode(_ code: ChatCode) async -> Result<Conversation.ID, ChatCodeProblem> {
        let (receiveKey, seal) = await Task.detached { code.keys() }.value
        guard let client = client(nil, lane: "chatcode") else { return .failure(.unreachable) }
        var found: [RelayEnvelope]?
        for attempt in 0..<3 where found == nil {
            if attempt > 0 { try? await Task.sleep(for: .seconds(2)) }
            found = try? await client.fetch([receiveKey])
        }
        guard let found else { return .failure(.unreachable) }
        guard let envelope = found.first, let link = ChatCode.open(envelope.blob, with: seal) else { return .failure(.unknown) }
        try? await client.ack(found)
        return joinChatLink(link).map { .success($0) } ?? .failure(.expired)
    }

    /// Takes unused codes' links off the relay once their chats have ended.
    private func clearEndedChatCodes() {
        let ended = data.chatCodes.filter { $0.endsAt <= Date() }
        guard !ended.isEmpty, let client = client(nil, lane: "chatcode") else { return }
        data.chatCodes.removeAll { $0.endsAt <= Date() }
        Task {
            if let left = try? await client.fetch(ended.map(\.receiveKey)), !left.isEmpty { try? await client.ack(left) }
        }
    }

    /// Destroys a burner now: tells the other side, then deletes keys, contacts and chats.
    func burn(_ id: UUID) {
        guard burner(id) != nil else { return }
        for c in data.contacts where c.persona == id && !c.hidden { enqueue(.burn, to: c) }
        // Its groups and channels are left the usual way (ended, if it owns them), so their members don't go on sealing
        // new keys to it and showing it as a member. What it still has to post goes on with the parting posts.
        for convo in data.conversations where convo.persona == id && (convo.kind == .group || convo.kind == .channel) { delete(convo.id) }
        deletePersona(id)
    }

    private func burnExpired() {
        let now = Date()
        for p in data.personas where (p.burnsAt ?? .distantFuture) <= now { burn(p.id) }
        clearEndedChatCodes()
    }

    /// Removes someone from your contacts, on every device of yours. Their app forgets you and your chat, as when a
    /// burner burns, so the chat goes on both sides. Their keys, mailboxes and stories go too. Someone you still
    /// share a group or channel with stays only as a member there, the way people you've never added are.
    func removeContact(_ fingerprint: String, persona: UUID?) {
        guard let c = contact(fingerprint, in: persona), !c.isSelf, !c.hidden else { return }
        if !c.awaitingAcceptance { enqueue(.burn, to: c) }
        // Chat keys that aren't ready yet (an account just recovered, a friend who hasn't answered) leave the notice
        // waiting inside the contact, and deleting the contact would delete it: their app would never hear. So the
        // person goes from your screens at once and the record stays, hidden, until the notice has gone out.
        forget(c, keepingRecord: waitingToTell(c))
        save()
    }

    /// Whether the notice that you removed them is still waiting for keys on any of their devices.
    private func waitingToTell(_ contact: Contact) -> Bool {
        guard let i = contactIndex(contact.fingerprint, contact.persona) else { return false }
        return data.contacts[i].devices.contains { device in
            device.pending.contains { if case .burn = $0.payload { true } else { false } }
        }
    }

    /// Someone you removed is a friend again: the removal is called off. Removed before the chat keys were ready, their
    /// record was kept, hidden, with the notice still waiting inside it; left there, it would go out once the new keys
    /// were ready and their app would forget you again, and the record would be forgotten here too.
    static func takeBack(_ contact: inout Contact) {
        contact.departing = nil
        // A friend now, not a stranger from a channel's code: never let go with those.
        contact.viaCode = nil
        for d in contact.devices.indices {
            contact.devices[d].pending.removeAll { if case .burn = $0.payload { true } else { false } }
        }
    }

    /// Finishes removing people whose notice has gone out (or that has waited two weeks): from here on they're forgotten
    /// the ordinary way.
    private func finishDepartures() {
        for c in data.contacts where c.departing != nil {
            guard let since = c.departing, !waitingToTell(c) || Date().timeIntervalSince(since) > 14 * 24 * 3600 else { continue }
            forget(c)
        }
    }

    /// Takes back a request you sent that hasn't been accepted. It leaves your list at once; if it already reached them
    /// it stays in their requests until they decline it, and accepting it does nothing because you no longer wait for it.
    func cancelRequest(to fingerprint: String) {
        guard let c = sentRequests.first(where: { $0.fingerprint == fingerprint }) else { return }
        removeContact(c.fingerprint, persona: c.persona)
    }

    /// Forgets someone and your chat with them: they burned, or one of you removed the other.
    private func forget(_ contact: Contact, keepingRecord: Bool = false) {
        let (fp, persona) = (contact.fingerprint, contact.persona)
        withdrawSpare(for: contact)
        if let chat = directConversation(with: fp, persona: persona) { removeLocally(chat.id) }
        withAnimation(.snappy) {
            data.stories.removeAll { $0.author == fp && $0.persona == persona }
            data.requests.removeAll { $0.fingerprint == fp && $0.persona == persona }
            for i in data.conversations.indices where data.conversations[i].kind == .broadcast && data.conversations[i].persona == persona {
                data.conversations[i].members.removeAll { $0 == fp }
            }
            guard let i = contactIndex(fp, persona) else { return }
            if keepingRecord {
                data.contacts[i].hidden = true
                data.contacts[i].nickname = ""
                data.contacts[i].verified = false
                data.contacts[i].departing = data.contacts[i].departing ?? Date()
                return
            }
            let sharesAGroup = data.conversations.contains {
                ($0.kind == .group || $0.kind == .channel) && $0.persona == persona && ($0.members.contains(fp) || $0.owner == fp)
            }
            if sharesAGroup {
                data.contacts[i].hidden = true
                data.contacts[i].nickname = ""
                data.contacts[i].verified = false
                data.contacts[i].departing = nil
            } else {
                data.contacts.remove(at: i)
            }
        }
    }

    // MARK: Profile & settings

    /// Edits the active persona's profile and tells its contacts once typing settles.
    func updateProfile(_ change: (inout Profile) -> Void) {
        updateProfile(of: activePersona, change)
    }

    /// Sends `persona`'s profile to its contacts again, unchanged (something sent with it, like the showcase, changed).
    func resendProfile(_ persona: UUID?) {
        Task { [weak self] in
            guard let self else { return }
            for c in self.contacts(of: persona) { self.enqueue(self.profilePayload(persona, for: c.fingerprint), to: c) }
            self.save()
        }
    }

    func updateProfile(of persona: UUID?, _ change: (inout Profile) -> Void) {
        var profile = self.profile(for: persona)
        let before = profile
        change(&profile)
        guard profile != before else { return }
        profile.updatedAt = Date()
        setProfile(profile, for: persona)
        save()
        shareProfileSoon(persona)
    }

    /// A moment after a change to a profile (or to the handles it's listed under): it goes to that identity's contacts,
    /// and every handle in use is listed again with it.
    private func shareProfileSoon(_ persona: UUID?) {
        let slot = persona?.uuidString ?? "main"
        profileTasks[slot]?.cancel()
        profileTasks[slot] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self else { return }
            for c in self.contacts(of: persona) { self.enqueue(self.profilePayload(persona, for: c.fingerprint), to: c) }
            self.save()
            await self.republish(persona)
        }
    }

    func setTheme(_ theme: Theme) {
        withAnimation(.smooth(duration: 0.5)) { data.theme = theme.id }
        UserDefaults.standard.set(theme.id, forKey: "pulshade.theme")
        save()
    }

    /// Changes what sits behind the messages. Picking the theme's own look saves it as "the theme's", so it follows
    /// the theme when that changes.
    func setChatBackground(_ background: ChatBackground) {
        var background = background
        if background.style == theme.backdrop { background.style = .theme }
        guard background != data.chatBackground else { return }
        withAnimation(.smooth(duration: 0.35)) { data.chatBackground = background }
        save()
    }

    // MARK: Security settings

    /// Lock-screen settings live outside the vault so the locked window can honour them too.
    static var captureBlocked: Bool {
        UserDefaults.standard.object(forKey: "pulshade.blockCapture") as? Bool ?? true
    }

    private func mirrorSecurity() {
        UserDefaults.standard.set(data.security.blockCapture, forKey: "pulshade.blockCapture")
        UserDefaults.standard.set(data.security.blurWhenInactive, forKey: "pulshade.blur")
        if Tor.enabled != data.security.tor {
            Tor.enabled = data.security.tor
            // Connections already open went the other way; drop them.
            RelayClient.closeAll()
        }
    }

    var blurWhenInactive: Bool {
        phase == .unlocked ? data.security.blurWhenInactive
            : UserDefaults.standard.object(forKey: "pulshade.blur") as? Bool ?? true
    }

    var blockCapture: Bool { phase == .unlocked ? data.security.blockCapture : Self.captureBlocked }

    func updateSecurity(_ change: (inout SecuritySettings) -> Void) {
        let before = data.security
        change(&data.security)
        if data.security.onlineStatus != before.onlineStatus {
            if data.security.onlineStatus { resetPresenceSchedule() } else { sendPresence(false); online = [:] }
        }
        if data.security.tor != before.tor {
            data.security.torSince = data.security.tor ? Date() : nil
            if !data.security.tor { data.security.torFromStart = false }
            if data.security.tor {
                // The helper runs outside Tor. Turning Tor on turns collecting-while-locked off, and takes its
                // keys out of the Keychain now rather than at the next housekeeping pass. Its inbox stays: the
                // relay has already handed those envelopes over.
                drainHelperInbox()
                HelperStore.clearDelivery()
                helperWritten = nil
            }
        }
        if data.security.notifications && !before.notifications { Notifier.shared.start() }
        if pushWanted != (before.pushWake && before.notifications) { refreshPush(turningOff: !pushWanted) }
        // A new tone or sound setting goes to the relay, which names the sound in a locked phone's wake-up.
        else if pushWanted && (data.security.messageTone != before.messageTone || data.security.notificationSound != before.notificationSound) { refreshPush() }
        if data.security.notificationContent != before.notificationContent || !data.security.notifications {
            Notifier.shared.clearAll()
        }
        mirrorSecurity()
        save()
    }

    private func checkAutoLock() {
        let minutes = data.security.autoLockMinutes
        // Locking hangs up, and nobody touches the screen with the phone at their ear.
        if call != nil { lastActivity = Date(); return }
        // Locking stops a story part-way out to its audience, and nobody touches the screen while waiting for one.
        if storyUploadProgress != nil { lastActivity = Date(); return }
        guard minutes > 0, Date().timeIntervalSince(lastActivity) > Double(minutes) * 60 else { return }
        lock(keepingKeys: true)
    }

    /// The iPhone locked: Pulshade locks with it, unless auto-lock is set to never. Not during a call (locking
    /// hangs up) or while a story is going out; then it locks when it's next brought back.
    func deviceLocked() {
        guard phase == .unlocked, data.security.autoLockMinutes > 0 || data.security.lockImmediately else { return }
        if call != nil || storyUploadProgress != nil { lockWhenBack = true; return }
        lock(keepingKeys: true)
    }

    /// Pulshade went to the background. With "Immediately" it locks now, with the same
    /// exceptions as `deviceLocked`.
    func leftApp() {
        guard phase == .unlocked, data.security.lockImmediately else { return }
        if call != nil || storyUploadProgress != nil { lockWhenBack = true; return }
        lock(keepingKeys: true)
    }

    /// A lock put off by a call or a story upload, done when the app is next brought back.
    @ObservationIgnored private var lockWhenBack = false

    /// Face ID would open one identity without asking which, skipping a decoy, so it's off while one is set.
    var biometricsBlocked: Bool { hasDecoy || hasPanic }
    var biometricsOn: Bool { !biometricsBlocked && vault.hasBiometrics }

    // MARK: Decoy & panic

    enum PasscodeSetupError: Error { case inUse, tooShort, wrongCurrent }

    /// In a decoy, these show what the decoy pretended to set up, so its settings look like the real thing.
    var hasDecoy: Bool { isPrimary ? data.decoySeed != nil : data.facade.decoy }

    /// A second, harmless identity behind its own passcode. It carries your name and theme so it looks
    /// like the real thing, with nothing in it.
    func setDecoy(passcode: String) async throws {
        guard passcode.count >= 6 else { throw PasscodeSetupError.tooShort }
        guard isPrimary else { return pretend { $0.decoy = true } }
        guard let main = identity else { return }
        let vault = vault
        guard !(await Task.detached { vault.passcodeInUse(passcode) }.value) else { throw PasscodeSetupError.inUse }
        let decoy = Identity.generate()
        var decoyData = AppData()
        decoyData.profile.name = data.profile.name
        decoyData.theme = data.theme
        decoyData.relay = data.relay
        try await Task.detached { try vault.setSlot(1, identity: decoy, passcode: passcode) }.value
        do {
            // Locked meanwhile (the stretching takes a while): this account can't note the decoy any more.
            guard identity?.fingerprint == main.fingerprint else { throw CancellationError() }
            try vault.save(decoyData, with: decoy)
        } catch {
            // A passcode that works but that the account doesn't know of would leave Face ID on, and its file would be
            // taken for filler: it's taken away again, and the person is told it wasn't saved.
            try? vault.clearSlot(1, identity: decoy)
            throw error
        }
        data.decoySeed = decoy.seed
        vault.disableBiometrics()
        // A decoy means no helper: the real account's envelope keys must not stay in the shared Keychain, where
        // someone who only has the decoy passcode (and the device) could reach them. Read what it already holds
        // first, then leave nothing of it.
        drainHelperInbox()
        HelperStore.clear()
        helperWritten = nil
        helperKnown = false
        save()
        rebalanceFiles()
    }

    /// Puts the decoy and panic passcodes behind new ones, keeping what they open: the same decoy account (and anything in
    /// it) and the same panic landing account, sealed again the way this build seals a slot (Argon2id, tied to this
    /// device's Secure Enclave). Asked for with the real account's new PIN when a 4-digit one must go
    /// (`ChangePasscodeSheet`), so neither is left on a keypad the lock screen no longer shows, nor sealed the older way.
    /// A new passcode may already open its own slot (a second try after one half worked), never any other. In a decoy it
    /// changes nothing, as setting either up there doesn't.
    func renewDisguises(decoy: String?, panic: String?) async throws {
        for new in [decoy, panic].compactMap({ $0 }) where new.count < LockStyle.minimumLength { throw PasscodeSetupError.tooShort }
        if let decoy, decoy == panic { throw PasscodeSetupError.inUse }
        guard isPrimary, phase == .unlocked, identity != nil else { return }
        let vault = vault
        func opensOnly(_ passcode: String, slot: Int) async -> Bool {
            switch await Task.detached(operation: { try? vault.unlock(passcode: passcode) }).value {
            case nil: return true
            case let .identity(_, at)?: return at == slot && slot == 1
            case let .panic(_, at)?: return at == slot && slot == 2
            }
        }
        let decoyWho = try data.decoySeed.map { try Identity(seed: $0) }
        let landing = try data.panicSeed.map { try Identity(seed: $0) }
        if let decoy, decoyWho != nil, !(await opensOnly(decoy, slot: 1)) { throw PasscodeSetupError.inUse }
        if let panic, landing != nil, !(await opensOnly(panic, slot: 2)) { throw PasscodeSetupError.inUse }
        if let decoy, let decoyWho { try await Task.detached { try vault.setSlot(1, identity: decoyWho, passcode: decoy) }.value }
        if let panic, let landing { try await Task.detached { try vault.setSlot(2, identity: landing, passcode: panic, panic: true) }.value }
    }

    func removeDecoy() {
        guard isPrimary else { return pretend { $0.decoy = false } }
        guard let seed = data.decoySeed else { return }
        // Only forget the seed once the slot really was cleared; otherwise a live decoy passcode would be
        // reported as removed and dropped from the files that track it.
        do { try vault.clearSlot(1, identity: try? Identity(seed: seed)) } catch { return }
        data.decoySeed = nil
        // Face ID may have been turned on inside the decoy.
        vault.disableBiometrics()
        save()
        rebalanceFiles()
    }

    var hasPanic: Bool { isPrimary ? data.panicSeed != nil : data.facade.panic }

    /// Inside a decoy, setting up a decoy or panic passcode only changes what the decoy's settings show.
    private func pretend(_ change: (inout Facade) -> Void) {
        change(&data.facade)
        save()
    }

    /// Keeps the decoy and panic identities wearing the real one's name, theme and settings (so the lock screen
    /// looks the same whichever opened last), and rewrites them and the filler files together, so every data
    /// file changes at the same moment and none stands out.
    ///
    /// A decoy holds no other account's keys and can't tell the real files from filler, so its session writes every
    /// other data file and Keychain item back as it is (`Vault.rewriteOthers`): the dates on the files and the items
    /// then move together as they do after the real account's session. What is in them doesn't change, which someone
    /// who copies the phone before and after can still see.
    private func refreshDisguises() {
        settleSaves()
        guard !diskWiped, let identity, phase == .unlocked else { return }
        guard isPrimary else { vault.rewriteOthers(than: identity); return }
        var real = [identity]
        // A decoy or panic account whose keys can't be worked out right now still has its file in the folder, and
        // nothing here could tell that file from filler.
        var unknown = false
        for seed in [data.decoySeed, data.panicSeed].compactMap({ $0 }) {
            guard let other = try? Identity(seed: seed) else { unknown = true; continue }
            // One that won't open is left as it is rather than replaced with an empty one.
            guard var copy = try? vault.load(with: other) ?? AppData() else { real.append(other); continue }
            copy.profile.name = data.profile.name
            copy.theme = data.theme
            copy.security = data.security
            try? vault.save(copy, with: other)
            real.append(other)
        }
        // Then no file is given new bytes: every other one is written back as it is, as from a decoy's session.
        guard !unknown else { vault.rewriteOthers(than: identity); return }
        vault.refreshFillers(real: real)
    }

    /// After updating from a build whose data files had no Keychain keys: the main account gives every one (its own, the
    /// decoy's and panic's, the fillers) its key in one go, so the Keychain's creation dates don't single out the real one.
    private func wrapDataFilesTogether() {
        guard isPrimary, vault.hasUnwrappedDataFiles else { return }
        save()
        settleSaves()
        refreshDisguises()
    }

    /// After updating from a build that made a filler's Keychain item anew at every lock and never a real file's: the
    /// items' creation dates (and, now and then, their lengths) said which data files were real. The main account makes
    /// every one anew together, once, keeping the keys they hold (`Vault.evenOutDataKeys`); after that they are only
    /// ever written over, or made anew all together. Checked at each unlock of the main account, so a pass that was
    /// cut short is done again. Never from a decoy.
    private func evenOutDataKeys() {
        guard isPrimary, let identity else { return }
        // Where the real files' sizes stand as the session starts, so the lock's pass can tell if one grew.
        let extras = [data.decoySeed, data.panicSeed].compactMap { $0 }.compactMap { try? Identity(seed: $0) }
        vault.noteLargest(real: [identity] + extras)
        guard vault.dataKeysStandOut else { return }
        settleSaves()
        vault.evenOutDataKeys()
    }

    private func rebalanceFiles() {
        settleSaves()
        guard let identity else { return }
        let seeds = [data.decoySeed, data.panicSeed].compactMap { $0 }
        let extras = seeds.compactMap { try? Identity(seed: $0) }
        // An account whose keys can't be worked out would be counted as filler, and filler can be trimmed.
        guard extras.count == seeds.count else { return }
        vault.rebalance(real: [identity] + extras)
    }

    /// A passcode that silently destroys the real identity and opens an empty one instead.
    func setPanic(passcode: String) async throws {
        guard passcode.count >= 6 else { throw PasscodeSetupError.tooShort }
        guard isPrimary else { return pretend { $0.panic = true } }
        guard let main = identity else { return }
        let vault = vault
        guard !(await Task.detached { vault.passcodeInUse(passcode) }.value) else { throw PasscodeSetupError.inUse }
        let landing = Identity.generate()
        var landingData = AppData()
        landingData.profile.name = data.profile.name
        landingData.theme = data.theme
        landingData.relay = data.relay
        // What the landing account needs to take the real account's relay backup away after the panic passcode.
        landingData.pendingBackupForget = backupProof("pulshade.backup.get.v1", main).key
        try await Task.detached { try vault.setSlot(2, identity: landing, passcode: passcode, panic: true) }.value
        do {
            guard identity?.fingerprint == main.fingerprint else { throw CancellationError() }
            try vault.save(landingData, with: landing)
        } catch {
            // As with a decoy: never a panic passcode the account doesn't know of (it would wipe the account and then
            // have nothing it could open).
            try? vault.clearSlot(2, identity: landing)
            throw error
        }
        data.panicSeed = landing.seed
        // The next backup carries the token's hash to the relay.
        data.backupDigest = nil
        vault.disableBiometrics()
        // No helper with a panic passcode set: the real account's envelope keys go from the shared Keychain now.
        drainHelperInbox()
        HelperStore.clear()
        helperWritten = nil
        helperKnown = false
        save()
        rebalanceFiles()
        scheduleBackup(after: 5...30)
    }

    func removePanic() {
        guard isPrimary else { return pretend { $0.panic = false } }
        guard let seed = data.panicSeed else { return }
        do { try vault.clearSlot(2, identity: try? Identity(seed: seed)) } catch { return }
        data.panicSeed = nil
        save()
        rebalanceFiles()
    }

    /// Inside a decoy this really turns Face ID on, for the decoy: it then opens the decoy, as it would the real one.
    func setBiometrics(_ on: Bool) {
        guard let identity, !biometricsBlocked else { return }
        if on { try? vault.enableBiometrics(for: identity, slot: slot) } else { vault.disableBiometrics() }
    }

    func unlockWithBiometrics() async -> Bool {
        let vault = vault
        guard let (identity, slot) = try? await Task.detached(operation: {
            try vault.unlockWithBiometrics(reason: "unlock PULSHADE")
        }).value else { return false }
        if covered {
            if slot == self.slot, identity.fingerprint == self.identity?.fingerprint {
                uncover()
                return true
            }
            // Face ID turned on in another account than the one covered: that one closes, as with a passcode (`unlock`).
            covered = false
            lock()
        }
        dataUnreadable = false
        guard let stored = try? storedData(identity) else { return false }
        self.identity = identity
        self.slot = slot
        data = stored
        recountAttempts()
        failedAttempts = 0
        didUnlock()
        return true
    }

    /// The active persona's fingerprint.
    var fingerprint: String { me(activePersona)?.fingerprint ?? "pulshade" }

    /// The active persona's public signing key, as the relay knows it (base64).
    var publicKey: String { me(activePersona)?.card.signing.base64EncodedString() ?? "" }
    var recoveryCode: String { identity?.recoveryCode ?? "" }

    /// Whether the chats list should still ask for the recovery code to be saved. Never in a decoy or a persona's view
    /// of things: only the account itself has one.
    var recoveryReminderDue: Bool { isPrimary && data.recoveryUnsaved == true }

    /// The person says they have written the recovery code down.
    func markRecoverySaved() {
        guard data.recoveryUnsaved != nil else { return }
        data.recoveryUnsaved = nil
        save()
    }

    // MARK: - Relay sync

    /// Sends something to a contact through their ratchet sessions, opening them first if needed.
    /// Every one of their devices gets its own copy.
    func enqueue(_ payload: Payload, to contact: Contact, message: UUID? = nil, resendOf: UUID? = nil) {
        guard let i = contactIndex(contact.fingerprint, contact.persona) else { return }
        // An invite to a group whose settings are too big to go inline names a copy on the blob store instead; it waits
        // (in `sendPending`) until that is there.
        var payload = payload
        if case let .groupInvite(invite) = payload, SettingsRef.needsBlob(invite.settings, limit: settingsInlineLimit) {
            guard let g = groupIndex(invite.settings.group, persona: contact.persona), var shared = data.conversations[g].shared,
                  let (ref, done) = settingsBlob(invite.settings, in: &shared) else { return }
            data.conversations[g].shared = shared
            payload = .groupInviteRef(GroupInviteRef(invite, settings: ref))
            if !done { tendSettingsUploads() }
        }
        for d in data.contacts[i].devices.indices where !isDormant(contact: i, device: d) {
            // A friend's device you haven't allowed only keeps what's worth having later: no signals, no calls (an old
            // one would ring when you allow it).
            if !data.contacts[i].isSelf, data.contacts[i].devices[d].unconfirmed == true, payload.isPassing { continue }
            // A signal waiting for keys is only worth its newest copy: a device that never answers would otherwise
            // collect every "typing" sent to it, here and then on the relay.
            if payload.isEphemeral, data.contacts[i].devices[d].session?.canSend != true {
                data.contacts[i].devices[d].pending.removeAll { $0.payload.isEphemeral }
            }
            // One copy sent again waits for keys at a time, however long they take.
            if let resendOf { data.contacts[i].devices[d].pending.removeAll { $0.resendOf == resendOf } }
            data.contacts[i].devices[d].pending.append(PendingPayload(payload: payload, message: message, resendOf: resendOf))
            // A device whose spare key is being fetched gets its keys from that, and what waits goes then.
            if data.contacts[i].devices[d].session == nil && data.contacts[i].devices[d].handshake == nil
                && data.contacts[i].devices[d].awaitingHello != true && !sparesFetching.contains(sessionKey(contact: i, device: d)) {
                openKeys(contact: i, device: d)
            }
        }
        sendPending(contact: i)
    }

    /// One payload to a contact over their chat's sessions, for code in other files; `message` ties it to a message of
    /// yours, for its ticks.
    func sendDirect(_ payload: Payload, to contact: Contact, message: UUID? = nil) {
        enqueue(payload, to: contact, message: message)
    }

    /// Encrypts whatever is waiting for each of a contact's devices, where the session can send yet.
    func sendPending(contact i: Int) {
        for d in data.contacts[i].devices.indices {
            // A friend's new device you haven't allowed: what's for it waits here, at most the newest few hundred. Only
            // the empty opener goes (`Payload.opener`): it says nothing, but without a first message from this side
            // their new device can't write, and what it sends is what you'd want to see once you allow it.
            let held = !data.contacts[i].isSelf && data.contacts[i].devices[d].unconfirmed == true
            if held, data.contacts[i].devices[d].pending.count > Self.maxHeldPending {
                // The opener is never what makes way.
                let all = data.contacts[i].devices[d].pending
                let openers = all.filter { $0.payload == Payload.opener }
                data.contacts[i].devices[d].pending = openers + all.filter { $0.payload != Payload.opener }.suffix(Self.maxHeldPending)
            }
            guard var session = data.contacts[i].devices[d].session, session.canSend,
                  data.contacts[i].devices[d].needsUpdate != true,
                  !data.contacts[i].devices[d].pending.isEmpty else { continue }
            // Nothing is sent to someone whose post-quantum keys aren't known (they are asked for), or whose app has none.
            guard data.contacts[i].pq != nil || data.contacts[i].isSelf else { sendPQIntro(contact: i); continue }
            var pending = data.contacts[i].devices[d].pending
            data.contacts[i].devices[d].pending = []
            if held {
                data.contacts[i].devices[d].pending = pending.filter { $0.payload != Payload.opener }
                pending = pending.filter { $0.payload == Payload.opener }
                if pending.isEmpty { continue }
            }
            for item in pending {
                // An invite naming settings still going up to the blob store waits for them; one whose copy runs out within
                // half a day is dropped. (An upload no longer listed was done and has made way for newer ones: one given
                // up takes its invites with it.)
                if case let .groupInviteRef(ref) = item.payload {
                    guard ref.settings.expires.timeIntervalSince(RelayClock.now) > 12 * 3600 else { continue }
                    if settingsUpload(ref.settings.id, group: ref.settings.group, persona: data.contacts[i].persona)?.done == false {
                        data.contacts[i].devices[d].pending.append(item)
                        continue
                    }
                }
                // To an app that reads frames, big things go without the base64 that nearly doubles them at each
                // layer. Short messages are sent exactly as before.
                let frames = data.contacts[i].devices[d].readsFrames == true
                guard let plain = try? item.payload.wire(framed: frames) else {
                    data.contacts[i].devices[d].pending.append(item)
                    continue
                }
                // Post-quantum chunks fill the padding the envelope has anyway. Not while our own keys still go along
                // in the envelope (`pqCardSent`), which makes it bigger than this can tell.
                let framed = frames && plain.count + 16 > Self.smallEnvelope
                let carriesCard = data.contacts[i].pqCardSent != true && !data.contacts[i].isSelf
                let fit: ((RatchetMessage) -> (size: Int, room: Int))? = carriesCard ? nil : { candidate in
                    guard let body = try? Payload.ratchet(candidate).wire(framed: framed) else { return (0, -1) }
                    return Envelope.ratchetFit(body: body.count)
                }
                guard let message = try? session.encrypt(plain, fit: fit) else {
                    // Couldn't be sealed: keep it to try again rather than dropping it silently.
                    data.contacts[i].devices[d].pending.append(item)
                    continue
                }
                seal(.ratchet(message), contact: i, device: d, message: item.message, ephemeral: item.payload.isEphemeral,
                     collapse: item.payload.collapseKind, resendOf: item.resendOf,
                     story: item.payload.storyID, viewReport: item.payload.storyViewID, rings: item.payload.rings,
                     framed: framed, wakes: item.payload.isInvite, lane: item.payload.isReceipt ? Lanes.once("receipt") : nil)
            }
            data.contacts[i].devices[d].session = session
        }
    }

    /// Whether keys may be pinned for a contact: if the invite that added them committed to their post-quantum keys, only keys
    /// that match it. Without such an invite (a public handle, a group, a request) the first verified card is what there is.
    private func pinMatchesInvite(_ pin: PQPin, contact: Contact?) -> Bool {
        guard let commit = contact?.pqCommit else { return true }
        return pin.commitment == commit
    }

    /// Sends this account's post-quantum card to a contact that hasn't got it: the way their keys are asked for, since they
    /// answer an introduction with theirs. Once per contact; a classical introduction is answered whenever one arrives.
    private func sendPQIntro(contact i: Int, force: Bool = false) {
        let c = data.contacts[i]
        guard c.pqCardSent != true || force, !c.isSelf, !c.devices.isEmpty, c.tooOld == nil, let me = me(c.persona) else { return }
        seal(.pqIntro(me.pqCard), contact: i, device: 0)
    }

    /// Every contact made before post-quantum keys, once after an update: introduces this account to it, and gets theirs back
    /// if their app has them. The contact, its chat and its session all stay as they were.
    func introducePQToContacts() {
        for i in data.contacts.indices where data.contacts[i].pq == nil && !data.contacts[i].hidden && !data.contacts[i].awaitingAcceptance {
            sendPQIntro(contact: i)
        }
    }

    /// When this device last answered a contact's classical introduction with its own card (memory only).
    @ObservationIgnored private var introRepliedAt: [String: Date] = [:]
    private static let introReplyGap: TimeInterval = 600

    /// Whether a contact's classical introduction may be answered now, and notes that it was.
    private func introReplyDue(_ fp: String, _ persona: UUID?) -> Bool {
        let key = "\(persona?.uuidString ?? "main")|\(fp)"
        if let last = introRepliedAt[key], Date().timeIntervalSince(last) < Self.introReplyGap { return false }
        introRepliedAt[key] = Date()
        return true
    }

    /// A classical envelope from a contact who has post-quantum keys or never will (an app from before): refused, and the person
    /// is told once a day to ask them to update, by name.
    private func noteTooOld(_ signer: Data, persona: UUID?) {
        guard let i = contactIndex(Identity.fingerprint(of: signer), persona), !data.contacts[i].isSelf else { return }
        if let last = data.contacts[i].tooOld, Date().timeIntervalSince(last) < 24 * 3600 { return }
        data.contacts[i].tooOld = Date()
        if let c = data.conversations.firstIndex(where: { $0.kind == .direct && $0.members == [data.contacts[i].fingerprint] && $0.persona == persona }) {
            data.conversations[c].messages.append(Message(sender: "system", text: "\(data.contacts[i].displayName) needs to update Pulshade before you can message each other.",
                                                          date: Date()))
        }
        save()
    }

    /// This device, as a contact should reach it: its id and the mailbox it reads them on.
    private func myDevice(for i: Int) -> DeviceCard {
        if data.contacts[i].receiveKey == nil { data.contacts[i].receiveKey = Mailbox.make().receiveKey }
        return DeviceCard(id: deviceID(for: data.contacts[i].persona), sendID: Mailbox.sendID(for: data.contacts[i].receiveKey!),
                          vouch: data.contacts[i].persona == nil ? data.deviceVouch : nil)
    }

    /// Opens a session with one device, introducing this device at the same time.
    private func startHandshake(contact i: Int, device d: Int) {
        guard let (handshake, request) = signedHandshake(persona: data.contacts[i].persona, to: data.contacts[i].signingKey, context: .device) else { return }
        if let earlier = data.contacts[i].devices[d].handshake { keepEarlierAsk(earlier, contact: i, device: d) }
        data.contacts[i].devices[d].handshake = handshake
        data.contacts[i].devices[d].needsKeys = nil
        // Only the newest ask is any use (it carries the keys this device is waiting on), so it replaces the last one
        // on the relay: a device that never answers holds one, however often it's asked.
        seal(.deviceHello(myDevice(for: i), request), contact: i, device: d, collapse: "hello")
    }

    /// Keeps an ask for keys that a newer one replaces: its answer may already be on the relay, waiting for this phone
    /// to wake. Only a few, and none older than `askLifetime`.
    private func keepEarlierAsk(_ ask: PendingHandshake, contact i: Int, device d: Int) {
        var asks = (data.contacts[i].devices[d].earlierAsks ?? []) + [ask]
        asks.removeAll { Date().timeIntervalSince($0.startedAt) > Self.askLifetime }
        data.contacts[i].devices[d].earlierAsks = Array(asks.suffix(Self.earlierAsksKept))
    }

    /// How many asks for keys, before the current one, are still taken an answer for.
    static let earlierAsksKept = 3
    /// How long the secret half of an unanswered ask for keys is kept: an answer that comes later can't be opened, and the
    /// chat mends by asking again (see docs/protocol.md, section 2). A friend request waiting to be accepted keeps its
    /// ask for `requestAskLifetime`, since nothing else can finish it.
    static let askLifetime: TimeInterval = 8 * 86_400
    static let requestAskLifetime: TimeInterval = replayWindow

    /// Forgets handshake secrets past their time: asks older than `askLifetime` (a request's, `requestAskLifetime`), and
    /// replaced spares past `spareGrace`. At unlock and with the rest of the upkeep, so they go on time even with the app
    /// left open. A device left with no keys and no ask is asked again (or its spare taken) by `resumeKeyFetch`.
    /// Old keys of skipped messages go the same way (`Ratchet.skippedLifetime`).
    @discardableResult
    func pruneHandshakeSecrets(now: Date = Date()) -> Bool {
        var changed = false
        for i in data.contacts.indices {
            let life = data.contacts[i].awaitingAcceptance ? Self.requestAskLifetime : Self.askLifetime
            for d in data.contacts[i].devices.indices {
                let link = data.contacts[i].devices[d]
                if let asks = link.earlierAsks, asks.contains(where: { now.timeIntervalSince($0.startedAt) > life }) {
                    let kept = asks.filter { now.timeIntervalSince($0.startedAt) <= life }
                    data.contacts[i].devices[d].earlierAsks = kept.isEmpty ? nil : kept
                    changed = true
                }
                if let ask = link.handshake, now.timeIntervalSince(ask.startedAt) > life {
                    changed = true
                    data.contacts[i].devices[d].handshake = nil
                    if link.session == nil && !data.contacts[i].awaitingAcceptance && !link.id.isEmpty {
                        data.contacts[i].devices[d].needsKeys = true
                    }
                }
                if let session = link.session, session.hasExpiredSkipped(now: now) {
                    data.contacts[i].devices[d].session?.dropExpiredSkipped(now: now)
                    changed = true
                }
            }
            let grace = now.addingTimeInterval(-Self.spareGrace)
            if data.contacts[i].oldSpares?.contains(where: { ($0.retiredAt ?? .distantPast) <= grace }) == true {
                data.contacts[i].oldSpares?.removeAll { ($0.retiredAt ?? .distantPast) <= grace }
                if data.contacts[i].oldSpares?.isEmpty == true { data.contacts[i].oldSpares = nil }
                changed = true
            }
        }
        return changed
    }

    /// When this device last opened fresh keys with a device because the post-quantum ratchet had stalled, by
    /// `sessionKey`. Memory only: at most one such ask a day per device.
    @ObservationIgnored private var pqRefreshedAt: [String: Date] = [:]

    /// Opens fresh keys with any device whose session's post-quantum ratchet has stalled (`Ratchet.postQuantumStalled`):
    /// the new handshake's root is post-quantum, as SPQR starts over when its epochs stop moving. The chat goes on on the
    /// old keys until the answer comes.
    private func refreshStalledPostQuantum() {
        let now = Date()
        for i in data.contacts.indices where !data.contacts[i].awaitingAcceptance {
            for d in data.contacts[i].devices.indices {
                let link = data.contacts[i].devices[d]
                guard let session = link.session, session.canSend, session.postQuantumStalled, link.handshake == nil,
                      link.awaitingHello != true, link.needsUpdate != true, link.unconfirmed != true,
                      !isDormant(contact: i, device: d) else { continue }
                let key = sessionKey(contact: i, device: d)
                guard now.timeIntervalSince(pqRefreshedAt[key] ?? .distantPast) > 86_400, !sparesFetching.contains(key) else { continue }
                pqRefreshedAt[key] = now
                startHandshake(contact: i, device: d)
            }
        }
    }

    /// Takes back an ask for keys still waiting in the outbox: it was answered already, through an earlier one.
    /// Whether it was: false when it has gone, or is going.
    @discardableResult
    private func withdrawHello(contact i: Int, device d: Int) -> Bool {
        // By kind and mailbox, not by tag: the tag changes every few minutes, and an ask queued earlier still counts.
        let box = data.contacts[i].devices[d].sendID
        let before = data.outbox.count
        data.outbox.removeAll { $0.collapseKind == "hello" && $0.sendID == box && !sendingIDs.contains($0.id) }
        return data.outbox.count < before
    }

    /// Answers a device's handshake. We speak first, so we say who we are straight away. `spare`: the ask is a spare key
    /// they left for us (see `SpareSlot`), so the answer also says which device this is, since they may not know it yet.
    /// `sentAt`: when they sent the ask, by their clock, where it's known.
    /// The ask must carry the asking device's keys, signed by its account, and its own signature over the ask; the keys
    /// are pinned (`pinDeviceKey`), and the answer is signed by this device's keys in turn. Whether it was answered.
    @discardableResult
    private func acceptSession(_ request: SessionInit, contact i: Int, device d: Int, spare: Bool = false, sentAt: Date? = nil,
                               context: HandshakeContext) -> Bool {
        let persona = data.contacts[i].persona
        guard let me = me(persona), let mine = deviceKey(for: persona),
              let theirPin = askerPin(request, contact: i, device: data.contacts[i].devices[d].id, context: context),
              !isRevoked(contact: i, id: data.contacts[i].devices[d].id, pin: theirPin),
              let (session, answer) = try? Handshake.accept(request, me: me, initiatorAgreement: data.contacts[i].agreementKey,
                                                             initiatorPin: theirPin, responderPin: mine.card.pin),
              let signed = try? Handshake.signed(answer, by: mine.key, card: mine.card,
                                                 HandshakeParties(from: me.card.signing, to: data.contacts[i].signingKey,
                                                                  device: deviceID(for: persona)),
                                                 askKem: request.kem, askerPin: theirPin) else { return false }
        pinDeviceKey(theirPin, contact: i, device: d)
        // What they wrote on the keys this replaces, still on its way, stays readable for now.
        if let old = data.contacts[i].devices[d].session { keepRecovered(old, sessionKey(contact: i, device: d)) }
        data.contacts[i].devices[d].session = session
        data.contacts[i].devices[d].handshake = nil
        data.contacts[i].devices[d].earlierAsks = nil
        data.contacts[i].devices[d].needsKeys = nil
        data.contacts[i].devices[d].awaitingHello = nil
        data.contacts[i].devices[d].answeredAt = nil
        data.contacts[i].devices[d].acceptedHello = request.ephemeral
        data.contacts[i].devices[d].acceptedHelloAt = sentAt
        data.contacts[i].devices[d].sessionAskAt = nil
        data.contacts[i].devices[d].spareTakenAt = nil
        // New keys are in place: no more asking for them because of messages that were read with the old ones.
        unreadable[sessionKey(contact: i, device: d)] = nil
        seal(spare ? .spareAccept(myDevice(for: i), signed) : .sessionAccept(signed), contact: i, device: d)
        // Someone who used a link that left the app isn't a contact yet: they get the name and picture, and the rest of
        // the profile only once their chat is taken in (`takeRequest`).
        // Whatever started the keys (a first hello, a new device, keys asked for again): a modified app mustn't get the full
        // profile just by starting them over another way.
        let withheld = profileWithheld(contact: i)
        let first: Payload = data.contacts[i].isSelf ? .sync(.hello)
            : profilePayload(data.contacts[i].persona, for: data.contacts[i].fingerprint, nameOnly: withheld)
        data.contacts[i].devices[d].pending.insert(PendingPayload(payload: first, message: nil), at: 0)
        // A held friend's device gets the empty opener now; the profile waits with the rest until you allow it.
        if !data.contacts[i].isSelf, data.contacts[i].devices[d].unconfirmed == true {
            data.contacts[i].devices[d].pending.insert(PendingPayload(payload: .opener, message: nil), at: 0)
        }
        sendPending(contact: i)
        resendUnconfirmed(contact: i, device: d)
        return true
    }

    /// When each device last had what wasn't confirmed sent again because of new keys. Memory only.
    @ObservationIgnored private var keyResendAt: [String: Date] = [:]
    /// The most messages sent again at once because of new keys, newest first; the timed resend covers older ones.
    static let keyResendBatch = 50
    /// The most devices of one contact that happens for in ten minutes.
    static let keyResendDevices = 3

    /// New keys with one of someone's devices: what of yours they haven't confirmed goes again now, to that device, on the
    /// new keys, rather than at the next timed try (which can be a day away). New keys usually mean the old ones had gone
    /// out of step, and what was written on them couldn't be opened on their side; they drop a copy they already have.
    /// At most once every ten minutes per device, the newest `keyResendBatch` messages: a contact asking for new keys over
    /// and over can't make this phone upload its history each time. One sent again by the timer moments ago goes too: that
    /// copy was written on the keys these replace. Groups keep their own mail.
    private func resendUnconfirmed(contact i: Int, device d: Int) {
        let c = data.contacts[i]
        guard !c.isSelf, !c.hidden, c.devices.indices.contains(d),
              let convo = directConversation(with: c.fingerprint, persona: c.persona) else { return }
        let key = sessionKey(contact: i, device: d)
        let now = Date(), cutoff = now.addingTimeInterval(-Self.resendWindow)
        guard now.timeIntervalSince(keyResendAt[key] ?? .distantPast) > 600 else { return }
        // Nor by turning up as one new phone after another.
        let all = key.dropLast(c.devices[d].id.hex.count)
        guard keyResendAt.count(where: { $0.key.hasPrefix(all) && now.timeIntervalSince($0.value) < 600 }) < Self.keyResendDevices else { return }
        let due = convo.messages.filter { message in
            message.isMine && !message.isVideo && message.status == .sent && message.date > cutoff
                && (message.expiresAt.map { $0 > now } ?? true) && mediaIsReadable(message)
        }.suffix(Self.keyResendBatch)
        guard !due.isEmpty else { return }
        keyResendAt[key] = now
        for message in due {
            guard let wire = wireForResend(message, in: convo, for: c) else { continue }
            noteResent(message.id, in: convo.id, at: now)
            data.contacts[i].devices[d].pending.removeAll { $0.resendOf == message.id }
            data.contacts[i].devices[d].pending.append(PendingPayload(payload: .message(wire), message: nil, resendOf: message.id))
        }
        sendPending(contact: i)
    }

    /// Seals a payload to one of a contact's devices, as the persona that knows them, and queues it.
    private func seal(_ payload: Payload, contact i: Int, device d: Int, message: UUID? = nil, ephemeral: Bool = false,
                      collapse: String? = nil, resendOf: UUID? = nil, story: UUID? = nil, viewReport: UUID? = nil, rings: Bool = false, framed: Bool = false,
                      wakes: Bool = false, toSendID: Data? = nil, toRelay: String?? = nil, lane: String? = nil) {
        let c = data.contacts[i]
        guard c.devices.indices.contains(d), let me = me(c.persona) else { return }
        let blob: Data
        var introduces = false
        if let pin = c.pq ?? (c.isSelf ? me.pq.pin : nil) {
            // Their post-quantum keys are known: version 3. Ours go along until they're known to have them.
            let introduce = c.pqCardSent != true && !c.isSelf
            guard let sealed = try? Envelope.seal(payload, from: me, device: deviceID(for: c.persona),
                                                  to: EnvelopeRecipient(agreement: c.agreementKey, pq: pin), framed: framed,
                                                  introduce: introduce) else { return }
            blob = sealed
            if introduce { data.contacts[i].pqCardSent = true }
            // Key setup and other control messages now carry a signature, so they are bigger than the messages sent beside them
            // and must still go first and on the ordinary lane.
            introduces = introduce || !payload.isRatchet
        } else if payload.carriesPQCard {
            // Nothing is known of their post-quantum keys, and this is what carries ours: the one classical envelope left.
            guard let sealed = try? Envelope.sealIntroduction(payload, from: me, device: deviceID(for: c.persona), to: c.agreementKey)
            else { return }
            blob = sealed
            data.contacts[i].pqCardSent = true
            introduces = true
        } else {
            // Not to anyone whose keys are unknown: nothing classical goes out. Their keys are asked for (by sending ours);
            // a message that was waiting stays where it is (`sendPending`).
            sendPQIntro(contact: i)
            return
        }
        let sendID = toSendID ?? c.devices[d].sendID
        // Only the newest of these waits for a mailbox.
        if ephemeral { data.outbox.removeAll { $0.ephemeral == true && $0.sendID == sendID } }
        // A friend request is the one thing besides a message that should wake a locked phone: it's how you hear that
        // someone wants to talk to you. The relay is only asked to wake for mail that says so.
        var asksToWake = wakes
        if case .request = payload { asksToWake = true }
        var outgoing = Outgoing(sendID: sendID, blob: blob, relay: toRelay ?? c.relay, message: message, ephemeral: ephemeral ? true : nil,
                                story: story, viewReport: viewReport, lane: lane ?? (c.persona == nil ? nil : Outgoing.lane(for: c.persona)), rings: rings ? true : nil,
                                wakes: asksToWake ? true : nil)
        if introduces { outgoing.introduces = true }
        // A signal carries no lifetime of its own (from build 22): one marked short-lived told the relay which deposits
        // were typing or "I'm here" rather than messages. A device that's away still doesn't come back to a pile of them:
        // the newest of a kind replaces the one before, and typing that arrives late is ignored (`isFreshSignal`).
        if let collapse {
            outgoing.collapse = Self.collapseTag(collapse, sendID: sendID, from: deviceID(for: c.persona))
            outgoing.collapseKind = collapse
        } else if let resendOf {
            outgoing.collapse = Self.resendTag(resendOf, sendID: sendID, from: deviceID(for: c.persona))
            outgoing.collapseKind = "resend"
            outgoing.resendOf = resendOf
            // As on the relay: the newest copy takes the place of one that hasn't left this phone yet. Not of one carrying
            // this account's post-quantum keys, which what follows it needs.
            data.outbox.removeAll {
                $0.collapseKind == "resend" && $0.collapse == outgoing.collapse && $0.introduces != true && !sendingIDs.contains($0.id)
            }
        }
        // Stamped so a Burn can take it back from the relay while it waits. Not signals, and not the Burn's own farewells.
        if !ephemeral && !burning {
            let stamp = Recall.stamp(me.recallKey)
            outgoing.recallN = stamp.n
            outgoing.recallHash = stamp.hash
        }
        data.outbox.append(outgoing)
        sealsMade += 1
        #if DEBUG
        sealTap?(outgoing)
        #endif
        kick()
    }

    #if DEBUG
    /// Tests: every envelope sealed for a contact, as it goes into the outbox.
    @ObservationIgnored var sealTap: ((Outgoing) -> Void)?
    #endif

    /// How old a typing signal may be, from when it reached the relay, and still be shown: long enough to cross a slow
    /// Tor circuit, short enough that it means something when it lands. ("I'm here" has its own, `presenceLife`.)
    static let signalLife: TimeInterval = 20

    /// Whether a signal that reached the relay at `deposited` (by this device's clock) is still worth showing. One
    /// with no time (an older relay) counts as fresh. `deposited` is the relay's `age` taken from this device's `Date()`
    /// when it was fetched (`RelayClient.fetch`), so it is compared with `Date()` too: `RelayClock.now` would count the
    /// difference between the two clocks as time gone by.
    static func isFreshSignal(deposited: Date?, now: Date = Date()) -> Bool {
        guard let deposited else { return true }
        return now.timeIntervalSince(deposited) <= signalLife
    }

    /// How long one collapse tag lasts. A signal is only kept two minutes and a key request that crosses a boundary
    /// just leaves one extra copy (the receiver ignores a stale ask), so the tag can change often.
    nonisolated static let collapseWindow: TimeInterval = 600

    /// The relay's tag for "the same kind of thing from the same sender": a hash of the kind, this device's id, the
    /// mailbox and a ten-minute window. Within a window it is stable, so the relay can replace the older copy; across
    /// windows it changes, so the relay can't tell for longer than that that signals to one mailbox come from one
    /// sender device.
    nonisolated static func collapseTag(_ kind: String, sendID: Data, from device: Data, at time: Date = Date()) -> Data {
        var hasher = SHA256()
        hasher.update(data: Data("pulshade.collapse.\(kind)".utf8))
        hasher.update(data: sendID)
        hasher.update(data: device)
        var window = Int64((time.timeIntervalSince1970 / collapseWindow).rounded(.down)).bigEndian
        withUnsafeBytes(of: &window) { hasher.update(bufferPointer: $0) }
        return Data(hasher.finalize().prefix(16))
    }

    /// The relay's tag for copies of one message sent again: the same for every try within a three-day window, so each
    /// replaces the one before while it waits. It changes every three days (`resendTagWindow`), so the relay can tie copies
    /// of one message together, and deposits made over different connections to one sender device, for three days at
    /// most rather than for the whole month a message is tried; a new window leaves at most one more copy waiting.
    nonisolated static let resendTagWindow: TimeInterval = 3 * 86_400

    nonisolated static func resendTag(_ message: UUID, sendID: Data, from device: Data, at time: Date = Date()) -> Data {
        var hasher = SHA256()
        hasher.update(data: Data("pulshade.resend".utf8))
        hasher.update(data: sendID)
        hasher.update(data: device)
        withUnsafeBytes(of: message.uuid) { hasher.update(bufferPointer: $0) }
        var window = Int64((time.timeIntervalSince1970 / resendTagWindow).rounded(.down)).bigEndian
        withUnsafeBytes(of: &window) { hasher.update(bufferPointer: $0) }
        return Data(hasher.finalize().prefix(16))
    }

    /// How long a device can stay silent, while another of the same person's devices still talks, before it's left
    /// out of what's sent (an old phone, a reinstall, a laptop put away). Heard from again, it's back at once.
    static var dormantAfter: TimeInterval = 30 * 24 * 3600

    /// A device left out of sending: silent for `dormantAfter` while another device of the same contact was heard
    /// from more recently. A contact's only device is never dormant, so nobody is cut off for being away.
    func isDormant(contact i: Int, device d: Int) -> Bool {
        let devices = data.contacts[i].devices
        guard devices.indices.contains(d), let heard = devices[d].lastHeard,
              Date().timeIntervalSince(heard) > Self.dormantAfter else { return false }
        return devices.indices.contains { $0 != d && (devices[$0].lastHeard ?? .distantPast) > heard }
    }

    /// Notes that a device was heard from: at most once an hour, so a busy chat doesn't rewrite it on every message.
    private func heard(contact i: Int, device d: Int) {
        guard data.contacts[i].devices.indices.contains(d) else { return }
        if let last = data.contacts[i].devices[d].lastHeard, Date().timeIntervalSince(last) < 3600 { return }
        data.contacts[i].devices[d].lastHeard = Date()
    }

    /// Seals a payload to a contact's first device, for introductions.
    private func seal(_ payload: Payload, to fingerprint: String, persona: UUID?, message: UUID? = nil) {
        guard let i = contactIndex(fingerprint, persona), !data.contacts[i].devices.isEmpty else { return }
        seal(payload, contact: i, device: 0, message: message)
    }

    // MARK: Sending again what a relay restart may have emptied

    /// Waiting mail lives in the relay's memory and, from this build's relay on, in a sealed journal on its disk, so a restart or crash keeps it; a relay without the journal, or a lost disk, still empties it. What the relay took but the other side
    /// hasn't confirmed is sent again, with nothing kept anywhere new: a friend request that hasn't been accepted, and
    /// your messages still marked "sent". The other side ignores a message it already has, and answers it with a
    /// receipt again, so a copy that wasn't needed does no harm.
    private var restartsHandled = 0
    /// A request's note, so sending it again carries the words too. Kept while the app is open.
    private var requestNotes: [String: String] = [:]
    /// The longest a message is sent again for after being sent: as long as the relay keeps mail (30 days), so a friend
    /// whose phone was off, or whose keys had to be mended, still gets it. Each copy sent again replaces the one before it
    /// on the relay (`resendTag`), so a friend who is gone for good has one spare copy waiting, not one per try.
    private static let resendWindow: TimeInterval = 30 * 24 * 3600
    /// How long mail this device can't use yet (a contact or device it hasn't met) is left on the relay.
    static let deferredMailLimit: TimeInterval = 10 * 60
    /// How long a message waits for its receipt before it is sent again, then again after the next wait, and so on.
    static var resendGaps: [TimeInterval] = [90, 300, 900, 2700, 7200, 21_600, 86_400]
    @ObservationIgnored private var lastDueCheck = Date.distantPast
    /// When invites to groups were last told about, so a flood of them makes a few banners an hour at most.
    @ObservationIgnored var offerNotices: [Date] = []
    static let offerNoticesPerHour = 5
    #if DEBUG
    /// For tests about other things: invites to groups and channels are taken as if you'd said yes at once.
    @ObservationIgnored var acceptsInvitesForTests = false
    /// For tests from before message requests: someone found by username sends a request to accept, as then.
    @ObservationIgnored var requestsFromSearchForTests = false
    #else
    let acceptsInvitesForTests = false
    let requestsFromSearchForTests = false
    #endif

    /// Whether a message has waited long enough since it was sent, or last sent again. What it has been through is kept
    /// with it (`Message.resentAt`), so one whose turn came while Pulshade was closed goes as soon as it is opened. (It
    /// used to be kept in memory only: each lock and launch started the wait over, and a day-long one never ran out.)
    private func resendIsDue(_ message: Message, now: Date) -> Bool {
        let waited = now.timeIntervalSince(message.resentAt ?? Self.leftAt(message))
        // Noted in the future: this phone's clock has been put back since. Sent once, which notes it afresh.
        return waited >= Self.resendGaps[min(max(message.resends ?? 0, 0), Self.resendGaps.count - 1)] || waited < -60
    }

    /// When the relay took a message, as far as is known: one that waited in the outbox for hours isn't overdue the
    /// moment it goes.
    private static func leftAt(_ message: Message) -> Date { max(message.date, message.sentAt ?? message.date) }

    /// How many of the timetable's waits have run out for a message this old.
    private static func resendStep(age: TimeInterval) -> Int {
        var passed = 0, elapsed: TimeInterval = 0
        // Bounded: a gap of nothing (as a test may set) would otherwise never end.
        while passed < 64 {
            let gap = resendGaps[min(passed, resendGaps.count - 1)]
            guard gap > 0, elapsed + gap <= age else { break }
            elapsed += gap
            passed += 1
        }
        return passed
    }

    /// Notes that a message is going again. Its next wait is the one for its age: a message days old isn't taken through
    /// the short first waits because Pulshade was closed for them.
    private func noteResent(_ id: UUID, in conversation: Conversation.ID, at now: Date) {
        guard let c = data.conversations.firstIndex(where: { $0.id == conversation }),
              let m = data.conversations[c].messages.firstIndex(where: { $0.id == id }) else { return }
        let message = data.conversations[c].messages[m]
        data.conversations[c].messages[m].resentAt = now
        data.conversations[c].messages[m].resends = max((message.resends ?? 0) + 1, Self.resendStep(age: now.timeIntervalSince(Self.leftAt(message))))
    }

    /// The timed resend, looked at every few seconds at most: housekeeping runs more often than that.
    private func resendOverdueMessages(force: Bool = false) {
        guard force || Date().timeIntervalSince(lastDueCheck) >= 15 else { return }
        lastDueCheck = Date()
        resendUnconfirmedMessages(dueOnly: true)
    }

    /// How many restarts have been seen across the relays this account uses.
    private func relayRestartTotal() -> Int {
        var hosts = Set<String>()
        if let main = reachable(nil) { hosts.insert(main) }
        for c in data.contacts { if let r = c.relay, let reach = reachable(r) { hosts.insert(reach) } }
        return hosts.compactMap { URL(string: $0) }.reduce(0) { $0 + RelayClient.restartCount(of: $1) }
    }

    /// The last time the relay was asked for its boot mark, and whether that is under way. Nothing else asks while the
    /// app is busy fetching, so without this a restart would only be noticed after the fact, or not at all.
    @ObservationIgnored private var lastBootCheck = Date.distantPast
    @ObservationIgnored private var checkingBoot = false

    /// Asks the relay for its boot mark about once a minute. A different one is a restart, and what it emptied is sent
    /// again (see `resendAfterRestart`). A tiny request, the same kind the app already makes.
    private func watchRelayBoot() {
        guard appActive, !checkingBoot, Date().timeIntervalSince(lastBootCheck) >= 45, let client = client(nil) else { return }
        checkingBoot = true
        lastBootCheck = Date()
        Task { [weak self] in
            _ = await client.health()
            self?.checkingBoot = false
        }
    }

    /// Housekeeping: notices a restart and sends again what it may have lost.
    private func resendAfterRestart() {
        watchRelayBoot()
        let total = relayRestartTotal()
        guard total > restartsHandled else { return }
        restartsHandled = total
        resendPendingRequests(waking: true)
        resendUnconfirmedMessages()
        resendStoriesAfterRestart()
    }

    /// Your live stories go again to anyone who hasn't said they have them, now rather than at the next timed try:
    /// what the relay was holding for them, the story and its clip, went with the restart. Not the ones still going
    /// out for the first time, which are on their way anyway.
    func resendStoriesAfterRestart() {
        for i in data.stories.indices {
            let story = data.stories[i]
            guard story.author == "me", story.isLive, var delivery = story.delivery,
                  outboxCopies(of: story.id) == 0, storyBacklog[story.id] == nil else { continue }
            let waiting = audience(of: story).filter { !delivery.confirmed.contains($0.fingerprint) }
            guard !waiting.isEmpty else { continue }
            delivery.last = Date()
            // A restart is a fresh reason to try: it leaves the timed tries that were left, and the clip goes too.
            delivery.resends = min(delivery.resends, 1)
            data.stories[i].delivery = delivery
            fanOut(story, to: waiting.map { ($0, true) })
        }
    }

    /// Friend requests still waiting for an answer, sealed again from what the contact already holds: the handshake's
    /// public half comes from its saved secrets, and its mailbox from the key kept for it.
    func resendPendingRequests(waking: Bool = false) {
        for c in data.contacts where c.awaitingAcceptance && !c.isSelf && c.addedAt > Date().addingTimeInterval(-7 * 24 * 3600) {
            guard let handshake = c.devices.first?.handshake, let public_ = handshake.publicEphemeral, let key = c.receiveKey,
                  let kem = try? MLKEM768.PrivateKey(seedRepresentation: handshake.kemSeed, publicKey: nil), me(c.persona) != nil else { continue }
            // Signed again by this device's keys: an unsigned ask isn't taken.
            guard let request = signedAsk(SessionInit(ephemeral: public_, kem: kem.publicKey.rawRepresentation), persona: c.persona,
                                          to: c.signingKey, context: .request) else { continue }
            let note = requestNotes["\(c.persona?.uuidString ?? "main")|\(c.fingerprint)"] ?? ""
            guard let meCard = card(sendID: Mailbox.sendID(for: key), persona: c.persona) else { continue }
            seal(.request(meCard, request, note: note),
                 to: c.fingerprint, persona: c.persona)
            // Sent again only to be sure it arrived: it wakes their phone only when the relay may have lost the first
            // (a restart), not every time this app is opened while it waits.
            if let last = data.outbox.indices.last, data.outbox[last].sendID == c.devices.first?.sendID { data.outbox[last].wakes = waking ? true : nil }
        }
    }

    /// Your own recent messages the relay took but nobody has confirmed. Videos and stories have their own ways of
    /// asking again, so only text, photos and voice notes go here.
    ///
    /// `dueOnly`: the timed kind, for messages that have waited long enough since they were sent (or sent again).
    /// A restart isn't the only way mail is lost (a phone that wasn't open to notice one, a crash, a reboot), so
    /// anything still unconfirmed is tried again, soon at first and then less often, until its receipt comes.
    /// The newest `keyResendBatch` at a time: the rest are still due at the next look, seconds later.
    func resendUnconfirmedMessages(dueOnly: Bool = false) {
        let now = Date(), cutoff = now.addingTimeInterval(-Self.resendWindow)
        var room = dueOnly ? Self.keyResendBatch : Int.max
        for i in data.conversations.indices {
            guard room > 0 else { return }
            let convo = data.conversations[i]
            // Groups keep their own mail (see `KeptPost`); only a direct chat is sent again from here.
            guard convo.kind == .direct else { continue }
            let lost = convo.messages.filter { message in
                message.isMine && !message.isVideo && message.date > cutoff && (message.expiresAt.map { $0 > now } ?? true)
                    && message.status == .sent && (!dueOnly || resendIsDue(message, now: now)) && mediaIsReadable(message)
            }.suffix(room)
            guard !lost.isEmpty else { continue }
            let missing = audience(convo)
            guard !missing.isEmpty else { continue }
            room -= lost.count
            for message in lost {
                noteResent(message.id, in: convo.id, at: now)
                // Not marked queued: it stays "sent" until the receipt comes, which is what makes it worth sending again.
                for member in missing {
                    if let wire = wireForResend(message, in: convo, for: member) { enqueue(.message(wire), to: member, resendOf: message.id) }
                }
            }
        }
    }

    // MARK: Two ticks while locked

    /// Parked in build 16, when the helper still collected mail (a second way for mail to arrive). Back in build 24, where
    /// it collects nothing and holds no keys: it only hands back the wake-up's code (see `LockedDelivery`). Tests switch it.
    static var lockedDeliveryAvailable = true

    /// Whether the notification helper hands back wake-ups while this iPhone is locked, so friends get their second tick.
    /// Never with Tor: the helper connects directly, which would show the relay this phone's address.
    var lockedDeliveryOn: Bool {
        let s = data.security
        guard Self.lockedDeliveryAvailable, pushWanted, s.lockedDeliveryChosen, !s.tor, AppData.directRelay != nil
        else { return false }
        return true
    }

    /// What the helper is given: the relay's direct address, nothing else. No key of any kind, no friends, no mailboxes.
    private func helperBundle(_ me: Identity, relay: String? = AppData.directRelay) -> HelperBundle? {
        relay.map { HelperBundle(relay: $0) }
    }

    /// The helper's bundle for this account as it stands, pointed at `relay` (tests use their own relay).
    func lockedDeliveryBundle(relay: String) -> HelperBundle? {
        identity.flatMap { helperBundle($0, relay: relay) }
    }

    /// Reads what the helper took off the relay while the phone was locked, through the same path as mail from the
    /// relay, oldest first. Each is removed only once what it changed is saved, as with the relay's acknowledgement.
    /// One this device can't use yet (a device it hasn't met) waits as long as it would have on the relay.
    func drainHelperInbox() {
        guard phase == .unlocked, isPrimary, identity != nil else { return }
        let waiting = HelperStore.inbox()
        guard !waiting.isEmpty else { return }
        var done: [String] = []
        for (name, item) in waiting {
            // Not a mailbox this account reads: never thrown away for that, only once it's as old as the relay would
            // keep it.
            guard persona(forMailbox: item.receiveKey) != nil else {
                if Date().timeIntervalSince(item.collected) > 7 * 24 * 3600 { done.append(name) }
                continue
            }
            let envelope = RelayEnvelope(receiveKey: item.receiveKey, id: 0, blob: item.blob, deposited: item.deposited)
            switch receive(envelope) {
            case .handled, .junk:
                done.append(name)
            case .retry where retryFromContact:
                holdForKeys(envelope)
                done.append(name)
            case .retry:
                if Date().timeIntervalSince(item.deposited ?? item.collected) >= Self.deferredMailLimit { done.append(name) }
            }
        }
        guard !done.isEmpty else { return }
        lastMailReceived = Date()
        save()
        settleSaves()
        HelperStore.remove(done)
    }

    /// Whether the last `.retry` from `receive` was from a friend this device knows, waiting only for their keys or the
    /// device that sent it, rather than from someone it doesn't know yet.
    @ObservationIgnored private var retryFromContact = false
    /// Set when a friend's keys are pinned, so what waited for them is read at the next pass, not the next round.
    @ObservationIgnored private var awaitingKeysDue = false
    @ObservationIgnored private var awaitingKeysTried = Date.distantPast
    /// How long mail can wait for a friend's keys: as long as the relay would have kept it.
    static let awaitingKeysLimit: TimeInterval = 7 * 24 * 3600
    /// The most kept at once; the oldest go first past it.
    static let awaitingKeysMax = 200

    /// Keeps an envelope from a friend until what it waits for arrives (`AppData.awaitingKeys`).
    func holdForKeys(_ envelope: RelayEnvelope) {
        var held = data.awaitingKeys ?? []
        guard !held.contains(where: { $0.blob == envelope.blob }) else { return }
        held.append(HeldMail(receiveKey: envelope.receiveKey, blob: envelope.blob, at: envelope.deposited ?? Date()))
        if held.count > Self.awaitingKeysMax { held.removeFirst(held.count - Self.awaitingKeysMax) }
        // And only so many bytes, as with mail from a device you haven't allowed: a count alone let anyone who may write to this
        // account fill the vault with the biggest envelopes there are. The oldest go, from the mailbox holding the most, so
        // one person can't push out what waits for the others.
        while held.count > 1, held.reduce(0, { $0 + $1.blob.count }) > Self.maxHeldMailBytes {
            let sizes = held.reduce(into: [Data: Int]()) { $0[$1.receiveKey, default: 0] += $1.blob.count }
            guard let most = sizes.max(by: { $0.value < $1.value })?.key, let oldest = held.firstIndex(where: { $0.receiveKey == most }) else { break }
            held.remove(at: oldest)
        }
        data.awaitingKeys = held
    }

    /// Reads, oldest first, what waited for a friend's keys: straight after keys are pinned, otherwise every 20 seconds.
    /// What still can't be read stays, up to a week; what's from someone no longer a friend goes.
    func retryAwaitingKeys(force: Bool = false) {
        guard phase == .unlocked, let waiting = data.awaitingKeys, !waiting.isEmpty else { return }
        guard force || awaitingKeysDue || Date().timeIntervalSince(awaitingKeysTried) >= 20 else { return }
        awaitingKeysDue = false
        awaitingKeysTried = Date()
        let now = Date()
        var still: [HeldMail] = []
        var changed = false
        for mail in waiting.sorted(by: { ($0.at ?? .distantPast) < ($1.at ?? .distantPast) }) {
            let result = receive(RelayEnvelope(receiveKey: mail.receiveKey, id: 0, blob: mail.blob, deposited: mail.at))
            if result == .retry, retryFromContact, now.timeIntervalSince(mail.at ?? now) < Self.awaitingKeysLimit {
                still.append(mail)
            } else {
                changed = true
            }
        }
        deposited = nil
        guard changed else { return }
        // Anything held while these were read (a reply's keys still on their way) stays too.
        let added = (data.awaitingKeys ?? []).filter { mail in !waiting.contains { $0.blob == mail.blob } }
        let kept = still + added
        data.awaitingKeys = kept.isEmpty ? nil : kept
        lastMailReceived = Date()
        save()
    }

    /// The bundle as last written, so it's only written again when it changes.
    @ObservationIgnored private var helperWritten: HelperBundle?
    @ObservationIgnored private var helperKnown = false
    @ObservationIgnored private var helperChecked = Date.distantPast

    /// Keeps the helper's bundle in step with the friends list and the setting, or removes it. Only with the main
    /// account open: a decoy never writes, and with a decoy or panic passcode set up there's no bundle at all.
    private func refreshHelper() {
        #if os(iOS)
        guard phase == .unlocked, isPrimary, identity != nil, Date().timeIntervalSince(helperChecked) >= 10 else { return }
        helperChecked = Date()
        reconcileHelper()
        #endif
    }

    /// The part of `refreshHelper` that decides what the Keychain should hold (apart from where it runs), so tests reach it on
    /// macOS too. With the setting off, the bundle and an older build's confirmed digests are removed, once what an older
    /// helper had taken off the relay has been read. If they can't be removed, it is tried again on the next pass.
    func reconcileHelper() {
        guard phase == .unlocked, isPrimary, let identity else { return }
        let bundle = lockedDeliveryOn ? helperBundle(identity) : nil
        guard !helperKnown || bundle != helperWritten else { return }
        if let bundle {
            // Not written (the Keychain refused it): tried again at the next pass rather than taken as done.
            guard HelperStore.save(bundle) else { return }
        } else {
            // Turned off: what the helper took off the relay is read first, so none of it goes unread. Only the
            // bundle goes: mail still waiting in the inbox stays for the next drain.
            drainHelperInbox()
            HelperStore.clearDelivery()
            if HelperStore.load() != nil || !HelperStore.confirmed().isEmpty { return }
        }
        helperWritten = bundle
        helperKnown = true
    }

    // MARK: Messages that didn't send

    /// How long a message may wait on this device before it shows as not sent, with a way to try again.
    static var unsentAfter: TimeInterval = 3 * 60

    /// Your messages that never reached the relay: still waiting after a few minutes, or given up on (the relay
    /// refused them, say). The chat shows them as "Not sent" with a tap to try again. Worked out every few seconds,
    /// and only assigned when it changes, so chats don't redraw for nothing.
    private(set) var unsentMessages: Set<UUID> = []

    /// When each message was last tried again by hand, so the wait starts over from then. Memory only.
    @ObservationIgnored private var retriedAt: [UUID: Date] = [:]

    /// Message ids something is still trying to send: an envelope in the outbox, one waiting for a session, or a group's
    /// photo still going up.
    private var stillGoing: Set<UUID> {
        var ids = Set(data.outbox.compactMap(\.message)).union(groupUploads.keys)
        for c in data.contacts { for d in c.devices { for p in d.pending { if let m = p.message { ids.insert(m) } } } }
        for convo in data.conversations { for item in convo.shared?.outbox ?? [] { if let m = item.message { ids.insert(m) } } }
        return ids
    }

    private func noteUnsent() {
        let now = Date()
        let going = stillGoing
        var found: Set<UUID> = []
        for convo in data.conversations where convo.kind != .channel {
            // Only the newest ones need looking at. Videos aren't here: their clip has its own upload and retries.
            for message in convo.messages.suffix(200) where message.isMine && message.status == .queued && !message.isSystem && !message.isVideo {
                // A file shows its own upload. One whose upload stopped with the app (it can't carry on: the prepared
                // file was only in memory) says so, and tapping it takes it away to be sent again.
                if message.fileNotUp {
                    if fileTasks[message.id] == nil, fileFailed[message.id] == nil {
                        fileFailed[message.id] = "The upload was cut short. Tap to remove it, then send the file again."
                    }
                    continue
                }
                let since = retriedAt[message.id] ?? message.date
                if !going.contains(message.id) || now.timeIntervalSince(since) > Self.unsentAfter { found.insert(message.id) }
            }
        }
        if found != unsentMessages { unsentMessages = found }
    }

    /// Sends a message that didn't go once more, from the start: whatever was left of the first try is taken out of
    /// the queue first, so it can't go twice. Someone who did get the first copy just ignores the second.
    func retrySend(_ id: UUID, in conversation: Conversation.ID) {
        guard let convo = self.conversation(conversation), convo.kind != .channel,
              let message = convo.messages.first(where: { $0.id == id && $0.isMine && !$0.isVideo }),
              // A file still going up (or cut short) has nothing to send yet: its own card shows how it's doing.
              !message.fileNotUp,
              // What it carries can't be read now: whatever is still waiting stays as it is.
              mediaIsReadable(message) else { return }
        data.outbox.removeAll { $0.message == id && !sendingIDs.contains($0.id) }
        for i in data.contacts.indices {
            for d in data.contacts[i].devices.indices where data.contacts[i].devices[d].pending.contains(where: { $0.message == id }) {
                data.contacts[i].devices[d].pending.removeAll { $0.message == id }
            }
        }
        retriedAt[id] = Date()
        unsentMessages.remove(id)
        if convo.shared != nil {
            // An upload that got nowhere in all this time makes way: the whole message goes into the mailbox instead.
            groupUploads[id]?.cancel()
            groupUploads[id] = nil
            // Still waiting to go in the outbox: it goes from there. Otherwise posted again (members ignore a repeat).
            if let wire = wireForResend(message, in: convo), !(convo.shared?.outbox.contains(where: { $0.message == id }) ?? false) {
                postIfGroup(.message(wire), in: conversation, message: id)
            }
        } else if !convo.isOldFormat {
            for member in audience(convo) {
                if let wire = wireForResend(message, in: convo, for: member) { enqueue(.message(wire), to: member, message: id) }
            }
        }
        save()
        kick()
    }

    /// How often the relay is asked which of your messages have reached their phone, while some are waiting to.
    static var collectedAskEvery: TimeInterval = 15
    /// How long one is asked about: as long as the relay remembers (a week).
    static let collectedWatchFor: TimeInterval = 7 * 24 * 3600
    @ObservationIgnored private var collectedAsked = Date.distantPast
    @ObservationIgnored private var collectedAsking = false
    /// For this long after a message is sent the relay is asked more often (`collectedSoonEvery`): a phone that is there
    /// is woken within seconds, and the second tick should follow it, not the next quarter-minute.
    static let collectedSoonFor: TimeInterval = 40
    static let collectedSoonEvery: TimeInterval = 5
    /// After this long with nothing new sent, less often: whoever it is waiting on is away, and their own receipt comes
    /// with their mail when they are back.
    static let collectedSlowAfter: TimeInterval = 600
    /// How many questions go over one connection before a fresh one is made. One question after another names the same
    /// envelopes, so the relay can tell they are one phone's whatever they come over, and a new Tor circuit for each
    /// (many seconds, and now and then one that never answers) only made the tick late. Not kept for ever: the relay
    /// asks more work of a connection that keeps asking (`pow::caller_extra`), from the eighth request in ten minutes.
    static let collectedLaneUses = 6
    /// The connection the questions go over, and how many have. Let go of when nothing is left to ask about, so what is
    /// asked next, about other messages, shares nothing with it.
    @ObservationIgnored private var collectedLane: (name: String, uses: Int)?

    /// How long to leave between questions, by how long ago the newest message being asked about was sent.
    static func collectedWait(sinceNewest age: TimeInterval) -> TimeInterval {
        if age < collectedSoonFor { return min(collectedSoonEvery, collectedAskEvery) }
        return age < collectedSlowAfter ? collectedAskEvery : collectedAskEvery * 4
    }

    private func dropCollectedLane() {
        if let lane = collectedLane { RelayClient.retire(lane: lane.name) }
        collectedLane = nil
    }

    /// The lane for the next question: the one in use, or a fresh one once it has carried its share (or `fresh` is asked
    /// for, after one that didn't answer).
    private func collectedLaneForNext(fresh: Bool = false) -> String {
        if let lane = collectedLane, !fresh, lane.uses < Self.collectedLaneUses {
            collectedLane = (lane.name, lane.uses + 1)
            return lane.name
        }
        dropCollectedLane()
        let name = Lanes.once("collected")
        collectedLane = (name, 1)
        return name
    }

    /// Asks the relay which of your messages it has handed to their phone, or woken their phone for (the phone's
    /// notification helper hands back the wake-up's code; it holds no keys). Each one it names gets its second tick.
    /// Only for direct chats and broadcasts, as with receipts. Asked on a connection of its own (`Lanes.once`), so the
    /// question isn't tied to anything else this phone does; it names envelopes only by hashes the relay already has.
    func askCollected() {
        guard phase == .unlocked, !collectedAsking else { return }
        guard let watch = data.collectWatch, !watch.isEmpty else { dropCollectedLane(); return }
        let newest = watch.values.map(\.at).max() ?? .distantPast
        guard Date().timeIntervalSince(collectedAsked) >= Self.collectedWait(sinceNewest: Date().timeIntervalSince(newest)) else { return }
        // Those with nothing left to learn go first: delivered another way, gone, or older than the relay remembers.
        let cutoff = Date().addingTimeInterval(-Self.collectedWatchFor)
        let asked = Set(watch.values.map(\.message))
        var open: Set<UUID> = []
        for c in data.conversations where c.kind == .direct || c.kind == .broadcast {
            for m in c.messages where m.isMine && m.shownStatus.rank < MessageStatus.delivered.rank && asked.contains(m.id) { open.insert(m.id) }
        }
        let live = watch.filter { $0.value.at > cutoff && open.contains($0.value.message) }
        if live.count != watch.count { data.collectWatch = live.isEmpty ? nil : live }
        guard !live.isEmpty else { dropCollectedLane(); return }
        collectedAsked = Date()
        collectedAsking = true
        let owner = identity?.fingerprint
        let byRelay = Dictionary(grouping: live, by: { $0.value.relay ?? "" })
        Task { [weak self] in
            var reached: [UUID] = []
            for (relay, entries) in byRelay {
                let hashes = entries.compactMap { Data(hexString: $0.key) }
                for start in stride(from: 0, to: hashes.count, by: 256) {
                    let batch = Array(hashes[start..<min(start + 256, hashes.count)])
                    // Over the connection kept for these questions; one that doesn't answer is let go of and the
                    // question asked once more on a fresh one, rather than left for the next turn.
                    var found: Set<Data>?
                    for again in [false, true] where found == nil {
                        guard let self, self.phase == .unlocked else { break }
                        let lane = self.collectedLaneForNext(fresh: again)
                        found = await self.client(relay.isEmpty ? nil : relay, lane: lane)?.collected(batch)
                    }
                    guard let found else { continue }
                    reached += found.compactMap { live[$0.hex]?.message }
                }
            }
            guard let self else { return }
            self.collectedAsking = false
            guard self.identity?.fingerprint == owner, !reached.isEmpty else { return }
            // Two ticks, but not a receipt: the status that decides sending again waits for their app (`Message.reachedAt`).
            let done = Set(reached)
            let now = Date()
            withAnimation(.smooth) {
                for c in self.data.conversations.indices {
                    for m in self.data.conversations[c].messages.indices
                        where self.data.conversations[c].messages[m].isMine && done.contains(self.data.conversations[c].messages[m].id)
                            && self.data.conversations[c].messages[m].reachedAt == nil {
                        self.data.conversations[c].messages[m].reachedAt = now
                    }
                }
            }
            if var watch = self.data.collectWatch {
                watch = watch.filter { !done.contains($0.value.message) }
                self.data.collectWatch = watch.isEmpty ? nil : watch
            }
            self.save()
        }
    }

    /// A device has the message. A direct chat's tick follows its receipts (read ones too, when they're on). A group's mail
    /// is "sent" once it's in the mailbox: nobody confirms it one by one.
    /// The most message ids one receipt, collected note or unsend is read for. Ours go in batches well under it
    /// (`sendDueReceipts`); a list longer than this is someone trying to keep this phone busy.
    static let maxIDsPerSignal = 2000

    /// `noteDelivery` for a whole receipt at once: the chats are gone through once, not once for every id, so a receipt
    /// listing thousands of made-up ids can't freeze the app.
    func noteDeliveries(of ids: [UUID], by fingerprint: String, read: Bool) {
        let wanted = Set(ids.prefix(Self.maxIDsPerSignal))
        guard !wanted.isEmpty else { return }
        let status: MessageStatus = read ? .read : .delivered
        for c in data.conversations.indices
        where (data.conversations[c].kind == .direct || data.conversations[c].kind == .broadcast)
            // Only from someone the message went to: another contact who learned its id can't tick it.
            && data.conversations[c].members.contains(fingerprint) {
            for m in data.conversations[c].messages.indices
            where data.conversations[c].messages[m].isMine && wanted.contains(data.conversations[c].messages[m].id) {
                data.conversations[c].messages[m].advance(to: status)
            }
        }
    }

    func noteDelivery(of id: UUID, by fingerprint: String, read: Bool) {
        for c in data.conversations.indices {
            guard data.conversations[c].messages.contains(where: { $0.id == id && $0.isMine }) else { continue }
            guard data.conversations[c].kind == .direct || data.conversations[c].kind == .broadcast else { continue }
            // Only from someone the message went to: another contact who learned its id can't tick it, or stop it being
            // sent again to the person who hasn't got it.
            guard data.conversations[c].members.contains(fingerprint) else { return }
            setStatus(read ? .read : .delivered, for: [id])
            return
        }
    }

    /// A message rebuilt as it goes out again. It must carry everything the first copy did: a file's pointer that
    /// only travelled with the lost copy can't be fetched, so the retry would show as an empty bubble.
    /// A file's pointer as it goes again to one person: with their token, so the relay can still erase it once all have it.
    private func resendPointer(_ message: Message, for member: Contact?) -> Attachment? {
        guard var a = message.attachment else { return nil }
        a.token = member.flatMap { message.readerTokens?[Self.personKey($0)] }
        a.collected = nil
        return a
    }

    /// Nil when what it carries can't be read from the media pool now: it goes another time, never as an empty bubble.
    func wireForResend(_ message: Message, in convo: Conversation, for member: Contact? = nil) -> WireMessage? {
        guard mediaIsReadable(message) else { return nil }
        // The sound itself goes, never where it is kept here.
        var voice = message.voice
        if let sound = voiceAudio(for: message) { voice?.audio = sound }
        voice?.audioFile = nil
        let mine = me(convo.persona)?.fingerprint
        let reply = message.reply.map {
            ReplyRef(id: $0.id, author: $0.author == "me" ? (mine ?? "") : $0.author,
                     snippet: $0.snippet, picture: $0.picture)
        }
        var wire = WireMessage(id: message.id, conversation: sharedID(convo),
                           kind: convo.kind == .broadcast ? .direct : convo.kind,
                           text: message.text, image: imageData(for: message), voice: voice,
                           date: RelayClock.relay(message.date),
                           // The message's own timer, not the chat's now: it may have been changed since.
                           expiresIn: message.expiresAt.map { max(1, $0.timeIntervalSince(message.date)) },
                           reply: reply, preview: message.preview, note: message.note,
                           mentions: message.mentions.isEmpty ? nil : message.mentions,
                           attachment: message.attachment?.kind == .file && !message.fileNotUp ? resendPointer(message, for: member) : nil,
                           noForward: message.noForward, forwarded: message.forwarded)
        wire.poll = message.poll?.card
        return wire
    }

    /// Handshakes that got no answer (the other side didn't know us yet, say) are tried again. Not a request's: it
    /// went with the request and is answered when they accept, which can be days later. Starting it again would
    /// leave their answer to the first one with nothing to open it.
    private func retryStaleHandshakes() {
        let now = Date()
        let cutoff = now.addingTimeInterval(-60)
        let patience = now.addingTimeInterval(-Self.keysPatience)
        let awake = [resumedAt, unlockedAt].compactMap { $0 }.max() ?? unlockedAt
        for i in data.contacts.indices where !data.contacts[i].awaitingAcceptance {
            // Never before the mailbox their answers come to has been looked in, since the ask and since this phone woke.
            // Coming back to Pulshade, housekeeping runs before the first check, and asking again then made the
            // answer already waiting there useless (it no longer matched): between two people who only share a group,
            // who meet on the first message, whoever reopened Pulshade more than a minute after writing never got
            // through.
            func looked(since date: Date?) -> Bool {
                guard let mailbox = data.contacts[i].receiveKey else { return true }
                return (mailboxChecked[mailbox] ?? .distantPast) > max(date ?? .distantPast, awake)
            }
            for d in data.contacts[i].devices.indices {
                // A device known from before this was kept starts its silence clock now.
                if data.contacts[i].devices[d].lastHeard == nil { data.contacts[i].devices[d].lastHeard = now }
                let link = data.contacts[i].devices[d]
                guard link.awaitingHello != true, !isDormant(contact: i, device: d) else { continue }
                let key = sessionKey(contact: i, device: d)
                // Its spare key is being fetched: asking for new keys now would cross it.
                if sparesFetching.contains(key) { continue }
                if link.session?.canSend == true { handshakeTries[key] = nil }
                // Asked and never answered: asked again less and less often (a minute, 5, 15, then hourly), so a
                // device that's gone isn't asked every minute for as long as this app is open.
                let tries = handshakeTries[key] ?? 0
                let backoff = now.addingTimeInterval(-Self.handshakeGaps[min(tries, Self.handshakeGaps.count - 1)])
                if link.session == nil && !link.pending.isEmpty && (link.handshake?.startedAt ?? .distantPast) < min(cutoff, backoff) {
                    guard looked(since: link.handshake?.startedAt) else { continue }
                    handshakeTries[key] = tries + 1
                    startHandshake(contact: i, device: d)
                } else if link.session == nil, let started = link.handshake?.startedAt, started < patience, tries == 0 || started < backoff {
                    guard looked(since: started) else { continue }
                    handshakeTries[key] = tries + 1
                    // Asked for new keys and never answered, with nothing waiting to send: the ask itself was lost
                    // (a relay restart, an app restart before it went). It used to wait forever, on "Setting up new
                    // keys", until you happened to write to them. Asked again, rarely, so a slow answer to the last
                    // one isn't overtaken.
                    startHandshake(contact: i, device: d)
                } else if let session = link.session, !session.canSend, link.handshake == nil {
                    // They answered our ask, and we can write on the new keys once their first message arrives.
                    // They send it straight away; when it never comes (lost, or stuck on their phone) the chat sat on
                    // "Setting up new keys" for good. After a while we ask again. The keys we have stay readable.
                    guard let since = keysAnsweredAt[key] else { keysAnsweredAt[key] = now; continue }
                    guard since < patience, looked(since: since) else { continue }
                    keysAnsweredAt[key] = nil
                    keepRecovered(session, key)
                    startHandshake(contact: i, device: d)
                }
            }
        }
    }

    /// When each mailbox was last fetched, as of the moment the fetch began. Memory only.
    @ObservationIgnored private var mailboxChecked: [Data: Date] = [:]

    /// How long to wait before asking a silent device for keys again, after each ask in turn.
    static var handshakeGaps: [TimeInterval] = [60, 300, 900, 3600]
    /// How many times each device has been asked for keys without answering, while the app is open.
    @ObservationIgnored private var handshakeTries: [String: Int] = [:]

    /// How long new keys wait for the other side before asking again. Long enough that an answer on its way over a
    /// slow Tor circuit isn't overtaken by a second ask (which would leave it with nothing to open it).
    static var keysPatience: TimeInterval = 5 * 60

    /// When a contact answered this device's ask for new keys, by contact and device. Memory only.
    @ObservationIgnored private var keysAnsweredAt: [String: Date] = [:]

    /// Device keys of contacts that came with a vouch from a device of theirs still trusted (`vouchKey`). Memory only.
    @ObservationIgnored private var vouchedPins: Set<String> = []

    /// The secrets of new devices' codes this device has sent the account to since it was opened. Memory only.

    /// One of a contact's devices by id. A device we only knew by its mailbox learns its id here.
    private func deviceIndex(_ i: Int, _ id: Data) -> Int? {
        if let d = data.contacts[i].devices.firstIndex(where: { $0.id == id }) { return d }
        if !id.isEmpty, let d = data.contacts[i].devices.firstIndex(where: { $0.id.isEmpty }) {
            data.contacts[i].devices[d].id = id
            return d
        }
        // An app from before device ids, whose only device has none either.
        if id.isEmpty, data.contacts[i].devices.count == 1, data.contacts[i].devices[0].id.isEmpty { return 0 }
        return nil
    }

    @discardableResult
    private func upsertDevice(_ i: Int, id: Data, sendID: Data, vouched: Bool = false) -> Int {
        let isSelf = data.contacts[i].isSelf
        // Known by this very id before now (not an old slot without one that `deviceIndex` names now).
        let knownByID = !id.isEmpty && data.contacts[i].devices.contains { $0.id == id }
        if let d = deviceIndex(i, id) {
            // A device of a friend's that now reads another mailbox is as good as a new device (anyone with their account's
            // keys could claim its id): said in the chat, and held again if you ask before new devices.
            if !isSelf, knownByID, data.contacts[i].devices[d].sendID != sendID, !data.contacts[i].devices[d].sendID.isEmpty {
                let hold = holdsNewDevices(contact: i, vouched: vouched)
                if hold { data.contacts[i].devices[d].unconfirmed = true }
                noteNewDevice(of: data.contacts[i], held: hold)
            }
            data.contacts[i].devices[d].sendID = sendID
            return d
        }
        // More than anyone owns: one makes way, so a contact can't grow the list without end. A held device goes first,
        // then the one heard from longest ago, so nobody can push a friend's real devices out by adding new ones.
        if data.contacts[i].devices.count >= Self.maxDevicesPerContact {
            let devices = data.contacts[i].devices
            let out = devices.firstIndex { $0.unconfirmed == true && !isSelf }
                ?? devices.indices.min { (devices[$0].lastHeard ?? .distantPast) < (devices[$1].lastHeard ?? .distantPast) } ?? 0
            data.contacts[i].devices.remove(at: out)
        }
        // A device we haven't met, from an account we already had one for: its messages from now on go to it as well,
        // so say so where the person would see it (their chat, or the list of your own devices).
        let announce = !data.contacts[i].devices.isEmpty && !id.isEmpty
        var link = DeviceLink(id: id, sendID: sendID)
        let hold = announce && !isSelf && holdsNewDevices(contact: i, vouched: vouched)
        if announce && (isSelf || hold) { link.unconfirmed = true }
        data.contacts[i].devices.append(link)
        if announce && !isSelf { noteNewDevice(of: data.contacts[i], held: hold) }
        // Your other devices hold it too.
        return data.contacts[i].devices.count - 1
    }


    // MARK: Unlinked devices

    /// The most unlinked devices remembered for one contact.
    static let maxRevoked = 32
    /// How long an unlinked device's session is kept, only to read a removal the other way round from it.
    static let revokedSessionLife: TimeInterval = 30 * 24 * 3600

    /// New devices of contact `i` wait until you allow them: you ask that for everyone, two of theirs unlinked each other,
    /// or their account unlinked a device and no device of theirs you still trust vouched for this one (`vouched`).
    private func holdsNewDevices(contact i: Int, vouched: Bool = false) -> Bool {
        data.security.holdNewDevices || data.contacts[i].contested != nil || (data.contacts[i].unlinked != nil && !vouched)
    }

    /// Whether `vouch` comes from a device of contact `i` this device still trusts (listed, allowed, with the keys pinned
    /// for it, never unlinked), for their device `device` with keys `pin`.
    private func vouchHolds(_ vouch: DeviceVouch, contact i: Int, device: Data, pin: Data) -> Bool {
        guard let pq = accountPQ(contact: i), vouch.by != device,
              let voucher = data.contacts[i].devices.first(where: { $0.id == vouch.by }), voucher.unconfirmed != true,
              voucher.keyPin == vouch.card.pin, !isRevoked(contact: i, id: vouch.by, pin: vouch.card.pin) else { return false }
        return vouch.checks(account: data.contacts[i].signingKey, accountPQ: pq, device: device, pin: pin)
    }

    private func vouchKey(contact i: Int, pin: Data) -> String {
        "\(data.contacts[i].persona?.uuidString ?? "main")|\(data.contacts[i].fingerprint)|\(pin.hex)"
    }

    /// A device contact `i`'s account unlinked, by its id or by its keys.
    private func isRevoked(contact i: Int, id: Data, pin: Data?) -> Bool {
        guard let gone = data.contacts[i].revoked else { return false }
        return gone.contains { (!id.isEmpty && $0.id == id) || (pin != nil && $0.pin == pin) }
    }

    /// Takes a device off contact `i` for good: its session, what waits for it, and its place in the list go, and it is
    /// remembered so it is never taken back (`RevokedDevice`). Its session is kept a while, read-only, when one of their
    /// devices said so (`by`), for the removal the other way round.
    private func revoke(_ id: Data, pin: Data?, by: Data?, contact i: Int) {
        guard !id.isEmpty else { return }
        let link = data.contacts[i].devices.first { $0.id == id }
        let key = "\(data.contacts[i].persona?.uuidString ?? "main")|\(data.contacts[i].fingerprint)|\(id.hex)"
        data.contacts[i].devices.removeAll { $0.id == id }
        unreadable[key] = nil
        keysAnsweredAt[key] = nil
        deadSpareFrom[key] = nil
        var gone = data.contacts[i].revoked ?? []
        if let k = gone.firstIndex(where: { $0.id == id }) {
            if gone[k].pin == nil { gone[k].pin = pin ?? link?.keyPin }
        } else {
            let keep = by != nil && !data.contacts[i].isSelf
            gone.append(RevokedDevice(id: id, pin: pin ?? link?.keyPin, by: by, at: Date(), session: keep ? link?.session : nil))
        }
        // Sessions past their time are let go; the oldest entries make way.
        for k in gone.indices where Date().timeIntervalSince(gone[k].at) > Self.revokedSessionLife { gone[k].session = nil }
        if gone.count > Self.maxRevoked { gone.removeFirst(gone.count - Self.maxRevoked) }
        data.contacts[i].revoked = gone
    }

    /// Contact `i`'s device `by` says their account unlinked these devices. It speaks over its own session, which only
    /// that device's keys (signed for by their account) could have opened, so this is their account and a device of
    /// theirs still on it. The devices are dropped and never taken back; they can only return with new device keys, as a
    /// new device. A device can't unlink itself this way (that's `deviceRemoved`).
    private func devicesUnlinked(_ ids: [Data], kept: [Data]? = nil, by: Data, contact i: Int) {
        guard !by.isEmpty, data.contacts[i].devices.contains(where: { $0.id == by && $0.unconfirmed != true }) else { return }
        var dropped = 0
        for id in ids.prefix(Self.maxDevicesPerContact) where !id.isEmpty && id != by && !isRevoked(contact: i, id: id, pin: nil) {
            if data.contacts[i].devices.contains(where: { $0.id == id }) { dropped += 1 }
            revoke(id, pin: nil, by: by, contact: i)
        }
        // From now on their new devices wait for a yes unless a device of theirs still trusted vouches for them
        // (`DeviceVouch`): the device they unlinked still has the account's keys.
        if ids.contains(where: { !$0.isEmpty && $0 != by }) { data.contacts[i].unlinked = Date() }
        // Their devices the one that unlinked doesn't know of (added by the one taken out, say) wait for a yes too.
        if let kept {
            let known = Set(kept.prefix(Self.maxDevicesPerContact)).union([by])
            for d in data.contacts[i].devices.indices where !data.contacts[i].devices[d].id.isEmpty
                && !known.contains(data.contacts[i].devices[d].id) && data.contacts[i].devices[d].unconfirmed != true {
                data.contacts[i].devices[d].unconfirmed = true
            }
        }
        if dropped > 0 { noteUnlinked(of: data.contacts[i]) }
        save()
    }

    /// Something arrived over the kept session of a device contact `i`'s account unlinked. Only one thing is read from
    /// it: that device unlinking the one that unlinked it. Then two of their devices each say the other is gone, and this
    /// device can't tell which is theirs and which was taken: both are dropped, the safety code counts as unchecked, and
    /// their next device is held until you allow it (`Contact.contested`). Nothing else from it is read.
    private func readRevoked(_ message: RatchetMessage, contact i: Int, entry r: Int) {
        guard var session = data.contacts[i].revoked?[r].session, let gone = data.contacts[i].revoked?[r],
              Date().timeIntervalSince(gone.at) < Self.revokedSessionLife,
              let plain = try? session.decrypt(message) else { return }
        data.contacts[i].revoked?[r].session = session
        guard let inner = try? Payload.fromWire(plain), case let .devicesUnlinked(ids, _) = inner,
              let by = gone.by, ids.contains(by) else { return }
        revoke(by, pin: nil, by: gone.id, contact: i)
        for k in (data.contacts[i].revoked ?? []).indices { data.contacts[i].revoked?[k].session = nil }
        data.contacts[i].contested = Date()
        data.contacts[i].verified = false
        let contact = data.contacts[i]
        if !contact.hidden, !contact.awaitingAcceptance {
            let convo = startConversation(kind: .direct, title: "", members: [contact.fingerprint], persona: .some(contact.persona))
            if let c = index(of: convo.id) {
                data.conversations[c].messages.append(Message(
                    sender: "system",
                    text: "Two phones both claimed to be \(contact.displayName), so neither gets your messages now. "
                        + "Check with them another way; their next phone waits until you allow it.",
                    date: Date()))
            }
        }
        save()
    }

    /// A line in the chat with a contact whose account unlinked a device: it gets nothing from you from now on.
    private func noteUnlinked(of contact: Contact) {
        guard !contact.hidden, !contact.awaitingAcceptance else { return }
        let convo = startConversation(kind: .direct, title: "", members: [contact.fingerprint], persona: .some(contact.persona))
        guard let c = index(of: convo.id) else { return }
        data.conversations[c].messages.append(Message(sender: "system", text: "\(contact.displayName) signed an old phone out of their account. "
                                                      + "It no longer gets your messages.", date: Date()))
    }

    /// A line in the chat with a contact whose account just added a device we hadn't seen. Their messages and ours
    /// reach it from now on, as with any device of theirs, which matters most when it isn't theirs.
    private func noteNewDevice(of contact: Contact, held: Bool) {
        // A friend always has a chat to say it in, even one you haven't written in yet. Someone known only from a
        // group has none, and isn't told about.
        guard !contact.hidden, !contact.awaitingAcceptance else { return }
        let convo = startConversation(kind: .direct, title: "", members: [contact.fingerprint], persona: .some(contact.persona))
        guard let c = index(of: convo.id) else { return }
        data.conversations[c].messages.append(Message(sender: "system", text: "\(contact.displayName) set up PULSHADE again, on a new phone or after reinstalling. "
                                                      + (held ? "Your messages wait until you allow it." : "If that seems odd, check with them."), date: Date()))
    }

    /// The most kept waiting for a friend's device you haven't allowed, and the most kept from it.
    static let maxHeldPending = 500
    static let maxHeldMail = 200
    /// The most held from a contact's unconfirmed devices, across all of them.
    static let maxHeldMailBytes = 16 * 1024 * 1024

    /// Keeps one sealed envelope from an unconfirmed device, dropping the oldest across this contact's devices to
    /// stay within `maxHeldMailBytes`. Confirmed devices hold nothing here and are never touched.
    func holdDeviceMail(_ mail: HeldMail, contact i: Int, device d: Int) {
        var held = data.contacts[i].devices[d].heldMail ?? []
        // The relay may hand the same one over twice.
        if !held.contains(where: { $0.blob == mail.blob }) { held.append(mail) }
        var dropped = false
        if held.count > Self.maxHeldMail {
            held.removeFirst(held.count - Self.maxHeldMail)
            dropped = true
        }
        data.contacts[i].devices[d].heldMail = held.isEmpty ? nil : held
        if trimHeldMail(contact: i) { dropped = true }
        if dropped { noteHeldMailDropped(contact: i) }
    }

    /// Drops the oldest sealed envelopes from a contact's unconfirmed devices until the total fits.
    private func trimHeldMail(contact i: Int) -> Bool {
        func total() -> Int {
            data.contacts[i].devices.reduce(0) { sum, device in
                sum + (device.heldMail ?? []).reduce(0) { $0 + $1.blob.count }
            }
        }
        var dropped = false
        while total() > Self.maxHeldMailBytes {
            var oldest: (device: Int, index: Int, at: Date)?
            for d in data.contacts[i].devices.indices {
                for (index, mail) in (data.contacts[i].devices[d].heldMail ?? []).enumerated() {
                    let at = mail.at ?? .distantPast
                    if oldest == nil || at < oldest!.at { oldest = (d, index, at) }
                }
            }
            guard let oldest else { break }
            data.contacts[i].devices[oldest.device].heldMail?.remove(at: oldest.index)
            if data.contacts[i].devices[oldest.device].heldMail?.isEmpty == true {
                data.contacts[i].devices[oldest.device].heldMail = nil
            }
            dropped = true
        }
        return dropped
    }

    /// Tells you once per contact that held mail was discarded; not once per envelope.
    private func noteHeldMailDropped(contact i: Int) {
        let c = data.contacts[i]
        let key = "\(c.fingerprint)|\(c.persona?.uuidString ?? "main")"
        guard !c.hidden, !c.awaitingAcceptance, !heldMailNoted.contains(key) else { return }
        heldMailNoted.insert(key)
        let convo = startConversation(kind: .direct, title: "", members: [c.fingerprint], persona: .some(c.persona))
        guard let j = index(of: convo.id) else { return }
        withAnimation(.snappy) {
            data.conversations[j].messages.append(Message(
                sender: "system",
                text: "Some messages from \(c.displayName)'s new phone were dropped to free space.",
                date: Date()))
        }
    }

    /// A friend's devices that their account added while "ask before new devices" was on, not allowed yet.
    func heldDevices(of fingerprint: String, persona: UUID?) -> Int {
        guard let i = contactIndex(fingerprint, persona), !data.contacts[i].isSelf else { return 0 }
        return data.contacts[i].devices.filter { $0.unconfirmed == true }.count
    }

    /// Lets a friend's new devices have your messages: what waited for them goes now.
    func allowHeldDevices(of fingerprint: String, persona: UUID?) {
        guard let i = contactIndex(fingerprint, persona), !data.contacts[i].isSelf else { return }
        for d in data.contacts[i].devices.indices where data.contacts[i].devices[d].unconfirmed == true { release(contact: i, device: d) }
        // Your other devices let it through too.
        save()
    }

    /// A held friend's device allowed (here or on another of your devices): what waited for it goes, and what it sent
    /// meanwhile is read now, in order.
    private func release(contact i: Int, device d: Int) {
        data.contacts[i].devices[d].unconfirmed = false
        let waiting = data.contacts[i].devices[d].heldMail ?? []
        data.contacts[i].devices[d].heldMail = nil
        sendPending(contact: i)
        let fp = data.contacts[i].fingerprint, persona = data.contacts[i].persona, id = data.contacts[i].devices[d].id
        var again: [HeldMail] = []
        for mail in waiting where receive(RelayEnvelope(receiveKey: mail.receiveKey, id: 0, blob: mail.blob)) == .retry { again.append(mail) }
        // Anything that couldn't be read yet stays, sealed, and is tried with the next one allowed.
        if !again.isEmpty, let c = contactIndex(fp, persona), let k = data.contacts[c].devices.firstIndex(where: { $0.id == id }) {
            data.contacts[c].devices[k].heldMail = again
        }
    }

    /// Whether a hello was sent before the other device answered ours: the two started at once, ours won and theirs
    /// got here after our session was already open. Taking it would replace that session with one they no longer have
    /// (they gave theirs up to answer ours), and nothing after would open on either side.
    private func hello(_ sentAt: Date, crossedOurs link: DeviceLink) -> Bool {
        guard link.session != nil, let answered = believable(link.answeredAt) else { return false }
        return sentAt <= answered
    }

    /// Whether a hello was sent before the one behind the keys in use: the same device asked again since (a phone that
    /// woke and asked anew), and both asks got here, the older one last (held back on the way, or kept to read later).
    /// Taking it would leave this side on keys the other has moved on from, and what each then wrote couldn't be read by
    /// the other: between two people who only share a group, each saw only their own messages. Clocks here are whole
    /// seconds, so only strictly earlier counts, and only within the time the relay keeps mail (a phone whose clock was
    /// set back can still start over).
    private func hello(_ sentAt: Date, overtakenIn link: DeviceLink) -> Bool {
        guard link.session != nil, let accepted = believable(link.acceptedHelloAt) else { return false }
        return sentAt < accepted && accepted.timeIntervalSince(sentAt) < Self.replayWindow
    }

    /// A time a device stamped on something it sent, as far as it can be trusted for ordering: one more than a couple of
    /// minutes ahead of the relay's clock (a clock set wrong, or an older build) would make everything after it look
    /// older, so new keys would be turned away for good. Such a time is ignored.
    func believable(_ date: Date?) -> Date? {
        return date.flatMap { $0 <= RelayClock.now.addingTimeInterval(120) ? $0 : nil }
    }

    /// Whether this device has lately failed to open what a device of theirs sent: the keys in use don't work, so
    /// there's nothing for the rules that keep them from being replaced to protect.
    private func keysBroken(contact i: Int, device d: Int) -> Bool {
        unreadable[sessionKey(contact: i, device: d)] != nil
    }

    /// How long this device's own ask for keys may go unanswered before it gives way to an ask of theirs, and before it
    /// nudges them (see `nudgeStuckDevices`).
    static let askPatience: TimeInterval = 120
    static let nudgeAfter: TimeInterval = 300

    /// Whether to take their ask over this device's own: ours has had no answer for a while, so they aren't taking it
    /// (an app that turns it down, or keys that went out of step), and theirs is the way through.
    private func yields(to sentAt: Date, contact i: Int, device d: Int) -> Bool {
        // Only with proof the keys are broken (something of theirs couldn't be opened): two asks that merely crossed are
        // settled by the usual rule, or both sides would give way and cross again.
        guard keysBroken(contact: i, device: d), let started = data.contacts[i].devices[d].handshake?.startedAt,
              Date().timeIntervalSince(started) > Self.askPatience else { return false }
        // Ours is taken back if it hasn't gone, so the two don't cross again.
        withdrawHello(contact: i, device: d)
        return true
    }

    /// Nudges, by device, for the current ask: how many, and when last. Memory only.
    @ObservationIgnored private var nudges: [String: (ask: Data, count: Int, at: Date)] = [:]

    /// A device that hasn't answered this one's ask for keys in a while is sent something sealed for it that its keys
    /// can't open. Every Pulshade, older builds included, answers that by asking for new keys itself, and this device
    /// takes that ask (`yields`). So two phones whose keys went out of step find their way back on their own, even when
    /// the other phone's app turns this one's asks down. A few times per ask, and only the newest waits on the relay.
    private func nudgeStuckDevices() {
        let now = Date()
        for i in data.contacts.indices where !data.contacts[i].isSelf && !data.contacts[i].awaitingAcceptance {
            for d in data.contacts[i].devices.indices {
                let link = data.contacts[i].devices[d]
                let key = sessionKey(contact: i, device: d)
                // Only where there's proof the keys are broken: something of theirs that couldn't be opened.
                guard let ask = link.handshake, link.sendID.count == 32, now.timeIntervalSince(ask.startedAt) > Self.nudgeAfter,
                      unreadable[key] != nil else { continue }
                let held = nudges[key]
                let count = held?.ask == ask.ephemeral ? held!.count : 0
                guard count < 3, now.timeIntervalSince(held?.at ?? .distantPast) > Self.nudgeAfter else { continue }
                nudges[key] = (ask.ephemeral, count + 1, now)
                let header = RatchetHeader(dh: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation, pn: 0, n: 0, v: RatchetHeader.version)
                seal(.ratchet(RatchetMessage(header: header, ciphertext: .random(64))), contact: i, device: d, collapse: "nudge")
            }
        }
    }

    /// Whether a hello was sent before this device answered that device's spare key: it was overtaken, and taking it
    /// would replace the session the answer opened with one they will drop.
    private func hello(_ sentAt: Date, crossedSpareOf link: DeviceLink) -> Bool {
        guard link.session != nil, let taken = link.spareTakenAt else { return false }
        // Strictly before, in whole seconds: the time a message says it was sent is cut to the second, and their ask
        // for new keys because our answer named a spare they no longer have can come in the very same second, and must
        // be taken. (Compared with the exact moment, an ask sent half a second after it read as sent before.)
        return sentAt < Date(timeIntervalSince1970: taken.timeIntervalSince1970.rounded(.down))
    }

    /// Whether their answer to a spare of this device's was sent before what opened the keys in use, so that the spare's
    /// keys are ones their device has already moved on from:
    /// - before their answer to an ask of this device's. They answered the spare, then took the ask (it was sent after,
    ///   see `hello(_:crossedSpareOf:)`) and moved to the keys that opens. Their clock stamps both, in whole seconds, so
    ///   the two can carry the same second. Then the spare's answer is still the older one: a device answers a spare only
    ///   when it has no keys and nothing asked, which it isn't in the second it has just answered an ask in. (Taken in
    ///   the order they came, two such answers that the relay turned round left this device on the spare's keys and
    ///   theirs on the ask's.)
    /// - no later than an ask of theirs that this device took. They answered the spare, then asked for new keys (a second
    ///   repair), and the ask got here first: they finish it with this device's answer and drop the spare's keys. An ask
    ///   never comes before a spare's answer in the same second either (nothing is asked while a spare is being fetched,
    ///   and no spare is fetched while an ask is out). Only within the time the relay keeps mail, as for an ask
    ///   (`hello(_:overtakenIn:)`): a phone whose clock was set back can still start over.
    /// An answer to a spare that came first and was taken is no trouble: the answer to the ask replaces it.
    private func spareAnswer(_ sentAt: Date, overtakenIn link: DeviceLink) -> Bool {
        guard link.session != nil else { return false }
        if let answered = believable(link.answeredAt) {
            // `sessionAskAt` is only there while the keys in use are from an answer to an ask of this device's.
            return sentAt < answered || (sentAt == answered && link.sessionAskAt != nil)
        }
        if link.acceptedHello != nil, let asked = believable(link.acceptedHelloAt) {
            return sentAt <= asked && asked.timeIntervalSince(sentAt) < Self.replayWindow
        }
        return false
    }

    /// When two devices start a handshake with each other at once, the lower (fingerprint, device) wins.
    private func myHandshakeWins(me: String, persona: UUID?, them: String, theirDevice: Data) -> Bool {
        (me + deviceID(for: persona).hex) < (them + theirDevice.hex)
    }

    /// This device's id as one persona's contacts see it. Each persona gets its own, so someone who knows
    /// two of your personas can't match them up by the device they write from.
    func deviceID(for persona: UUID?) -> Data { Self.deviceID(data.deviceID, for: persona) }

    /// The id a device with main id `main` writes to one persona's contacts with.
    static func deviceID(_ main: Data, for persona: UUID?) -> Data {
        guard let persona else { return main }
        let code = HMAC<SHA256>.authenticationCode(for: Data("pulshade.device.\(persona.uuidString)".utf8),
                                                   using: SymmetricKey(data: main))
        return Data(code.prefix(16))
    }

    private func startTicking() {
        tickTask?.cancel()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                self.tick()
            }
        }
    }

    private func tick() {
        guard phase == .unlocked else { return }
        purgeExpired()
        eraseOwedBackup()
        auditOwnNames()
        refreshNameReports()
        sendDueReceipts()
        burnExpired()
        tickPresence()
        if online.values.contains(where: { $0 < Date().addingTimeInterval(-Self.presenceLife) }) {
            online = online.filter { $0.value >= Date().addingTimeInterval(-Self.presenceLife) }
        }
        // Drop stale typing dots.
        let cutoff = Date().addingTimeInterval(-5)
        if typing.values.contains(where: { $0.values.contains { $0 < cutoff } }) {
            typing = typing.mapValues { $0.filter { $0.value >= cutoff } }.filter { !$0.value.isEmpty }
        }
        checkAutoLock()
        if Date() >= nextAnnouncementCheck {
            nextAnnouncementCheck = Date().addingTimeInterval(60)
            Task { await refreshAnnouncements(waiting: false) }
        }
        if Date() >= nextCollectibleCheck {
            nextCollectibleCheck = Date().addingTimeInterval(.random(in: 20 * 60...40 * 60))
            Task { await refreshCollectibleList() }
        }
        collectiblesTick()
        giftsTick()
        scheduledTick()
    }

    private func startSync() {
        syncTask?.cancel()
        resumeStoryUploads()
        if trafficShaping { watchNetwork() }
        guard trafficShaping else {
            // Tests: one round at a time, at a steady pace.
            syncTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    await self.syncOnce()
                    try? await Task.sleep(for: .seconds(2))
                }
            }
            return
        }
        // Each lane checks its mailboxes on its own random clock, so a lane whose Tor circuit is slow holds up
        // nobody else, and no two lanes' checks line up. Sending and housekeeping run on their own beat.
        syncTask = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                while !Task.isCancelled {
                    guard let self else { return }
                    await self.housekeep()
                    for lane in self.currentLanes().keys where !self.polling.contains(lane) {
                        self.polling.insert(lane)
                        group.addTask { [weak self] in await self?.pollLane(lane) }
                    }
                    try? await Task.sleep(for: .seconds(Double.random(in: 1.5...3)))
                }
                group.cancelAll()
            }
        }
    }

    /// A lane of mailboxes fetched together, on its own connection and Tor circuit.
    struct Lane: Hashable, Sendable { var relay: String?; var name: String }
    /// Lanes with a polling loop running.
    private var polling: Set<Lane> = []
    /// Mailboxes being fetched right now, so two fetches never collect (and handle) the same envelope.
    private var fetching: Set<Data> = []
    /// Which circuit each sending lane is on now (`SendLanes`). Memory only.
    @ObservationIgnored var sendLanes = SendLanes()

    /// Mailboxes grouped by relay and by who they belong to. Each persona, each public profile's request
    /// mailbox and the reports mailbox is its own lane, so the relay can't tell from one request that
    /// they're the same person. Over Tor a persona's one-to-one mailboxes are spread over a few lanes, and every shared
    /// group is read on its own (see `Lanes`).
    func currentLanes() -> [Lane: Set<Data>] {
        func name(_ persona: UUID?) -> String { persona?.uuidString ?? "main" }
        let split = isolatesLanes
        let salt = laneSalt
        func fetchLane(_ persona: UUID?, _ key: Data) -> String {
            split ? Lanes.fetchLane(persona: persona, bucket: Lanes.bucket(of: key, salt: salt)) : name(persona)
        }
        var lanes: [Lane: Set<Data>] = [Lane(relay: nil, name: "main"): []]
        for c in data.contacts { for key in Self.mailboxes(of: c) { lanes[Lane(relay: c.relay, name: fetchLane(c.persona, key)), default: []].insert(key) } }
        for invite in data.invites {
            let lane = invite.isPublic ? "public-" + name(invite.persona) : fetchLane(invite.persona, invite.receiveKey)
            lanes[Lane(relay: invite.relay, name: lane), default: []].insert(invite.receiveKey)
        }
        // Shared groups are read on lanes of their own over Tor; otherwise they ride along on their persona's lane, which
        // a persona whose only mail is in groups still needs.
        let groups = liveGroups
        for convo in groups {
            let lane = Lane(relay: nil, name: groupLane(convo, among: groups.count))
            if lanes[lane] == nil { lanes[lane] = [] }
        }
        return lanes
    }

    /// Shared groups still in use on this device.
    var liveGroups: [Conversation] { data.conversations.filter { $0.shared.map { !$0.gone } == true } }

    /// The lane a shared group is read on: over Tor, its own while there are at most `Lanes.maxGroupLanes`, otherwise one
    /// of that many shared only with other groups; over a direct connection, its persona's.
    func groupLane(_ convo: Conversation, among count: Int) -> String {
        guard isolatesLanes else { return convo.persona?.uuidString ?? "main" }
        guard count > Lanes.maxGroupLanes else { return "group|" + convo.id.uuidString }
        return "groups/" + String(Lanes.bucket(of: Data(convo.id.uuidString.utf8), salt: laneSalt, count: Lanes.maxGroupLanes))
    }

    /// Whether traffic is spread over separate lanes (`Lanes`). Over Tor each lane is a circuit of its own; over a direct
    /// connection they all come from one address, so spreading buys nothing and only uses up the relay's allowance of
    /// waiting fetches for that address.
    var isolatesLanes: Bool {
        #if DEBUG
        if isolateLanesForTests { return true }
        #endif
        return reachable(nil).flatMap(URL.init(string:)).map(Tor.uses) ?? false
    }
    #if DEBUG
    /// Tests run without Tor: this has them use the lanes Tor would.
    @ObservationIgnored var isolateLanesForTests = false
    #endif

    /// Which of a persona's fetch lanes each mailbox goes on: made from the account's seed, so every device of the account
    /// (and the account restored) spreads them the same way, and the relay never sees one mailbox read beside different
    /// others. Without an identity, nothing is fetched anyway.
    private var laneSalt: Data {
        guard let seed = identity?.seed else { return Data(count: 32) }
        return Data(HMAC<SHA256>.authenticationCode(for: Data("pulshade.lanes.v1".utf8), using: SymmetricKey(data: seed)))
    }

    /// One lane's loop: check, wait a random moment, check again, until the lane goes away or Pulshade locks. A lane that
    /// goes away (a group left, say) lets go of its connections.
    private func pollLane(_ lane: Lane) async {
        defer {
            polling.remove(lane)
            if currentLanes()[lane] == nil { RelayClient.retire(lane: lane.name) }
        }
        let owner = identity?.fingerprint
        // The first check waits its turn too (see `staggerLanes`): main at once, the rest each at their own moment.
        if trafficShaping, laneResumeAt[lane] == nil { laneResumeAt[lane] = Date().addingTimeInterval(resumeDelay(lane, urgent: false)) }
        while !Task.isCancelled, phase == .unlocked, identity?.fingerprint == owner {
            if let at = laneResumeAt[lane], at > Date() {
                try? await Task.sleep(for: .seconds(min(at.timeIntervalSinceNow, 60)))
                continue
            }
            guard let keys = currentLanes()[lane] else { return }
            let round = laneRound
            let waited = await poll(lane, keys: keys)
            // A fetch that waited on the relay already spent its time there: go straight back, with a moment's
            // jitter. One that didn't (an older relay, an error, an empty lane) waits its turn as before, unless the
            // lanes were started again meanwhile (`staggerLanes`): then the fetch was cut off with its connection, or
            // had failed while the app was away, and the pause would only be time spent deaf.
            if waited {
                try? await Task.sleep(for: .seconds(Double.random(in: 0.1...0.6)))
            } else {
                let until = Date().addingTimeInterval(Double.random(in: 1.5...3))
                while laneRound == round, Date() < until, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
            }
        }
    }

    /// Counts each time the lanes are started again. Memory only.
    @ObservationIgnored private var laneRound = 0
    #if DEBUG
    /// Tests: what coming back to the front does to the lanes (the phone's own `reconnect` isn't built off iOS).
    func restartLanesForTests() {
        staggerLanes()
        RelayClient.closeAll()
    }
    #endif

    /// When each lane may next ask the relay, after a reconnect. Memory only.
    @ObservationIgnored private var laneResumeAt: [Lane: Date] = [:]

    private func resumeDelay(_ lane: Lane, urgent: Bool) -> TimeInterval {
        // Over a direct connection every lane comes from the one address: spreading them hides nothing (`isolatesLanes`).
        guard isolatesLanes else { return 0 }
        let mainPersona = lane.name == "main" || lane.name.hasPrefix("main/")
        return Lanes.resumeDelay(lane: lane.name, mainPersona: mainPersona, urgent: urgent)
    }

    /// After coming back to the front, a refresh or an unlock: each lane starts again at its own random moment rather
    /// than all in the same second, which would show the relay they're one phone's. `urgent` (a wake-up push, waiting
    /// for its message) keeps the spread to a few seconds.
    private func staggerLanes(urgent: Bool = false) {
        guard trafficShaping else { return }
        laneRound += 1
        let now = Date()
        laneResumeAt = Dictionary(uniqueKeysWithValues: currentLanes().keys.map { ($0, now.addingTimeInterval(resumeDelay($0, urgent: urgent))) })
    }

    /// How long a lane's fetch asks the relay to wait for mail. Tests use plain checks, at a steady beat.
    private var fetchWait: Int { trafficShaping ? 25 : 0 }

    /// Fetches a lane's mailboxes once (or, for an empty main lane, just checks the relay is there). True when
    /// the relay held it open waiting for mail, so the lane needn't pause before the next one.
    @discardableResult
    private func poll(_ lane: Lane, keys: Set<Data>) async -> Bool {
        guard let client = client(lane.relay, lane: lane.name) else { return false }
        let owner = identity?.fingerprint
        let hasGroups = !groupCursors(for: lane).isEmpty
        if keys.isEmpty && !hasGroups {
            if lane.name == "main" { noteRelay(reached: await client.health()) }
            return false
        }
        let mine = keys.subtracting(fetching)
        guard !mine.isEmpty || hasGroups else { return false }
        fetching.formUnion(mine)
        defer { fetching.subtract(mine) }
        // A lane with no working route yet (after a launch, or coming back from the background) finds one first,
        // racing fresh circuits, rather than letting the fetch sit for minutes on one that carries nothing.
        if Tor.uses(client.base), !client.isEstablished, !(await Self.reach(client)) {
            if lane.relay == nil { noteRelay(reached: false) }
            return false
        }
        let wait = fetchWait
        do {
            // The relay answers with a limited amount at a time, so a plain check (no waiting) asks again until it
            // has nothing more. A waiting one is back at the relay within a moment anyway, see `pollLane`.
            for _ in 0..<(wait == 0 ? 10 : 1) {
                let started = Date()
                // Group mailboxes are read from where each was left, alongside the lane's own.
                let cursors = groupCursors(for: lane)
                RelayClient.setQuiet(quietMailboxes())
                RelayClient.setQuietAll(hidesCollection)
                let (envelopes, groupMail, more, readToEnd) = try await client.fetch(Array(mine), groups: cursors.map { ($0.key, $0.after) }, wait: wait)
                if lane.relay == nil { noteRelay(reached: true) }
                // Whatever is handled below comes before any housekeeping that reads this.
                for key in mine { mailboxChecked[key] = started }
                // Mail, or an empty answer after a real wait. An instant empty one means the relay doesn't wait.
                let waited = wait > 0 && (!envelopes.isEmpty || !groupMail.isEmpty || Date().timeIntervalSince(started) > Double(wait) / 2)
                if identity?.fingerprint == owner, !groupMail.isEmpty {
                    for mail in groupMail {
                        guard let at = cursors.first(where: { $0.key == mail.receiveKey }) else { continue }
                        receiveGroupMail(mail, convo: at.convo, epoch: at.epoch)
                    }
                    askDueChains()
                    lastMailReceived = Date()
                    save()
                }
                // Read to the end: the posts this device made that haven't come back by now can be posted again. Only the
                // mailboxes that really were (with hundreds, they go in several requests, and one may have had more).
                if identity?.fingerprint == owner {
                    let finished = cursors.filter { readToEnd.contains($0.key) }
                    if !finished.isEmpty { noteGroupsFetched(finished, at: started) }
                }
                // More group mail than fitted: straight back for the rest.
                if more, envelopes.isEmpty { if wait > 0 { return true } else { continue } }
                guard identity?.fingerprint == owner, !envelopes.isEmpty else { return waited }
                // Only what this device is finished with comes off the relay. One it can't use yet (a device it
                // hasn't met, a chat whose details haven't arrived) stays for the next check instead of being lost.
                var done: [RelayEnvelope] = []
                var deferred = false
                for envelope in envelopes {
                    let result = receive(envelope)
                    #if DEBUG
                    receiveResultTap?(result)
                    #endif
                    switch result {
                    case .retry where retryFromContact:
                        // From a friend whose keys (or device) haven't come yet: kept sealed in the vault until they do,
                        // and taken off the relay like anything else this device is done with.
                        holdForKeys(envelope)
                        done.append(envelope)
                    case .retry:
                        // Held only briefly. Past that it isn't waiting on a hello or a roster, it's from someone
                        // we don't know, and keeping it would have it fetched again on every check (and crowd out
                        // newer mail: the relay hands out the oldest first). Without a deposit time, don't hold it.
                        if let at = envelope.deposited, Date().timeIntervalSince(at) < Self.deferredMailLimit {
                            deferred = true
                        } else {
                            done.append(envelope)
                        }
                    case .handled, .junk: done.append(envelope)
                    }
                }
                lastMailReceived = Date()
                deposited = nil
                // When every envelope was deferred, nothing changed: don't rewrite the whole vault just to
                // acknowledge nothing, and leave the mail where it is.
                if !done.isEmpty {
                    save()
                    // The relay forgets everything it acknowledges. Write first, so a crash or a suspended app
                    // between the answer and the disk can't take the message down with it. This one blocks until the
                    // write lands: `settleSavesAsync` (waits off the main actor) let a second check start in the gap
                    // and made the relay-flow video test fail under load, so it isn't used here yet.
                    settleSaves()
                    try await client.ack(done)
                }
                // A lane left holding only mail it couldn't use isn't in a hurry: take the ordinary beat.
                if wait > 0 { return waited && !deferred }
            }
            return false
        } catch {
            if lane.relay == nil { noteRelay(reached: false) }
            return false
        }
    }

    /// Sending, retries and receipts, every couple of seconds.
    private func housekeep() async {
        drainHelperInbox()
        retryAwaitingKeys()
        tendGroups()
        tendGroupUploads()
        tendSettingsTransfers()
        tendJoinLinks()
        tendPublicNamesNow()
        tendStoryUpload()
        tendSentMedia()
        refreshPush()
        watchTor()
        watchStall()
        if pruneHandshakeSecrets() { save() }
        resumeKeyFetch()
        retryStaleHandshakes()
        retryUnreadable()
        nudgeStuckDevices()
        refreshStalledPostQuantum()
        tendSpares()
        tendBlobSpends()
        tendMailboxMoves()
        tendMailboxes()
        // Held follows whose person's keys came some other way (another of your devices, say).
        for c in data.contacts where c.followLater != nil && c.pq != nil { sendFollowsLater(c.fingerprint, persona: c.persona) }
        // An app left open for days would otherwise keep every envelope digest it ever saw. Only assign when
        // something has actually aged out: writing redraws every view that reads the data.
        let stale = Date().addingTimeInterval(-Self.replayWindow)
        let staleSeen = Date().addingTimeInterval(-Self.seenRetention)
        if data.seenEnvelopes.contains(where: { $0.value <= staleSeen }) {
            data.seenEnvelopes = data.seenEnvelopes.filter { $0.value > staleSeen }
        }
        if data.sentDigests.contains(where: { $0.value.at <= stale }) {
            data.sentDigests = data.sentDigests.filter { $0.value.at > stale }
        }
        resendAfterRestart()
        resendOverdueMessages()
        noteUnsent()
        askCollected()
        refreshHelper()
        resendUnconfirmedStories()
        resendUnconfirmedViews()
        finishDepartures()
        // Only written when something is stale: assigning redraws every view that reads the data.
        let clipCutoff = Date().addingTimeInterval(-(StoryLifetime.twoDays.rawValue + 3600))
        if data.clipParts.contains(where: { $0.value.date <= clipCutoff }) {
            data.clipParts = data.clipParts.filter { $0.value.date > clipCutoff }
        }
        // Stalled videos that never completed: their asking bookkeeping goes with the story's life.
        if clipActivity.contains(where: { $0.value <= clipCutoff }) {
            clipActivity = clipActivity.filter { $0.value > clipCutoff }
        }
        if clipAsks.contains(where: { $0.value.at <= clipCutoff }) {
            clipAsks = clipAsks.filter { $0.value.at > clipCutoff }
        }
        refileOldClipParts()
        askForStalledClips()
        sendDueReceipts()
        drainStoryBacklog()
        // A long upload mustn't hold up everything else housekeeping does, so sending runs on its own; the tests
        // send and then look, so there it is waited for.
        if trafficShaping { Task { await flush() } } else { await flush() }
        // Sending lanes are not kept warm (a lane pinged every minute links everything sent on it, burst to burst): one
        // that has gone quiet is let go of, and the next send builds a fresh one (`SendLanes`).
        for lane in sendLanes.takeIdle() { RelayClient.retire(lane: lane) }
    }

    // MARK: Connection health

    /// Messages and stories still waiting on this device to reach the relay, and how long the oldest has waited.
    var waitingToSend: (count: Int, oldest: Date?) {
        let items = data.outbox.filter { $0.ephemeral != true }
        return (items.count, items.compactMap(\.queued).min())
    }

    /// Why a waiting envelope didn't go the last time it was tried. Memory only, for the Network page.
    enum SendHold: String {
        case unreachable = "No connection yet. It sends by itself when there is one."
        case full = "Their inbox is full. It sends by itself once they open PULSHADE."
        case slowUpload = "The upload took too long. It tries again by itself."
        case busy = "Sending a lot at once. It sends by itself in a moment."
        case refused = "It couldn't be sent. Try sending it again."
    }

    private(set) var sendHolds: [UUID: SendHold] = [:]
    /// Times the relay has refused each envelope outright. A few refusals and it never will take it.
    @ObservationIgnored private var refusals: [UUID: Int] = [:]

    /// What's waiting to send, for the Network page: what kind of thing it is, why it's waiting, and who it's for.
    struct WaitingReport {
        var kinds: [(String, Int)] = []
        var reasons: [(String, Int)] = []
        var people: [(String, Int)] = []
        var mailboxes = 0
    }

    var waitingReport: WaitingReport {
        let items = data.outbox.filter { $0.ephemeral != true }
        func tally(_ names: [String]) -> [(String, Int)] {
            Dictionary(names.map { ($0, 1) }, uniquingKeysWith: +).sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
        }
        let kinds = items.map { item -> String in
            if item.story != nil { return "Story pieces" }
            if item.viewReport != nil { return "Story views" }
            if item.rings == true { return "Calls" }
            if item.message != nil { return item.isBulk ? "Photos and videos" : "Messages" }
            if item.wakes == true { return "Friend requests" }
            return "Receipts and updates"
        }
        let reasons = items.map { item -> String in
            if sendingIDs.contains(item.id) { return "Sending now" }
            if reachable(item.relay) == nil { return "This contact uses a server PULSHADE can't reach, so it can't be sent." }
            if let hold = sendHolds[item.id] { return hold.rawValue }
            if mailboxBackoff[item.sendID] != nil { return SendHold.full.rawValue }
            return "Not tried yet"
        }
        // Who it's for, by the mailbox it goes to: one of a contact's devices, or one of your own.
        var owners: [Data: String] = [:]
        for c in data.contacts {
            let name = c.isSelf ? "Your other devices" : displayName(c.fingerprint)
            for d in c.devices { owners[d.sendID] = name }
        }
        return WaitingReport(kinds: tally(kinds), reasons: tally(reasons),
                             people: Array(tally(items.map { owners[$0.sendID] ?? "Someone no longer in your contacts" }).prefix(5)),
                             mailboxes: Set(items.map(\.sendID)).count)
    }

    /// Under Automatic bridges: when the relay hasn't answered for a while over Tor, try the other way in. Plain Tor
    /// is tried for 40 seconds, then Snowflake for 75 (it connects slower), and so on, a few times. A network that
    /// blocks Tor then gets Snowflake without anyone opening a setting, and the choice is remembered.
    private func watchTor() {
        #if os(iOS)
        if backgroundedAt != nil { return }
        #endif
        guard phase == .unlocked, trafficShaping, Bridges.current == .auto, overTor, autoSwitches < 4 else { return }
        // A send that went through means the way in works, even if a big upload has the fetches waiting behind it.
        let since = [lastRelayReached, lastDepositOK, bridgeSwitchedAt, resumedAt, unlockedAt].compactMap { $0 }.max() ?? unlockedAt
        guard Date().timeIntervalSince(since) > (Bridges.autoUsesSnowflake ? 75 : 40) else { return }
        autoSwitches += 1
        bridgeSwitchedAt = Date()
        let toSnowflake = !Bridges.autoUsesSnowflake
        Task.detached(priority: .userInitiated) { [weak self] in
            Bridges.switchAuto(toSnowflake: toSnowflake)
            await MainActor.run { if let self, self.phase == .unlocked { self.resync() } }
        }
    }

    /// A new network (wifi to mobile data, or a different cell) kills the connections Tor had open. Rather than
    /// letting each lane find that out by timing out, drop them at once and look again.
    private func watchNetwork() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let kinds = [NWInterface.InterfaceType.wifi, .cellular, .wiredEthernet].filter { path.usesInterfaceType($0) }
            let now = "\(path.status)|\(kinds.map(\.hashValue))"
            Task { @MainActor in
                guard let self else { return }
                defer { self.lastPath = now }
                guard let before = self.lastPath, before != now, path.status == .satisfied, self.phase == .unlocked,
                      self.overTor else { return }
                self.resumedAt = Date()
                self.autoSwitches = 0
                Task.detached(priority: .userInitiated) {
                    // A new network gets a fresh try at plain Tor. Snowflake, which an earlier network may have forced,
                    // is a good deal slower, and left alone it would carry on being used here for as long as it answers.
                    // If plain Tor doesn't get through within 40 seconds, Automatic moves to Snowflake again by itself.
                    if Bridges.current == .auto, Bridges.autoUsesSnowflake { _ = Bridges.switchAuto(toSnowflake: false) }
                    Tor.wake()
                    await MainActor.run {
                        RelayClient.closeAll()
                        if self.phase == .unlocked { self.resync() }
                    }
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "pulshade.path", qos: .utility))
    }

    /// Sends right away instead of waiting for the next poll.
    func kick() {
        guard phase == .unlocked else { return }
        Task { await flush() }
    }

    /// The relay counts as unreachable after two failures in a row with nothing getting through for 20 seconds,
    /// so one dropped request doesn't cover the app. Failures while Tor itself is still connecting don't count,
    /// nor do those in the background or the first minute back from it: the strip says it's reconnecting instead.
    private func noteRelay(reached: Bool) {
        if reached {
            relayFailures = 0
            lastRelayContact = Date()
            lastRelayReached = Date()
            autoSwitches = 0
            // Back in touch: files still waiting to be erased on the relay go now.
            if link == .offline, !data.blobWipes.isEmpty { runBlobWipes() }
            link = .online
            if relayUnreachable { withAnimation(.smooth) { relayUnreachable = false } }
            if connecting { withAnimation(.smooth(duration: 0.5)) { connecting = false } }
        } else {
            // Only for the first minute: if Tor never connects, that's the relay being out of reach too.
            if overTor && (0..<100).contains(Tor.progress)
                && Date().timeIntervalSince(unlockedAt) < 60 {
                lastRelayContact = Date()
                return
            }
            #if os(iOS)
            if backgroundedAt != nil { return }
            #endif
            if overTor, let resumedAt, Date().timeIntervalSince(resumedAt) < 60 {
                lastRelayContact = Date()
                if !relayUnreachable, !connecting { withAnimation(.smooth) { connecting = true } }
                return
            }
            relayFailures += 1
            guard relayFailures >= 2, Date().timeIntervalSince(lastRelayContact) > 20 else { return }
            link = .offline
            if !relayUnreachable { withAnimation(.smooth) { relayUnreachable = true } }
        }
    }

    /// Whether the main relay is reached over Tor.
    var overTor: Bool { reachable(nil).flatMap(URL.init(string:)).map(Tor.uses) ?? false }

    /// Tries the main relay now, from the offline screen.
    func retryRelay() async {
        guard !retryingRelay, let client = client(nil) else { return }
        retryingRelay = true
        defer { retryingRelay = false }
        // Races fresh routes against the one in use, so a stuck connection doesn't have to time out first.
        let reached = await Self.reach(client)
        if !reached { lastRelayContact = .distantPast }
        noteRelay(reached: reached)
        if reached { resync() }
    }

    /// Everything checked again: each lane at its own moment (`staggerLanes`), the main one at once. In tests, which have
    /// no lanes running on their own, one full round.
    private func resync(urgent: Bool = false) {
        if trafficShaping { staggerLanes(urgent: urgent) } else { Task { await syncOnce() } }
    }

    /// The check the app makes by itself. Gentler: a connection busy with a big upload answers slowly, which isn't
    /// the same as being dead, so a fresh route is only tried if the check still hasn't answered after 15 seconds.
    /// Throwing the route away every few seconds, as the first version did, left Tor no time to connect at all.
    private func autoCheck() async {
        guard !autoChecking, let client = client(nil) else { return }
        autoChecking = true
        defer { autoChecking = false }
        // Once the strip says it can't reach the server, as quick as the Retry button: waiting longer is for a
        // connection that's only busy, which doesn't show the strip.
        let reached = await Self.reach(client, patience: relayUnreachable ? 5 : 15)
        if !reached { lastRelayContact = .distantPast }
        noteRelay(reached: reached)
        if reached { kick() }
    }

    @ObservationIgnored private var autoChecking = false

    /// A send to the main relay failed. This used to mark the app offline on the spot, and it stayed so until a fetch
    /// next came back, which waits up to 25 seconds for mail: opening a chat (which sends its read receipts) could show
    /// "no connection" on a connection that was fine, until "Check connection" was pressed. Now the relay is asked,
    /// as that button does: if it answers, the app is online and what failed is sent again; if not, it is offline.
    private func checkAfterFailedSend() {
        // Tests run one round at a time and look at the result straight after it.
        guard trafficShaping else { link = .offline; return }
        guard !sendChecking, let client = client(nil) else { return }
        sendChecking = true
        Task { [weak self] in
            let reached = await Self.reach(client, patience: 3)
            guard let self else { return }
            self.sendChecking = false
            guard self.phase == .unlocked else { return }
            if reached {
                self.noteRelay(reached: true)
                // Sent again now, but not over and over if it keeps failing while the relay answers.
                if Date().timeIntervalSince(self.lastSendRecheck) > 5 {
                    self.lastSendRecheck = Date()
                    self.kick()
                }
            } else {
                self.link = .offline
            }
        }
    }

    @ObservationIgnored private var sendChecking = false
    @ObservationIgnored private var lastSendRecheck = Date.distantPast

    /// When the last time the app checked the connection by itself.
    @ObservationIgnored private var lastAutoRetry = Date.distantPast

    /// What pressing "Check connection" does, done for you, over Tor or not: when something has waited to send for 15 seconds,
    /// or the relay has been silent for 40 (a fetch waits up to 25 for mail, so a quiet but healthy connection can't
    /// be told from a dead one sooner), look again on fresh routes and then send and fetch at once. A route that died
    /// quietly would take a minute to time out on its own. Every 5 seconds while it lasts (a check still under way is
    /// never doubled up), and never in the background or
    /// right after a launch or a new network.
    private func watchStall() {
        #if os(iOS)
        if backgroundedAt != nil { return }
        #endif
        guard phase == .unlocked, trafficShaping, !retryingRelay, !autoChecking else { return }
        let now = Date()
        let since = [resumedAt, unlockedAt].compactMap { $0 }.max() ?? unlockedAt
        // Silence counts, not how long something has waited: a big upload legitimately takes a while.
        let limit: TimeInterval = waitingToSend.count > 0 ? 15 : 40
        guard now.timeIntervalSince(lastRelayContact) > limit, now.timeIntervalSince(lastAutoRetry) > 5,
              now.timeIntervalSince(since) > 15 else { return }
        lastAutoRetry = now
        Task { await autoCheck() }
    }

    /// A client for a contact's relay, or the default relay when nil. Each lane has its own connections, so
    /// requests on different lanes don't arrive together over one.
    // MARK: Wake-up pushes

    /// What the relay was last told about this phone's push, so it's only told again when something changed. Dropped
    /// at lock: it holds this account's mailbox keys, which a decoy or another account must never see or act on.
    /// `parts` are the requests they went in (`pushParts`), so what's taken off later goes in the same company.
    private var pushTold: (token: String, keys: Set<Data>, parts: [Set<Data>], sound: Bool, tone: MessageTone, voip: String?, at: Date)?
    private var pushBusy = false
    /// After a registration didn't go through, nothing more is asked of the relay before this (`pushRetryWait`).
    private var pushRetryAt: Date?
    /// Where push stands, in words, for Settings: off, waiting for Apple, refused by the relay, or registered.
    private(set) var pushStatus = ""
    /// Asked Apple for a token this launch, so it isn't asked again every couple of seconds.
    private var pushAsked = false
    /// A device token to take off the relay as soon as Apple hands this launch one, after a wipe, a panic passcode
    /// or a decoy, where there's no account to say whose mailboxes they were.
    private var pushForgetPending = false
    /// The token being taken off the relay, kept until the relay has said it's gone, and when it may be asked again.
    @ObservationIgnored private var pushForgetToken: String?
    @ObservationIgnored private var pushForgetRetryAt: Date?
    @ObservationIgnored private var pushForgetting = false

    /// The mailboxes wake-ups cover: the main identity's, without those of people you've blocked or whose chat you've
    /// muted. Anyone who knows a mailbox can write to it, so a banner for it would otherwise be theirs to ring.
    func pushKeys() -> Set<Data> { Set(pushParts().flatMap { $0 }) }

    /// The same mailboxes, in the parts they're registered in, each with a request of its own on a connection of its own
    /// (`refreshPush`): your @handle's request mailbox, your one-to-one mailboxes spread as they are for fetching
    /// (`Lanes.bucket`), and each shared group on its own. So no one request names everything this phone is woken for.
    /// (The relay still holds one token for them all: see docs/push-notifications.md.)
    /// Only where lanes are kept apart (`isolatesLanes`, over Tor). Over a direct connection every request comes from the
    /// same address, so splitting hides nothing, and a part per group soon used up the relay's 60 wake-up requests an hour
    /// for that address (renewed every 15 minutes): there it is one part, sent 256 mailboxes at a time as before build 22.
    func pushParts() -> [Set<Data>] {
        var parts: [Set<Data>] = []
        // Friend requests arrive at the public mailbox of your @handle, which has a lane of its own so the relay can't
        // tell it belongs to the same person.
        if data.security.pushRequests {
            let handle = Set(data.invites.filter { $0.isPublic && $0.persona == nil && $0.relay == nil }.map(\.receiveKey))
            if !handle.isEmpty { parts.append(handle) }
        }
        var direct: [Int: Set<Data>] = [:]
        let salt = laneSalt
        for c in data.contacts where c.persona == nil && c.relay == nil {
            let muted = data.conversations.contains { $0.kind == .direct && $0.persona == nil && $0.members == [c.fingerprint] && $0.muted }
            if muted || data.blocked.contains(c.fingerprint) { continue }
            for key in Self.mailboxes(of: c) { direct[Lanes.bucket(of: key, salt: salt), default: []].insert(key) }
        }
        for invite in data.invites where !invite.isPublic && invite.persona == nil && invite.relay == nil {
            direct[Lanes.bucket(of: invite.receiveKey, salt: salt), default: []].insert(invite.receiveKey)
        }
        parts += direct.keys.sorted().compactMap { direct[$0] }
        // Shared groups wake the phone through their current mailbox, unless muted.
        for convo in data.conversations where convo.persona == nil && !convo.muted {
            if let shared = convo.shared, !shared.gone, let epoch = shared.current { parts.append([epoch.receiveKey]) }
        }
        parts = parts.filter { !$0.isEmpty }
        guard isolatesLanes else {
            let all = parts.reduce(into: Set<Data>()) { $0.formUnion($1) }
            return all.isEmpty ? [] : [all]
        }
        return parts
    }

    /// The requests that take mailboxes no longer covered (`keys`) off the relay: those of each part they were registered
    /// in go together, 256 at a time, since that request named them together anyway. (One request per mailbox used up the
    /// relay's allowance as quickly as the parts did.)
    static func pushRemovals(told parts: [Set<Data>], keys: Set<Data>) -> [[Data]] {
        parts.flatMap { part -> [[Data]] in
            let gone = part.subtracting(keys).sorted { $0.hex < $1.hex }
            return stride(from: 0, to: gone.count, by: 256).map { Array(gone[$0..<min($0 + 256, gone.count)]) }
        }
    }

    /// How long to leave the relay alone after a registration didn't go through. Refused (over its 60 an hour, say): 15
    /// to 60 minutes, at random; trying again at every turn of the upkeep, every couple of seconds, only kept it over.
    /// Not reached at all, nothing was counted, so sooner: 1 to 5 minutes. A registration still in place lasts days on the
    /// relay, so a wait costs no wake-ups.
    static func pushRetryWait(refused: Bool) -> TimeInterval {
        refused ? .random(in: 900...3600) : .random(in: 60...300)
    }

    /// The pause between wake-up registrations' parts.
    static let pushPartGap: ClosedRange<Double> = 1...20
    /// How long a registration the relay took is left before it is renewed.
    static let pushRenewAfter: TimeInterval = 15 * 60

    /// What a registration was made with, as a hash: a different token, sound, tone or call token and every mailbox has
    /// to be registered again.
    static func pushMark(token: String, sandbox: Bool, sound: Bool, tone: MessageTone, voip: String?) -> String {
        Data(SHA256.hash(data: Data("pulshade.push.mark.v1|\(token)|\(sandbox)|\(sound)|\(tone.rawValue)|\(voip ?? "")".utf8))).hex
    }

    /// The parts to send now, in order. First those with a mailbox the relay has never taken (`fresh`: a new friend, a
    /// new group, a first registration), which go one after another with no pause: until they are in, mail there wakes
    /// nobody. Then renewals, the longest unrenewed first, so a round cut short (the app put away, Tor slow) carries on
    /// next time where it stopped rather than starting over at random. A part renewed within `pushRenewAfter` is left out.
    static func pushRound(parts: [Set<Data>], confirmed: [String: Date], now: Date) -> [(part: Set<Data>, fresh: Bool)] {
        var fresh: [Set<Data>] = []
        var renewals: [(part: Set<Data>, oldest: Date)] = []
        for part in parts where !part.isEmpty {
            let dates = part.map { confirmed[$0.hex] }
            if dates.contains(where: { $0 == nil }) { fresh.append(part); continue }
            let oldest = dates.compactMap { $0 }.min() ?? .distantPast
            // A date ahead of the clock (the clock was set back) counts as never renewed.
            if oldest > now || now.timeIntervalSince(oldest) >= pushRenewAfter { renewals.append((part, min(oldest, now))) }
        }
        return fresh.shuffled().map { ($0, true) } + renewals.sorted { $0.oldest < $1.oldest }.map { ($0.part, false) }
    }

    /// Whether this phone should be woken through Apple when mail lands.
    private var pushWanted: Bool { data.security.pushWake && data.security.notifications }

    /// Keeps the relay's idea of this phone's push in step with the setting, the token and the mailboxes. Only the
    /// default identity's mailboxes: one token on two identities' mailboxes would let the relay link them.
    func refreshPush(turningOff: Bool = false) {
        #if os(iOS)
        if let address = reachable(nil), let base = URL(string: address), RelayClient.restartedSinceLastAsked(base) {
            pushTold = nil
        }
        if pushForgetPending {
            if let token = pushForgetToken ?? Push.token {
                if pushForgetToken == nil {
                    pushForgetToken = token
                    UIApplication.shared.unregisterForRemoteNotifications()
                    Push.token = nil
                    pushAsked = false
                }
                guard !pushForgetting, pushForgetRetryAt.map({ Date() >= $0 }) ?? true else { return }
                pushForgetting = true
                Task {
                    defer { pushForgetting = false }
                    // Asked again until the relay has answered: given up after one try with no connection, the account
                    // open now registered the same token, and the real one's mail went on ringing here.
                    guard let client = client(nil, lane: "push"), (try? await client.forgetPush(token: token)) != nil else {
                        pushForgetRetryAt = Date().addingTimeInterval(Self.pushRetryWait(refused: false))
                        return
                    }
                    pushForgetPending = false
                    pushForgetToken = nil
                    pushForgetRetryAt = nil
                    // The relay has none of this account's mailboxes now, whatever it took earlier.
                    if phase == .unlocked, data.pushConfirmed != nil { data.pushConfirmed = nil; save() }
                }
            } else if !pushAsked {
                pushAsked = true
                UIApplication.shared.registerForRemoteNotifications()
            }
            return
        }
        // The last: turned off while a round was under way, and the round then failed part-way. What it had registered went on
        // waking this phone. (Only with the token at hand: without it, a group's mailbox would be let go of for every member.)
        guard phase == .unlocked, !pushBusy,
              pushWanted || pushTold != nil || turningOff || (data.pushConfirmed != nil && Push.token != nil) else {
            if !pushWanted { pushStatus = data.security.notifications ? "Off" : "Turn notifications on first" }
            return
        }
        let keys = pushKeys()
        if pushWanted {
            if Push.token == nil, !pushAsked { pushAsked = true; UIApplication.shared.registerForRemoteNotifications() }
            guard let token = Push.token else {
                pushStatus = Push.failure.map { "Apple didn't give this phone a token: \($0)" } ?? "Waiting for Apple to give this phone a token"
                return
            }
            guard !keys.isEmpty else { pushStatus = "No mailboxes to register yet"; return }
            if let wait = pushRetryAt, Date() < wait { return }
            let sound = data.security.notificationSound
            let tone = data.security.messageTone
            let voip = CallRinger.voipToken
            if let told = pushTold, told.token == token, told.keys == keys, told.sound == sound, told.tone == tone, told.voip == voip,
               Date().timeIntervalSince(told.at) < 15 * 60 { return }
            // Mailboxes registered before and not now (a contact blocked or muted since) are taken off the relay.
            var removals = Self.pushRemovals(told: pushTold?.parts ?? [], keys: keys)
            let registered = pushParts()
            // What the relay has already taken, as far as this phone knows: kept with the account, so it outlasts a launch.
            let mark = Self.pushMark(token: token, sandbox: Push.sandbox, sound: sound, tone: tone, voip: voip)
            let confirmed = data.pushConfirmed?.mark == mark ? data.pushConfirmed?.keys ?? [:] : [:]
            // Mailboxes registered in an earlier launch and not wanted now come off too.
            let offAlready = Set(removals.flatMap { $0 })
            let stale = confirmed.keys.compactMap { Data(hexString: $0) }.filter { !keys.contains($0) && !offAlready.contains($0) }
                .sorted { $0.hex < $1.hex }
            removals += stride(from: 0, to: stale.count, by: 256).map { Array(stale[$0..<min($0 + 256, stale.count)]) }
            let round = Self.pushRound(parts: registered, confirmed: confirmed, now: Date())
            if round.isEmpty, removals.isEmpty {
                // Everything was taken a moment ago (before this launch, say): nothing to send.
                let at = keys.compactMap { confirmed[$0.hex] }.min() ?? Date()
                pushTold = (token, keys, registered, sound, tone, voip, at)
                pushStatus = "Registered \(keys.count) mailbox\(keys.count == 1 ? "" : "es") at \(at.formatted(date: .omitted, time: .shortened)), token ending \(token.suffix(4))"
                return
            }
            let shaping = trafficShaping
            pushBusy = true
            Task {
                defer { pushBusy = false }
                // The app put away part-way through gets a little time from iOS to finish: a mailbox left unregistered
                // would wake nobody until Pulshade was next opened.
                let background = BackgroundTime(named: "wake-ups")
                defer { background.end() }
                // Whether the relay sends wake-ups at all is asked only until it has taken one: the question costs a
                // connection of its own, and over Tor that is time a new mailbox spends unregistered.
                if confirmed.isEmpty {
                    let check = Lanes.once("push")
                    defer { RelayClient.retire(lane: check) }
                    guard let client = client(nil, lane: check), await client.pushEnabled() else {
                        pushStatus = "The server isn't set up for wake-ups"
                        pushRetryAt = Date().addingTimeInterval(Self.pushRetryWait(refused: false))
                        return
                    }
                }
                // Each part in a request of its own, on a connection of its own (`pushParts`); the relay takes 256
                // mailboxes at a time. Renewals each go at their own moment; parts with a mailbox never registered go
                // straight away (`pushRound`).
                var ok = true
                var done = 0
                for (n, entry) in round.enumerated() {
                    let part = entry.part
                    if n > 0, shaping, !entry.fresh { try? await Task.sleep(for: .seconds(Double.random(in: Self.pushPartGap))) }
                    let lane = Lanes.once("push")
                    defer { RelayClient.retire(lane: lane) }
                    guard let client = self.client(nil, lane: lane) else { ok = false; break }
                    let all = part.sorted { $0.hex < $1.hex }
                    for start in stride(from: 0, to: all.count, by: 256) {
                        do {
                            try await client.registerPush(keys: Array(all[start..<min(start + 256, all.count)]), token: token,
                                                          sandbox: Push.sandbox, sound: sound, tone: tone, voip: voip)
                        } catch {
                            ok = false
                            let refused = error as? PushRefused
                            let retry = Date().addingTimeInterval(Self.pushRetryWait(refused: refused != nil))
                            pushRetryAt = retry
                            let when = "trying again at \(retry.formatted(date: .omitted, time: .shortened))"
                            pushStatus = refused.map { "The server refused the registration (\($0.status)), \(when)" } ?? "Couldn't reach the server to register, \(when)"
                            break
                        }
                    }
                    if !ok { break }
                    done += 1
                    // Noted as soon as the relay has it, so a round cut short is not started over. Only for the account
                    // that asked: after a lock (or a decoy opening) these mailboxes are not this data's.
                    if phase == .unlocked, pushKeys().isSuperset(of: part) {
                        var kept = data.pushConfirmed?.mark == mark ? data.pushConfirmed?.keys ?? [:] : [:]
                        let now = Date()
                        for key in part { kept[key.hex] = now }
                        data.pushConfirmed = PushConfirmed(mark: mark, keys: kept)
                        save()
                    }
                }
                if !ok, done > 0 { pushStatus += " (\(done) of \(round.count) parts registered)" }
                if ok {
                    pushRetryAt = nil
                    for batch in removals {
                        let lane = Lanes.once("push")
                        try? await self.client(nil, lane: lane)?.unregisterPush(keys: batch, token: token)
                        RelayClient.retire(lane: lane)
                    }
                    if phase == .unlocked, var kept = data.pushConfirmed, kept.mark == mark {
                        let wanted = Set(pushKeys().map(\.hex))
                        kept.keys = kept.keys.filter { wanted.contains($0.key) }
                        if kept != data.pushConfirmed { data.pushConfirmed = kept; save() }
                    }
                    pushTold = (token, keys, registered, sound, tone, voip, Date())
                    pushStatus = "Registered \(keys.count) mailbox\(keys.count == 1 ? "" : "es") in \(registered.count) part\(registered.count == 1 ? "" : "s") at \(Date().formatted(date: .omitted, time: .shortened)), token ending \(token.suffix(4))"
                }
            }
        } else {
            let forgotten = keys.union(pushTold?.keys ?? [])
            let told = pushTold?.token ?? Push.token
            pushTold = nil
            if data.pushConfirmed != nil { data.pushConfirmed = nil; save() }
            pushAsked = false
            UIApplication.shared.unregisterForRemoteNotifications()
            guard !forgotten.isEmpty else { return }
            pushBusy = true
            Task {
                defer { pushBusy = false }
                let all = Array(forgotten)
                for start in stride(from: 0, to: all.count, by: 256) {
                    try? await client(nil, lane: "push")?.unregisterPush(keys: Array(all[start..<min(start + 256, all.count)]), token: told)
                }
            }
        }
        #endif
    }

    /// Takes this phone's wake-ups off the relay without needing to know whose mailboxes they were. Used when an
    /// account is wiped, and when a decoy opens (whose empty account must not buzz for the real one). The real account
    /// registers again the next time it's unlocked.
    private func withdrawPush() {
        #if os(iOS)
        pushTold = nil
        pushForgetPending = true
        pushForgetRetryAt = nil
        refreshPush()
        #endif
    }

    /// The connection for proving a profile's handles are its own. Never the one its mail
    /// is fetched on, so the relay can't tie a handle to a mailbox, or two personas to one account.
    static func directoryLane(_ persona: UUID?) -> String { "dir|" + (persona?.uuidString ?? "main") }
    /// Each persona's collector key talks to the relay on a lane of its own, never the one its signed @handle requests
    /// use: a shared connection (and Tor circuit) would let the relay tie the handle to what the collector key holds.
    /// A link tapped somewhere with no question of its own, waiting for "Leave Pulshade?" at the root.
    var externalLink: URL?

    static func collectorLane(_ persona: UUID?) -> String { "collect|" + (persona?.uuidString ?? "main") }

    func client(_ relay: String?, lane: String = "main") -> RelayClient? {
        guard let address = reachable(relay), let url = URL(string: address) else { return nil }
        return RelayClient(base: url, lane: lane)
    }

    /// Sending lanes already made ready (`readySendLane`), so each is asked for once.
    @ObservationIgnored private var readiedLanes: Set<String> = []

    /// Gets the connection this chat's next message will go out on ready, when the chat is opened or typed in. Over Tor
    /// a sending lane moves to a fresh circuit after a quiet spell (`SendLanes`), and building one takes 5 to 15 seconds:
    /// the first message after a pause used to wait for it, and showed up on the other phone that much later. Now the
    /// circuit is built while the message is being written. Nothing about the message goes with it (the relay's health
    /// check, which says nothing of who asks), and the relay sees only that the circuit came up a little before the
    /// mail instead of with it. Over a direct connection there is nothing to build.
    func readySendLane(for id: Conversation.ID) {
        guard phase == .unlocked, let convo = conversation(id), convo.kind != .channel,
              let address = reachable(nil), let url = URL(string: address), Tor.uses(url) else { return }
        let base = convo.shared != nil && isolatesLanes ? Lanes.groupSendLane(convo.id) : Outgoing.lane(for: convo.persona)
        let current = sendLanes.current(base)
        if let retired = current.retired { RelayClient.retire(lane: retired); readiedLanes.remove(retired) }
        guard !readiedLanes.contains(current.name) else { return }
        if readiedLanes.count > 64 { readiedLanes.removeAll() }
        readiedLanes.insert(current.name)
        let client = RelayClient(base: url, lane: current.name)
        guard !client.isEstablished else { return }
        // Counted as in use while it is being built, so the lane isn't moved on from under it.
        sendLanes.note(current.name, busy: 1)
        Task { [weak self] in
            _ = await client.health()
            self?.sendLanes.note(current.name, busy: -1)
        }
    }

    /// Where to actually connect for a relay: never anywhere but an allowed one, whatever a contact or code once
    /// said, and for Pulshade's own, its onion address with Tor on and its direct one with Tor off.
    func reachable(_ relay: String?) -> String? {
        Invite.allowedRelay(relay ?? data.relay).map { Invite.route($0, overTor: Tor.enabled) }
    }

    /// One fetch at a time: two overlapping ones could both collect, and handle, the same envelope.
    private var syncing = false
    /// Tests: a sync is under way (one asked for now returns at once without doing anything).
    var isSyncing: Bool { syncing }

    /// Whether what's about to be sent may go: whatever sealing it moved on (a ratchet, a group's chain) has to be on the
    /// disk before it leaves, and the nonces follow from that state alone, so a state rolled back to one already used
    /// would seal a new message under a nonce and key already spent. Whenever envelopes are waiting this starts any write that
    /// is queued and waits for the save queue to drain, so a write the debounce has already started counts too (it may still
    /// be under way, and its outcome isn't known until it ends). If the last write failed, this writes again now with
    /// everything as it stands, and if it still isn't on the disk it says no: the envelopes stay queued and go on a later
    /// pass, once a write has landed. The write itself happens off the main thread; this only waits for it.
    ///
    /// Says which may go: what was waiting when that write's state was taken. Anything sealed after that moved the keys on
    /// past what is on the disk, so it isn't among them and goes on a pass of its own (`sealedSince`). Nil: nothing may.
    func stateIsOnDiskBeforeSending() async -> Set<UUID>? {
        let ready = waitingToLeave
        // Leaving: nothing of the account is on the disk any more, so nothing can be rolled back and sealed again.
        if diskWiped || ready.isEmpty { return ready }
        // What is on the disk, or on its way there, may be from before the last of these was sealed.
        if sealsMade != sealsSaved || saveHealth.lastWriteFailed { save() }
        await settleSavesAsync()
        return saveHealth.lastWriteFailed ? nil : ready
    }

    /// Everything sealed that is waiting to leave: envelopes, group posts and the last posts of groups that are gone.
    private var waitingToLeave: Set<UUID> {
        var ids = Set(data.outbox.map(\.id))
        ids.formUnion(data.partingPosts.map(\.post.id))
        for convo in data.conversations { if let posts = convo.shared?.outbox, !posts.isEmpty { ids.formUnion(posts.map(\.id)) } }
        return ids
    }

    /// Whether something was sealed since a pass was told what it may send (`ready`), and nothing is sending it. Each pass
    /// starts with everything waiting by then, so a pass started for this never finds the same thing again: something held
    /// back, or a server out of reach, can't start one after another.
    func sealedSince(_ ready: Set<UUID>) -> Bool {
        data.outbox.contains { !ready.contains($0.id) && !sendingIDs.contains($0.id) }
            || data.partingPosts.contains { !ready.contains($0.post.id) && !groupPostsGoing.contains($0.post.id) }
            || data.conversations.contains { $0.shared?.outbox.contains { !ready.contains($0.id) && !groupPostsGoing.contains($0.id) } == true }
    }

    /// The outbox with copies of old messages going again put last, so what was just written never waits behind them. Only
    /// copies that go with their message (`resendOf`), so an unsend can't get there before one; and not one carrying this
    /// account's post-quantum keys.
    static func newFirst(_ outbox: [Outgoing]) -> [Outgoing] {
        let copy: (Outgoing) -> Bool = { $0.resendOf != nil && $0.introduces != true }
        let again = outbox.filter(copy)
        return again.isEmpty ? outbox : outbox.filter { !copy($0) } + again
    }

    /// Sends queued envelopes: the oldest waiting one of each mailbox (so what's written to one mailbox goes out in
    /// order), the smallest first, and a new one is started the moment another finishes. A story to thirty people
    /// doesn't go out one slow round trip after another, and a short message never waits behind its photos.
    /// One that fails holds up only its own mailbox, and a relay that's down only its own envelopes. A large one
    /// that fails (a slow upload, not a relay that's gone) doesn't stop the small ones behind it.
    private func flush() async {
        guard let ready = await stateIsOnDiskBeforeSending() else { return }
        await flushGroups(ready)
        await flushPartingPosts(ready)
        let owner = identity?.fingerprint
        var down: Set<String> = []
        // Mailboxes that are full this time: what's written to them waits, nothing else does. And those a big upload
        // to just failed: that was a slow upload, not the mailbox, so short messages to it still go.
        var held: Set<Data> = []
        var heldBig: Set<Data> = []
        // Connections the relay asked to slow down this time: only what goes on them waits.
        var heldLanes: Set<String> = []
        var tried: Set<UUID> = []
        var aborted = false

        // The smallest waiting item that may go, if there's room for it. Short messages keep their order among
        // themselves, and so do photos and story pieces, but a short message doesn't wait behind a story's pieces
        // for the same person (the ratchet reads them in either order). Big ones share one connection, so more than
        // a couple at once only makes each slower, and slow enough to time out; short ones are tiny and always
        // get through.
        func pick() -> (item: Outgoing, lane: String)? {
            guard !aborted else { return nil }
            let now = Date()
            var best: (item: Outgoing, lane: String)?
            var seenSmall: Set<Data> = [], seenBig: Set<Data> = []
            for item in Self.newFirst(data.outbox) where ready.contains(item.id) && !tried.contains(item.id) && !sendingIDs.contains(item.id) {
                let relay = item.relay ?? data.relay
                // A mailbox that just said it was full is left alone until its short backoff ends. A relay
                // that's unreachable is not backed off: retry as soon as it's back.
                if let backoff = mailboxBackoff[item.sendID], now < backoff.until { continue }
                // Photos and story pieces go on a connection of their own, so a big upload neither crowds out the short
                // messages nor takes their connection down with it when it fails.
                let lane = (item.lane ?? Outgoing.lane(for: nil)) + (item.isBulk ? Self.bulkSuffix : "")
                guard !down.contains(relay), !held.contains(item.sendID), !heldLanes.contains(lane) else { continue }
                if item.isBulk {
                    guard !heldBig.contains(item.sendID), !seenBig.contains(item.sendID),
                          !sendingBigMail.contains(item.sendID) else { continue }
                    seenBig.insert(item.sendID)
                } else {
                    guard !seenSmall.contains(item.sendID), !sendingSmallMail.contains(item.sendID) else { continue }
                    seenSmall.insert(item.sendID)
                }
                guard reachable(item.relay) != nil else { continue }
                // A lane without a working route finds one first, once: not for every item that's waiting.
                if routeFinding.contains(lane) { continue }
                if best == nil || item.weight < best!.item.weight { best = (item, lane) }
            }
            guard let best else { return nil }
            let big = best.item.isBulk
            let bigInFlight = sendingBig.count
            if big ? bigInFlight >= Self.bigUploads : sendingIDs.count >= Self.sendLanes + Self.bigUploads { return nil }
            return best
        }

        await withTaskGroup(of: (Outgoing, String, String, Error?).self) { group in
            var running = 0
            while true {
                while let next = pick() {
                    let item = next.item, lane = next.lane
                    // The circuit for this lane now: a fresh one after a quiet spell (`SendLanes`). A lane used once
                    // (a receipt) is already fresh, and is let go of as soon as it's done.
                    let once = lane.hasPrefix(Lanes.oncePrefix)
                    let current = once ? (name: lane, retired: nil) : sendLanes.current(lane)
                    if let retired = current.retired { RelayClient.retire(lane: retired) }
                    guard let client = client(item.relay, lane: current.name) else { tried.insert(item.id); continue }
                    if !once { sendLanes.note(current.name, busy: 1) }
                    let sentOn = current.name
                    let findsRoute = Tor.uses(client.base) && !client.isEstablished
                    if findsRoute { routeFinding.insert(lane) }
                    tried.insert(item.id)
                    sendingIDs.insert(item.id)
                    if item.isBulk {
                        sendingBig.insert(item.id)
                        sendingBigMail.insert(item.sendID)
                    } else {
                        sendingSmallMail.insert(item.sendID)
                    }
                    running += 1
                    group.addTask {
                        // As with fetching: a lane without a working route finds one before it sends.
                        if findsRoute { _ = await Self.reach(client) }
                        do {
                            try await client.deposit(item.blob, to: item.sendID, wake: item.message != nil || item.rings == true || item.wakes == true, ring: item.rings == true,
                                                     recall: item.recallN.flatMap { n in item.recallHash.map { (n, $0) } },
                                                     life: item.life, collapse: item.collapse)
                            return (item, lane, sentOn, nil)
                        } catch { return (item, lane, sentOn, error) }
                    }
                }
                guard running > 0, let (item, lane, sentOn, error) = await group.next() else { break }
                running -= 1
                if lane.hasPrefix(Lanes.oncePrefix) { RelayClient.retire(lane: sentOn) } else { sendLanes.note(sentOn, busy: -1) }
                routeFinding.remove(lane)
                sendingIDs.remove(item.id)
                if sendingBig.remove(item.id) != nil { sendingBigMail.remove(item.sendID) } else { sendingSmallMail.remove(item.sendID) }
                guard identity?.fingerprint == owner else { aborted = true; group.cancelAll(); continue }
                // Something sealed meanwhile may have been waiting for this very mailbox or for room, and isn't this pass's to
                // send: it gets its pass now, not at the next beat.
                if sealedSince(ready) { kick() }
                if let of = item.resendOf ?? item.message { unsendAgain(of, after: item) }
                if let error {
                    // A message that was unsent or cleared while this was on its way isn't tried again.
                    if let of = item.resendOf ?? item.message, !data.conversations.contains(where: { $0.messages.contains { $0.id == of } }) {
                        dropCopies { $0 == of }
                    }
                    if error is RelayTooLarge {
                        // Too big for the relay, now and always: waiting would hold up everything behind it.
                        data.outbox.removeAll { $0.id == item.id }
                        mailboxBackoff[item.sendID] = nil
                        continue
                    }
                    let refused = (error as? RelayRefused)?.status
                    if error is RelayMailboxFull {
                        held.insert(item.sendID)
                        let failures = (mailboxBackoff[item.sendID]?.failures ?? 0) + 1
                        mailboxBackoff[item.sendID] = (Date().addingTimeInterval(retryDelay(failures)), failures)
                        sendHolds[item.id] = .full
                    } else if refused == 429 {
                        heldLanes.insert(lane)
                        sendHolds[item.id] = .busy
                    } else if let refused, (400..<500).contains(refused) {
                        // The relay answered and turned down this one envelope: the relay is fine, so everything
                        // else still goes. (This used to count as the relay being down, and a tiny envelope it always
                        // refused, tried first for being the smallest, held the whole outbox back on every try.)
                        // Refused a few times, it never will be taken.
                        let times = (refusals[item.id] ?? 0) + 1
                        if times >= 3 {
                            data.outbox.removeAll { $0.id == item.id }
                            refusals[item.id] = nil
                            sendHolds[item.id] = nil
                            continue
                        }
                        refusals[item.id] = times
                        sendHolds[item.id] = .refused
                    } else if item.blob.count > Self.largeEnvelope {
                        heldBig.insert(item.sendID)
                        sendHolds[item.id] = .slowUpload
                    } else {
                        down.insert(item.relay ?? data.relay)
                        sendHolds[item.id] = .unreachable
                    }
                    // A signal that couldn't be sent is not worth sending later.
                    if item.ephemeral == true {
                        data.outbox.removeAll { $0.id == item.id }
                        mailboxBackoff[item.sendID] = nil
                    }
                } else {
                    lastDepositOK = Date()
                    data.outbox.removeAll { $0.id == item.id }
                    mailboxBackoff[item.sendID] = nil
                    if sendHolds[item.id] != nil { sendHolds[item.id] = nil }
                    refusals[item.id] = nil
                    if let message = item.message {
                        setStatus(.sent, for: [message])
                        // So their phone can confirm it while locked (`Payload.collected`, from builds before 24).
                        data.sentDigests[LockedDelivery.digest(of: item.blob).hex] = SentDigest(message: message, at: Date())
                        // And so the relay can say once it reaches their phone, which needs no keys there (`askCollected`).
                        if let hash = item.recallHash {
                            var watch = data.collectWatch ?? [:]
                            watch[hash.hex] = CollectWatch(message: message, relay: item.relay, at: Date())
                            data.collectWatch = watch
                        }
                    }
                    if item.story != nil { drainStoryBacklog() }
                    if let story = item.story { markUploadedIfDone(story) }
                }
            }
        }
        if aborted { return }
        if !down.isEmpty {
            // One send that didn't go through is not the relay being gone: the route it went on may have been a bad one
            // (a read receipt goes on a route of its own, made that moment, and over Tor a new route often carries
            // nothing). The relay is asked first, and only its silence means offline.
            if down.contains(data.relay) { checkAfterFailedSend() }
        }
        // Forget backoff for mailboxes no longer waiting (a cancelled send, a deleted chat).
        let live = Set(data.outbox.map(\.sendID))
        mailboxBackoff = mailboxBackoff.filter { live.contains($0.key) }
        let waiting = Set(data.outbox.map(\.id))
        if sendHolds.keys.contains(where: { !waiting.contains($0) }) { sendHolds = sendHolds.filter { waiting.contains($0.key) } }
        refusals = refusals.filter { waiting.contains($0.key) }
        saveIfChanged()
        // What was sealed while this went on and wasn't its to send. The tests send and then look, so there it is waited for.
        guard sealedSince(ready) else { return }
        if trafficShaping { kick() } else { await flush() }
    }

    /// A message unsent for everyone while this big copy of it (a photo) was being handed over: its unsend, being small, may
    /// have got there first, and the copy would stay with them for good. So it is unsent once more, now that the copy is
    /// there (or may be: a send that failed can still have arrived).
    private func unsendAgain(_ message: UUID, after item: Outgoing) {
        guard unsentWhileGoing.contains(message) else { return }
        if item.isBulk, let to = data.contacts.first(where: { $0.devices.contains { $0.sendID == item.sendID } }) {
            enqueue(.unsend(ids: [message]), to: to)
        }
        // Copies for other people, or another of theirs, may still be going.
        if !data.outbox.contains(where: { ($0.resendOf ?? $0.message) == message && sendingIDs.contains($0.id) }) { unsentWhileGoing.remove(message) }
    }

    /// Outbox items being sent right now by any flush, so two never send the same one, or write to one mailbox
    /// at the same time. A message sent during a long upload starts its own flush and goes straight out.
    @ObservationIgnored private var sendingIDs: Set<UUID> = []
    @ObservationIgnored private var sendingSmallMail: Set<Data> = []
    /// The last time the relay took something we sent.
    @ObservationIgnored private var lastDepositOK: Date?
    /// Lanes where a send is finding a route right now.
    @ObservationIgnored private var routeFinding: Set<String> = []
    @ObservationIgnored private var sendingBigMail: Set<Data> = []
    @ObservationIgnored private var sendingBig: Set<UUID> = []
    /// A mailbox the relay said was full (`507`), and when it may be tried again. Kept across flushes so a
    /// full mailbox isn't asked again every couple of seconds; it clears on the first success. Capped short,
    /// since a full mailbox is about the recipient, not the connection.
    @ObservationIgnored private var mailboxBackoff: [Data: (until: Date, failures: Int)] = [:]

    /// How long to wait before trying a full mailbox again: 30 s, doubling to at most two minutes. A relay
    /// that's down is not backed off — a Tor hiccup or waking from sleep shouldn't hold messages back once the
    /// connection is back. Off in tests, like the rest of the traffic shaping, so retries happen at once.
    private func retryDelay(_ failures: Int) -> TimeInterval {
        guard trafficShaping else { return 0 }
        let steps = min(max(failures - 1, 0), 2)
        return min(2 * 60, 30 * pow(2, Double(steps)))
    }
    /// Under this an envelope is a short message or a receipt.
    private static var smallEnvelope: Int { Outgoing.smallEnvelope }
    /// Added to a sending lane's name for the connection that carries the big uploads.
    private static let bulkSuffix = "|bulk"
    /// Photos and the like sent at once. They share a connection, so more only makes each of them slower.
    private static let bigUploads = 2

    /// Mailboxes written to at once when sending.
    static let sendLanes = 6
    /// Above this an envelope is a photo or a group's details, not a short message: if it fails, it's more likely
    /// a slow upload than the relay being gone.
    private static let largeEnvelope = 65_536

    /// One full round: send, then check every lane in a random order. Tests and Retry use it; normally each
    /// lane runs on its own (see `startSync`).
    func syncOnce() async {
        guard let identity else { link = .offline; return }
        guard !syncing else { return }
        syncing = true
        defer { syncing = false }
        await housekeep()
        let owner = identity.fingerprint
        for (n, (lane, keys)) in currentLanes().shuffled().enumerated() {
            if n > 0 && trafficShaping && !keys.isEmpty {
                try? await Task.sleep(for: .milliseconds(Int.random(in: 150...900)))
                guard self.identity?.fingerprint == owner else { return }
            }
            await poll(lane, keys: keys)
        }
        guard self.identity?.fingerprint == owner else { return }
        await flush()
    }

    /// Which persona reads a mailbox: the one whose contact or invite owns it.
    private func persona(forMailbox receiveKey: Data) -> UUID?? {
        if let c = data.contacts.first(where: { Self.mailboxes(of: $0).contains(receiveKey) }) { return .some(c.persona) }
        if let invite = data.invites.first(where: { $0.receiveKey == receiveKey }) { return .some(invite.persona) }
        return nil
    }

    /// A friend still writing to your public request mailbox never heard that you accepted (the answer was lost, or
    /// reached a handshake their side had since started again). Tell them again, so they move to their own mailbox and
    /// stop showing the request as waiting. Once they've heard, nothing more of theirs comes this way.
    private func remindAccepted(_ fp: String, _ persona: UUID?) {
        guard let i = contactIndex(fp, persona) else { return }
        let c = data.contacts[i]
        guard !c.isSelf, !c.hidden, !c.awaitingAcceptance, let receiveKey = c.receiveKey,
              c.devices.contains(where: { $0.session != nil }) else { return }
        enqueue(.accepted(sendID: Mailbox.sendID(for: receiveKey)), to: c)
    }

    /// Tests only: sees every envelope this device takes in, so one can be handed to `receive` again.
    @ObservationIgnored var envelopeTap: ((RelayEnvelope) -> Void)?
    /// Tests only: mail this says yes to is left on the relay for now, as if it hadn't arrived yet.
    @ObservationIgnored var holdMail: ((RelayEnvelope) -> Bool)?
    /// Tests only: what became of each envelope fetched from the relay (the delivery counter tallies these).
    #if DEBUG
    @ObservationIgnored var receiveResultTap: ((ReceiveResult) -> Void)?
    #endif

    /// What became of an envelope taken from the relay.
    enum ReceiveResult: Equatable {
        /// Read and acted on: it can be acknowledged and forgotten.
        case handled
        /// Not for this device, or impossible to use: acknowledging it is all that can be done.
        case junk
        /// Unusable yet, but it may be once the contact or device it names is known. Left on the relay.
        case retry
    }

    @discardableResult
    func receive(_ envelope: RelayEnvelope) -> ReceiveResult {
        retryFromContact = false
        if holdMail?(envelope) == true { return .retry }
        envelopeTap?(envelope)
        deposited = envelope.deposited
        // A logged-in device no longer shows a code for new devices to answer (someone filming both screens could
        // answer it with digits ground to match): it only scans theirs. Nothing that lands on a link mailbox is a request.
        guard let persona = persona(forMailbox: envelope.receiveKey), let me = me(persona) else { return .junk }
        let opened: Envelope.Opened
        do {
            opened = try Envelope.openFull(envelope.blob, with: me,
                                           known: { [self] in $0 == me.card.signing ? me.pq.pin : contact(Identity.fingerprint(of: $0), in: persona)?.pq })
        } catch let EnvelopeRefusal.classical(signer, sentAt) {
            // Only a recent one says anything: an old classical envelope can be replayed by the relay or anyone who kept a copy,
            // and must not put "needs to update" under a friend's name or stop this account introducing itself.
            let age = RelayClock.now.timeIntervalSince(sentAt)
            if age < Self.replayWindow, age > -24 * 3600 { noteTooOld(signer, persona: persona) }
            return .junk
        } catch let EnvelopeRefusal.unpinned(signer) {
            // From a contact whose keys are on their way (their hello is in another mailbox, fetched after this one): left on
            // the relay for the next check, as with mail from a device not met yet, rather than lost.
            if let known = contactIndex(Identity.fingerprint(of: signer), persona), data.contacts[known].pq == nil {
                retryFromContact = true
                // Their hello may never come (lost, or in a mailbox already gone): ask them for their keys, which they answer
                // with a card of theirs. Not more than once in a while per friend.
                if introReplyDue(data.contacts[known].fingerprint, persona) { sendPQIntro(contact: known, force: true) }
                return .retry
            }
            return .junk
        } catch { return .junk }
        let payload = opened.payload, signer = opened.signer, device = opened.device
        let fp = Identity.fingerprint(of: signer)
        // Keys the envelope introduced are pinned now; one sealed to ours shows they have our card.
        if let known = contactIndex(fp, persona) {
            if data.contacts[known].pq == nil, let pin = opened.introduced {
                // Held to what their invite committed to: anything else isn't the person who made the invite.
                guard pinMatchesInvite(pin, contact: data.contacts[known]) else { return .junk }
                data.contacts[known].pq = pin
                // What was waiting for their keys goes now, both ways, and your other devices are told them.
                awaitingKeysDue = true
                sendPending(contact: known)
                sendFollowsLater(fp, persona: persona)
            }
            if opened.postQuantum, data.contacts[known].pqCardSent != true { data.contacts[known].pqCardSent = true }
            if data.contacts[known].tooOld != nil { data.contacts[known].tooOld = nil }
        }
        // Anything outside a ratchet session could be sent again by the relay. Each one counts once, and only
        // while the relay could still be holding it.
        // The digest is only written down once the sender is someone this account knows (a contact, or the invite the
        // mailbox belongs to): anyone with a public key can seal an envelope to this account, and each one counted
        // before that would grow the table, and make a real envelope for a contact not yet added look like a repeat.
        let replayDigest = Data(SHA256.hash(data: envelope.blob).prefix(16)).hex
        let isRatchet: Bool = { if case .ratchet = payload { return true } else { return false } }()
        // Friend requests to a public username and hellos to a channel's code can come from anyone: they count in a pool
        // of their own, so a flood of them can't push out (or raise the floor over) what only contacts can send.
        let fromAnyone: Bool = {
            switch payload {
            case .request: return true
            case .hello: return data.invites.contains { $0.receiveKey == envelope.receiveKey && ($0.isPublic || $0.channel != nil) }
            default: return false
            }
        }()
        let pool: SeenPool = fromAnyone ? .stranger : .contact
        if !isRatchet {
            let age = RelayClock.now.timeIntervalSince(opened.sentAt)
            // No more than a day ahead of either clock, so a relay moving its clock can't let a send time sit far ahead
            // (and with it a floor).
            let horizon = min(RelayClock.now, Date()).addingTimeInterval(24 * 3600)
            guard age < Self.replayWindow, opened.sentAt <= horizon, !wasSeen(replayDigest, in: pool) else { return .junk }
            // The pool was full once and let go of digests up to its floor: anything sent by then may be one of them.
            if let key = pool.floorKey, let floor = data.seenEnvelopes[key], opened.sentAt <= floor { return .junk }
        }
        // Kept under the later of now and its signed send time, so a let-go digest always lies at or under the floor.
        func markSeen() { if !isRatchet { noteSeen(replayDigest, in: pool, sentAt: opened.sentAt) } }

        if case let .pqIntro(card) = payload {
            guard let known = contactIndex(fp, persona), let pin = card.verified(signer: signer, agreement: opened.agreement),
                  data.contacts[known].pq == pin else { return .junk }
            markSeen()
            // Sent in a classical envelope: they haven't got ours, so they get it now. At most once in a while per contact: a
            // reply carries a whole card, and an introduction sent again must not make this device answer each time.
            // A classical one also says they don't have our card, whatever we thought: the answer carries it, or they couldn't
            // open it (nor anything else we send) without the keys they're asking for.
            if !opened.postQuantum, introReplyDue(fp, persona) {
                data.contacts[known].pqCardSent = nil
                sendPQIntro(contact: known, force: true)
            }
            save()
            return .handled
        }

        if case .erased = payload {
            // Signed by their identity key, so only they can erase themselves from here.
            if contactIndex(fp, persona) != nil { markSeen() }
            eraseTraces(of: fp)
            return .handled
        }

        if case let .hello(card, request) = payload {
            // The card must name the agreement key the envelope was actually sealed with: the signing key's
            // binding covers that one, not whatever a payload chooses to claim.
            guard card.signingKey == signer, card.agreementKey == opened.agreement,
                  let invite = data.invites.first(where: { $0.receiveKey == envelope.receiveKey && !$0.isPublic }) else { return .junk }
            guard let pin = card.pq?.verified(signer: signer, agreement: opened.agreement) ?? opened.introduced,
                  contact(fp, in: invite.persona)?.pq == nil || contact(fp, in: invite.persona)?.pq == pin,
                  pinMatchesInvite(pin, contact: contact(fp, in: invite.persona)),
                  let mine = self.me(invite.persona),
                  let helloPin = Handshake.devicePin(of: request, HandshakeParties(from: signer, to: mine.card.signing, device: device),
                                                     accountPQ: pin, context: .hello)
            else { return .junk }
            markSeen()
            // A device their account unlinked gets nothing by saying hello on a code (a friend's follow included, which
            // otherwise changes nothing about them and only lets them in).
            if let i = contactIndex(fp, invite.persona), isRevoked(contact: i, id: device, pin: helloPin) { return .junk }
            acceptHello(card, request, fingerprint: fp, device: device, via: invite, pq: pin, sentAt: opened.sentAt)
            noteReads(opened, from: fp, persona: invite.persona)
            // Following through a channel's code: invited into its mailbox now that their app's abilities are known (when
            // their app can take part), up to the hourly limit.
            // Only someone actually kept (there was room): one turned away uses none of the hour's places.
            if let channelID = invite.channel, let c = index(of: channelID), data.conversations[c].shared != nil,
               contact(fp, in: invite.persona) != nil {
                if data.conversations[c].shared?.chatInEpoch == true, !hasReadThrough(at: c) {
                    // Letting them in would start a new epoch on settings that may be days behind: they wait with those past
                    // the hourly limit until the channel has been read (`tendGroups`).
                    let waiting = data.conversations[c].shared?.joinWaiting ?? []
                    if !waiting.contains(fp), waiting.count < GroupRoster.Body.maxEntries { data.conversations[c].shared?.joinWaiting = waiting + [fp] }
                } else {
                    admitFromCode([fp], at: c)
                }
                save()
            }
            return .handled
        }
        if case let .request(card, request, note) = payload {
            guard card.signingKey == signer, card.agreementKey == opened.agreement, !data.blocked.contains(fp),
                  card.relay == nil || Invite.allowedRelay(card.relay) != nil,
                  let pin = card.pq?.verified(signer: signer, agreement: opened.agreement),
                  contact(fp, in: persona)?.pq == nil || contact(fp, in: persona)?.pq == pin,
                  pinMatchesInvite(pin, contact: contact(fp, in: persona)),
                  let invite = data.invites.first(where: { $0.receiveKey == envelope.receiveKey && $0.isPublic }),
                  Handshake.devicePin(of: request, HandshakeParties(from: signer, to: me.card.signing, device: device), accountPQ: pin,
                                      context: .request) != nil
            else { return .junk }
            markSeen()
            // A stranger's card is kept in the vault until answered, so it is held to the sizes a profile may have.
            var kept = card
            kept.name = ProfileText.name(card.name)
            if let avatar = card.avatar, avatar.count > Self.maxAvatarBytes { kept.avatar = nil }
            var incoming = FriendRequest(fingerprint: fp, card: kept, handshake: request, note: String(note.prefix(280)),
                                         persona: invite.persona)
            incoming.device = device
            // From a device their account unlinked: not taken, whatever it says.
            if let known = contactIndex(fp, invite.persona), isRevoked(contact: known, id: device, pin: nil) { return .junk }
            // Someone known only from a group isn't a friend yet: theirs is an ordinary request.
            if let known = contactIndex(fp, invite.persona), !data.contacts[known].hidden {
                // Already a friend: they've lost the chat on their side (a reinstall, a detach), and their identity
                // key signed this, so it's them. Reconnect now, rather than leave each side waiting on the other.
                // A request in a classical envelope (they have lost our keys too, so it can't be sealed to them) is not
                // trusted that far: it could be forged by someone who has broken X25519 and Ed25519. It waits for you
                // to accept it, like a stranger's, and what you set for them is kept (`acceptRequest`).
                if data.contacts[known].awaitingAcceptance { return .handled }
                if opened.postQuantum { reconnect(incoming, keeping: data.contacts[known]); return .handled }
            }
            // The same request sent again (the relay may have lost the first): already here, so no second banner. The same
            // keys make it the same request: it is signed afresh each time it is sent, and a post-quantum signature comes out
            // different every time.
            if data.requests.contains(where: { $0.fingerprint == fp && $0.persona == invite.persona
                && $0.handshake.ephemeral == request.ephemeral && $0.handshake.kem == request.kem }) { return .handled }
            // Anyone may start a chat (unless you said contacts only): it opens under Message requests, as someone not
            // in your contacts.
            if data.security.messagesFrom == .everyone, !requestsFromSearchForTests, contactIndex(fp, invite.persona).map({ data.contacts[$0].hidden }) ?? true {
                // The same request again (the relay may have lost our answer's ack, or this phone restarted): one chat,
                // opened once. A session already opened from this very request says so, whatever happened since.
                let key = "\(invite.persona?.uuidString ?? "main")|\(fp)|\(request.ephemeral.hex)"
                let answered = contactIndex(fp, invite.persona).map { k in
                    data.contacts[k].devices.contains { $0.session != nil && $0.acceptedHello == request.ephemeral }
                } ?? false
                if requestChatsOpened.contains(key) || answered { return .handled }
                // Past the limits (too many waiting, or too many in the last hour) it's an ordinary request to accept:
                // a flood of throwaway accounts can't push real ones out or make this phone keep mailboxes for them.
                if roomForRequestChat(invite.persona) {
                    requestChatsOpened.insert(key)
                    openRequestChat(incoming)
                    return .handled
                }
            }
            withAnimation(.snappy) {
                data.requests.removeAll { $0.fingerprint == fp && $0.persona == invite.persona }
                data.requests.insert(incoming, at: 0)
                // Anyone who knows a username can send requests from throwaway keys: the oldest make way.
                if data.requests.count > Self.maxRequests { data.requests.removeLast(data.requests.count - Self.maxRequests) }
            }
            if data.security.notifications {
                Notifier.shared.post(("PULSHADE", "New friend request"), conversation: incoming.id, sound: data.security.notificationSound, hidden: data.security.notificationContent == .hidden)
            }
            return .handled
        }
        // A message from someone this persona doesn't know yet. Kept rather than acknowledged: the contact
        // may arrive a moment later (a group's roster, a hello in the same fetch).
        guard let i = contactIndex(fp, persona) else { return .retry }
        // A device their account unlinked: nothing it says is taken, bar one thing read from its kept session (`readRevoked`).
        if !device.isEmpty, let r = data.contacts[i].revoked?.firstIndex(where: { $0.id == device }) {
            markSeen()
            if case let .ratchet(message) = payload, !data.contacts[i].isSelf { readRevoked(message, contact: i, entry: r) }
            return .handled
        }
        markSeen()
        // The notification helper's note (`.collected`) says caps 0 because it knows nothing of what the app reads: taking that
        // as the truth would mark the friend's device as needing an update (bit 7 absent) until its next real envelope.
        if case .collected = payload {} else { noteReads(opened, from: fp, persona: persona) }
        let viaRequestMailbox = data.invites.contains { $0.isPublic && $0.receiveKey == envelope.receiveKey }
        defer { if viaRequestMailbox { remindAccepted(fp, persona) } }

        switch payload {
        case let .deviceHello(card, request):
            // A device introducing itself (a new one, or one restarting its session). Signed by the account,
            // so it really is theirs. Every current app names its device: one that doesn't could take over another
            // device's place unannounced.
            // Its own keys must sign it, under a card its account signed for this id: anything else isn't taken.
            guard card.id == device, !device.isEmpty, let pin = askerPin(request, contact: i, device: device, context: .device),
                  !isRevoked(contact: i, id: device, pin: pin) else { return .junk }
            // Vouched for by a device of theirs still trusted: not held for want of one (`holdsNewDevices`).
            let vouched = !data.contacts[i].isSelf && card.vouch.map { vouchHolds($0, contact: i, device: device, pin: pin) } == true
            if vouched { vouchedPins.insert(vouchKey(contact: i, pin: pin)) }
            let d = upsertDevice(i, id: card.id, sendID: card.sendID, vouched: vouched)
            // Held only because their account unlinked a device, and now vouched for with the keys it was held under. A hold
            // for any other reason (you ask before new devices, on this device or another of yours) isn't a vouch's to lift.
            if vouched, data.contacts[i].unlinked != nil, data.contacts[i].devices[d].unconfirmed == true,
               !holdsNewDevices(contact: i, vouched: true),
               data.contacts[i].devices[d].keyPin == nil || data.contacts[i].devices[d].keyPin == pin {
                release(contact: i, device: d)
            }
            // The same hello again (a relay redelivery) must not replace the session it already opened.
            if data.contacts[i].devices[d].session != nil && data.contacts[i].devices[d].acceptedHello == request.ephemeral {
                return .handled
            }
            if data.contacts[i].devices[d].handshake != nil && myHandshakeWins(me: me.fingerprint, persona: persona, them: fp, theirDevice: device)
                && !yields(to: opened.sentAt, contact: i, device: d) {
                return .handled
            }
            // Keys that can't open what they send aren't worth keeping: their hello is taken whatever its time.
            let broken = keysBroken(contact: i, device: d)
            if !broken, hello(opened.sentAt, crossedOurs: data.contacts[i].devices[d])
                && myHandshakeWins(me: me.fingerprint, persona: persona, them: fp, theirDevice: device) {
                return .handled
            }
            // Sent before this device answered their spare: they drop that ask when the answer reaches them.
            if !broken, hello(opened.sentAt, crossedSpareOf: data.contacts[i].devices[d]) { return .handled }
            if !broken, hello(opened.sentAt, overtakenIn: data.contacts[i].devices[d]) { return .handled }
            acceptSession(request, contact: i, device: d, sentAt: opened.sentAt, context: .device)
            return .handled
        case let .sessionInit(request):
            // Every current app names its device: one that doesn't could take a device's place unannounced.
            guard !device.isEmpty, let d = deviceIndex(i, device) else { return .junk }
            if hello(opened.sentAt, crossedSpareOf: data.contacts[i].devices[d]) { return .handled }
            if data.contacts[i].devices[d].session != nil && data.contacts[i].devices[d].acceptedHello == request.ephemeral {
                return .handled
            }
            if data.contacts[i].devices[d].handshake != nil && myHandshakeWins(me: me.fingerprint, persona: persona, them: fp, theirDevice: device)
                && !yields(to: opened.sentAt, contact: i, device: d) {
                return .handled
            }
            let broken = keysBroken(contact: i, device: d)
            if !broken, hello(opened.sentAt, crossedOurs: data.contacts[i].devices[d])
                && myHandshakeWins(me: me.fingerprint, persona: persona, them: fp, theirDevice: device) {
                return .handled
            }
            if !broken, hello(opened.sentAt, overtakenIn: data.contacts[i].devices[d]) { return .handled }
            acceptSession(request, contact: i, device: d, sentAt: opened.sentAt, context: .initial)
            return .handled
        case let .sessionAccept(answer):
            guard let d = deviceIndex(i, device) else { return .junk }
            let link = data.contacts[i].devices[d]
            // The answer may be to an ask this device has since made again: a phone that was asleep when it came
            // asks again on waking, and the answer to the first ask is still the one they hold.
            let asks = [link.handshake].compactMap { $0 } + (link.earlierAsks ?? [])
            guard let pending = asks.first(where: { $0.publicEphemeral == answer.replyTo }),
                  let theirPin = answererPin(answer, to: pending, contact: i, device: link.id),
                  !isRevoked(contact: i, id: link.id, pin: theirPin),
                  let session = try? Handshake.complete(pending, answer, me: me, responderAgreement: data.contacts[i].agreementKey,
                                                        responderPin: theirPin) else { return .junk }
            pinDeviceKey(theirPin, contact: i, device: d)
            if link.handshake?.publicEphemeral != answer.replyTo {
                // Never older than the answer behind the keys in use.
                let broken = keysBroken(contact: i, device: d)
                if !broken, link.session != nil, let answered = believable(link.answeredAt), opened.sentAt < answered { return .junk }
                // Nor to an ask older than the one behind them: their side took the newer ask (see `hello(_:overtakenIn:)`),
                // and these keys would be ones they've moved on from. The two answers can arrive either way round.
                if !broken, link.session != nil, let askAt = believable(link.sessionAskAt), pending.startedAt < askAt { return .junk }
                // The newer ask isn't needed now if it hasn't gone: taken back.
                if link.handshake != nil, !withdrawHello(contact: i, device: d) {
                    // It has gone, so they'll answer it too and move to the keys it opens, dropping these. Anything
                    // written on these meanwhile would reach them after they'd moved (and, with Pulshade closed in
                    // between, could never be read). So these are only read from, for what they wrote on them, and
                    // what this device has to say waits for the answer to the newer ask.
                    keepRecovered(session, sessionKey(contact: i, device: d))
                    data.contacts[i].devices[d].earlierAsks?.removeAll { $0.publicEphemeral == answer.replyTo }
                    if data.contacts[i].devices[d].earlierAsks?.isEmpty == true { data.contacts[i].devices[d].earlierAsks = nil }
                    heard(contact: i, device: d)
                    return .handled
                }
            }
            // The session is open: the ask it answers and every ask older than it are of no more use (while these keys work,
            // an answer to one is refused as older than them), so their secret halves go now. One made after it stays, in case
            // they answered that too and move to it.
            data.contacts[i].devices[d].earlierAsks?.removeAll { $0.publicEphemeral == answer.replyTo || $0.startedAt <= pending.startedAt }
            if data.contacts[i].devices[d].earlierAsks?.isEmpty == true { data.contacts[i].devices[d].earlierAsks = nil }
            // What they wrote on the keys this replaces, still on its way, stays readable for now.
            if let old = link.session { keepRecovered(old, sessionKey(contact: i, device: d)) }
            data.contacts[i].devices[d].session = session
            data.contacts[i].devices[d].handshake = nil
            data.contacts[i].devices[d].needsKeys = nil
            data.contacts[i].devices[d].sessionAskAt = pending.startedAt
            data.contacts[i].devices[d].acceptedHelloAt = nil
            heard(contact: i, device: d)
            // When they answered, by their clock: a hello of theirs sent before that crossed ours (see `hello(_:crossedOurs:)`).
            data.contacts[i].devices[d].answeredAt = opened.sentAt
            // New keys are in place: no more asking for them because of messages that were read with the old ones.
            unreadable[sessionKey(contact: i, device: d)] = nil
            // We can write on these keys once their first message arrives; they send it straight after answering.
            keysAnsweredAt[sessionKey(contact: i, device: d)] = Date()
            resendUnconfirmed(contact: i, device: d)
            return .handled
        case let .spareAccept(card, answer):
            // A device of theirs took the spare key this device left for them (see `SpareSlot`) and is already
            // writing on the session it opens. Signed by the account, so it's theirs.
            guard card.id == device, !card.id.isEmpty else { return .junk }
            let currentPin = deviceKey(for: persona)?.card.pin
            // Only spares this device's present keys signed, and a last-resort one no older than a friend would take:
            // anything else is answered as a spare this device no longer has.
            let spares = (data.contacts[i].liveSpares + (data.contacts[i].oldSpares ?? [])).filter { spare in
                spare.handshake.pin == currentPin
                    && (!spare.place.reusable || Date().timeIntervalSince(spare.madeAt) < Self.spareMaxAge)
            }
            let used = spares.first(where: { $0.handshake.publicEphemeral == answer.replyTo })
            // Signed by the answering device's own keys, under a card its account signed: anything else isn't taken.
            let theirPin = used.flatMap { answererPin(answer, to: $0.handshake, contact: i, device: device) }
            if used != nil, theirPin == nil { return .junk }
            if let theirPin, isRevoked(contact: i, id: device, pin: theirPin) { return .junk }
            // An answer to the last-resort spare that was taken already (sent again, by the relay or anyone): finishing
            // it a second time would put the chat back on keys it has moved on from.
            if let used, used.place.reusable, used.answers?.contains(answer.ephemeral) == true { return .handled }
            guard let used, let theirPin,
                  let session = try? Handshake.complete(used.handshake, answer, me: me, responderAgreement: data.contacts[i].agreementKey,
                                                        responderPin: theirPin) else {
                // A spare this device no longer has (it was used already, or the account was recovered from a backup
                // older than it): what they write on it can't be read here. Nothing in it was checked against a device's
                // keys, so it adds no device and moves none to another mailbox: only a device already known by this very
                // id is asked for new keys, at the mailbox it already has (its ask is checked as usual). Expect what they
                // already wrote on it to be unreadable for a while, without asking again over each one.
                guard let d = data.contacts[i].devices.firstIndex(where: { $0.id == card.id }) else { return .junk }
                deadSpareFrom[sessionKey(contact: i, device: d)] = Date()
                if data.contacts[i].devices[d].handshake == nil { startHandshake(contact: i, device: d) }
                return .handled
            }
            let d = upsertDevice(i, id: card.id, sendID: card.sendID)
            pinDeviceKey(theirPin, contact: i, device: d)
            if used.place.reusable {
                // The last-resort spare stays for anyone else who needs it, until it's replaced; this answer is noted.
                func note(_ spare: inout SpareKey) {
                    spare.answers = Array(((spare.answers ?? []) + [answer.ephemeral]).suffix(Self.spareAnswersKept))
                }
                if var live = data.contacts[i].spare(in: .lastResort), live.handshake.publicEphemeral == answer.replyTo {
                    note(&live)
                    data.contacts[i].setSpare(live, in: .lastResort)
                } else if let n = data.contacts[i].oldSpares?.firstIndex(where: { $0.handshake.publicEphemeral == answer.replyTo }) {
                    note(&data.contacts[i].oldSpares![n])
                }
            } else {
                // Each one-time spare opens one session. The next one is made and left on the relay soon after.
                if data.contacts[i].spare(in: used.place)?.handshake.publicEphemeral == answer.replyTo {
                    data.contacts[i].setSpare(nil, in: used.place)
                    nextSpareWork = min(nextSpareWork, Date().addingTimeInterval(.random(in: 30...180)))
                }
                data.contacts[i].oldSpares?.removeAll { $0.handshake.publicEphemeral == answer.replyTo }
                if data.contacts[i].oldSpares?.isEmpty == true { data.contacts[i].oldSpares = nil }
            }
            // Both recovered at about the same time: each took the other's spare, and each now hears that the other
            // took theirs. Left alone, each would switch to the other's answer and the two would end up apart. The
            // lower side's spare wins on both ends (as with crossed hellos): the higher side keeps the keys it opened
            // by answering the lower side's spare, and the lower side switches to them on hearing the answer. Only
            // while their answer could have crossed ours: once anything of theirs has opened on the keys we made from
            // their spare (`spareTakenAt` is cleared then), or our answer is older than the relay keeps mail, this is
            // a friend who recovered later, and their answer is the one to take.
            let link = data.contacts[i].devices[d]
            if link.session != nil, let taken = link.spareTakenAt, opened.sentAt.timeIntervalSince(taken) < Self.replayWindow,
               !myHandshakeWins(me: me.fingerprint, persona: persona, them: fp, theirDevice: device) {
                // What they wrote on it before hearing our answer stays readable.
                keepRecovered(session, sessionKey(contact: i, device: d))
                heard(contact: i, device: d)
                return .handled
            }
            // Sent before what opened the keys in use: they answered the spare first and have moved on since (see
            // `spareAnswer(_:overtakenIn:)`), and the answers got here the other way round. Going back to the spare's
            // keys would leave the two sides apart.
            if !keysBroken(contact: i, device: d), spareAnswer(opened.sentAt, overtakenIn: link) {
                // What they wrote on the spare's keys in between stays readable.
                keepRecovered(session, sessionKey(contact: i, device: d))
                heard(contact: i, device: d)
                return .handled
            }
            // An ask of this device's that has gone out crossed their answer. Sent before they answered the spare,
            // they turn it away; sent after, they take it and move to the keys it opens, and their answer to it is on
            // its way. So it is kept, with any before it, for that answer to be finished (see `.sessionAccept`): dropped
            // here, the answer couldn't be, and the two sides would be on different keys. One still waiting to go
            // is taken back, and kept all the same: the relay may have it from a send that seemed to fail.
            if let ask = link.handshake {
                withdrawHello(contact: i, device: d)
                keepEarlierAsk(ask, contact: i, device: d)
            }
            // Mail already sent on the keys this replaces stays readable for now.
            if let old = data.contacts[i].devices[d].session { keepRecovered(old, sessionKey(contact: i, device: d)) }
            data.contacts[i].devices[d].spareTakenAt = nil
            data.contacts[i].devices[d].session = session
            data.contacts[i].devices[d].sessionAskAt = nil
            data.contacts[i].devices[d].acceptedHelloAt = nil
            data.contacts[i].devices[d].handshake = nil
            data.contacts[i].devices[d].needsKeys = nil
            data.contacts[i].devices[d].awaitingHello = nil
            data.contacts[i].devices[d].acceptedHello = nil
            heard(contact: i, device: d)
            data.contacts[i].devices[d].answeredAt = opened.sentAt
            unreadable[sessionKey(contact: i, device: d)] = nil
            keysAnsweredAt[sessionKey(contact: i, device: d)] = Date()
            // Something small on these keys as soon as they can carry it, so their device knows this one has its
            // answer (see the crossing above).
            data.contacts[i].devices[d].pending.insert(PendingPayload(payload: .receipt(ids: []), message: nil), at: 0)
            return .handled
        case let .collected(digests):
            // A friend's phone has these envelopes of yours, said by its notification helper while it was locked
            // (see `LockedDelivery`): the second tick, before they've opened Pulshade.
            let ids = digests.compactMap { data.sentDigests[$0.hex]?.message }
            if !ids.isEmpty { withAnimation(.smooth) { noteDeliveries(of: ids, by: fp, read: false) } }
            return .handled
        case let .ratchet(message):
            // A message from a device this account hasn't met yet (its hello may be right behind in the same
            // fetch). Kept rather than acknowledged, so it can be read once the device is known.
            guard let d = deviceIndex(i, device) else { retryFromContact = true; return .retry }
            // From a friend's device you haven't allowed: kept sealed and unread until you do, so it can't put words in
            // their mouth next to the Allow button. Opened in order then, as if it had just come.
            if !data.contacts[i].isSelf, data.contacts[i].devices[d].unconfirmed == true {
                holdDeviceMail(HeldMail(receiveKey: envelope.receiveKey, blob: envelope.blob, at: Date()),
                               contact: i, device: d)
                return .handled
            }
            // A build from before the sparse post-quantum ratchet: its messages aren't read, and the chat tells whose app
            // has to update. Not a broken session, so no new keys are started over it.
            // One from a newer build (a version past this one's) can't be read either, but it is this app that is behind,
            // so the friend isn't blamed for it.
            if (message.header.v ?? 0) < RatchetHeader.version { markNeedsUpdate(contact: i, device: d) }
            if message.header.v != RatchetHeader.version || data.contacts[i].devices[d].needsUpdate == true { return .handled }
            let keptKey = sessionKey(contact: i, device: d)
            // The very same ciphertext again (the relay sent it twice, or its sender sent it again after a dropped
            // connection): already read, so nothing to do. Without this it can't be opened a second time, which looked
            // like the two phones being out of step and started new keys over a healthy chat.
            let readBefore = replayDigest
            if wasSeen(readBefore, in: .ratchet) { return .handled }
            var plain: Data?
            if var session = data.contacts[i].devices[d].session, let opened = try? session.decrypt(message) {
                data.contacts[i].devices[d].session = session
                heard(contact: i, device: d)
                noteMailboxHeard(envelope.receiveKey, contact: i, device: d)
                // They're on the keys this device made from their spare: they have our answer.
                if data.contacts[i].devices[d].spareTakenAt != nil { data.contacts[i].devices[d].spareTakenAt = nil }
                plain = opened
            } else if let (n, old, opened) = openRecovered(message, keptKey) {
                // Sent to the keys this account had before it was recovered, while the phone was gone: still readable.
                recoveredSessions[keptKey]?[n] = old
                plain = opened
            }
            guard let plain else {
                // Written on a spare this device no longer had: expected, and new keys are already on their way.
                if let since = deadSpareFrom[keptKey], Date().timeIntervalSince(since) < 600 { return .handled }
                // Sent before the keys this chat is on now were set up, or longer ago than the relay keeps mail: an old
                // envelope (sent again by the relay, say), not keys out of step. New keys over it would throw away a
                // working session (and use up the friend's spare) on nothing.
                let link = data.contacts[i].devices[d]
                let since = [link.answeredAt, link.acceptedHelloAt, link.spareTakenAt].compactMap { $0 }.max()
                if link.session != nil,
                   RelayClock.now.timeIntervalSince(opened.sentAt) > Self.replayWindow || since.map({ opened.sentAt < $0 }) == true {
                    return .handled
                }
                // Stamped in the very second they answered the ask behind the keys in use (stamps are whole seconds): what
                // they wrote on the keys of a spare they answered just before, got here ahead of that answer (see
                // `spareAnswer(_:overtakenIn:)`). Not keys out of step either: a repair over it would be a second one for
                // nothing. If these keys really don't work, the next thing they send, a second or more later, says so.
                if link.session != nil, link.sessionAskAt != nil, let answered = believable(link.answeredAt), opened.sentAt == answered {
                    return .handled
                }
                // Sent no later than the newest digest the table had to let go of: very likely one read already that the
                // relay is sending again, so no new keys over it either.
                if link.session != nil, let floor = data.seenEnvelopes[SeenPool.ratchet.floorKey!], opened.sentAt <= floor {
                    return .handled
                }
                // Signed by their account, yet this device's keys can't open it: the two are out of step (a backup that
                // was a little behind, say). Said once in a while, so a new session is opened with them, which they
                // accept; until then what they sent can't be read, and what's sent to them can't be either.
                // Also with no session at all: a device that lost its keys still hears from a chat it once had.
                unreadable[keptKey] = Unreadable(fingerprint: fp, persona: persona, device: data.contacts[i].devices[d].id,
                                                 since: unreadable[keptKey]?.since ?? Date())
                mendSession(contact: i, device: d)
                // No session with that device yet (a new friend whose first keys are still on their way, or held for theirs):
                // the message was sealed to keys that are coming, so it waits for them instead of being thrown away and only
                // read when the sender's app happens to send it again.
                if link.session == nil { retryFromContact = true; return .retry }
                return .handled
            }
            // The keys were kept above, before reading what it says, so a message this version can't read (one from a
            // newer app) still counts and doesn't leave the session behind.
            unreadable[keptKey] = nil
            deadSpareFrom[keptKey] = nil
            noteSeen(readBefore, in: .ratchet)
            // Opened by the session and not read before: what its envelope says the app reads counts now.
            notePinsRead(opened, from: fp, persona: persona, device: device)
            guard let inner = try? Payload.fromWire(plain), !inner.isSetup else { return .handled }
            handlingSentAt = opened.sentAt
            handle(inner, from: fp, persona: persona, device: device)
            handlingSentAt = nil
            // The first message in lets a new session start sending. Look them up again: handling it may
            // have removed them (a burned burner, say).
            if let i = contactIndex(fp, persona) { sendPending(contact: i) }
            return .handled
        default:
            // Anything else arriving outside a session is refused.
            return .junk
        }
    }

    private func isRatchetPayload(_ payload: Payload) -> Bool {
        if case .ratchet = payload { return true }
        return false
    }

    /// Keeps what a device's app says it can read, as of the last thing it sent. Only written when it changes.
    private func noteReads(_ opened: Envelope.Opened, from fp: String, persona: UUID?) {
        guard let i = contactIndex(fp, persona), let d = deviceIndex(i, opened.device) else { return }
        if (data.contacts[i].devices[d].readsFrames == true) != opened.readsFrames {
            data.contacts[i].devices[d].readsFrames = opened.readsFrames ? true : nil
        }
        if (data.contacts[i].devices[d].readsAttachments == true) != opened.readsAttachments {
            data.contacts[i].devices[d].readsAttachments = opened.readsAttachments ? true : nil
        }
        if (data.contacts[i].devices[d].takesSpares == true) != opened.takesSpares {
            data.contacts[i].devices[d].takesSpares = opened.takesSpares ? true : nil
        }
        if (data.contacts[i].devices[d].readsSharedGroups == true) != opened.readsSharedGroups {
            data.contacts[i].devices[d].readsSharedGroups = opened.readsSharedGroups ? true : nil
        }
        if (data.contacts[i].devices[d].readsMediaBlobs == true) != opened.readsMediaBlobs {
            data.contacts[i].devices[d].readsMediaBlobs = opened.readsMediaBlobs ? true : nil
        }
        if (data.contacts[i].devices[d].readsChannels == true) != opened.readsChannels {
            data.contacts[i].devices[d].readsChannels = opened.readsChannels ? true : nil
        }
        if (data.contacts[i].devices[d].readsGifts == true) != opened.readsGifts {
            data.contacts[i].devices[d].readsGifts = opened.readsGifts ? true : nil
        }
        if (data.contacts[i].devices[d].readsSignedHistory == true) != opened.readsSignedHistory {
            data.contacts[i].devices[d].readsSignedHistory = opened.readsSignedHistory ? true : nil
        }
        // Pins and votes are noted apart (`notePinsRead`): a ratchet message says nothing until its session opened it.
        if !isRatchetPayload(opened.payload) { notePinsRead(opened, from: fp, persona: persona, device: opened.device) }
        // Said on everything it sends, so a device that updates is let in again by its next envelope. A ratchet message in an
        // older header form is behind whatever its envelope says, so it never lets the device back in.
        var behind = !opened.readsPostQuantumRatchet
        if case let .ratchet(message) = opened.payload, (message.header.v ?? 0) < RatchetHeader.version { behind = true }
        if behind {
            markNeedsUpdate(contact: i, device: d)
        } else if data.contacts[i].devices[d].needsUpdate == true {
            data.contacts[i].devices[d].needsUpdate = nil
        }
    }

    /// A friend's device is on a build from before this one's ratchet: nothing goes either way until it updates, and the chat
    /// says by name whose app has to update, once each time it falls behind.
    private func markNeedsUpdate(contact i: Int, device d: Int) {
        guard data.contacts[i].devices[d].needsUpdate != true else { return }
        data.contacts[i].devices[d].needsUpdate = true
        guard !data.contacts[i].isSelf, !data.contacts[i].hidden else { return }
        let fp = data.contacts[i].fingerprint, persona = data.contacts[i].persona
        if let c = data.conversations.firstIndex(where: { $0.kind == .direct && $0.members == [fp] && $0.persona == persona }) {
            data.conversations[c].messages.append(Message(sender: "system", text: "\(data.contacts[i].displayName) needs to update Pulshade before you can message each other.",
                                                          date: Date()))
        }
        save()
    }

    static let maxAvatarBytes = 512 * 1024
    /// The most friend requests kept waiting for an answer.
    static let maxRequests = 200
    /// The most clips one sender may have part-way here at once, out of the 32 there is room for.
    static let maxClipsPerSender = 6
    static let maxBannerBytes = 2 * 1024 * 1024
    static let maxDevicesPerContact = 16

    /// Longer than the relay keeps anything (30 days).
    static let replayWindow: TimeInterval = 32 * 24 * 3600
    /// How long a seen envelope's digest is kept. The age check uses the relay's clock, which a hostile relay can
    /// move by up to `RelayClock`'s 7-day limit to make an old envelope look young, so digests outlive that too.
    static let seenRetention: TimeInterval = replayWindow + 7 * 24 * 3600

    /// The most envelope digests kept. Far more than a busy account sees in the retention time; past it the oldest go
    /// first, so what an outsider can make this table hold is bounded whatever they send.
    @ObservationIgnored var maxSeenEnvelopes = 50_000

    /// Whether a digest is in a pool. Digests saved before the pools existed have no prefix, so those count for all of them.
    private func wasSeen(_ digest: String, in pool: SeenPool) -> Bool {
        data.seenEnvelopes[pool.prefix + digest] != nil || data.seenEnvelopes[digest] != nil
    }

    /// Writes a digest down in its pool. Past `maxSeenEnvelopes` in that pool the oldest of it go, and the newest time
    /// among them becomes the pool's floor, below which its envelopes are refused, so flooding it can't make an old one
    /// count again. Other pools are untouched.
    private func noteSeen(_ digest: String, in pool: SeenPool, sentAt: Date? = nil) {
        data.seenEnvelopes[pool.prefix + digest] = max(Date(), sentAt ?? .distantPast)
        // Cheap test first: only when the whole table is past one pool's cap can this pool be.
        guard data.seenEnvelopes.count > maxSeenEnvelopes else { return }
        let mine = data.seenEnvelopes.filter { pool.holds($0.key) }
        guard mine.count > maxSeenEnvelopes else { return }
        let keep = maxSeenEnvelopes * 9 / 10
        let sorted = mine.sorted { $0.value > $1.value }
        for (key, _) in sorted.dropFirst(keep) { data.seenEnvelopes[key] = nil }
        // Send times are whole seconds, so the floor is too: a let-go envelope's send time is still at or under it, and one
        // sent later in that second isn't refused for nothing.
        if let floorKey = pool.floorKey, let dropped = sorted.dropFirst(keep).first?.value {
            let floor = Date(timeIntervalSince1970: dropped.timeIntervalSince1970.rounded(.down))
            data.seenEnvelopes[floorKey] = max(data.seenEnvelopes[floorKey] ?? .distantPast, floor)
        }
    }

    /// Tests: the floor of the pool contacts' envelopes count in, and of the one anyone's can, if they were ever full.
    var seenFloorForTests: Date? { data.seenEnvelopes[SeenPool.contact.floorKey!] }
    var strangerFloorForTests: Date? { data.seenEnvelopes[SeenPool.stranger.floorKey!] }

    /// Tests: writes a digest down as if an envelope of that pool had been read.
    func noteSeenForTests(_ digest: String, in pool: SeenPool, sentAt: Date) { noteSeen(digest, in: pool, sentAt: sentAt) }

    /// Tests: how many envelope digests are kept.
    var seenEnvelopeCount: Int { data.seenEnvelopes.keys.filter { !AppData.seenFloorKeys.contains($0) }.count }

    func handle(_ payload: Payload, from fp: String, persona: UUID?, device: Data) {
        guard var sender = contact(fp, in: persona) else { return }
        switch payload {
        case .report:
            // Reports go to the Pulshade Admin app, sealed on their own; one arriving here means nothing.
            break
        case let .groupInvite(invite):
            acceptGroupInvite(invite, from: sender)
        case let .groupInviteRef(ref):
            queueInviteFetch(ref, from: sender)
        case let .groupJoin(group, card):
            acceptGroupJoin(group, card: card, from: sender)
        case .channelHistory:
            // Earlier posts on the inviter's word alone, from apps before build 24: no longer taken, since they could be
            // made up. Only posts their authors signed are (`groupHistory`).
            break
        case let .groupHistory(group, posts):
            guard !sender.isSelf else { break }
            takeGroupHistory(group, posts: posts, from: sender)
        case let .channelLeave(group):
            // From a follower, over the chat they were invited in; who they are comes from this chat's session.
            guard !sender.isSelf else { break }
            followerLeft(group, from: sender)
        case let .channelKeyWanted(group, held):
            guard !sender.isSelf else { break }
            answerKeyRequest(group, held: held, from: sender)
        case let .groupSettingsWanted(group, since):
            guard !sender.isSelf else { break }
            answerSettingsWanted(group, since: since, from: sender)
        case let .groupSettingsChain(group, versions):
            // Checked a step at a time like any version, whoever sends them.
            guard !sender.isSelf, let i = groupIndex(group, persona: sender.persona) else { break }
            adoptChain(versions, at: i)
        case let .groupChainWanted(group, wants):
            guard !sender.isSelf else { break }
            answerFollowerChainWants(group, wants: wants, from: sender)
        case let .groupChainKeys(group, keys):
            guard !sender.isSelf else { break }
            takeChainKeysFromInviter(group, keys: keys, from: sender)
        case .groupSettings, .groupSettingsRef, .groupRekey, .groupLinks, .groupRoster, .groupKeyWanted, .groupCatchUp, .memberCard, .friendAsk,
             .membersAdded, .left, .groupDirect:
            // Only ever said in a group's own mailbox.
            break
        case .deviceRemoved:
            guard let i = contactIndex(fp, persona), data.contacts[i].devices.count > 1 else { break }
            data.contacts[i].devices.removeAll { $0.id == device }
        case let .devicesUnlinked(ids, kept):
            // Your own devices hear of it by sync (`deviceLoggedOut`).
            guard let i = contactIndex(fp, persona), !data.contacts[i].isSelf else { break }
            devicesUnlinked(ids, kept: kept, by: device, contact: i)
        case .erased:
            eraseTraces(of: fp)
        case .hello, .request, .pqIntro, .sessionInit, .deviceHello, .sessionAccept, .spareAccept, .ratchet, .collected:
            break
        case let .sync(event):
            // Only another device of this account, on a build that could link.
            guard sender.isSelf else { break }
            handleOwnDevice(event)
        case let .callOffer(invite):
            guard !sender.isSelf, !sender.hidden else { break }
            receiveCall(invite, from: sender)
        case let .callAnswer(id, accepted):
            guard !sender.isSelf else { break }
            callAnswered(id, accepted: accepted, by: sender)
        case let .callEnd(id):
            guard call?.invite.id == id, call?.peer == fp, call?.persona == persona else { break }
            endCall(note: call?.phase == .ringing && call?.outgoing == false ? "Missed call" : nil, tell: false)
        case let .profile(name, avatar, color, banner, bio, handle, links, notes, showcase, stamp, handles):
            // An older profile arriving after a newer one (sent again, or delivered out of order) is ignored: it could
            // bring back a note taken away or an old wallet.
            if let stamp, let held = sender.profileStamp, stamp <= held { break }
            // Kept no more than a day ahead of this phone's clock: one sent while their clock was set wrong, far ahead, would
            // otherwise have every later profile of theirs ignored until that day came.
            if let stamp { sender.profileStamp = min(stamp, Self.latestTimerStamp()) }
            sender.name = ProfileText.name(name)
            sender.bio = ProfileText.bio(bio)
            // Never trust what arrives: keep only entries that pass the same checks as ours.
            let newLinks = Optional(ProfileLink.cleaned(links)).flatMap { $0.isEmpty ? nil : $0 }
            // A wallet they already showed that now reads differently: remember when, so the sheet can warn.
            let wallets = { (list: [ProfileLink]?) in Set((list ?? []).filter(\.kind.isWallet).map { $0.kind.rawValue + ":" + $0.value }) }
            if !wallets(sender.links).isEmpty, wallets(sender.links) != wallets(newLinks) { sender.walletChangedAt = Date() }
            // And any address for a kind of wallet they've shown before, even if they took it down in between.
            var known = sender.knownWallets ?? [:]
            for old in sender.links ?? [] where old.kind.isWallet && known[old.kind.rawValue] == nil { known[old.kind.rawValue] = old.value }
            for link in newLinks ?? [] where link.kind.isWallet {
                if let before = known[link.kind.rawValue], before != link.value { sender.walletChangedAt = Date() }
                known[link.kind.rawValue] = link.value
            }
            sender.knownWallets = known.isEmpty ? nil : known
            sender.links = newLinks
            sender.notes = Optional(ProfileNote.cleaned(notes)).flatMap { $0.isEmpty ? nil : $0 }
            // Kept only in shape; whether it's theirs and the relay signed it is checked when shown.
            sender.showcase = Showcase.received(showcase)
            let claimed = handle.flatMap(DirectoryProfile.validHandle)
            if claimed != sender.handle { sender.handle = nil }
            if let claimed, claimed != sender.handle { confirmHandle(claimed, of: sender) }
            // Their other handles: the ones already confirmed stay while they're still claimed, new ones are checked.
            let extras = claimed == nil ? [] : DirectoryProfile.claimedExtras(handles, main: claimed)
            let kept = (sender.moreHandles ?? []).filter { extras.contains($0) }
            sender.moreHandles = kept.isEmpty ? nil : kept
            sender.claimedHandles = extras.isEmpty ? nil : extras
            for extra in extras where !kept.contains(extra) { confirmHandle(extra, of: sender, extra: true) }
            // A picture bigger than any this app makes is not kept, so one contact can't fill the vault.
            sender.avatar = avatar.flatMap { $0.count <= Self.maxAvatarBytes ? $0 : nil }
            sender.banner = banner.flatMap { $0.count <= Self.maxBannerBytes ? $0 : nil }
            sender.color = color.map { $0.wrapped(Signature.colors.count) }
            upsert(sender)
            refreshDirectTitle(fp)
        case let .message(wire):
            // A message for a group or channel only comes in that group's own mailbox (see `receiveGroupMail`), never one by one.
            guard wire.conversation == nil else { break }
            deliver(wire, from: sender)
        case let .gift(id, item, serial, token, note):
            receiveGift(id: id, item: item, serial: serial, token: token, note: note, from: sender,
                        sentAt: handlingSentAt ?? RelayClock.now)
        case let .giftOpened(id):
            giftWasOpened(id, by: sender)
        case let .receipt(ids, read, head):
            if let head { crossCheckHead(head, from: fp, persona: persona) }
            // With read receipts off you don't see other people's either.
            let seen = read == true && data.security.readReceipts
            withAnimation(.smooth) { noteDeliveries(of: ids, by: fp, read: seen) }
        case let .story(id, style, date, lasts, loops):
            // Already taken back: a late or repeated copy mustn't bring it back. And only a friend's: someone you only
            // share a group with doesn't get to show you stories, whatever their app sends.
            guard removedStories["\(fp)|\(id)"] == nil, !sender.hidden, !sender.awaitingAcceptance else { break }
            let cleanedStyle = Self.cleanedStoryStyle(style)
            let lifetime = lasts.map { min(max($0, 3600), StoryLifetime.twoDays.rawValue) }
            // The same story can reach two of your personas (one friend in both): each keeps its own copy, so
            // only the copy for this persona counts as "sent before". The id is never taken from someone else.
            guard !data.stories.contains(where: { $0.id == id && $0.author != fp }) else { break }
            if let i = data.stories.firstIndex(where: { $0.id == id && $0.author == fp && $0.persona == persona }) {
                // A new version of one they sent before. New media that would push this device over is ignored, so
                // the media already stored is never deleted.
                let oldBytes = Self.mediaBytes(data.stories[i])
                let newBytes = Self.mediaBytes(cleanedStyle)
                // Recount first: a story update after something was deleted must not be refused for a total that
                // no longer reflects what is stored.
                if newBytes > 0, !fitsReceivedMedia(newBytes - oldBytes) { break }
                var style = cleanedStyle
                // A new caption on a clip they already sent comes without the clip.
                if case let .video(bytes, caption) = style, bytes.isEmpty, case let .video(have, _) = data.stories[i].style, !have.isEmpty {
                    style = .video(have, caption: caption)
                }
                if case let .image(bytes, caption) = style, bytes.isEmpty, case let .image(have, _) = data.stories[i].style, !have.isEmpty {
                    style = .image(have, caption: caption)
                }
                var newRef: MediaFileRef?
                if newBytes > 0 {
                    switch style {
                    case let .image(data, caption):
                        if let ref = storeReceivedMedia(data) { style = .image(Data(), caption: caption); newRef = ref }
                    case let .video(data, caption):
                        if let ref = storeReceivedMedia(data) { style = .video(Data(), caption: caption); newRef = ref }
                    case .text:
                        break
                    }
                }
                let oldRef = data.stories[i].mediaFile
                data.stories[i].style = style
                if newBytes > 0 {
                    deleteStoredMedia(oldRef)
                    data.stories[i].mediaFile = newRef
                }
                data.stories[i].lifetime = lifetime
                data.stories[i].loops = loops == true ? true : nil
                receivedMediaBytes += Self.mediaBytes(data.stories[i]) - oldBytes
                if newBytes > 0 {
                    data.stories[i].mediaDropped = nil
                    data.stories[i].mediaGone = nil
                }
                if !data.stories[i].isLive {
                    receivedMediaBytes -= Self.mediaBytes(data.stories[i])
                    data.stories.remove(at: i)
                    break
                }
                acknowledgeStory(id, author: fp, persona: persona)
                // Sent again because pieces went missing: what's here now may complete it. The story arriving again
                // is not progress (only a piece is), or a sender that keeps repeating it would keep this from
                // ever asking for the clip.
                if data.stories[i].isReady || data.stories[i].mediaDropped == true {
                    clipActivity[ClipKey(id, persona)] = nil
                } else if clipActivity[ClipKey(id, persona)] == nil {
                    clipActivity[ClipKey(id, persona)] = Date()
                }
                assembleClip(id, persona: persona)
                break
            }
            let styleBytes = Self.mediaBytes(cleanedStyle)
            var style = cleanedStyle
            var dropped = false
            if styleBytes > 0, !fitsReceivedMedia(styleBytes) {
                style = Self.withoutMedia(style)
                dropped = true
            }
            var storyMedia: MediaFileRef?
            if !dropped, styleBytes > 0 {
                switch style {
                case let .image(data, caption):
                    if let ref = storeReceivedMedia(data) { style = .image(Data(), caption: caption); storyMedia = ref }
                case let .video(data, caption):
                    if let ref = storeReceivedMedia(data) { style = .video(Data(), caption: caption); storyMedia = ref }
                case .text:
                    break
                }
            }
            var story = Story(id: id, author: fp, style: style, date: dated(date))
            story.mediaFile = storyMedia
            story.mediaDropped = dropped ? true : nil
            if !story.isReady {
                if dropped || !fitsReceivedMedia(0) {
                    story.mediaDropped = true
                    clipActivity[ClipKey(id, persona)] = nil
                } else {
                    clipActivity[ClipKey(id, persona)] = Date()
                }
            }
            story.persona = persona
            story.lifetime = lifetime
            story.loops = loops == true ? true : nil
            if story.isLive {
                // A contact may send as many distinct story ids as they like. Past a hundred live ones for this author
                // and persona, the oldest go, so a flood can't fill the vault or make every scan grow without end.
                let theirs = data.stories.filter { $0.author == fp && $0.persona == persona }
                if theirs.count >= Self.maxStoriesPerAuthor {
                    let keep = Set(theirs.sorted { $0.date > $1.date }.prefix(Self.maxStoriesPerAuthor - 1).map(\.id))
                    data.stories.removeAll { $0.author == fp && $0.persona == persona && !keep.contains($0.id) }
                }
                receivedMediaBytes += Self.mediaBytes(story)
                withAnimation(.snappy) { data.stories.append(story) }
            }
            assembleClip(id, persona: persona)
            acknowledgeStory(id, author: fp, persona: persona)
        case let .storyPart(id, index, of, bytes):
            let key = ClipKey(id, persona)
            guard removedStories["\(fp)|\(id)"] == nil else { break }
            // A piece sent again after the clip came together, or for a story whose media was not saved: nothing to do,
            // unless the user has just asked for that item again.
            if !mediaRequested.contains(id), data.stories.contains(where: { $0.id == id && $0.author == fp && $0.persona == persona
                && ($0.isReady || $0.mediaDropped == true) }) { break }
            if let at = mediaMessage(id, persona: .some(persona), author: fp), data.conversations[at.convo].persona == persona,
               (data.conversations[at.convo].messages[at.message].mediaDropped == true
                || !Self.isPending(data.conversations[at.convo].messages[at.message])), !mediaRequested.contains(id) { break }
            guard (1...StoryClipPieces.maxPieces).contains(of), (0..<of).contains(index), bytes.count <= StoryClipPieces.framedSize,
                  data.clipParts[key.stored] != nil
                    // Half the places are kept for contacts, so strangers writing in can't use them all up.
                    || (data.clipParts.count < (sender.hidden ? 16 : 32)
                        && data.clipParts.values.filter { $0.author == fp }.count < Self.maxClipsPerSender)
            else { break }
            var pending = data.clipParts[key.stored] ?? ClipParts(id: id, author: fp, persona: persona, of: of)
            // Pieces under this id were started by someone else: the one whose message or story it really is takes the
            // place over, so another member can't block their media by sending pieces under its id first.
            if pending.author != fp || pending.persona != persona {
                let owns = mediaMessage(id, persona: .some(persona), author: fp).map {
                    data.conversations[$0.convo].messages[$0.message].sender == fp
                } ?? data.stories.contains { $0.id == id && $0.author == fp && $0.persona == persona }
                guard owns else { break }
                pending = ClipParts(id: id, author: fp, persona: persona, of: of)
            }
            // Cut differently from the pieces already here (their app or mine updated part-way): start over with these.
            if pending.of != of { pending = ClipParts(id: id, author: fp, persona: persona, of: of) }
            pending.parts[index] = bytes
            // A clip arrives a piece at a time; keep the pieces to the size the finished clip is allowed, so a sender
            // can't park megabytes of parts here waiting to be joined.
            guard Self.storyClipFits(pending.parts) else { break }
            data.clipParts[key.stored] = pending
            clipActivity[key] = Date()
            assembleClip(id, persona: persona)
        case let .clipBlob(id, a):
            guard a.isValid, [.video, .photo, .voice].contains(a.kind), a.size <= 8_000_000 else { break }
            receiveClipBlob(id, a, from: sender, persona: persona)
        case let .storyReceived(id):
            // One of my contacts has the story: it's no longer sent to them again.
            guard let i = data.stories.firstIndex(where: { $0.id == id && $0.author == "me" && $0.persona == persona }),
                  var delivery = data.stories[i].delivery, !delivery.confirmed.contains(fp) else { break }
            delivery.confirmed.append(fp)
            data.stories[i].delivery = delivery
        case let .storyWant(id, parts):
            // A video, photo or voice note you sent them in a chat they're in: again.
            if let at = mediaMessage(id, persona: .some(persona)), data.conversations[at.convo].messages[at.message].isMine,
               data.conversations[at.convo].persona == persona, data.conversations[at.convo].members.contains(fp),
               let sent = sentMedia(data.conversations[at.convo].messages[at.message]),
               !sender.isSelf, !data.blocked.contains(fp) {
                let key = "\(fp)|\(id)"
                if let last = clipResent[key], Date().timeIntervalSince(last) < clipQuiet { break }
                clipResent[key] = Date()
                deliverClip(sent.bytes, id: id, to: sender, known: nil, only: parts, kind: sent.kind)
                break
            }
            // Only for a story of yours that's still up, on this persona, and that they're meant to see.
            guard let story = data.stories.first(where: { $0.id == id && $0.author == "me" && $0.persona == persona }),
                  story.isLive, story.shownTo.includes(fp), removedStories["me|\(id)"] == nil,
                  !sender.isSelf, !data.blocked.contains(fp) else { break }
            let key = "\(fp)|\(id)"
            if let last = clipResent[key], Date().timeIntervalSince(last) < clipQuiet { break }
            clipResent[key] = Date()
            resendStory(story, to: sender, pieces: parts)
        case let .storyViewed(id):
            if let i = data.stories.firstIndex(where: { $0.id == id && $0.author == "me" && $0.persona == persona }),
               data.stories[i].shownTo.includes(fp), data.stories[i].viewers?[fp] == nil {
                data.stories[i].viewers = (data.stories[i].viewers ?? [:]).merging([fp: min(deposited ?? Date(), Date())]) { old, _ in old }
            }
            // Recorded or not (the story is gone, or they were taken out of the audience), answer so the viewer can
            // stop trying. Never to someone who isn't a contact: stories don't go to them, and an answer would tell a
            // stranger this phone is running.
            guard !sender.hidden, !data.blocked.contains(fp) else { break }
            enqueue(.storyViewedAck(id: id), to: sender)
        case let .storyViewedAck(id):
            // The author's app has dealt with our view: no more trying.
            guard let i = data.stories.firstIndex(where: { $0.id == id && $0.author == fp && $0.persona == persona }),
                  var report = data.stories[i].viewReport else { break }
            report.confirmed = true
            data.stories[i].viewReport = report
        case let .storyRemoved(id):
            if data.clipParts[ClipKey(id, persona).stored]?.author == fp { data.clipParts[ClipKey(id, persona).stored] = nil }
            noteRemoved("\(fp)|\(id)")
            if let story = data.stories.first(where: { $0.id == id && $0.author == fp && $0.persona == persona }) {
                deleteStoredMedia(in: story)
            }
            withAnimation { data.stories.removeAll { $0.id == id && $0.author == fp && $0.persona == persona } }
        case .storiesWanted:
            // A friend's account was recovered and has no stories: theirs are sent again, by the audience each one has
            // (so only what they could already see). Asked at most once in ten minutes, since a story can be a big video.
            let key = "\(fp)|\(persona?.uuidString ?? "main")"
            guard !sender.isSelf, !sender.hidden, !sender.awaitingAcceptance, !data.blocked.contains(fp),
                  Date().timeIntervalSince(storiesWantedAt[key] ?? .distantPast) > 600 else { break }
            storiesWantedAt[key] = Date()
            shareStories(with: sender)
        case .storiesCleared:
            // Only theirs: whoever sends this can take back their own stories and nobody else's.
            for story in data.stories where story.author == fp && story.persona == persona {
                noteRemoved("\(fp)|\(story.id)")
                deleteStoredMedia(in: story)
            }
            data.clipParts = data.clipParts.filter { !($0.value.author == fp && $0.value.persona == persona) }
            withAnimation { data.stories.removeAll { $0.author == fp && $0.persona == persona } }
        case let .unsend(ids):
            applyUnsend(Array(ids.prefix(Self.maxIDsPerSignal)), from: sender)
        case let .reaction(message, emoji):
            applyReaction(emoji, to: message, from: sender)
        case let .pin(message, on, stamp):
            // Over a chat's own session this is about the direct chat with whoever sent it, and no other. A group's pins
            // are read in its mailbox (`receiveGroupMail`), where who may pin is known.
            receiveDirectPin(message, on: on, stamp: stamp, from: sender)
        case let .pollVote(message, choices, card, stamp):
            receiveDirectVote(message, choices: choices, card: card, stamp: stamp, from: sender)
        case let .typing(shared):
            // A typing signal waits on the relay as long as a message would, so one that reached it a while ago says
            // nothing now.
            guard data.security.typingIndicators, Self.isFreshSignal(deposited: deposited),
                  let i = conversationIndex(shared, from: sender) else { break }
            typing[data.conversations[i].id, default: [:]][fp] = Date()
        case let .wantsPresence(wants):
            guard !sender.isSelf, let i = contactIndex(fp, persona) else { break }
            data.contacts[i].wantsMyPresence = wants
            // Someone who just asked is answered within moments.
            if wants { presenceDue[presenceKey(fp, persona)] = Date().addingTimeInterval(jitter(0.5...3)) }
        case let .presence(here):
            guard data.security.onlineStatus, !sender.isSelf, !sender.hidden, !data.blocked.contains(fp) else { break }
            let key = presenceKey(fp, persona)
            let cutoff = Date().addingTimeInterval(-Self.presenceLife)
            let wasHere = (online[key] ?? .distantPast) > cutoff
            let at = min(deposited ?? Date(), Date())
            if here, at > cutoff {
                online[key] = at
                // They've just arrived: let them see you're here too.
                if !wasHere, sender.wantsMyPresence == true { presenceDue[key] = Date().addingTimeInterval(jitter(0.5...3)) }
            } else if !here {
                online[key] = nil
            }
        case let .disappearing(shared, seconds, stamp):
            // Only in a direct chat: a group's timer is part of its settings.
            guard shared == nil else { break }
            // An unknown or out-of-range value is ignored, not applied as "turn the timer off", and leaves no stamp behind.
            let valid: TimeInterval?
            if let seconds {
                guard let timer = Disappear(rawValue: seconds) else { break }
                valid = timer.rawValue
            } else {
                valid = nil
            }
            guard let i = conversationIndex(shared, from: sender, create: true) else { break }
            // A stamp can't be more than a day ahead of this phone's clock, so a made-up one can't pin the timer for good.
            let stamp = stamp.map { min($0, Self.latestTimerStamp()) }
            // An older change arriving late, or one that crossed with a later one of yours, is ignored.
            guard timerChangeWins(stamp, by: fp, at: i) else { break }
            if let stamp {
                data.conversations[i].timerStamp = stamp
                data.conversations[i].timerBy = fp
            }
            guard data.conversations[i].disappearAfter != valid else { break }
            applyTimer(valid, at: i)
        case .burn:
            forget(sender)
        case let .chatDeleted(shared):
            // Only a direct chat is deleted this way. A group's owner deletes it in the group's own mailbox.
            guard shared == nil, let i = conversationIndex(nil, from: sender) else { break }
            clearForThem(data.conversations[i].id)
        case let .mailbox(sendID):
            // That device of theirs reads us on a new mailbox now (`tendMailboxes` on their side). Only the device the session
            // is with can say so, so it isn't a new device and nothing is held.
            guard sendID.count == 32, let i = contactIndex(fp, persona), let d = deviceIndex(i, device),
                  data.contacts[i].devices[d].session != nil else { break }
            data.contacts[i].devices[d].sendID = sendID
            save()
        case let .accepted(sendID):
            // They accepted our request: switch to the private mailbox they opened for us.
            guard sender.awaitingAcceptance, sendID.count == 32 else { break }
            sender.sendID = sendID
            sender.awaitingAcceptance = false
            upsert(sender)
            let convo = startConversation(kind: .direct, title: sender.displayName, members: [fp], persona: .some(persona))
            noteConnected(convo.id)
            if !sender.hidden { shareStories(with: sender) }
        }
    }

    /// Most people kept for one channel who said hello on its code and haven't got in yet.
    @ObservationIgnored var maxCodeStrangers = AppModel.defaultMaxCodeStrangers
    static let defaultMaxCodeStrangers = 1_000
    /// How long someone who said hello on a channel's code and never got in is kept: as long as their invite lasts.
    static let codeStrangerLife: TimeInterval = inviteLife

    /// Makes room for one more person saying hello on a channel's code. Whoever said hello longer ago than an invite
    /// lasts and never got in is let go; past the limit, the one who said hello first and hasn't got in (and isn't
    /// waiting their turn) makes way, so a flood of throwaway accounts that never answer can't keep newcomers out.
    /// False only if everyone held is waiting their turn.
    private func roomForCodeHello(_ channel: UUID, persona: UUID?) -> Bool {
        let now = Date()
        func shared(_ c: Contact) -> SharedGroup? { c.viaCode.flatMap { index(of: $0) }.flatMap { data.conversations[$0].shared } }
        func admitted(_ c: Contact) -> Bool { shared(c)?.knownAs[c.fingerprint] != nil }
        func queued(_ c: Contact) -> Bool { shared(c)?.joinWaiting?.contains(c.fingerprint) == true }
        func invitedLately(_ c: Contact) -> Bool {
            shared(c)?.invited[c.fingerprint].map { now.timeIntervalSince($0) < Self.inviteLife } == true
        }
        func inAGroup(_ c: Contact) -> Bool {
            data.conversations.contains { $0.persona == c.persona && ($0.members.contains(c.fingerprint) || $0.owner == c.fingerprint) }
        }
        // Anyone this account depends on, whatever channel code they first came through: the one a channel is followed
        // through, someone known in any channel, someone invited to (or asked to staff) a channel other than the one whose
        // code they said hello on, or someone asked to be a friend. An unanswered invite to that same channel doesn't count:
        // that's the stranger the limit is for.
        let convos = data.conversations
        let inviters = Set(convos.compactMap { $0.shared?.ownerAccount })
        let known = Set(convos.flatMap { $0.shared?.knownAs.keys.map { $0 } ?? [] })
        func neededElsewhere(_ c: Contact) -> Bool {
            inviters.contains(c.fingerprint) || known.contains(c.fingerprint)
                || convos.contains { $0.id != c.viaCode && ($0.shared?.invited[c.fingerprint] != nil || $0.shared?.staffInvited?[c.fingerprint] != nil) }
        }
        func stranger(_ c: Contact) -> Bool {
            c.viaCode != nil && c.hidden && !c.isSelf && !c.awaitingAcceptance && !admitted(c) && !inAGroup(c) && !neededElsewhere(c)
        }
        // Worked out first and taken out after: the checks read the vault's data, which can't be read while it's changed.
        let contacts = data.contacts
        var gone = Set(contacts.indices.filter { i in
            let c = contacts[i]
            return stranger(c) && now.timeIntervalSince(c.addedAt) > Self.codeStrangerLife && !queued(c) && !invitedLately(c)
        })
        var held = contacts.indices.filter { !gone.contains($0) && contacts[$0].viaCode == channel && contacts[$0].persona == persona && stranger(contacts[$0]) }
        while held.count >= maxCodeStrangers {
            guard let oldest = held.filter({ !queued(contacts[$0]) }).min(by: { contacts[$0].addedAt < contacts[$1].addedAt }) else { break }
            gone.insert(oldest)
            held.removeAll { $0 == oldest }
        }
        if !gone.isEmpty {
            data.contacts = contacts.indices.filter { !gone.contains($0) }.map { contacts[$0] }
            save()
        }
        return held.count < maxCodeStrangers
    }

    /// A friend invite's link is leaving the app (copied or shared): from now on, whoever uses it is a message request.
    func noteSentOut(_ target: String) {
        guard let code = Invite(code: target), code.kind == .contact,
              let i = data.invites.firstIndex(where: { !$0.isPublic && $0.channel == nil && Mailbox.sendID(for: $0.receiveKey) == code.sendID }),
              data.invites[i].sentOut != true else { return }
        data.invites[i].sentOut = true
        save()
    }

    private func acceptHello(_ card: PeerCard, _ request: SessionInit, fingerprint fp: String, device: Data,
                             via invite: OpenInvite, pq: PQPin, sentAt: Date? = nil) {
        let persona = invite.persona
        let known = contact(fp, in: persona)
        // Both added each other at about the same time (each scanned the other's code): this hello crossed the one this
        // device sent them. Taking both would leave each side on the keys it answered and reading the mailbox from its
        // own invite, so neither could read or even fetch what the other writes. One side's ask wins on both ends, as
        // with other crossed hellos: the winner keeps its ask, its mailbox and the mailbox it writes to, and leaves this
        // hello unanswered; the other side takes the winner's hello as if it had been added the ordinary way.
        if invite.channel == nil, let known, !known.hidden, let i = contactIndex(fp, persona),
           let d = data.contacts[i].devices.firstIndex(where: { $0.id == device || $0.id.isEmpty }) {
            let link = data.contacts[i].devices[d]
            let crossed = link.handshake != nil || sentAt.map { hello($0, crossedOurs: link) } == true
            // Our side gives way: our hello carried our post-quantum card, but they may read this answer before that hello
            // (another mailbox), so the answer carries the card again.
            if crossed { data.contacts[i].pqCardSent = nil }
            if crossed, let me = me(persona), myHandshakeWins(me: me.fingerprint, persona: persona, them: fp, theirDevice: device) {
                data.contacts[i].pq = pq
                data.contacts[i].name = ProfileText.name(card.name)
                data.contacts[i].avatar = card.avatar.flatMap { $0.count <= Self.maxAvatarBytes ? $0 : nil }
                data.contacts[i].color = card.color
                data.invites.removeAll { $0.receiveKey == invite.receiveKey }
                save()
                return
            }
        }
        var peer = contact(fp, in: persona) ?? Contact(fingerprint: fp, signingKey: card.signingKey,
                                                     agreementKey: card.agreementKey, sendID: card.sendID, device: device)
        peer.persona = persona
        peer.pq = pq
        peer.relay = invite.relay
        peer.name = ProfileText.name(card.name)
        peer.avatar = card.avatar.flatMap { $0.count <= Self.maxAvatarBytes ? $0 : nil }
        peer.color = card.color

        func answer() {
            // A hello that names no device could take over another device's place unannounced.
            guard let i = contactIndex(fp, persona), !device.isEmpty || data.contacts[i].devices.isEmpty else { return }
            let d = upsertDevice(i, id: device, sendID: card.sendID)
            acceptSession(request, contact: i, device: d, context: .hello)
        }

        if let channelID = invite.channel {
            // A friend, or someone already following another of these channels, from an app that leaves things as they are:
            // the hello names the mailbox this device already writes to them at. Nothing about them changes (no new
            // session, nothing replaced); the caller lets them into the channel.
            if let known, known.devices.contains(where: { $0.sendID == card.sendID }) {
                _ = channelID
                return
            }
            if known == nil {
                // A stranger on the code: no picture kept (staff never show one), and only while there's room.
                guard roomForCodeHello(channelID, persona: persona) else { return }
                peer.viaCode = channelID
                peer.avatar = nil
            }
            peer.hidden = known?.hidden ?? true
            upsert(peer)
            answer()
            // The channel invites them into its mailbox once what their app reads is known (`noteReads`, right after this).
            save()
        } else {
            // A link that left the app may have been read on its way (a preview, a server, a forwarded message), so
            // whoever used it can write but isn't a contact until this account says so. A contact already stays one.
            // An invite saved by a build from before doesn't say whether its link was sent, so it counts as sent.
            let asRequest = invite.sentOut != false && (known?.hidden ?? true)
            peer.hidden = asRequest
            Self.takeBack(&peer)
            peer.receiveKey = invite.receiveKey
            upsert(peer)
            data.invites.removeAll { $0.receiveKey == invite.receiveKey }
            answer()
            let hadChat = directConversation(with: fp, persona: persona) != nil
            let convo = startConversation(kind: .direct, title: peer.displayName, members: [fp], persona: .some(persona))
            if asRequest {
                if !hadChat, let c = index(of: convo.id) { data.conversations[c].isRequest = true }
            } else {
                shareStories(with: peer)
            }
        }
    }

    /// How many people a channel's code lets in on its own in an hour. The rest wait (kept, and let in as the hour allows),
    /// so someone with the code can't make staff send an invite and rekey for a crowd of throwaway accounts at once.
    @ObservationIgnored var channelAdmitsPerHour = AppModel.defaultChannelAdmitsPerHour
    static let defaultChannelAdmitsPerHour = 60

    /// Invites people who followed through a channel's code, up to the hourly limit; the rest wait. Only people who are new
    /// count: someone already in the roster, or invited within the hour, or already waiting is skipped (one identity saying
    /// hello again and again uses no more of the limit and sends nothing more). People this account knows otherwise (a
    /// friend) go first. Strangers are let in by lot, and when the waiting list is full a newcomer takes a place drawn at
    /// random: whoever keeps the list topped up with throwaway accounts can't hold everyone else out for good, as keeping the
    /// earliest would let them. Called with no one new, it lets in whoever is waiting as the hour allows.
    func admitFromCode(_ fingerprints: [String], at i: Int) {
        guard let shared = data.conversations[i].shared else { return }
        let id = data.conversations[i].id
        let now = Date()
        let known = Set(shared.roster?.live.map { Identity.fingerprint(of: $0.signingKey) } ?? [])
        let live = Set(shared.knownAs.filter { known.contains($0.value) }.keys)
        func settled(_ fp: String) -> Bool {
            live.contains(fp) || shared.invited[fp].map { now.timeIntervalSince($0) < 3600 } == true
        }
        let persona = data.conversations[i].persona
        var seen = Set<String>()
        var queue = (shared.joinWaiting ?? []).filter { !settled($0) && seen.insert($0).inserted }
        for fp in fingerprints where !settled(fp) && seen.insert(fp).inserted { queue.append(fp) }
        let friends = Set(data.contacts.filter { $0.persona == persona && !$0.hidden }.map(\.fingerprint))
        queue = queue.filter { friends.contains($0) } + queue.filter { !friends.contains($0) }.shuffled()
        let recent = (channelAdmits[id] ?? []).filter { now.timeIntervalSince($0) < 3600 }
        let room = max(0, channelAdmitsPerHour - recent.count)
        let go = Array(queue.prefix(room))
        var rest = Array(queue.dropFirst(room))
        channelAdmits[id] = recent + go.map { _ in now }
        if !go.isEmpty {
            // Whoever the invite refused for good (an app too old) is dropped; whoever it simply had no room for waits.
            let refused = Set(invite(go, at: i))
            let invited = data.conversations[i].shared?.invited ?? [:]
            let unplaced = go.filter { !refused.contains($0) && invited[$0] == nil && contact($0, in: persona) != nil }
            rest = unplaced + rest
        }
        data.conversations[i].shared?.joinWaiting = rest.isEmpty ? nil : Array(rest.prefix(GroupRoster.Body.maxEntries))
    }

    /// The conversation a signal from `sender` belongs to: a shared group/channel id, or their direct chat.
    private func conversationIndex(_ shared: UUID?, from sender: Contact, create: Bool = false) -> Int? {
        if let shared {
            // Never one kept in the older format: nothing is read for it any more.
            guard let found = groupIndex(shared, persona: sender.persona), !data.conversations[found].isOldFormat,
                  data.conversations[found].members.contains(sender.fingerprint) else { return nil }
            return found
        }
        let existing = directConversation(with: sender.fingerprint, persona: sender.persona).flatMap { index(of: $0.id) }
        // Someone not in your contacts writes only into a chat already there (a message request, or one you started):
        // knowing someone from a group or a channel's code doesn't let them open one.
        if sender.hidden { return existing }
        if let found = existing { return found }
        guard create else { return nil }
        _ = startConversation(kind: .direct, title: sender.displayName, members: [sender.fingerprint], persona: .some(sender.persona))
        return directConversation(with: sender.fingerprint, persona: sender.persona).flatMap { index(of: $0.id) }
    }

    /// When the envelope being read reached the relay, by this device's clock.
    @ObservationIgnored var deposited: Date?

    /// When something was sent, by this device's clock. The sender's stamp is by the relay's clock as it saw it,
    /// and nothing can have been sent after the relay took it in, so a sender's wrong clock can't move it later.
    private func dated(_ sent: Date) -> Date {
        min(RelayClock.local(sent), deposited ?? Date(), Date())
    }

    /// `history`: an earlier post of a group or channel handed to this newcomer (`takeGroupHistory`): put in its place by date,
    /// with no notification and not counted as unread.
    func deliver(_ wire: WireMessage, from sender: Contact, history: Bool = false) {
        guard let i = conversationIndex(wire.conversation, from: sender, create: !history) else { return }
        if wire.conversation != nil, !data.conversations[i].canPost(sender.fingerprint) { return }
        guard !data.conversations[i].messages.contains(where: { $0.id == wire.id }), !deletedTheirs.contains(wire.id) else {
            // Sent again because the relay may have lost it: say again that it's here, so their tick catches up. Only
            // so often (`Lanes.duplicateReceiptGap`), so sending the same message over and over can't be used to find
            // out when this device is running.
            if wire.conversation == nil, data.conversations[i].isRequest != true { queueReceipt(wire.id, to: sender, duplicate: true) }
            return
        }
        let date = dated(wire.date)
        // A timed message's time on this device starts when it is seen here (`startTimers`), not when it was sent: one that
        // waited on the relay longer than its timer is still shown, for as long as the timer says. An earlier post handed
        // to a newcomer keeps the time it was posted with.
        let life = wire.expiresIn.map { min($0, Disappear.longest) }
        let expires = history ? life.map { date.addingTimeInterval($0) } : nil
        if let expires, expires <= Date() { return }
        let mine = myFingerprint(in: data.conversations[i])
        // A quoted story found here: its picture is drawn from this device's copy once the message is in (below).
        var quotedStory: Story?
        let reply = wire.reply.map { quoted in
            // Attribute a quote only from what this device already holds: a message in this chat, or a story here.
            // Never trust the author the sender claims, and never show an author for something not found locally.
            // When it is found, the words and picture come from this device's copy too, so nobody can put words under
            // someone's name that they never wrote.
            if let local = data.conversations[i].messages.first(where: { $0.id == quoted.id }) {
                return ReplyRef(id: quoted.id, author: local.sender == mine ? "me" : local.sender,
                                snippet: Self.snippet(of: local), picture: Self.quotePicture(imageData(for: local)))
            }
            if let story = data.stories.first(where: { $0.id == quoted.id }) {
                quotedStory = story
                return ReplyRef(id: quoted.id, author: story.author == mine ? "me" : story.author,
                                snippet: Self.snippet(of: story), picture: nil)
            }
            return ReplyRef(id: quoted.id, author: "", snippet: String(quoted.snippet.prefix(120)),
                            picture: quoted.picture.flatMap { $0.count <= ReplyRef.maxPicture && PlatformImage.checked($0) != nil ? $0 : nil })
        }
        let preview = wire.preview.flatMap { p in
            // Only plain http(s) links, and only for the link the message itself starts with: a card can't point
            // somewhere other than what its words show.
            !LinkPreviews.isWebLink(p.url) || LinkPreviews.firstLink(in: wire.text)?.absoluteString != p.url ? nil
                : LinkPreview(url: p.url, title: p.title.flatMap { Self.previewLine($0, max: 200) },
                              site: p.site.flatMap { Self.previewLine($0, max: 80) },
                              image: p.image.flatMap { $0.count <= 400_000 && PlatformImage.checked($0) != nil ? $0 : nil })
        }
        // A picture too big to decode is left off; the words stay.
        let picture = wire.image.flatMap { ImageLimits.isReasonable($0) || $0.isEmpty ? $0 : nil }
        var message = Message(id: wire.id, sender: sender.fingerprint, text: String(wire.text.prefix(20_000)),
                              image: picture, voice: wire.voice?.checked, date: date, status: .delivered, expiresAt: expires,
                              reply: reply, preview: preview)
        if !history { message.expiresAfter = life }
        // A note card is just a title: opening it reads the note from their profile.
        message.note = wire.note.flatMap(NoteCard.cleaned)
        message.noForward = wire.noForward == true ? true : nil
        message.forwarded = wire.forwarded == true ? true : nil
        // A poll that keeps to the limits is shown as one, and its words become exactly what the card says, so search,
        // previews and Copy can't show anything else. One that doesn't is dropped, and the message stays as its text.
        if let poll = receivedPoll(wire, in: data.conversations[i]) {
            message.poll = poll
            message.text = poll.card.fallbackText
            message.preview = nil
        }
        // A mention counts only in a group, and only as far as it fits the words; yours is stored as "me".
        if data.conversations[i].kind == .group, message.poll == nil {
            message.mentions = Mention.cleaned(wire.mentions, in: message.text).map {
                Mention(fingerprint: $0.fingerprint == mine ? "me" : $0.fingerprint, start: $0.start, length: $0.length)
            }
        }
        // A file on the relay: kept only if well-formed and not already gone. The words that stood in for it are dropped.
        if let a = wire.attachment, a.isValid, a.expires > RelayClock.now {
            var a = a
            // As long as the relay keeps it (`chatFileLife` one to one, a week in groups), and a day more for clocks.
            let life = data.conversations[i].kind == .direct ? Self.chatFileLife : 7 * 86_400
            a.expires = min(a.expires, RelayClock.now.addingTimeInterval(life + 86_400))
            message.attachment = a
            message.text = ""
        }
        let roomForNewMedia = fitsReceivedMedia(0)
        let clipKey = ClipKey(wire.id, data.conversations[i].persona)
        if let clip = wire.clip {
            // A video: its clip comes in pieces after this (some may be here already).
            message.clipSeconds = min(max(clip.seconds, 0), ChatVideo.maxSeconds)
            if roomForNewMedia {
                message.video = Data()
                clipActivity[clipKey] = Date()
            } else {
                message.mediaDropped = true
                message.image = nil
            }
        } else if message.attachment == nil, let follows = wire.mediaFollows {
            // A photo or voice note that follows on its own: until then the message holds a tiny preview, or the voice
            // note's length and waveform.
            if roomForNewMedia {
                switch follows {
                case .photo where wire.voice == nil:
                    message.awaiting = .photo
                    if let preview = message.image, preview.count > ReplyRef.maxPicture { message.image = nil }
                case .voice where wire.voice != nil && wire.image == nil:
                    message.awaiting = .voice
                    message.voice?.audio = Data()
                default:
                    break
                }
                if message.awaiting != nil { clipActivity[clipKey] = Date() }
            } else {
                message.mediaDropped = true
                message.image = nil
                message.voice?.audio = Data()
            }
        }
        // The photo and voice note go into the sealed pool below, where they take their padded size on disk.
        var incomingMedia = Self.mediaBytes(message)
        if message.awaiting == nil, let image = message.image, !image.isEmpty {
            incomingMedia += MediaPool.sealedSize(ofPlain: image.count) - image.count
        }
        if let audio = message.voice?.audio, !audio.isEmpty {
            incomingMedia += MediaPool.sealedSize(ofPlain: audio.count) - audio.count
        }
        var counted = false
        if incomingMedia > 0 {
            if fitsReceivedMedia(incomingMedia) {
                receivedMediaBytes += incomingMedia
                counted = true
            } else {
                // Too much here already: keep the words, time and reactions, and let the UI offer to fetch the main
                // media anyway. Small quote and link-preview pictures are simply left off.
                let hadPrimary = message.image != nil || message.video != nil || message.voice != nil
                message.image = nil
                message.video = nil
                message.voice?.audio = Data()
                message.reply?.picture = nil
                message.preview?.image = nil
                message.awaiting = nil
                if hadPrimary { message.mediaDropped = true }
                message.mediaGone = nil
                clipActivity[clipKey] = nil
            }
        }
        // Received media lives in the sealed pool; the vault keeps only the reference. If sealing fails, the inline
        // bytes stay in the encrypted vault rather than anything going to disk in the clear.
        if message.awaiting == nil, let image = message.image, !image.isEmpty, let ref = storeReceivedMedia(image) {
            message.image = nil
            message.imageFile = ref
        }
        if let voice = message.voice, !voice.audio.isEmpty, let ref = storeReceivedMedia(voice.audio) {
            message.voice?.audio = Data()
            message.voice?.audioFile = ref
        }
        // What was counted above assumed both went into the pool; one that stayed inline counts its own length.
        if counted { receivedMediaBytes += Self.mediaBytes(message) - incomingMedia }
        if history {
            let at = data.conversations[i].messages.firstIndex { $0.date > message.date } ?? data.conversations[i].messages.endIndex
            data.conversations[i].messages.insert(message, at: at)
            if Self.isPending(message) { assembleClip(wire.id, persona: data.conversations[i].persona) }
            return
        }
        typing[data.conversations[i].id]?[sender.fingerprint] = nil
        withAnimation(.chatMove) { data.conversations[i].messages.append(message) }
        if Self.isPending(message) { assembleClip(wire.id, persona: data.conversations[i].persona) }
        if let quotedStory { fillStoryQuote(message.id, from: quotedStory) }
        // Someone you blocked, in a group you share: kept (folded away in the chat) but quiet.
        let blockedSender = foldedAsBlocked(message, in: data.conversations[i])
        if !blockedSender {
            if openConversation != data.conversations[i].id || !appActive { data.conversations[i].unread += 1 }
            // In the chat that is open on screen: seen as it lands, so its timer starts now.
            else { startTimers(at: i) }
            if !data.conversations[i].muted { data.conversations[i].archived = false }
            notify(message, at: i)
        }
        // Only a direct chat has ticks (a group's mail is "sent" once it's in the mailbox). Seen straight away when the chat
        // is open in front of you.
        // Not from a message request: a tick for each message would tell a stranger when this phone is online.
        if wire.conversation == nil, data.conversations[i].isRequest != true {
            let seen = openConversation == data.conversations[i].id && appActive && sendsReadReceipts(data.conversations[i])
            queueReceipt(wire.id, to: sender, read: seen)
        }
    }

    /// Shows a contact's @handle only once the directory has it signed by their key, so nobody can pass themselves
    /// off as someone else's handle (or the creator's).
    /// Checks a handle a contact's profile claims. It waits a random while and goes on a connection used for nothing
    /// else, so the relay can't tie the lookup to the profile that just arrived, or to another persona's lookups.
    /// `extra` is one of their other handles (`Contact.moreHandles`), kept only if they still claim it by then.
    private func confirmHandle(_ handle: String, of contact: Contact, extra: Bool = false) {
        let (fp, persona) = (contact.fingerprint, contact.persona)
        let who = "\(persona?.uuidString ?? "")|\(fp)"
        let check = extra ? who + "|" + handle : who
        guard handleChecks.insert(check).inserted else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Double.random(in: 2...20)))
            defer { self?.handleChecks.remove(check) }
            guard let self, let found = await self.lookedUp(handle), found.fingerprint == fp,
                  var current = self.contact(fp, in: persona) else { return }
            if extra {
                var list = current.moreHandles ?? []
                guard current.claimedHandles?.contains(handle) == true, handle != current.handle, !list.contains(handle),
                      list.count < Self.maxHandles - 1 else { return }
                list.append(handle)
                current.moreHandles = list
            } else {
                current.handle = handle
                current.moreHandles = current.moreHandles.flatMap { more in
                    let rest = more.filter { $0 != handle }
                    return rest.isEmpty ? nil : rest
                }
            }
            self.upsert(current)
            self.save()
        }
    }

    /// How long to wait before asking for a handle again when the relay couldn't be reached, try by try.
    nonisolated static let lookupRetryWaits: [Double] = [20, 90]
    #if DEBUG
    /// Tests shorten the waits between tries.
    nonisolated(unsafe) static var lookupRetryScale = 1.0
    #else
    static let lookupRetryScale = 1.0
    #endif

    /// A handle looked up for a check, each try on a connection of its own, used once. A try that couldn't reach the
    /// relay is made again after a while (`lookupRetryWaits`), so one bad moment doesn't leave a handle unshown until
    /// its owner next changes their profile. Nil if nobody has it, it isn't a person's, or the relay stayed out of reach.
    func lookedUp(_ handle: String) async -> DirectoryProfile? {
        for wait in [0] + Self.lookupRetryWaits {
            if wait > 0 { try? await Task.sleep(for: .seconds(wait * Self.lookupRetryScale * Double.random(in: 0.8...1.2))) }
            guard phase == .unlocked else { return nil }
            let lane = "lookup-once|" + UUID().uuidString
            defer { RelayClient.retire(lane: lane) }
            do { return try await findProfile(handle, lane: lane) } catch DirectoryError.unreachable { continue } catch { return nil }
        }
        return nil
    }

    /// Checks again the handles contacts claim that weren't confirmed before the app last closed (or whose check never
    /// reached the relay). A few at a time, each after its own wait and on its own connection, like any other check.
    func recheckClaimedHandles() {
        var left = 10
        for c in data.contacts where !c.isSelf {
            for handle in DirectoryProfile.claimedExtras(c.claimedHandles, main: c.handle) where c.moreHandles?.contains(handle) != true {
                guard left > 0 else { return }
                left -= 1
                confirmHandle(handle, of: c, extra: true)
            }
        }
    }

    /// The other handles a profile found in the directory claims, each looked up (on a connection of its own, used once)
    /// and given back only if the directory has it under the same key. So nobody can list a handle that isn't theirs.
    func confirmedHandles(of profile: DirectoryProfile) async -> [String] {
        var confirmed: [String] = []
        for handle in DirectoryProfile.claimedExtras(profile.moreHandles, main: profile.handle) {
            if let found = await lookedUp(handle), found.signingKey == profile.signingKey { confirmed.append(handle) }
        }
        return confirmed
    }

    /// Read receipts go only in direct chats, only with the setting on, and never in a one-time chat.
    private func sendsReadReceipts(_ convo: Conversation) -> Bool {
        guard data.security.readReceipts, convo.kind == .direct, convo.isRequest != true else { return false }
        return data.personas.first(where: { $0.id == convo.persona })?.oneTimeChat != true
    }

    /// Delivery receipts wait a random while (`Lanes.receiptDelay`, 1 to 5 seconds) and go out together, each on a
    /// connection used for nothing else (`Lanes.once`), so a receipt doesn't follow the fetch that brought the message
    /// closely enough, or on the same circuit as anything else, to show the relay who was writing to whom.
    /// Read receipts are batched the same way.
    func queueReceipt(_ id: UUID, to sender: Contact, read: Bool = false, duplicate: Bool = false) {
        lastIncomingAt = Date()
        if duplicate, !allowDuplicateReceipt(id, from: sender) { return }
        // Delivery receipts always go (the sender would otherwise keep sending again); read receipts only with the setting on.
        if let i = pendingReceipts.firstIndex(where: { $0.fingerprint == sender.fingerprint && $0.persona == sender.persona
                                                       && $0.read == read }) {
            if !pendingReceipts[i].ids.contains(id) { pendingReceipts[i].ids.append(id) }
            return
        }
        let wait = trafficShaping ? Lanes.receiptWait(room: appActive ? nil : backgroundRoom, spread: isolatesLanes) : 0
        pendingReceipts.append(ReceiptBatch(fingerprint: sender.fingerprint, persona: sender.persona, ids: [id], read: read,
                                            due: Date().addingTimeInterval(wait)))
    }

    /// When a receipt for a duplicate went out, by message, and those sent for each contact (fingerprint and persona) in
    /// the last hour. Memory only.
    @ObservationIgnored private var duplicateReceipts: [UUID: Date] = [:]
    @ObservationIgnored private var duplicateReceiptsByContact: [String: [Date]] = [:]

    /// Whether a duplicate of message `id` may be answered with a receipt now: once a day for each message, and no more
    /// than `Lanes.duplicateReceiptsPerHour` an hour for each contact.
    func allowDuplicateReceipt(_ id: UUID, from sender: Contact, now: Date = Date()) -> Bool {
        if let at = duplicateReceipts[id], now.timeIntervalSince(at) < Lanes.duplicateReceiptGap { return false }
        let who = presenceKey(sender.fingerprint, sender.persona)
        let recent = (duplicateReceiptsByContact[who] ?? []).filter { now.timeIntervalSince($0) < 3600 }
        guard recent.count < Lanes.duplicateReceiptsPerHour else { duplicateReceiptsByContact[who] = recent; return false }
        duplicateReceiptsByContact[who] = recent + [now]
        if duplicateReceipts.count > 5000 { duplicateReceipts = duplicateReceipts.filter { now.timeIntervalSince($0.value) < Lanes.duplicateReceiptGap } }
        duplicateReceipts[id] = now
        return true
    }

    /// Seconds left of the time iOS gives a wake-up push, less what sending a receipt on a fresh circuit takes. Nil when
    /// there is no such limit (the app in front, the macOS test build, or no push being handled).
    private var backgroundRoom: TimeInterval? {
        if let started = pushHandlingSince {
            return Self.pushWindow - Date().timeIntervalSince(started) - Self.receiptSendTime
        }
        // Put away, with the little time `finishSendingBehind` has.
        guard let backgroundedAt else { return nil }
        return Self.sendBehindFor - Date().timeIntervalSince(backgroundedAt) - Self.receiptSendTime
    }

    /// Pulshade is being put away: receipts still waiting their moment are brought forward to fit the time iOS leaves
    /// (`finishSendingBehind`). Left as they were they stayed in memory until the app was next opened, and the sender
    /// saw one tick until then.
    func hurryReceipts(now: Date = Date()) {
        let room = max(0.5, Self.sendBehindFor - Self.receiptSendTime)
        for i in pendingReceipts.indices where pendingReceipts[i].due > now.addingTimeInterval(room) {
            pendingReceipts[i].due = now.addingTimeInterval(trafficShaping ? .random(in: 0.5...room) : 0)
        }
    }
    #if DEBUG
    /// Tests: when each waiting receipt is due.
    var receiptsDueForTests: [Date] { pendingReceipts.map(\.due) }
    #endif
    /// When the wake-up push being handled now arrived. Memory only.
    @ObservationIgnored private var pushHandlingSince: Date?
    /// About what iOS allows a woken app, and what a receipt on a fresh circuit needs of it.
    static let pushWindow: TimeInterval = 28
    static let receiptSendTime: TimeInterval = 8

    /// Receipts for this contact that are waiting their few seconds go now.
    private func sendReceiptsNow(to c: Contact) {
        for i in pendingReceipts.indices where pendingReceipts[i].fingerprint == c.fingerprint && pendingReceipts[i].persona == c.persona {
            pendingReceipts[i].due = .distantPast
        }
        sendDueReceipts()
    }

    func sendDueReceipts() {
        let now = Date()
        let due = pendingReceipts.filter { $0.due <= now }
        guard !due.isEmpty else { return }
        pendingReceipts.removeAll { $0.due <= now }
        for batch in due {
            if let c = contact(batch.fingerprint, in: batch.persona) {
                // In pieces well under what the other phone reads of one (`maxIDsPerSignal`).
                if batch.ids.isEmpty { enqueue(.receipt(ids: [], read: batch.read ? true : nil), to: c) }
                for start in stride(from: 0, to: batch.ids.count, by: 500) {
                    let ids = Array(batch.ids[start..<min(start + 500, batch.ids.count)])
                    // The name record's head goes along on the first piece, when this friend hasn't heard it yet.
                    enqueue(.receipt(ids: ids, read: batch.read ? true : nil, head: start == 0 ? headToTell(c) : nil), to: c)
                }
            }
        }
    }

    private func applyUnsend(_ ids: [UUID], from sender: Contact) {
        let ids = Set(ids)
        for i in data.conversations.indices
        where !data.conversations[i].isOldFormat
            && data.conversations[i].messages.contains(where: { ids.contains($0.id) && $0.sender == sender.fingerprint }) {
            removeReceived(data.conversations[i].messages.filter { ids.contains($0.id) && $0.sender == sender.fingerprint }, at: i)
        }
        // Yours, which they deleted for both of you: only ever in their own direct chat with you, never in a group or a
        // broadcast list, where the message is other people's too.
        guard !sender.isSelf, let i = data.conversations.firstIndex(where: {
            $0.kind == .direct && $0.members == [sender.fingerprint] && $0.persona == sender.persona && $0.isRequest != true
        }) else { return }
        let going = data.conversations[i].messages.filter { ids.contains($0.id) && $0.isMine }
        guard !going.isEmpty else { return }
        let gone = Set(going.map(\.id))
        for id in gone { giftMessageRemoved(id) }
        // No copy of it goes to them again.
        dropQueued(gone)
        eraseFiles(in: going)
        withAnimation(.easeOut(duration: 0.38)) { data.conversations[i].messages.removeAll { gone.contains($0.id) } }
        forgetPins(at: i)
        blankQuotes(of: gone, at: i, saying: "Message deleted")
    }

    /// Takes messages someone sent you out of a chat. What was stored of them (photos, voice notes, videos in the sealed pool)
    /// goes too, and so does a banner that may still show the words.
    private func removeReceived(_ going: [Message], at i: Int) {
        let gone = Set(going.map(\.id))
        deleteStoredMedia(in: going)
        for m in going {
            let key = ClipKey(m.id, data.conversations[i].persona)
            clipActivity[key] = nil
            data.clipParts[key.stored] = nil
        }
        Notifier.shared.clear(data.conversations[i].id)
        withAnimation(.easeOut(duration: 0.38)) { data.conversations[i].messages.removeAll { gone.contains($0.id) } }
        forgetPins(at: i)
        blankQuotes(of: gone, at: i, saying: "Message deleted")
        clampUnread(i)
        rebuildReceivedMedia()
    }

    /// The unread count can't be more than the messages from others still there, after some were taken away.
    private func clampUnread(_ i: Int) {
        let theirs = data.conversations[i].messages.count { !$0.isMine && !$0.isSystem }
        if data.conversations[i].unread > theirs { data.conversations[i].unread = theirs }
    }

    private func applyReaction(_ emoji: String?, to messageID: UUID, from sender: Contact) {
        for i in data.conversations.indices
        where data.conversations[i].persona == sender.persona && !data.conversations[i].isOldFormat
            && data.conversations[i].members.contains(sender.fingerprint) {
            guard let m = data.conversations[i].messages.firstIndex(where: { $0.id == messageID }) else { continue }
            let clean = emoji.map { String($0.prefix(8)) }
            withAnimation(.snappy) { data.conversations[i].messages[m].reactions[sender.fingerprint] = clean }
            return
        }
    }

    /// In a chat with one friend: their name, if their app is from before the sparse post-quantum ratchet and has to update
    /// before anything can go either way.
    func peerNeedingUpdate(in convo: Conversation) -> String? {
        guard convo.kind == .direct else { return nil }
        let behind = friendsNeedingUpdate(persona: convo.persona)
        return convo.members.first { behind.contains($0) }.map { displayName($0) }
    }
}

// MARK: - One device per account

extension AppModel {
    /// An account lives on one iPhone. Builds before 22 could link more: those were kept as a hidden contact of your own
    /// (`Contact.isSelf`) holding your other devices, which `endLinkedDevices` takes apart.
    private var selfIndex: Int? { data.contacts.firstIndex { $0.isSelf } }

    /// Once the relay is in reach after an unlock, ends any linking left from an older build.
    func endLinkedDevicesWhenOnline() {
        guard selfIndex != nil else { return }
        Task { [weak self] in
            while let self, self.phase == .unlocked, self.selfIndex != nil {
                if self.link == .online { await self.endLinkedDevices(); return }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// Ends linking left from an older build, on the device that keeps the account: the one with the lowest id among
    /// the account's devices heard from in the last month (`dormantAfter`). One silent longer, or never heard from (a Mac
    /// put away, a phone wiped by an instant Detach), doesn't count. It is unlinked like the rest but never makes this
    /// device give way. The keeper tells the others to wipe themselves (`accountDetached`, which every build since linking
    /// obeys). Once that has left for every device that counts, it tells every contact they're all unlinked, forgets
    /// them and moves the groups to keys they can't work out. Any other device does nothing here: it keeps the account
    /// until the keeper's word arrives (`leaveForAnotherDevice`), so a device list gone stale can never wipe the only
    /// phone left. Should two devices each think they keep it, both keep it, which loses nothing.
    func endLinkedDevices() async {
        guard !endingLinks, !burning, !burnPending, !detaching, let identity, let i = selfIndex else { return }
        let now = Date()
        let mine = data.deviceID
        func recent(_ d: DeviceLink) -> Bool { d.lastHeard.map { now.timeIntervalSince($0) < Self.dormantAfter } ?? false }
        let siblings = data.contacts[i].devices.filter { $0.id != mine }
        // One known only by its mailbox can't be compared with: wait, keeping the account.
        if siblings.contains(where: { $0.id.isEmpty && recent($0) }) { return }
        let live = siblings.filter { !$0.id.isEmpty && recent($0) }
        guard live.allSatisfy({ mine.hex < $0.id.hex }) else { return }
        endingLinks = true
        defer { endingLinks = false }
        if !live.isEmpty {
            let liveIDs = Set(live.map(\.id))
            func waiting(_ d: DeviceLink) -> Bool {
                d.pending.contains { if case .sync(.accountDetached) = $0.payload { true } else { false } }
            }
            if !data.contacts[i].devices.contains(where: { liveIDs.contains($0.id) && waiting($0) }) {
                enqueue(.sync(.accountDetached), to: data.contacts[i])
            }
            _ = try? await sendEverything()
            // Burn, Detach or a lock while it was sending: they go on, this waits for the next unlock.
            guard !burning, !burnPending, !detaching, phase == .unlocked, self.identity?.seed == identity.seed,
                  let i = selfIndex else { return }
            // Not yet gone to one of them (no session yet, say): tried again at the next unlock.
            if data.contacts[i].devices.contains(where: { liveIDs.contains($0.id) && waiting($0) }) { return }
        }
        guard let i = selfIndex else { return }
        let others = data.contacts[i].devices.map(\.id).filter { !$0.isEmpty && $0 != mine }
        if !others.isEmpty {
            for c in data.contacts where !c.isSelf && !c.awaitingAcceptance && !c.devices.isEmpty {
                enqueue(.devicesUnlinked(others.map { Self.deviceID($0, for: c.persona) }, kept: [deviceID(for: c.persona)]), to: c)
            }
        }
        data.contacts.remove(at: i)
        if !others.isEmpty { renewGroupSecret() }
        save()
        kick()
        if !live.isEmpty {
            burnNotice = "Pulshade now works on one iPhone per account. Your account stays on this iPhone, and your other devices were signed out."
        }
    }

    /// The device keeping the account told this one to go (or an older build detached every device). Contacts are told
    /// this device is gone, then it wipes, leaving the files on the relay, which the account still shows elsewhere. It
    /// wipes even if the goodbyes can't go: the account is already in the other device's hands.
    private func leaveForAnotherDevice() {
        guard !burning, !burnPending, !detaching, !leavingForAnotherDevice, identity != nil else { return }
        for c in data.contacts where !c.isSelf && !c.awaitingAcceptance { enqueue(.deviceRemoved, to: c) }
        // Marked first, as Burn does: killed while it waits, the next launch wipes this device before anything opens it.
        guard Self.markWipeDue(burnStore, keepingSettings: true) else { return }
        leavingForAnotherDevice = true
        // The files go before the goodbyes do; they are sent from memory.
        wipeDiskFirst(leavingNoTrace: false)
        Task {
            _ = try? await sendEverything()
            defer { leavingForAnotherDevice = false }
            // A Burn started meanwhile does the wipe itself, with its own order. Anything else (a lock meanwhile) doesn't
            // stop it: the files are gone already, and the rest has to follow.
            guard !burning, !burnPending else { return }
            destroyEverything()
            burnNotice = "Pulshade now works on one iPhone per account. Your account stays on your other device, so this iPhone was signed out."
        }
    }

    /// Word from another device of this account, on a build that could link. Only the two that end the account here are
    /// taken: everything else it says was synced data, which an account on one device no longer takes.
    func handleOwnDevice(_ event: SyncEvent) {
        switch event {
        case .accountErased:
            // Burned on that device. The files on the relay are that device's to erase.
            guard !burning, !burnPending else { return }
            leavingForAnotherDevice = true
            destroyEverything(leavingNoTrace: true)
            leavingForAnotherDevice = false
        case .accountDetached:
            leaveForAnotherDevice()
        default:
            break
        }
    }

    enum ScanResult { case contact(Contact), chat(Conversation.ID), expired, unknown, outdated }

    /// What a code would do, shown for a yes before anything happens.
    struct CodePreview: Equatable {
        enum Kind: Equatable { case contact, channel, chat(endsAt: Date) }
        var kind: Kind
        /// A relay the code names that isn't yours: it would see your connection from then on.
        var relay: String?
    }

    func inspectCode(_ text: String) -> CodePreview? {
        let code = scannedPayload(text)
        if let link = ChatLink(code) { return CodePreview(kind: .chat(endsAt: link.endsAt), relay: foreignRelay(Invite(code: link.invite)?.relay)) }
        guard let invite = Invite(code: code) else { return nil }
        return CodePreview(kind: invite.kind == .channel ? .channel : .contact, relay: foreignRelay(invite.relay))
    }

    private func foreignRelay(_ relay: String?) -> String? {
        guard let relay, relay != data.relay else { return nil }
        return relay
    }

    /// Whatever the camera read: a friend's invite adds them, a one-time chat link opens its chat.
    func useScannedCode(_ text: String) -> ScanResult {
        let code = scannedPayload(text)
        if let link = ChatLink(code) {
            return joinChatLink(link).map(ScanResult.chat) ?? .expired
        }
        if Invite(code: code) != nil, let contact = addContact(code: code, nickname: "") { return .contact(contact) }
        return Invite.isOutdated(code) ? .outdated : .unknown
    }
}

// MARK: - Detach & burn

extension AppModel {
    enum LeaveError: Error { case wrongRecoveryCode, offline, backupNotRemoved, burnNotSaved, wipeNotMarked }

    /// Takes the account off this device, keeping everything but the chats. The recovery code is needed first. The
    /// account (profile, @handles, contacts, groups, personas, settings) is sealed and left on the relay for it,
    /// without a single message, story or request, and the device is wiped.
    func detach(recoveryCode: String? = nil) async throws {
        try open(recoveryCode: recoveryCode)
        guard let identity else { return }
        guard let code = recoveryCode, Identity.seed(fromRecoveryCode: code) == identity.seed else {
            throw LeaveError.wrongRecoveryCode
        }
        guard Self.markWipeDue(burnStore) else { throw LeaveError.wipeNotMarked }
        // The vault stops opening before anything goes to the relay: its file keys leave the Keychain and wait in memory.
        // It isn't destroyed yet, because the backup is what the person keeps and has to land first: if it can't, the keys
        // go back and nothing is lost. Killed meanwhile, the next launch finishes the wipe (the keys are gone already).
        let held = vault.holdFileKeys()
        do {
            try await leaveBackup(of: identity)
        } catch {
            // Nothing was wiped, and the person is told it didn't work: the keys go back, and the mark goes, or the next
            // launch would wipe. Keys that can't be put back leave the mark: the vault no longer opens, so it's wiped.
            if (try? vault.putBackFileKeys(held)) != nil { Self.clearWipeDue(burnStore) }
            throw error
        }
        destroyEverything(leavingNoTrace: true)
    }

    /// Burns the account: as if it never existed. Every chat goes for both sides, every contact forgets it,
    /// every @handle is retired (unclaimable for three months, tied to no key), the relay's backup and waiting
    /// envelopes are gone, every device it's on is
    /// wiped, and this one keeps nothing, not even a Keychain item.
    ///
    /// `thisDeviceOnly` is for when the relay can't be reached: it wipes this device at once and nothing else.
    /// The relay's copy of the backup stays (it opens only with the recovery code and the relay erases it 180 days
    /// after its last save), handles are not retired and contacts are not told.
    @discardableResult
    func burn(recoveryCode: String? = nil, thisDeviceOnly: Bool = false) async throws -> BurnResult {
        try open(recoveryCode: recoveryCode)
        if thisDeviceOnly {
            data.security.keepBackup = false
            backupTask?.cancel()
            backupTask = nil
            destroyEverything(leavingNoTrace: true)
            burnNotice = "This device is wiped. Your account is still on the server."
            return .deviceOnly
        }
        // An earlier Burn on this phone may still be finishing on the server (an account made since is being burned now). Its
        // tries stop here, since each writes its own order down as it goes, and what it has left joins this one's below.
        // Not waited for: a Burn never waits on the network, and what an old try still finds out it no longer writes.
        burnTask?.cancel()
        burnRound += 1
        guard let identity else { resumeBurnCleanup(); throw LeaveError.offline }
        // No upload may land after the delete.
        data.security.keepBackup = false
        backupTask?.cancel()
        backupTask = nil
        // Everything to take back from contacts is queued, sealed, but nothing has to be sent yet: it all goes into the order.
        burning = true
        let outboxBefore = Set(data.outbox.map(\.id))
        for id in data.conversations.map(\.id) { delete(id) }
        for c in data.contacts where !c.isSelf {
            // Someone we only sent a request to has no session with us yet, so it goes straight to them.
            if c.awaitingAcceptance { seal(.erased, to: c.fingerprint, persona: c.persona) } else { enqueue(.erased, to: c) }
        }
        for id in data.stories.filter({ $0.author == "me" }).map(\.id) { deleteStory(id) }
        // Groups' and channels' public names are let go of while their keys are still in memory: once they're gone, nobody
        // could. A release has to be signed at the moment it's sent, so it can't wait in the burn order.
        for name in data.publicNames { dropPublicName(of: name.conversation) }
        var order = makeBurnOrder(identity: identity, outboxBefore: outboxBefore)
        if let earlier = burnStore.load(), !earlier.isTooOld { order.take(unfinishedOf: earlier) }
        // Marked first, so a wipe cut short (the app killed, the battery gone) is finished at the next launch.
        // The device is marked as due a wipe and the order is kept before anything is sent: if the app is killed from
        // here on, the next launch wipes the phone before anything can open it, and the relay side still finishes.
        // If either can't be written, nothing goes further: a Burn that would silently skip the server is refused.
        guard Self.markWipeDue(burnStore) else { burning = false; resumeBurnCleanup(); throw LeaveError.burnNotSaved }
        guard burnStore.save(order) else {
            try? FileManager.default.removeItem(at: Self.wipeDueFile(burnStore))
            burning = false
            resumeBurnCleanup()
            throw LeaveError.burnNotSaved
        }
        // The phone's files go before anything is sent: everything the relay side needs is in the sealed order or in
        // memory, so a phone taken while it's under way holds nothing that opens.
        wipeDiskFirst(leavingNoTrace: true)
        // The names, a few seconds at most.
        let names = Task { await self.releasePendingNames(); await self.revokeAllShortLinks() }
        let namesTimer = Task { try? await Task.sleep(for: .seconds(15)); names.cancel() }
        await names.value
        namesTimer.cancel()
        burning = false
        // One go at the order, briefly, while what deleting your groups still has to post goes out from memory (the sync
        // sent it before; it no longer runs once the files are gone).
        let attempt = Task { () -> Bool in
            async let posted: Void = self.flush()
            let done = await self.attemptBurnCleanup()
            await posted
            return done
        }
        let timer = Task { try? await Task.sleep(for: .seconds(20)); attempt.cancel() }
        let finished = await attempt.value
        timer.cancel()
        // Whatever the relay said, memory and the rest are cleared now. The order outlives the wipe so the rest can finish.
        destroyEverything(leavingNoTrace: true, keepingBurnOrder: true)
        if finished { return .complete }
        burnNotice = "This phone is wiped. Pulshade is finishing the erase on the server and will keep trying until it is done, for up to 30 days. Until then this iPhone keeps an encrypted note of what's left, which shows an account was burned here."
        startBurnLoop()
        return .pending
    }

    /// Mailboxes in one part of a burn order: what the relay takes in one request (`MAX_BURN_MAILBOXES`), well inside
    /// its 256 KiB for the whole request.
    static let burnMailboxesPerPart = 2048

    /// Everything a Burn still has to do on the relay, signed now while the keys are known: erase the backup, retire the
    /// handles, take back what is still waiting, erase the files, empty and close every mailbox, and drop the farewells.
    /// In parts (`BurnOrder.Part`): one for each persona, with its handle, recall key and mailboxes (the main one's also
    /// erases the backup), and one for the files, each signed with a time of its own, so no one request ties the personas
    /// together.
    func makeBurnOrder(identity: Identity, outboxBefore: Set<UUID>) -> BurnOrder {
        let now = UInt64(RelayClock.now.timeIntervalSince1970)
        // Each part's time is a little before now, by a different random amount: the relay accepts signatures up to
        // 30 days old, and parts all stamped with the same second would say they're one order.
        func stamp() -> UInt64 { now - (trafficShaping ? UInt64.random(in: 0...900) : 0) }
        func signed(_ label: String, key: Data, by signer: Curve25519.Signing.PrivateKey, ts: UInt64) -> BurnOrder.Signed {
            let message = Data(label.utf8) + key + withUnsafeBytes(of: ts.bigEndian) { Data($0) }
            return BurnOrder.Signed(key: key, sig: (try? signer.signature(for: message)) ?? Data())
        }
        var order = BurnOrder(ts: now, relay: reachable(nil) ?? data.relay)
        var parts: [BurnOrder.Part] = []
        // Every persona anything is kept under, even one whose own entry is gone: its contacts' mailboxes are closed all
        // the same, only without its signature (the relay rations those, `UNSIGNED_CLOSINGS_PER_HOUR`).
        var personas: [UUID?] = [nil] + data.personas.map { Optional($0.id) }
        for persona in data.contacts.map(\.persona) + data.invites.map(\.persona) where !personas.contains(persona) {
            personas.append(persona)
        }
        for persona in personas {
            let owner: Identity? = persona == nil ? identity : self.me(persona)
            var boxes = Set(data.contacts.filter { $0.persona == persona }.flatMap(Self.mailboxes(of:)))
            boxes.formUnion(data.invites.filter { $0.persona == persona }.map(\.receiveKey))
            // The relay takes `burnMailboxesPerPart` at a time; past that the persona's mailboxes go in more parts, each
            // signed with its handle like the first (retiring a handle twice does nothing more), so none are left out
            // and none is held to the ration for unsigned closings.
            let all = boxes.sorted { $0.hex < $1.hex }
            for start in stride(from: 0, to: max(all.count, 1), by: Self.burnMailboxesPerPart) {
                var part = BurnOrder.Part(ts: stamp())
                if let me = owner {
                    // The collector key too, so the relay lets go of the persona's collectibles.
                    part.handles = [signed("pulshade.burn.retire.v1", key: me.card.signing, by: me.signingKey, ts: part.ts),
                                    signed("pulshade.burn.retire.v1", key: me.collectorKey.publicKey.rawRepresentation, by: me.collectorKey, ts: part.ts)]
                }
                if start == 0 {
                    if persona == nil {
                        part.backup = signed("pulshade.burn.backup.v1", key: identity.backupSigningKey.publicKey.rawRepresentation,
                                             by: identity.backupSigningKey, ts: part.ts)
                    }
                    if let owner { part.recall = [owner.recallKey] }
                }
                part.mailboxes = Array(all[start..<min(start + Self.burnMailboxesPerPart, all.count)])
                if !part.isEmpty { parts.append(part) }
            }
        }
        // The files on their own: erasing them needs only each file's secret, and says nothing about whose they were.
        if !data.blobWipes.isEmpty {
            for start in stride(from: 0, to: data.blobWipes.count, by: 1024) {
                var part = BurnOrder.Part(ts: stamp())
                part.blobs = Array(data.blobWipes[start..<min(start + 1024, data.blobWipes.count)])
                parts.append(part)
            }
        }
        order.parts = parts
        order.ts = parts.map(\.ts).min() ?? now
        var room = 4_000_000
        for item in data.outbox where !outboxBefore.contains(item.id) {
            guard let address = reachable(item.relay), room >= item.blob.count else { continue }
            room -= item.blob.count
            order.farewells.append(BurnOrder.Farewell(sendID: item.sendID, blob: item.blob, relay: address))
        }
        return order
    }

    /// One go at finishing the burn order kept on this phone. True when nothing is left to do (or there is no order).
    func attemptBurnCleanup() async -> Bool {
        guard var order = burnStore.load() else {
            if !burnStore.exists { burnPending = false; return true }
            // Can't be opened (its key is gone, or the phone hasn't been unlocked yet): tried again, but not for ever.
            let made = (try? burnStore.file.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? Date()
            if Date().timeIntervalSince(made) > 30 * 86_400 { burnStore.delete(); burnPending = false; return true }
            return false
        }
        if order.isTooOld {
            burnStore.delete()
            burnPending = false
            burnNotice = "Pulshade couldn't finish erasing your account on the server within 30 days. Your phone is wiped, and what is left there can't be opened."
            return true
        }
        guard let base = URL(string: order.relay) else { burnStore.delete(); burnPending = false; return true }
        let round = burnRound
        if var parts = order.parts {
            // Each part on a connection of its own, in a random order, a random few seconds apart.
            var first = true
            for k in parts.indices.shuffled() where !parts[k].done {
                if !first, trafficShaping { try? await Task.sleep(for: .seconds(Double.random(in: Self.burnPartGap))) }
                if Task.isCancelled { break }
                first = false
                let lane = Lanes.once("burn")
                let sent: Bool
                if parts[k].isEmpty {
                    sent = true
                } else if let body = try? BurnOrder.requestBody(parts[k]) {
                    sent = (try? await RelayClient(base: base, lane: lane).burn(body)) != nil
                } else {
                    sent = false
                }
                RelayClient.retire(lane: lane)
                guard round == burnRound else { return false }
                guard sent else { continue }
                parts[k].done = true
                order.parts = parts
                burnStore.save(order)
            }
        } else {
            let client = RelayClient(base: base, lane: Lanes.once("burn"))
            if !order.serverDone, let body = try? order.requestBody(), (try? await client.burn(body)) != nil, round == burnRound {
                order.serverDone = true
                burnStore.save(order)
            }
            RelayClient.retire(lane: client.lane)
        }
        // The farewells, a few at a time, each on a connection of its own (sharing one would tie those contacts together);
        // each that is taken is crossed off.
        let left = await BurnOrder.drop(order.farewells) { farewell in
            guard let url = URL(string: farewell.relay) else { return true }
            let lane = Lanes.once("farewell")
            defer { RelayClient.retire(lane: lane) }
            do { try await RelayClient(base: url, lane: lane).deposit(farewell.blob, to: farewell.sendID); return true }
            catch is RelayTooLarge { return true }
            catch { return false }
        }
        guard round == burnRound else { return false }
        if left != order.farewells { order.farewells = left; burnStore.save(order) }
        guard order.isFinished else { return false }
        burnStore.delete()
        burnPending = false
        burnNotice = "Burn complete. This iPhone is wiped, and the server has done its part."
        return true
    }

    /// The pause between a Burn's parts.
    static let burnPartGap: ClosedRange<Double> = 2...12

    /// Tries the burn order now, again a minute later, then every hour, until the relay confirms.
    func startBurnLoop() {
        burnTask?.cancel()
        burnPending = true
        burnTask = Task { [weak self] in
            var early: [Double] = [60, 300, 900]
            while !Task.isCancelled {
                guard let self else { return }
                if await self.attemptBurnCleanup() { return }
                try? await Task.sleep(for: .seconds(early.isEmpty ? 3600 : early.removeFirst()))
            }
        }
    }

    /// Set before any wipe of this device starts (and before a Burn or Detach talks to the relay), and gone once the wipe
    /// is done. Found at launch, the wipe was cut short.
    static func wipeDueFile(_ store: BurnOrderStore) -> URL {
        store.file.deletingPathExtension().appendingPathExtension("wipe-due")
    }

    /// What the mark holds for a wipe that keeps the settings Pulshade needs to reach the relay (Detach of one device of
    /// several). Empty is a wipe that leaves no trace.
    private static let keepingSettingsMark = Data("keep".utf8)

    /// Marks a wipe as due. A mark already there is kept as it is (a wipe that leaves no trace never becomes one that
    /// keeps the settings). True if a mark is there afterwards.
    @discardableResult
    static func markWipeDue(_ store: BurnOrderStore, keepingSettings: Bool = false) -> Bool {
        let file = wipeDueFile(store)
        if FileManager.default.fileExists(atPath: file.path) { return true }
        return FileManager.default.createFile(atPath: file.path, contents: keepingSettings ? keepingSettingsMark : Data())
    }

    static func clearWipeDue(_ store: BurnOrderStore) {
        try? FileManager.default.removeItem(at: wipeDueFile(store))
    }

    /// At launch: a wipe that was cut short (a Burn or Detach waiting on the relay, or a wipe itself, when the app was
    /// killed) is finished now, before anything can open the account.
    func finishCutShortWipe() {
        let file = Self.wipeDueFile(burnStore)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let keeping = (try? Data(contentsOf: file)) == Self.keepingSettingsMark
        destroyEverything(leavingNoTrace: !keeping, keepingBurnOrder: true)
    }

    /// At launch: a burn that wasn't finished carries on.
    func resumeBurnCleanup() {
        guard burnStore.exists else { return }
        startBurnLoop()
    }

    /// Burns one persona for good, leaving your main identity and other personas as they are: its @handles are
    /// retired, its chats deleted for both sides, its contacts told to forget it, and once that's sent, its keys and
    /// everything else of it go from all your devices.
    func burnPersona(_ id: UUID) async throws {
        guard data.personas.contains(where: { $0.id == id }), let client = client(nil), await client.health() else {
            throw LeaveError.offline
        }
        await retireHandles(persona: id)
        for convo in data.conversations where convo.persona == id { delete(convo.id) }
        // Its groups' and channels' names are let go of, and short links to its invites marked, before its keys are gone.
        await releasePendingNames()
        await revokeShortLinks(ofPersona: id)
        for c in data.contacts where c.persona == id && !c.isSelf {
            if c.awaitingAcceptance { seal(.erased, to: c.fingerprint, persona: id) } else { enqueue(.erased, to: c) }
        }
        for story in data.stories where story.author == "me" && story.persona == id { deleteStory(story.id) }
        await runBlobWipes().value
        try await sendEverything()
        // Collects whatever is still waiting in its mailboxes, so the relay doesn't hold it for days.
        let shaping = trafficShaping
        trafficShaping = false
        await syncOnce()
        trafficShaping = shaping
        data.requests.removeAll { $0.persona == id }
        deletePersona(id)
    }

    /// From the lock screen there's no passcode: the recovery code opens the account just long enough to
    /// leave. Only this device's own account opens; the screen stays locked throughout.
    ///
    /// A code, once given, is always checked: also when the keys are still in memory because the screen is only
    /// covered. Without a code only an open, uncovered account can leave, so nothing behind the lock screen skips it.
    private func open(recoveryCode: String?) throws {
        guard let code = recoveryCode else {
            guard identity != nil, !covered, phase == .unlocked else { throw LeaveError.wrongRecoveryCode }
            return
        }
        guard let seed = Identity.seed(fromRecoveryCode: code) else { throw LeaveError.wrongRecoveryCode }
        if let identity {
            guard Self.sameBytes(seed, identity.seed) else { throw LeaveError.wrongRecoveryCode }
            return
        }
        guard let identity = try? Identity(seed: seed),
              let stored = try? vault.load(with: identity) else { throw LeaveError.wrongRecoveryCode }
        self.identity = identity
        slot = 0
        data = stored
    }

    /// Sends Detach or Burn's farewells from the lock screen, then locks again if they couldn't go.
    func leaveFromLock(burning: Bool, recoveryCode: String) async throws {
        do {
            if burning { try await burn(recoveryCode: recoveryCode) } else { try await detach(recoveryCode: recoveryCode) }
        } catch {
            if phase == .locked {
                identity = nil
                data = AppData()
            }
            throw error
        }
    }

    /// Everything a detached account keeps: no direct chats, no messages in groups or channels, no stories,
    /// requests, reports, one-time chats or unsent envelopes. Groups and channels stay so you're still in them.
    /// Compares two secrets in time that doesn't depend on where they first differ.
    static func sameBytes(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    nonisolated static func withoutChats(_ data: AppData, keepingDevices: Bool) -> AppData {
        var kept = data
        kept.conversations = data.conversations.filter { $0.kind != .direct }.map {
            var c = $0
            c.messages = []
            c.pins = nil
            // A shared group's sending chains and tag belong to this device alone: another (or this one restored) makes
            // its own, so no message key is ever used twice. What's waiting to be posted is chat.
            c.shared?.myTag = nil
            c.shared?.chains = [:]
            c.shared?.outbox = []
            // Posts kept to be posted again are chat too, and so is when this device last read or asked.
            c.shared?.kept = nil
            c.shared?.lastFetch = nil
            c.shared?.catchUpSince = nil
            c.shared?.catchUpAsked = nil
            c.shared?.refusedAsks = nil
            // Uploads still going belong with the outbox; fetches waiting are this device's own. Only finished uploads
            // stay (their erase secrets, without the settings themselves).
            let finished = c.shared?.settingsUploads?.filter(\.done).map { upload -> SettingsUpload in
                var u = upload
                u.plain = nil
                return u
            }
            c.shared?.settingsUploads = finished
            c.shared?.settingsFetches = nil
            // The keys of chat itself go like a contact's sessions: the pairwise sessions with other members' devices, the
            // chain keys read from them, where this device's own chains began and were, new keys not yet named, and posts
            // held to read later. A restored device opens new sessions and asks for chains as any member does, and asks
            // for a key it then lacks (`missedKey`).
            c.shared?.peers = nil
            c.shared?.chainAsked = nil
            c.shared?.followerWants = nil
            c.shared?.reader = GroupReader()
            c.shared?.chainStarts = nil
            c.shared?.chainMarks = nil
            c.shared?.candidates = []
            c.shared?.heldMail = nil
            return c
        }
        kept.stories = []
        // Pieces set aside because they wouldn't read stay on this device only: never in a backup or a detached copy.
        kept.setAside = nil
        kept.setAsideUnseen = nil
        // The media pool's filler belongs to this device's files: never in a backup or a detached copy.
        kept.mediaFillers = nil
        // Mail waiting for a friend's keys was sealed to this device's session state: never in a backup or a detached copy.
        kept.awaitingKeys = nil
        // Reader uses this device still has to spend are about files it sent: chat, like the rest.
        kept.blobSpends = []
        kept.inviteFetches = []
        kept.requests = []
        kept.outbox = []
        kept.chatCodes = []
        if !keepingDevices, let i = kept.contacts.firstIndex(where: \.isSelf) { kept.contacts[i].devices = [] }
        return kept
    }

    /// `unreadable`: a copy is on the relay but this version can't open it (it may come from a newer one). It must
    /// not be taken for no backup, or starting over would later save across it. `older`: the copy the relay gave is
    /// older than one this device already made or restored for the account (the relay served an old one), so it isn't
    /// restored; its date, if it says one.
    enum BackupLookup { case found(AppData), none, unreachable, unreadable, older(Date?) }

    /// The account a log out left on the relay, opened with the recovery code's key.
    func backup(of identity: Identity) async -> BackupLookup {
        guard let client = client(nil, lane: "backup") else { return .unreachable }
        let (key, sig, ts) = backupProof("pulshade.backup.get.v1", identity)
        let sealed: Data?
        do { sealed = try await client.backup(key: key, sig: sig, ts: ts) } catch { return .unreachable }
        guard let sealed else { return .none }
        guard let box = try? AES.GCM.SealedBox(combined: sealed),
              let plain = try? AES.GCM.open(box, using: identity.backupKey) else { return .unreadable }
        let json = Self.unpadded(plain)
        // A backup with one piece that won't read still brings back everything else.
        guard var restored = (try? JSONDecoder.pulshade.decode(AppData.self, from: json)) ?? AppData.rescue(json)
        else { return .unreadable }
        // What a backup couldn't give back isn't kept: a backup never holds anything set aside on the device it came from.
        restored.setAside = nil
        restored.setAsideUnseen = nil
        restored.awaitingKeys = nil
        // Older than one this device made or restored for this account (its saved data is still here): the relay handed
        // back an old copy. Not restored. A device that has none of the account's data can't tell; it shows the date.
        if let seen = (try? vault.load(with: identity))?.backupStamp, (restored.backupStamp?.counter ?? 0) < seen.counter {
            return .older(restored.backupStamp?.madeAt)
        }
        return .found(restored)
    }

    private func deleteBackup(of identity: Identity) async throws {
        guard let client = client(nil, lane: "backup") else { throw LeaveError.offline }
        let (key, sig, ts) = backupProof("pulshade.backup.del.v1", identity)
        try await client.deleteBackup(key: key, sig: sig, ts: ts)
    }

    /// Stops syncing so nothing changes after the snapshot, then seals everything and leaves it on the relay.
    /// If it can't be left there, syncing starts again and nothing on this device is touched.
    private func leaveBackup(of identity: Identity) async throws {
        syncTask?.cancel()
        while syncing { try? await Task.sleep(for: .milliseconds(50)) }
        await flush()
        do {
            guard let client = client(nil, lane: "backup") else { throw LeaveError.offline }
            let sealed = try Self.sealedBackup(of: data, with: identity, stamp: .next(after: data.backupStamp))
            let (key, sig, ts) = backupProof("pulshade.backup.put.v1", identity, body: sealed)
            try await client.putBackup(sealed, key: key, sig: sig, ts: ts, forgetHash: forgetHash(for: identity))
        } catch {
            startSync()
            throw LeaveError.offline
        }
    }

    // MARK: Keeping the backup fresh

    /// A hash of the panic passcode's delete-only token, sent with each backup so the relay can honour it. Always
    /// sent: with no panic passcode it is a stand-in no one holds a token for, the same for every upload of this
    /// account (as a real one is), so the relay can't tell from the header whether a panic passcode exists.
    private func forgetHash(for identity: Identity) -> Data {
        if let seed = data.panicSeed { return Data(SHA256.hash(data: Self.forgetToken(landingSeed: seed))) }
        return Self.decoyForgetHash(for: identity)
    }

    static func decoyForgetHash(for identity: Identity) -> Data {
        let stand = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: identity.seed),
                                           info: Data("pulshade.backup.forget.standin.v1".utf8), outputByteCount: 32).bytes
        return Data(SHA256.hash(data: stand))
    }

    /// What goes in a backup: everything but chats, and not the two fields that track the backup itself.
    nonisolated static func backupContents(of data: AppData) -> AppData {
        var kept = withoutChats(data, keepingDevices: false)
        kept.backupSavedAt = nil
        kept.backupDigest = nil
        // Its stamp goes in as it is sealed (`stamped`), so an unchanged account still compares equal.
        kept.backupStamp = nil
        // Nothing you wrote that is still waiting to be sent: that is chat, and chats never go in the backup.
        // No session keys either: a recovered account opens fresh ones with every contact (`startFreshSessions`), so a
        // copy of the backup, with the recovery code, shows no chat key that was ever used. Only a contact who hasn't
        // accepted yet keeps its half of the handshake, since nothing else can finish it.
        for c in kept.contacts.indices {
            for d in kept.contacts[c].devices.indices {
                kept.contacts[c].devices[d].pending.removeAll { $0.message != nil || $0.resendOf != nil || $0.payload.staysOutOfBackup }
                guard !kept.contacts[c].awaitingAcceptance else { continue }
                kept.contacts[c].devices[d].session = nil
                kept.contacts[c].devices[d].handshake = nil
                kept.contacts[c].devices[d].earlierAsks = nil
                kept.contacts[c].devices[d].awaitingHello = nil
                kept.contacts[c].devices[d].acceptedHello = nil
                kept.contacts[c].devices[d].acceptedHelloAt = nil
                kept.contacts[c].devices[d].sessionAskAt = nil
            }
        }
        // Nor story video still arriving, or the decoy and panic identities, which live only on the device
        // they were set up on.
        kept.clipParts = [:]
        // Nor the last posts of groups you left or deleted, or the notes of when your messages were handed to the relay:
        // both are about chat on this device.
        kept.partingPosts = []
        // Nor messages waiting for their time: chat that hasn't been sent is still chat.
        kept.scheduled = nil
        kept.seenNames = nil
        kept.nameAlerts = nil
        kept.nameReports = nil
        kept.nameTrouble = nil
        kept.nameChain = nil
        kept.nameWaiting = nil
        kept.nameUnchecked = nil
        kept.nameWitnessed = nil
        kept.nameWitnessAsked = nil
        kept.nameUncheckedAt = nil
        kept.nameHeadMisses = nil
        kept.nameLetGo = nil
        kept.pushConfirmed = nil
        kept.nameSlips = nil
        kept.sentDigests = [:]
        kept.collectWatch = nil
        // Nor this device's own keys, which never leave it, nor the spares they signed: a copy of the backup must not be
        // able to finish one in this device's name. A recovered account makes new ones, with new keys.
        kept.deviceKey = nil
        for c in kept.contacts.indices {
            kept.contacts[c].spare = nil
            kept.contacts[c].oldSpares = nil
            kept.contacts[c].moreSpares = nil
        }
        // Nor your own chat background photo: it's big, and the look falls back to the theme's until you set it again.
        kept.chatBackground.photo = nil
        kept.decoySeed = nil
        kept.panicSeed = nil
        kept.pendingBackupForget = nil
        return kept
    }

    /// Pads to a power of two (at least 64 KB) behind a marker and the real length, so the relay learns a rough size
    /// class and not how many contacts there are. The old, unpadded form starts with `{`, never with the marker.
    nonisolated static func padded(_ plain: Data) -> Data {
        var size = 64 * 1024
        while size < plain.count + 5 { size *= 2 }
        var out = Data([0x01])
        withUnsafeBytes(of: UInt32(plain.count).bigEndian) { out.append(contentsOf: $0) }
        out.append(plain)
        out.append(Data(count: size - out.count))
        return out
    }

    static func unpadded(_ data: Data) -> Data {
        guard data.first == 0x01, data.count >= 5 else { return data }
        let length = data.dropFirst().prefix(4).reduce(0) { $0 << 8 | Int($1) }
        guard 5 + length <= data.count else { return data }
        return data.subdata(in: 5..<(5 + length))
    }

    static func sealedBackup(of data: AppData, with identity: Identity, stamp: BackupStamp) throws -> Data {
        let plain = try JSONEncoder.pulshade.encode(stamped(backupContents(of: data), stamp))
        return try AES.GCM.seal(padded(plain), using: identity.backupKey).combined!
    }

    /// What a backup holds, with its stamp: inside the seal, so the relay can't change its count or date.
    nonisolated static func stamped(_ contents: AppData, _ stamp: BackupStamp) -> AppData {
        var out = contents
        out.backupStamp = stamp
        return out
    }

    /// Called after every save: waits a random few minutes, then saves the backup if anything in it changed.
    /// Only the main identity does it, never a decoy.
    func scheduleBackup(after wait: ClosedRange<Int>? = nil) {
        guard backupTask == nil, data.security.keepBackup, isPrimary, phase == .unlocked else { return }
        let range = wait ?? Self.backupWait
        backupTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Int.random(in: range)))
            guard !Task.isCancelled, let self else { return }
            self.backupTask = nil
            await self.saveBackup()
        }
    }

    /// What decides whether the backup changed enough to upload (`saveBackup`): its contents without what changes on its
    /// own often enough that an upload right after would tie this backup on the relay to it. Spares change every few days
    /// per friend (an upload every few minutes while they're first made; one made since an upload is simply not in it, and
    /// its friend falls back). Mailbox moves (`tendMailboxes`) happen weekly
    /// for each friend, on theirs and on this side: a backup going up minutes after each would tell the relay which
    /// mailboxes are this account's. Both still go in the backup, with the next upload that happens anyway or the weekly
    /// one. A recovery from a backup made before a move still works: the recovered account opens fresh sessions, and the
    /// hello that opens each names the mailbox it reads (`DeviceCard.sendID`), which the friend's device then writes to.
    /// What was waiting in a mailbox moved to since is not read.
    nonisolated static func backupChangeDigest(of data: AppData) -> Data? {
        var kept = backupContents(of: data)
        for c in kept.contacts.indices {
            kept.contacts[c].spare = nil
            kept.contacts[c].oldSpares = nil
            kept.contacts[c].moreSpares = nil
            kept.contacts[c].receiveKey = nil
            kept.contacts[c].mailboxSince = nil
            kept.contacts[c].formerMailboxes = nil
            kept.contacts[c].movedHeard = nil
            for d in kept.contacts[c].devices.indices {
                kept.contacts[c].devices[d].sendID = Data()
                // The word of a move, while it waits for a session to go on.
                kept.contacts[c].devices[d].pending.removeAll { if case .mailbox = $0.payload { return true } else { return false } }
            }
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(kept)).map { Data(SHA256.hash(data: $0)) }
    }

    /// Seals and uploads the backup if it changed (or is a week old). Quiet on failure: it tries again later.
    @discardableResult
    func saveBackup() async -> Bool {
        guard data.security.keepBackup, isPrimary, phase == .unlocked, let identity, let client = client(nil, lane: "backup") else { return false }
        let stamp = BackupStamp.next(after: data.backupStamp)
        let week = data.backupSavedAt.map { Date().timeIntervalSince($0) > 7 * 24 * 3600 } ?? true
        // Put together off the main thread, from the account as it is now: with everyone's pictures in it that takes long
        // enough to be felt.
        let snapshot = data, last = week ? nil : data.backupDigest, backupKey = identity.backupKey
        let made = await Task.detached(priority: .utility) { () -> (digest: Data, sealed: Data?)? in
            guard let digest = AppModel.backupChangeDigest(of: snapshot) else { return nil }
            if digest == last { return (digest, nil) }
            // Keys in a fixed order, so the same account always encodes to the same bytes and an unchanged one is
            // never uploaded again.
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            encoder.outputFormatting = .sortedKeys
            guard let plain = try? encoder.encode(AppModel.stamped(AppModel.backupContents(of: snapshot), stamp)),
                  let sealed = try? AES.GCM.seal(AppModel.padded(plain), using: backupKey).combined else { return nil }
            return (digest, sealed)
        }.value
        // Locked, wiped, burning, or backups turned off meanwhile: nothing goes up any more.
        guard let made, phase == .unlocked, !diskWiped, isPrimary, data.security.keepBackup,
              self.identity?.fingerprint == identity.fingerprint else { return false }
        guard let sealed = made.sealed else { return true }
        let digest = made.digest
        let (key, sig, ts) = backupProof("pulshade.backup.put.v1", identity, body: sealed)
        do { try await client.putBackup(sealed, key: key, sig: sig, ts: ts, forgetHash: forgetHash(for: identity)) } catch {
            // Try again in a while.
            scheduleBackup(after: 300...900)
            return false
        }
        // Nothing of the account changed, so this save doesn't ask for another upload.
        guard self.identity?.fingerprint == identity.fingerprint, data.security.keepBackup else { return true }
        data.backupDigest = digest
        data.backupSavedAt = Date()
        data.backupStamp = stamp
        save()
        return true
    }

    /// One line for Settings and the Detach screen: how fresh the relay's copy is.
    var backupStatus: String {
        guard data.security.keepBackup else { return "Backups are off" }
        guard let saved = isPrimary ? data.backupSavedAt : facadeBackupAt else { return "Not saved yet" }
        let seconds = Int(Date().timeIntervalSince(saved))
        if seconds < 60 { return "Saved just now" }
        if seconds < 3600 { return "Saved \(seconds / 60) min ago" }
        if seconds < 86400 { return "Saved \(seconds / 3600) h ago" }
        return "Saved \(seconds / 86400) d ago"
    }

    /// The switch in Settings. Off also takes the copy off the relay.
    func setKeepBackup(_ on: Bool) {
        data.security.keepBackup = on
        if on {
            data.backupDeleteOwed = nil
            scheduleBackup(after: 0...5)
        } else {
            backupTask?.cancel()
            backupTask = nil
            data.backupSavedAt = nil
            data.backupDigest = nil
            data.backupDeleteOwed = true
            backupDeleteTried = .distantPast
            eraseOwedBackup()
        }
        save()
    }

    /// With backups off, the relay's copy is asked to go until the relay has said it is gone: once is not enough when
    /// the phone was offline or the relay didn't answer. Tried at unlock and every few minutes while open.
    func eraseOwedBackup() {
        guard data.backupDeleteOwed == true, !data.security.keepBackup, isPrimary, phase == .unlocked, !backupDeleting,
              let identity, Date().timeIntervalSince(backupDeleteTried) >= 300 else { return }
        backupDeleting = true
        backupDeleteTried = Date()
        Task { [weak self] in
            let done = (try? await self?.deleteBackup(of: identity)) != nil
            guard let self else { return }
            self.backupDeleting = false
            guard done, self.identity?.fingerprint == identity.fingerprint, !self.data.security.keepBackup else { return }
            self.data.backupDeleteOwed = nil
            self.save()
        }
    }

    /// `label | backup key | ts`, plus the contents' hash for an upload, signed with the backup key.
    /// The delete-only token for the relay backup: made from the panic landing account's seed, so the panic passcode
    /// (which opens that account and nothing real) can work it out without holding any key to the real account. It
    /// can erase the backup and do nothing else with it.
    static func forgetToken(landingSeed: Data) -> Data {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: landingSeed), info: Data("pulshade.backup.forget.v1".utf8),
                               outputByteCount: 32).bytes
    }

    /// After the panic passcode: asks the relay to erase the real account's backup, trying again at each unlock
    /// until it has answered.
    func forgetPendingBackup() async {
        guard let key = data.pendingBackupForget, let seed = identity?.seed, let client = client(nil, lane: "backup") else { return }
        guard let status = try? await client.forgetBackup(key: key, token: Self.forgetToken(landingSeed: seed)) else { return }
        // 410: nothing to erase. 404 would be a relay that doesn't know this yet, so it is tried again later.
        if (200..<300).contains(status) || status == 410 || status == 401 {
            data.pendingBackupForget = nil
            save()
        }
    }

    func backupProof(_ label: String, _ identity: Identity, body: Data? = nil) -> (key: Data, sig: Data, ts: UInt64) {
        let signer = identity.backupSigningKey
        let key = signer.publicKey.rawRepresentation
        let ts = UInt64(RelayClock.now.timeIntervalSince1970)
        var message = Data(label.utf8) + key + withUnsafeBytes(of: ts.bigEndian) { Data($0) }
        if let body { message += Data(SHA256.hash(data: body)) }
        return (key, (try? signer.signature(for: message)) ?? Data(), ts)
    }

    /// Sends everything waiting, retrying briefly. Throws if the relay can't be reached.
    private func sendEverything() async throws {
        for _ in 0..<20 {
            await flush()
            if data.outbox.isEmpty { return }
            try? await Task.sleep(for: .milliseconds(250))
        }
        throw LeaveError.offline
    }

    /// Someone erased their account: they, their chats, messages, stories and requests all go.
    func eraseTraces(of fp: String) {
        for story in data.stories where story.author == fp { deleteStoredMedia(in: story) }
        for convo in data.conversations {
            deleteStoredMedia(in: convo.messages.filter { $0.sender == fp })
        }
        withAnimation(.snappy) {
            data.requests.removeAll { $0.fingerprint == fp }
            data.stories.removeAll { $0.author == fp }
            data.conversations.removeAll { ($0.kind == .direct && $0.members == [fp]) || $0.owner == fp }
            // Every chat, not just ones they're still in: leaving first doesn't keep their messages behind.
            for i in data.conversations.indices {
                data.conversations[i].messages.removeAll { $0.sender == fp }
                forgetPins(at: i)
                // Their reactions, their answers to polls, and the quotes of their words in replies.
                for m in data.conversations[i].messages.indices {
                    data.conversations[i].messages[m].reactions[fp] = nil
                    if data.conversations[i].messages[m].poll?.votes[fp] != nil { data.conversations[i].messages[m].poll?.votes[fp] = nil }
                    if data.conversations[i].messages[m].reply?.author == fp { data.conversations[i].messages[m].reply = nil }
                }
                data.conversations[i].members.removeAll { $0 == fp }
                data.conversations[i].admins.removeAll { $0 == fp }
                data.conversations[i].mods.removeAll { $0 == fp }
            }
            data.contacts.removeAll { $0.fingerprint == fp && !$0.isSelf }
        }
        save()
    }
}

// MARK: - Reports

extension AppModel {
    enum ReportError: Error { case notSetUp, unreachable, outOfDate }

    /// Sends a report to the Pulshade team, sealed to the admin app's keys so the relay can't read it. The relay
    /// says where the admin app's mailbox is, but only an address signed by the admin key built into the app is used.
    /// It's sent from a throwaway identity, so the report says nothing about who you are unless you add your
    /// @handle.
    ///
    /// It is sealed to an X25519 key and an ML-KEM-768 key together (`ReportSeal`), and only to both: a mailbox
    /// without an ML-KEM key the admin key signed (one from an admin app from before, or with the key taken off on
    /// the way) gets nothing, and the report fails as "not set up" instead of going out under the X25519 key alone.
    ///
    /// The mailbox carries the date the admin app published it, under the same signature. This device remembers the
    /// newest it has seen (`AppData.reportsIssued`, kept up to date once a day by `noteReportsMailbox`) and sends
    /// nothing to an older one, nor to one older than `ReportInbox.life` (`outOfDate`). A relay that goes back to a
    /// mailbox the admin app has replaced is refused once this device has seen the new one, and in any case once the
    /// old one is that old.
    /// Once a day, with the announcements: reads the reports mailbox the relay hands out and remembers when the newest
    /// genuine one was published, so this device knows of a replaced mailbox before it ever sends a report.
    func noteReportsMailbox(with client: RelayClient) async {
        guard phase == .unlocked, Date().timeIntervalSince(data.reportsCheckedAt ?? .distantPast) >= 86_400 else { return }
        let inbox: ReportInbox?
        do { inbox = try await client.reportInbox() } catch { return }
        guard phase == .unlocked else { return }
        data.reportsCheckedAt = Date()
        if let issued = inbox?.sealingKeys(adminKey: Self.adminKey)?.issued, ReportInbox.isCurrent(issued, newest: data.reportsIssued),
           issued > (data.reportsIssued ?? 0) {
            data.reportsIssued = issued
        }
        save()
    }

    func report(subjectKey: Data, handle: String?, name: String, reason: String, details: String,
                includeHandle: Bool = false) async throws {
        guard identity != nil, let client = client(nil, lane: "report") else { throw ReportError.unreachable }
        let inbox: ReportInbox?
        do { inbox = try await client.reportInbox() } catch { throw ReportError.unreachable }
        guard let inbox, let keys = inbox.sealingKeys(adminKey: Self.adminKey), let sendID = Data(base64Encoded: inbox.sendID)
        else { throw ReportError.notSetUp }
        guard ReportInbox.isCurrent(keys.issued, newest: data.reportsIssued) else { throw ReportError.outOfDate }
        if keys.issued > (data.reportsIssued ?? 0) { data.reportsIssued = keys.issued }
        let card = ReportCard(subjectKey: subjectKey, subjectHandle: handle, subjectName: String(name.prefix(64)),
                              reason: reason, details: String(details.prefix(1000)),
                              reporterHandle: includeHandle ? activeProfile.handle : nil)
        let blob = try ReportSeal.seal(card, to: keys.agreement, kem: keys.kem)
        data.outbox.append(Outgoing(sendID: sendID, blob: blob, relay: nil))
        save()
        await flush()
    }

}

// MARK: - Calls

/// A call ringing or in progress: who with, which of your personas, and how far it's got.
struct ActiveCall: Equatable {
    enum Phase: Equatable { case ringing, connecting, live(since: Date) }
    var invite: CallInvite
    var peer: String
    var persona: UUID?
    var outgoing: Bool
    var phase: Phase
    var muted = false
    var speaker = false
}

extension AppModel {
    /// Rings someone. Their devices all ring; the first to pick up gets the call.
    func startCall(with fingerprint: String, persona: UUID?) {
        guard call == nil, let contact = contact(fingerprint, in: persona), !contact.hidden else { return }
        guard !microphoneRefused else { callProblem = Self.microphoneOff; return }
        VoicePlayer.shared.stop()
        let invite = CallInvite(id: UUID(), room: .random(32), key: .random(32))
        call = ActiveCall(invite: invite, peer: fingerprint, persona: persona, outgoing: true, phase: .ringing,
                          speaker: true)
        enqueue(.callOffer(invite), to: contact)
        save()
        kick()
        // Wait in the room so the audio can start the moment they answer.
        connectCall()
        // The caller hears Pulshade's ringing until they pick up.
        callMedia?.setRinging(true)
        // Long enough for a locked phone to be answered, unlocked and to fetch the call over Tor.
        ringFor(seconds: 90, else: "No answer")
    }

    func answerCall() {
        guard var current = call, !current.outgoing, current.phase == .ringing,
              let contact = contact(current.peer, in: current.persona) else { return }
        // Without the microphone they would hear nothing: the call is turned down, and why is said.
        guard !microphoneRefused else { declineCall(); callProblem = Self.microphoneOff; return }
        VoicePlayer.shared.stop()
        current.phase = .connecting
        call = current
        connectWithin(seconds: 60)
        #if os(iOS)
        CallRinger.shared.answeredInApp()
        #endif
        enqueue(.callAnswer(id: current.invite.id, accepted: true), to: contact)
        save()
        kick()
        connectCall()
    }

    func declineCall() {
        guard let current = call, !current.outgoing, current.phase == .ringing else { return }
        if let contact = contact(current.peer, in: current.persona) {
            enqueue(.callAnswer(id: current.invite.id, accepted: false), to: contact)
        }
        noteCall("Declined call", current)
        stopCall()
        save()
        kick()
    }

    /// Hangs up, or stops ringing someone.
    func hangUp() {
        guard let current = call else { return }
        if current.outgoing, current.phase == .ringing {
            endCall(note: "Cancelled call", tell: true)
        } else if !current.outgoing, current.phase == .ringing {
            declineCall()
        } else {
            endCall(note: nil, tell: true)
        }
    }

    func toggleMute() {
        guard var current = call else { return }
        current.muted.toggle()
        call = current
        callMedia?.muted = current.muted
    }

    func toggleSpeaker() {
        guard var current = call else { return }
        current.speaker.toggle()
        call = current
        callMedia?.setSpeaker(current.speaker)
    }

    /// The iPhone is at your ear: the earpiece, whatever the speaker button says. Away again, back as it was.
    func heldToEar(_ near: Bool) {
        guard let current = call else { return }
        callMedia?.setSpeaker(near ? false : current.speaker)
    }

    /// The other side's connection, for tests: what arrived, and a way to send without a microphone.
    var callMediaForTests: CallMedia? { callMedia }

    fileprivate func receiveCall(_ invite: CallInvite, from sender: Contact) {
        guard invite.room.count == 32, invite.key.count == 32 else { return }
        #if os(iOS)
        if CallRinger.shared.consumeEarlyDecline() {
            // Already declined on the call screen, before this arrived.
            enqueue(.callAnswer(id: invite.id, accepted: false), to: sender)
            kick()
            return
        }
        #endif
        guard call == nil else {
            // Already on a call: busy.
            enqueue(.callAnswer(id: invite.id, accepted: false), to: sender)
            return
        }
        call = ActiveCall(invite: invite, peer: sender.fingerprint, persona: sender.persona, outgoing: false, phase: .ringing,
                          speaker: true)
        let name = data.security.notificationContent == .hidden ? "PULSHADE" : sender.displayName
        var onCallScreen = false
        #if os(iOS)
        // The system's call screen, when the call push put it up, learns who's calling.
        onCallScreen = CallRinger.shared.inviteArrived(id: invite.id, name: name)
        #endif
        if data.security.notifications && !onCallScreen {
            Notifier.shared.post((name, "Incoming call"), conversation: UUID(), sound: data.security.notificationSound, hidden: data.security.notificationContent == .hidden)
        }
        // The caller's own timer decides first; this only covers a caller who never says they've gone. Not for a call
        // already answered on the system's screen, which has the timer of one being connected.
        if call?.phase == .ringing { ringFor(seconds: 120, else: "Missed call") }
    }

    fileprivate func callAnswered(_ id: UUID, accepted: Bool, by sender: Contact) {
        guard var current = call, current.invite.id == id, current.outgoing, current.phase == .ringing,
              current.peer == sender.fingerprint, current.persona == sender.persona else { return }
        callTimeout?.cancel()
        guard accepted else {
            endCall(note: "Declined", tell: false)
            return
        }
        callMedia?.setRinging(false)
        current.phase = .connecting
        call = current
        connectWithin(seconds: 60)
    }

    /// Whether Pulshade has been refused the microphone (not merely never asked).
    private var microphoneRefused: Bool { callAudio && AVAudioApplication.shared.recordPermission == .denied }
    private static let microphoneOff = "PULSHADE isn't allowed to use the microphone, so they wouldn't hear you. Allow it in Settings, then call again."

    /// Opens the room on the relay. The call goes live when the other side is first heard.
    private func connectCall() {
        guard let current = call else { return }
        guard let relay = reachable(contact(current.peer, in: current.persona)?.relay) else { return }
        let media = CallMedia(relay: relay, invite: current.invite, caller: current.outgoing, withAudio: callAudio) { [weak self] event in
            guard let self, self.call?.invite.id == current.invite.id else { return }
            switch event {
            case .peerHeard:
                guard var live = self.call, live.phase != .ringing || live.outgoing else { return }
                if case .live = live.phase { return }
                self.callMedia?.setRinging(false)
                live.phase = .live(since: Date())
                self.call = live
            case .closed:
                // The other side left the room, or the connection dropped.
                self.endCall(note: self.call?.phase == .connecting || self.call?.phase == .ringing ? "Call failed" : nil, tell: true)
            }
        }
        callMedia = media
        media?.setSpeaker(current.speaker)
        // Joining the room a random moment later keeps the relay from pairing the room with the message that
        // rang, or with whoever fetched it.
        let wait = trafficShaping ? Double.random(in: 0.5...2.5) : 0
        Task {
            // Ask for the microphone first: without it the call would carry silence.
            if self.callAudio, !(await AVAudioApplication.requestRecordPermission()) {
                guard self.callMedia === media, self.call?.invite.id == current.invite.id else { return }
                self.endCall(note: "Call failed", tell: true)
                self.callProblem = Self.microphoneOff
                return
            }
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            guard self.callMedia === media else { return }
            media?.start()
        }
    }

    private func ringFor(seconds: Int, else note: String) {
        callTimeout?.cancel()
        let id = call?.invite.id
        callTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, let current = self.call, current.invite.id == id, current.phase == .ringing else { return }
            self.endCall(note: note, tell: current.outgoing)
        }
    }

    /// Answered: how long the two sides have to hear each other. Without a limit, a phone that died between answering and
    /// joining left this one on "Connecting…" for good, with the microphone on and the auto-lock held off.
    private func connectWithin(seconds: Int) {
        callTimeout?.cancel()
        let id = call?.invite.id
        callTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, let current = self.call, current.invite.id == id, current.phase == .connecting else { return }
            self.endCall(note: "Call failed", tell: true)
        }
    }

    /// Ends the call, notes it in the chat and, if asked, tells the other side.
    private func endCall(note: String?, tell: Bool) {
        guard let current = call else { return }
        if tell, let contact = contact(current.peer, in: current.persona) {
            enqueue(.callEnd(id: current.invite.id), to: contact)
            kick()
        }
        if let note {
            noteCall(note, current)
        } else if case let .live(since) = current.phase {
            let length = Duration.seconds(Int(Date().timeIntervalSince(since)))
            noteCall("\(current.outgoing ? "Outgoing" : "Incoming") call · \(length.formatted(.time(pattern: .minuteSecond)))", current)
        } else {
            noteCall(current.outgoing ? "Cancelled call" : "Missed call", current)
        }
        stopCall()
        save()
    }

    /// Drops the call and its connection without a word to anyone.
    private func stopCall() {
        callTimeout?.cancel()
        callMedia?.stop()
        callMedia = nil
        #if os(iOS)
        CallRinger.shared.callEnded(missed: call?.phase == .ringing)
        #endif
        call = nil
    }

    /// "Missed call", "Outgoing call · 4:12" and so on, as a note in your chat with them.
    private func noteCall(_ text: String, _ current: ActiveCall) {
        let note = Message(sender: "system", text: "📞 \(text)", status: .delivered)
        if let i = data.conversations.firstIndex(where: { $0.kind == .direct && $0.members == [current.peer] && $0.persona == current.persona }) {
            withAnimation(.snappy) { data.conversations[i].messages.append(note) }
        } else if let contact = contact(current.peer, in: current.persona) {
            let convo = startConversation(kind: .direct, title: contact.displayName, members: [current.peer], persona: .some(current.persona))
            if let i = index(of: convo.id) { data.conversations[i].messages.append(note) }
        }
    }
}

extension AppModel {
    /// What a web link stands for, opened as its own link would be. Each waits on its screen while Pulshade is locked; a
    /// short link is looked up once Pulshade is open (`openedShort`).
    func openTarget(_ target: WebLinks.Target) {
        switch target {
        case let .name(handle, check): openedKeyCheck = check; openedHandle = handle
        case let .group(code): openedGroupLink = OpenedGroupLink(code: code)
        case let .invite(code): openedCode = code
        case let .chat(link): openedCode = link.link
        case let .short(code): openedShort = code
        }
    }

    /// Text pasted in by hand (an invite link copied on the web page before Pulshade was installed, say): the first
    /// word of it that is a Pulshade link is opened as if it had been tapped. False when none is.
    func openPasted(_ text: String) -> Bool {
        for word in text.split(whereSeparator: \.isWhitespace).prefix(50) {
            guard word.utf8.count <= 4096, let url = URL(string: String(word)) else { continue }
            if WebLinks.parse(url) != nil || Self.isAppLink(url) {
                open(url)
                return true
            }
        }
        return false
    }

    /// A pulshade:// link with something after it.
    static func isAppLink(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "pulshade" && url.host()?.isEmpty == false
    }

    /// A pulshade:// link opened from outside: a profile link goes to Contacts, anything else to the scan screen.
    /// Both wait there while Pulshade is locked.
    func open(_ url: URL) {
        // A web link (`https://<domain>/name` or `/+code`): the same as the pulshade:// link it stands for.
        if let target = WebLinks.parse(url) {
            openTarget(target)
            return
        }
        guard url.scheme?.lowercased() == "pulshade" else { return }
        // `pulshade://i/<letters>`, the pulsh.me page's Open button for a short link.
        if url.host()?.lowercased() == "i", url.pathComponents.count == 2, let short = ShortCode(url.lastPathComponent) {
            openedShort = short
        } else if let code = GroupLinkCode(url.absoluteString) {
            openedGroupLink = OpenedGroupLink(code: code)
        } else if let link = DirectoryProfile.handle(fromLink: url) {
            openedKeyCheck = link.keyCheck
            openedHandle = link.handle
        } else {
            openedCode = url.absoluteString
        }
    }
}


/// What the persona-switch animation shows: who you have just become.
struct PersonaFlash: Identifiable, Equatable {
    let id = UUID()
    var name: String
    var avatar: Data?
    var seed: String
    var isMain: Bool
}
