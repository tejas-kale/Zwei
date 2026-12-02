import CloudKit
import Foundation
import os
import UserNotifications

/// Fetches the encrypted Post when possible. The notification already contains a safe fallback title.
final class NotificationService: UNNotificationServiceExtension, @unchecked Sendable {
    private let logger = Logger(subsystem: "com.tejaskale.zwei", category: "NotificationService")
    private let lock = NSLock()
    private var completion: ((UNNotificationContent) -> Void)?
    private var fallback: UNNotificationContent?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        lock.withLock {
            completion = contentHandler
            fallback = request.content
        }
        #if ZWEI_CLOUDKIT
            guard let notification = CKQueryNotification(fromRemoteNotificationDictionary: request.content.userInfo),
                  let recordID = notification.recordID else {
                logger.info("No CloudKit query record ID; using fallback")
                finish(request.content)
                return
            }
            CKContainer(identifier: "iCloud.com.tejaskale.zwei").privateCloudDatabase.fetch(withRecordID: recordID) { [weak self] record, error in
                guard let self else { return }
                guard let original = self.lock.withLock({ self.fallback }) else { return }
                guard error == nil, let text = record?.encryptedValues["text"] as? String,
                      let line = text.split(whereSeparator: \.isNewline).first,
                      let content = original.mutableCopy() as? UNMutableNotificationContent else {
                    self.logger.info("Post fetch or decrypt failed; using fallback")
                    self.finish(original)
                    return
                }
                content.body = String(line)
                self.logger.info("Fetched and decrypted Post first line")
                self.finish(content)
            }
        #else
            logger.info("CloudKit disabled; using fallback")
            finish(request.content)
        #endif
    }

    override func serviceExtensionTimeWillExpire() {
        if let fallback = lock.withLock({ fallback }) { finish(fallback) }
    }

    private func finish(_ content: UNNotificationContent) {
        let handler = lock.withLock {
            let handler = completion
            completion = nil
            return handler
        }
        handler?(content)
    }
}
