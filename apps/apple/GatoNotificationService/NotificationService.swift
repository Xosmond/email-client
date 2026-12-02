import GatoCore
import UserNotifications

/// Notification Service Extension.
///
/// - Groups alerts per account+mailbox (`thread-id` = `<acct>:<mbox>`), and sets the account
///   label as summary argument ("3 más de Trabajo").
/// - Reads the shared DB (App Group, Data Protection: until first unlock) read-only to label the
///   alert with the local account name. It deliberately does NOT add sender/subject from the local
///   DB: the preview mode (full/sender/none) chosen on the Relay screen also governs what the
///   lock screen shows.
/// - Leaves the relay's test notification and anything without `acct` untouched.
final class NotificationService: UNNotificationServiceExtension {
    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        guard let route = NotificationRoute(userInfo: request.content.userInfo),
              let content = request.content.mutableCopy() as? UNMutableNotificationContent else {
            contentHandler(request.content)
            return
        }
        content.threadIdentifier = route.threadIdentifier
        content.targetContentIdentifier = "\(route.accountID):\(route.mailbox):\(route.uidValidity):\(route.uid)"
        if let store = MailStore.openReadOnly(), let account = try? store.account(id: route.accountID) {
            content.subtitle = account.label
            content.summaryArgument = account.label
        } else if !request.content.subtitle.isEmpty {
            content.summaryArgument = request.content.subtitle
        }
        contentHandler(content)
    }

    override func serviceExtensionTimeWillExpire() {
        // Nothing slow happens in didReceive; the original content has already been delivered.
    }
}
