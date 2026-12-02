import Foundation
import os
import Synchronization
import UserNotifications
import ZweiDomain
#if os(macOS)
    import AppKit
    import CoreGraphics
#elseif os(iOS)
    import UIKit
#endif
#if ZWEI_CLOUDKIT
    import CloudKit
    import ZweiSource
#endif

/// Injectable notification boundary: the app model can run without contacting system notification services.
@MainActor struct PostAlertDelivery {
    var start: (PostAlertDelegate) async -> Void
    var show: (SourceEntry) async -> Void
    var update: ([SourceEntry], Int) async -> Void

    static var live: Self {
        Self(start: { delegate in
            UNUserNotificationCenter.current().delegate = delegate
            await PostAlerts.register()
        }, show: { await PostAlerts.show($0) }, update: { entries, count in
            await PostAlerts.updateBadgeAndClearAcknowledged(entries: entries, count: count)
        })
    }

    static var silent: Self { Self(start: { _ in }, show: { _ in }, update: { _, _ in }) }
}

/// The platform boundary for Post alerts. Content stays encrypted except for the agreed fallback title.
enum PostAlerts {
    static let openMainWindow = Notification.Name("Zwei.openMainWindowForPost")
    private static let phoneForeground = Mutex(false)
    static func setPhoneForeground(_ value: Bool) { phoneForeground.withLock { $0 = value } }
    static func shouldSuppressMacAlert(for entry: SourceEntry) -> Bool {
        #if os(iOS)
            phoneForeground.withLock { $0 }
        #else
            false
        #endif
    }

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

    @MainActor static func show(_ post: SourceEntry) async {
        #if os(macOS)
            let foreground = NSApp.isActive
        #else
            let foreground = UIApplication.shared.applicationState == .active
        #endif
        guard AlertPolicy.shouldShowBanner(isPost: post.kind == .post, isForeground: foreground) else { return }
        #if os(iOS) && ZWEI_CLOUDKIT
            let macLastUsed = await lastMacActivity()
            guard AlertPolicy.phoneLocalAlert(macLastUsed: macLastUsed, now: Date()) else { return }
        #endif
        let content = UNMutableNotificationContent()
        content.title = AlertPolicy.title(workflowName: post.post?.workflowName,
            isFailure: post.post?.isFailure ?? false, hasProposal: post.post?.hasProposal ?? false)
        content.sound = .default
        content.userInfo = ["postID": post.id.description]
        do {
            try await UNUserNotificationCenter.current().add(UNNotificationRequest(
                identifier: "post.\(post.id)", content: content, trigger: nil))
        } catch { logger.error("Local Post alert failed: \(error.localizedDescription, privacy: .public)") }
    }

    @MainActor static func updateBadgeAndClearAcknowledged(entries: [SourceEntry], count: Int? = nil) async {
        let timeline = ChatTimeline(entries)
        let knownPosts = timeline.entries.filter { $0.kind == .post }
        let pending = Set(knownPosts.filter { timeline.isUnacknowledgedPost($0) }.map { $0.id.description })
        let known = Set(knownPosts.map { $0.id.description })
        let center = UNUserNotificationCenter.current()
        try? await center.setBadgeCount(count ?? AlertPolicy.needsYouCount(entries: entries))
        let delivered = await center.deliveredNotifications()
        let toRemove = delivered.compactMap { notification -> String? in
            let request = notification.request
            var postID = request.content.userInfo["postID"] as? String
            #if os(iOS) && ZWEI_CLOUDKIT
                if postID == nil, let query = CKQueryNotification(fromRemoteNotificationDictionary: request.content.userInfo),
                   query.subscriptionID == "post-alerts-v1" { postID = query.recordID?.recordName }
            #endif
            guard let postID, known.contains(postID), !pending.contains(postID) else { return nil }
            return request.identifier
        }
        center.removeDeliveredNotifications(withIdentifiers: toRemove)
    }

    #if ZWEI_CLOUDKIT
        private static var presenceID: CKRecord.ID {
            CKRecord.ID(recordName: "mac-activity", zoneID: CKRecordZone.ID(zoneName: SourceSyncSchema.zoneName))
        }

        #if os(macOS)
            static func publishMacActivity() async {
                let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .null)
                guard idle <= 120 else { return }
                let db = CKContainer(identifier: SourceSyncSchema.containerIdentifier).privateCloudDatabase
                do {
                    let record: CKRecord
                    do { record = try await db.record(for: presenceID) }
                    catch let error as CKError where error.code == .unknownItem {
                        record = CKRecord(recordType: "MacActivity", recordID: presenceID)
                    }
                    record["lastUsed"] = Date().addingTimeInterval(-idle) as CKRecordValue
                    _ = try await db.save(record)
                } catch { logger.error("Mac activity update failed: \(error.localizedDescription, privacy: .public)") }
            }
        #else
            private static func lastMacActivity() async -> Date? {
                let db = CKContainer(identifier: SourceSyncSchema.containerIdentifier).privateCloudDatabase
                do { return try await db.record(for: presenceID)["lastUsed"] as? Date }
                catch {
                    logger.info("Mac activity unavailable; iPhone may alert")
                    return nil
                }
            }
        #endif
    #endif

    @MainActor static func register() async {
        #if os(iOS)
            setPhoneForeground(UIApplication.shared.applicationState == .active)
        #endif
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
                let db = CKContainer(identifier: SourceSyncSchema.containerIdentifier).privateCloudDatabase
                logger.info("Visible Post subscription predicate: kind = post, phonePushEnabled = 1")
                do {
                    _ = try await db.subscription(for: "post-alerts-v1")
                    logger.info("Visible Post subscription already registered")
                } catch let error as CKError where error.code == .unknownItem {
                    _ = try await db.save(subscription)
                    logger.info("Visible Post subscription registered")
                }
            #endif
        } catch {
            logger.error("Alert registration failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// Only opens the Post; Alerts never offer write or acknowledgement actions.
@MainActor final class PostAlertDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = PostAlertDelegate()
    private var pendingTap: EntryID?
    var onTap: ((EntryID) -> Void)? {
        didSet {
            if let pendingTap, let onTap {
                self.pendingTap = nil
                onTap(pendingTap)
            }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        var name = response.notification.request.content.userInfo["postID"] as? String
        #if os(iOS) && ZWEI_CLOUDKIT
            if name == nil, let query = CKQueryNotification(fromRemoteNotificationDictionary: response.notification.request.content.userInfo),
               query.subscriptionID == "post-alerts-v1" { name = query.recordID?.recordName }
        #endif
        guard let name, let uuid = UUID(uuidString: name) else { return }
        await MainActor.run {
            let id = EntryID(uuid)
            if let onTap { onTap(id) } else { pendingTap = id }
        }
    }
}
