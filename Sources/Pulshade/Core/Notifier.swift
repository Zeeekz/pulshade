import Foundation
import UserNotifications

/// Notifications for new messages.
///
/// The system stores notification text in its own database, outside Pulshade's encryption, so by
/// default a notification only says "New message". One notification per chat is kept and
/// replaced, and all of them are cleared when Pulshade locks.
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

    func post(_ content: (title: String, body: String), conversation: UUID, sound: Bool, tone: MessageTone = .standard) {
        guard let center else { return }
        let note = UNMutableNotificationContent()
        note.title = content.title
        note.body = content.body
        note.threadIdentifier = conversation.uuidString
        note.userInfo = ["conversation": conversation.uuidString]
        if sound {
            if let name = tone.fileName {
                MessageTone.install()
                note.sound = UNNotificationSound(named: UNNotificationSoundName(name))
            } else {
                note.sound = .default
            }
        }
        // Same identifier per chat: a new message replaces the old banner instead of piling up.
        center.add(UNNotificationRequest(identifier: conversation.uuidString, content: note, trigger: nil))
    }

    func clear(_ conversation: UUID) {
        center?.removeDeliveredNotifications(withIdentifiers: [conversation.uuidString])
    }

    /// Removes the "New message" banners Apple delivered while the phone was locked.
    func clearWakeBanners() async {
        guard let center else { return }
        let delivered = await center.deliveredNotifications()
        let ids = delivered.filter { $0.request.trigger is UNPushNotificationTrigger }.map(\.request.identifier)
        center.removeDeliveredNotifications(withIdentifiers: ids + [Self.standInID])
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
        note.threadIdentifier = "pulshade"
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
        DispatchQueue.main.async {
            if let raw, let id = UUID(uuidString: raw) { MainActor.assumeIsolated { Notifier.shared.onOpen?(id) } }
            completionHandler()
        }
    }
}
