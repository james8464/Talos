import Foundation
import UserNotifications

final class NotificationManager {
    static let shared = NotificationManager()

    func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
    }

    func notify(title: String, body: String) {
        UNUserNotificationCenter.current().add(Self.completionRequest(title: title, body: body))
    }

    static func completionRequest(title: String, body: String) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        // AppModel plays the user's optional completion sound once, including
        // in the background. A notification must never add a second sound.
        return UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
    }
}
