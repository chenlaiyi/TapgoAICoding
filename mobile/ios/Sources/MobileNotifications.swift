import Combine
import UIKit
import UserNotifications

/// Local alerts for a finished turn, a pending decision, or a failed turn, plus tap-to-open routing.
@MainActor
final class MobileNotifications: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    /// Preference shared with the Remote settings toggle.
    static let enabledKey = "mobile.notifications.enabled"
    static let shared = MobileNotifications()

    /// Destination to consume at the app root when a delivered notification is tapped.
    @Published private(set) var pendingDestination: MobileNotificationDestination?

    private let center = UNUserNotificationCenter.current()

    private override init() {
        super.init()
        center.delegate = self
    }

    /// Asks for alert and sound permission.
    /// - Returns: whether the person allowed notifications.
    func requestAuthorization() async -> Bool {
        (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }

    /// Takes the route once so a Mac switch cannot hand it to the previous home view.
    func consumeDestination() -> MobileNotificationDestination? {
        defer { pendingDestination = nil }
        return pendingDestination
    }

    /// Posts one alert when the app is not in front, if the preference and system permission allow it.
    /// - Parameters:
    ///   - title: alert title.
    ///   - body: alert body.
    ///   - destination: paired computer, conversation, and optional pending request the alert opens.
    ///   - timeSensitive: elevates approval and failure alerts so Focus modes do not bury them.
    func post(title: String, body: String, destination: MobileNotificationDestination, timeSensitive: Bool = false) async {
        guard UserDefaults.standard.bool(forKey: Self.enabledKey) else { return }
        guard UIApplication.shared.applicationState != .active else { return }
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if timeSensitive {
            content.interruptionLevel = .timeSensitive
        }
        content.userInfo = destination.userInfo
        if let computerID = destination.computerID {
            content.threadIdentifier = "\(computerID) \(destination.sessionID)"
        }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        try? await center.add(request)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if let destination = MobileNotificationDestination(userInfo: response.notification.request.content.userInfo) {
            Task { @MainActor in
                MobileNotifications.shared.pendingDestination = destination
            }
        }
        completionHandler()
    }
}
