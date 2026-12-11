#if os(iOS)
import UIKit

extension Notification.Name {
    /// Apple gave this phone a push token (or a new one).
    static let pulshadePushToken = Notification.Name("pulshade.push.token")
}

/// Where Apple's answer to "register me for pushes" lands. The token goes to the relay, never anywhere else.
enum Push {
    /// This phone's token, as hex, once Apple has issued it.
    nonisolated(unsafe) static var token: String?
    /// Why Apple didn't give a token, if it didn't, for the status line in Settings.
    nonisolated(unsafe) static var failure: String?

    /// A debug build is signed for Apple's sandbox, whose tokens only the sandbox accepts. TestFlight and the
    /// App Store use the real one.
    static var sandbox: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }
}

/// A little time from iOS to finish something after the app is put away (about half a minute). Ended when the work is
/// done, or by iOS when the time is up.
@MainActor
final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(named name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    /// Ended, by whoever asked for it or by iOS.
    var isOver: Bool { id == .invalid }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

final class PushDelegate: NSObject, UIApplicationDelegate {
    /// Only the system keyboard: an add-on keyboard can keep or send what is typed, the recovery code included.
    func application(_ application: UIApplication, shouldAllowExtensionPointIdentifier extensionPointIdentifier: UIApplication.ExtensionPointIdentifier) -> Bool {
        extensionPointIdentifier != .keyboard
    }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // A call push that wakes a closed app finds this ready, and the tones are where the system looks for them.
        MainActor.assumeIsolated { CallRinger.shared.start() }
        MessageTone.install()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Push.token = deviceToken.map { String(format: "%02x", $0) }.joined()
        Push.failure = nil
        NotificationCenter.default.post(name: .pulshadePushToken, object: nil)
    }

    /// The message push carries a wake-up too: if Pulshade is open behind a locked screen it fetches at once, so the
    /// message lands and the sender's second tick comes while the banner is still fresh. iOS gives about 30 seconds.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        Task { @MainActor in
            await CallRinger.shared.model?.messagePushArrived()
            completionHandler(.newData)
        }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Push.token = nil
        Push.failure = error.localizedDescription
    }
}
#endif
