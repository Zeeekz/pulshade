import Foundation
import UserNotifications

/// Notifications for new messages.
///
/// The system stores notification text in its own database, outside Pulshade's encryption, so by
/// default a notification only says "New message". One notification per chat is kept and
/// replaced, and all of them are cleared when Pulshade locks.
///
/// The system keeps more than the text there: the notification's own name, the thread it is grouped under and
/// anything attached for the tap. With the "New message" setting none of those names the chat either (`address`);
/// which chat a notification was for is then remembered in memory only.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()

    /// Called with the conversation id when someone clicks a notification.
    var onOpen: ((UUID) -> Void)?

    private var center: UNUserNotificationCenter? {
        // Notifications need a real .app bundle; tests and `swift run` would crash asking for one.
        Bundle.main.bundleURL.pathExtension == "app" ? .current() : nil
    }

    func attach() {
        center?.delegate = self
    }

    func start() {
        center?.delegate = self
        MessageTone.install()
        center?.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    /// The thread every notification that hides its chat goes under: the same one as the stand-in banner.
    static let hiddenThread = "pulshade"

    /// The random name each chat's hidden notification goes by, for as long as Pulshade runs. Memory only.
    private var hiddenNames: [UUID: String] = [:]
    private var hiddenChats: [String: UUID] = [:]
    /// The chats in `hiddenNames`, oldest first. A notification that belongs to no chat (an incoming call) is posted
    /// under an id of its own each time, so the oldest are dropped past `hiddenLimit`; a banner whose name was
    /// dropped is cleared like one left from before Pulshade was closed (`clearWakeBanners`).
    private var hiddenOrder: [UUID] = []
    static let hiddenLimit = 200

    /// The name the Announcements chat's hidden notification always goes by. Announcements are public and the same
    /// for everyone, and the banner already says "New announcement", so the name gives nothing more away; fixed, it
    /// can be taken down after Pulshade was closed in between (an announcement taken back, found by a later wake).
    static let hiddenAnnouncementID = "pulshade-announcement"

    /// How a notification is named, grouped and tied to its chat in the system's database.
    struct Address: Equatable {
        var identifier: String
        var thread: String
        var userInfo: [String: String]
    }

    /// With the "New message" setting (`hidden`), a notification shows nothing of its chat, and nothing it is filed
    /// under may either: the chat's id used to be its name, its thread and its tap target, in the system's database
    /// for whoever reads that. A hidden one gets a random name (the same one while Pulshade runs, so a new message
    /// still replaces the chat's banner rather than piling up), one thread shared by all, and nothing attached. Which
    /// chat a name stands for is kept here, in memory: after Pulshade has been closed, tapping an old banner just
    /// opens the app. With a setting that shows the chat's name anyway, the id stays, and with it the grouping by chat.
    func address(for conversation: UUID, hidden: Bool) -> Address {
        guard hidden else {
            return Address(identifier: conversation.uuidString, thread: conversation.uuidString,
                           userInfo: ["conversation": conversation.uuidString])
        }
        if let name = hiddenNames[conversation] {
            // Used again: the last to be dropped.
            if let i = hiddenOrder.firstIndex(of: conversation) { hiddenOrder.append(hiddenOrder.remove(at: i)) }
            return Address(identifier: name, thread: Self.hiddenThread, userInfo: [:])
        }
        let name = conversation == Conversation.announcementsID ? Self.hiddenAnnouncementID : Data.random(16).hex
        hiddenNames[conversation] = name
        hiddenChats[name] = conversation
        hiddenOrder.append(conversation)
        while hiddenOrder.count > Self.hiddenLimit {
            let oldest = hiddenOrder.removeFirst()
            if let gone = hiddenNames.removeValue(forKey: oldest) { hiddenChats[gone] = nil }
        }
        return Address(identifier: name, thread: Self.hiddenThread, userInfo: [:])
    }

    /// The chat a tapped notification was for: the one attached to it, or the one its random name stands for.
    func conversation(identifier: String, attached: String?) -> UUID? {
        attached.flatMap(UUID.init(uuidString:)) ?? hiddenChats[identifier]
    }

    /// Every name a chat's notification may be under, for taking it down.
    func identifiers(for conversation: UUID) -> [String] {
        if conversation == Conversation.announcementsID { return [conversation.uuidString, Self.hiddenAnnouncementID] }
        return [conversation.uuidString] + (hiddenNames[conversation].map { [$0] } ?? [])
    }

    #if DEBUG
    /// Tests only: how many hidden names are remembered.
    var hiddenCountForTests: Int { hiddenNames.count }
    #endif

    private func forgetHiddenNames() {
        hiddenNames = [:]
        hiddenChats = [:]
        hiddenOrder = []
    }

    func post(_ content: (title: String, body: String), conversation: UUID, sound: Bool, tone: MessageTone = .standard,
              hidden: Bool) {
        guard let center else { return }
        let address = address(for: conversation, hidden: hidden)
        let note = UNMutableNotificationContent()
        note.title = content.title
        note.body = content.body
        note.threadIdentifier = address.thread
        note.userInfo = address.userInfo
        if sound {
            if let name = tone.fileName {
                MessageTone.install()
                note.sound = UNNotificationSound(named: UNNotificationSoundName(name))
            } else {
                note.sound = .default
            }
        }
        // Same identifier per chat: a new message replaces the old banner instead of piling up.
        center.add(UNNotificationRequest(identifier: address.identifier, content: note, trigger: nil))
    }

    func clear(_ conversation: UUID) {
        center?.removeDeliveredNotifications(withIdentifiers: identifiers(for: conversation))
    }

    /// Removes the "New message" banners Apple delivered while the phone was locked, and hidden banners left from
    /// before Pulshade was last closed: nothing remembers which chat those were for, so reading the chat can't take
    /// them down, and with Pulshade open they have done their job.
    func clearWakeBanners() async {
        guard let center else { return }
        let delivered = await center.deliveredNotifications()
        let ids = delivered.filter { $0.request.trigger is UNPushNotificationTrigger }.map(\.request.identifier)
        let orphans = delivered.map(\.request).filter {
            Self.isOrphan(identifier: $0.identifier, thread: $0.content.threadIdentifier, known: hiddenChats.keys)
        }.map(\.identifier)
        center.removeDeliveredNotifications(withIdentifiers: ids + orphans + [Self.standInID])
    }

    /// Whether a delivered notification is a hidden one no chat is remembered for.
    static func isOrphan(identifier: String, thread: String, known: some Collection<String>) -> Bool {
        thread == hiddenThread && identifier != standInID && !known.contains(identifier)
    }

    /// Apple's banners only, leaving Pulshade's own stand-in: for a push that came after the stand-in had gone up.
    func clearLatePushBanners() async {
        guard let center else { return }
        let ids = await center.deliveredNotifications().filter { $0.request.trigger is UNPushNotificationTrigger }.map(\.request.identifier)
        if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
    }

    /// Whether one of Apple's "New message" banners has arrived since `since`.
    func wakeBannerArrived(since: Date) async -> Bool {
        guard let center else { return true }
        return await center.deliveredNotifications().contains { $0.request.trigger is UNPushNotificationTrigger && $0.date >= since }
    }

    /// The banner Apple's push should have put up and didn't: the same words, from Pulshade itself. One at a time.
    static let standInID = "pulshade-wake-stand-in"
    func postStandIn(sound: Bool, tone: MessageTone) {
        guard let center else { return }
        let note = UNMutableNotificationContent()
        note.title = "PULSHADE"
        note.body = "New message"
        note.threadIdentifier = Self.hiddenThread
        if sound {
            if let name = tone.fileName {
                MessageTone.install()
                note.sound = UNNotificationSound(named: UNNotificationSoundName(name))
            } else {
                note.sound = .default
            }
        }
        center.add(UNNotificationRequest(identifier: Self.standInID, content: note, trigger: nil))
    }

    func clearAll() {
        center?.removeAllDeliveredNotifications()
        center?.removeAllPendingNotificationRequests()
        forgetHiddenNames()
    }

    /// What a notification says, given the privacy setting.
    static func content(for message: Message, in conversation: Conversation, sender: String,
                        style: NotificationContent) -> (title: String, body: String) {
        switch style {
        case .hidden:
            return ("PULSHADE", "New message")
        case .name:
            return (title(conversation, sender: sender), message.mentionsMe ? "Mentioned you" : "New message")
        case .full:
            let body: String
            if let poll = message.poll { body = poll.card.summary }
            else if message.voice != nil { body = "🎤 Voice note" }
            else if !message.text.isEmpty { body = String(message.text.prefix(200)) }
            else if message.isVideo { body = "🎥 Video" }
            else if message.image != nil || message.imageFile != nil { body = "📷 Photo" }
            else { body = "New message" }
            let prefix = message.mentionsMe ? "\(sender) mentioned you: " : conversation.kind == .group ? "\(sender): " : ""
            return (title(conversation, sender: sender), prefix + body)
        }
    }

    private static func title(_ conversation: Conversation, sender: String) -> String {
        conversation.kind == .direct ? sender : conversation.title
    }

    // MARK: UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification)
        async -> UNNotificationPresentationOptions {
        // A wake-up push arriving while Pulshade is open is redundant: the app fetches the mail itself.
        if notification.request.trigger is UNPushNotificationTrigger { return [] }
        return [.banner, .sound, .list]
    }

    /// Finishes on the main thread: UIKit aborts the app if the completion of a tapped notification arrives from
    /// a background one while the app is being brought forward.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping @Sendable () -> Void) {
        let raw = response.notification.request.content.userInfo["conversation"] as? String
        let name = response.notification.request.identifier
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                // A hidden banner from before Pulshade was last closed names no chat: the app just opens.
                if let id = Notifier.shared.conversation(identifier: name, attached: raw) { Notifier.shared.onOpen?(id) }
            }
            completionHandler()
        }
    }
}
