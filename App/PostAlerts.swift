import Foundation
import os
import UserNotifications
import ZweiDomain
#if os(macOS)
    import CoreGraphics
#elseif os(iOS)
    import UIKit
#endif
#if ZWEI_CLOUDKIT
    import CloudKit
    import ZweiSource
#endif

/// The platform boundary for Post alerts. Content stays encrypted except for the agreed fallback title.
enum PostAlerts {
    private static let logger = Logger(subsystem: "com.tejaskale.zwei", category: "PostAlerts")

    static func phonePushEnabled(for entry: SourceEntry) -> Bool {
        #if os(macOS)
            let now = Date()
            let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .null)
            return AlertPolicy.phonePushEnabled(writingDevice: .mac, macLastUsed: now.addingTimeInterval(-idle), now: now)
        #else
            return false
        #endif
    }

    @MainActor static func register() async {
        do {
            _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
            #if os(iOS) && ZWEI_CLOUDKIT
                UIApplication.shared.registerForRemoteNotifications()
                let predicate = NSPredicate(format: "kind == %@ AND phonePushEnabled == %d", "post", 1)
                let subscription = CKQuerySubscription(recordType: SourceSyncSchema.entryRecordType,
                    predicate: predicate, subscriptionID: "post-alerts-v1", options: .firesOnRecordCreation)
                subscription.zoneID = CKRecordZone.ID(zoneName: SourceSyncSchema.zoneName)
                let info = CKSubscription.NotificationInfo()
                info.alertLocalizationKey = "POST_ALERT"
                info.alertLocalizationArgs = ["alertTitle"]
                info.shouldSendMutableContent = true
                info.soundName = "default"
                subscription.notificationInfo = info
                logger.info("Registering visible Post subscription: kind = post, phonePushEnabled = 1")
                _ = try await CKContainer(identifier: SourceSyncSchema.containerIdentifier).privateCloudDatabase.save(subscription)
                logger.info("Visible Post subscription registered")
            #endif
        } catch {
            logger.error("Alert registration failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
