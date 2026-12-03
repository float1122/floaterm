import UIKit
import UserNotifications

/// App delegate receives tokens and taps only; permission is requested from paired Settings.
final class MobileNotifications: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    static let shared = MobileNotifications()
    var token: Data?
    var route: RemoteNotificationRoute?
    var tokenChanged: ((Data) -> Void)?
    var registrationFailed: (() -> Void)?
    var tapped: ((RemoteNotificationRoute) -> Void)?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = Self.shared
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Self.shared.token = deviceToken
        Self.shared.tokenChanged?(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Self.shared.registrationFailed?()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let route = RemoteNotificationRoute(response.notification.request.content.userInfo) {
            DispatchQueue.main.async {
                Self.shared.route = route
                Self.shared.tapped?(route)
            }
        }
        completionHandler()
    }
}
