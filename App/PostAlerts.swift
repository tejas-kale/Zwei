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
    /// The Chat window group's id; SwiftUI starts its windows' identifiers with it.
    static let chatWindowID = "main"
    private static let phoneForeground = Mutex(false)
    static func setPhoneForeground(_ value: Bool) { phoneForeground.withLock { $0 = value } }

    /// Whether this device alerts for each of its own Posts, decided once: the Alert and the flag uploaded for the
    /// other device (`phonePushEnabled`, `suppressMacAlert`) read the same decision, so exactly one device alerts.
    private static let localDecisions = Mutex<[EntryID: Bool]>([:])
    private static func decideOnce(_ id: EntryID, _ decide: () -> Bool) -> Bool {
        localDecisions.withLock { decisions in
            if let decided = decisions[id] { return decided }
            let decided = decide()
            decisions[id] = decided
            return decided
        }
    }

    /// The Mac's last input as the iPhone last read it from `MacActivity`; nil (never read, or unreadable) lets the
    /// iPhone alert.
    private static let knownMacLastUsed = Mutex<Date?>(nil)

    static func shouldSuppressMacAlert(for entry: SourceEntry) -> Bool {
        #if os(iOS)
            AlertPolicy.phoneSuppressesMacAlert(
                phoneInFront: phoneForeground.withLock { $0 }, phoneAlertedLocally: phoneAlertsLocally(for: entry))
        #else
            false
        #endif
    }

    private static let logger = Logger(subsystem: "com.tejaskale.zwei", category: "PostAlerts")

    static func phonePushEnabled(for entry: SourceEntry) -> Bool {
        #if os(macOS)
            !macAlertsLocally(for: entry)
        #else
            false
        #endif
    }

    #if os(macOS)
        private static func macLastUsed(now: Date) -> Date {
            now.addingTimeInterval(-CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .null))
        }

        /// A Mac-written Post alerts on the Mac while the Mac is in use, otherwise on the iPhone.
        static func macAlertsLocally(for entry: SourceEntry) -> Bool {
            decideOnce(entry.id) {
                let now = Date()
                return AlertPolicy.macLocalAlert(macLastUsed: macLastUsed(now: now), now: now)
            }
        }

        /// Whether the Mac's source listener alerts for `entry`, written by this Mac or synced from the iPhone.
        static func macShouldAlert(for entry: SourceEntry, thisDevice: DeviceID) -> Bool {
            let own = entry.device == thisDevice
            return entry.kind == .post && AlertPolicy.macShouldAlert(
                writtenByThisMac: own, macAlertsLocally: own && macAlertsLocally(for: entry),
                suppressedByPhone: entry.post?.suppressMacAlert == true)
        }
    #else
        /// An iPhone-written Post alerts on the iPhone unless the Mac was used in the last two minutes.
        static func phoneAlertsLocally(for entry: SourceEntry) -> Bool {
            decideOnce(entry.id) {
                AlertPolicy.phoneLocalAlert(macLastUsed: knownMacLastUsed.withLock { $0 }, now: Date())
            }
        }
    #endif

    @MainActor static func show(_ post: SourceEntry) async {
        #if os(macOS)
            let chatWindowIsMain = NSApp.mainWindow?.identifier?.rawValue.hasPrefix(chatWindowID) ?? false
            let foreground = AlertPolicy.isChatInFront(appIsActive: NSApp.isActive, chatWindowIsMain: chatWindowIsMain)
        #else
            let foreground = UIApplication.shared.applicationState == .active
        #endif
        guard AlertPolicy.shouldShowBanner(isPost: post.kind == .post, isForeground: foreground) else {
            logger.notice("Post alert skipped: Chat in front (\(post.id.description, privacy: .public))")
            return
        }
        #if os(iOS)
            guard phoneAlertsLocally(for: post) else {
                logger.notice("Post alert left to the Mac in use (\(post.id.description, privacy: .public))")
                return
            }
        #endif
        let content = UNMutableNotificationContent()
        content.title = AlertPolicy.title(workflowName: post.post?.workflowName,
            isFailure: post.post?.isFailure ?? false, hasProposal: post.post?.hasProposal ?? false)
        content.sound = .default
        content.userInfo = ["postID": post.id.description]
        do {
            try await UNUserNotificationCenter.current().add(UNNotificationRequest(
                identifier: "post.\(post.id)", content: content, trigger: nil))
            logger.notice("Post alert added (\(post.id.description, privacy: .public))")
        } catch { logger.error("Local Post alert failed: \(error.localizedDescription, privacy: .public)") }
    }

    @MainActor static func updateBadgeAndClearAcknowledged(entries: [SourceEntry], count: Int? = nil) async {
        let cleared = Set(AlertPolicy.postsWhoseAlertsShouldClear(entries: entries).map(\.description))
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
            guard let postID, cleared.contains(postID) else { return nil }
            return request.identifier
        }
        center.removeDeliveredNotifications(withIdentifiers: toRemove)
    }

    #if ZWEI_CLOUDKIT
        private static var presenceID: CKRecord.ID {
            CKRecord.ID(recordName: "mac-activity", zoneID: CKRecordZone.ID(zoneName: SourceSyncSchema.zoneName))
        }

        #if os(macOS)
            /// Records when the Mac was last used while it is in use, and returns whether the Mac should fetch: the
            /// iPhone leaves its Posts' Alerts to a Mac in use, and the Mac has no push to learn of them.
            @discardableResult static func publishMacActivity() async -> Bool {
                let now = Date()
                let lastUsed = macLastUsed(now: now)
                let shouldFetch = AlertPolicy.macShouldFetchChanges(macLastUsed: lastUsed, now: now)
                guard AlertPolicy.macLocalAlert(macLastUsed: lastUsed, now: now) else { return shouldFetch }
                let db = CKContainer(identifier: SourceSyncSchema.containerIdentifier).privateCloudDatabase
                do {
                    let record: CKRecord
                    do { record = try await db.record(for: presenceID) }
                    catch let error as CKError where error.code == .unknownItem {
                        record = CKRecord(recordType: "MacActivity", recordID: presenceID)
                    }
                    record["lastUsed"] = lastUsed as CKRecordValue
                    _ = try await db.save(record)
                } catch { logger.error("Mac activity update failed: \(error.localizedDescription, privacy: .public)") }
                return shouldFetch
            }
        #else
            /// Reads the Mac's last input before this iPhone writes Posts (a background Run), so each Post's decision
            /// to alert here or leave it to the Mac uses it.
            static func refreshMacActivity() async {
                let db = CKContainer(identifier: SourceSyncSchema.containerIdentifier).privateCloudDatabase
                let lastUsed: Date?
                do { lastUsed = try await db.record(for: presenceID)["lastUsed"] as? Date }
                catch {
                    logger.info("Mac activity unavailable; iPhone may alert")
                    lastUsed = nil
                }
                knownMacLastUsed.withLock { $0 = lastUsed }
            }
        #endif
    #endif

    @MainActor static func register() async {
        #if os(iOS)
            setPhoneForeground(UIApplication.shared.applicationState == .active)
        #endif
        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
            if granted {
                logger.notice("Alerts allowed")
            } else {
                logger.error("Alerts not allowed: turn on Zwei in System Settings → Notifications")
            }
            #if os(iOS) && ZWEI_CLOUDKIT
                await refreshMacActivity()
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
                // Saved once per definition, not only when missing: saving under the same ID replaces a subscription
                // that an earlier build registered with another predicate or notification info. Change the key
                // whenever the definition above changes.
                let savedKey = "postAlerts.subscriptionSaved.2"
                let db = CKContainer(identifier: SourceSyncSchema.containerIdentifier).privateCloudDatabase
                var needsSave = !UserDefaults.standard.bool(forKey: savedKey)
                if !needsSave {
                    do { _ = try await db.subscription(for: "post-alerts-v1") }
                    catch let error as CKError where error.code == .unknownItem { needsSave = true }
                }
                if needsSave {
                    _ = try await db.save(subscription)
                    UserDefaults.standard.set(true, forKey: savedKey)
                    logger.notice("Visible Post subscription saved: kind = post, phonePushEnabled = 1")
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

    /// A local Post alert is added only after `PostAlerts.show` decided the Chat is not in front. Without this, the
    /// system hides it whenever Zwei is the active app (for example with only Settings open on the Mac). CloudKit
    /// pushes arriving while Zwei is open stay hidden, as before.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        notification.request.content.userInfo["postID"] is String ? [.banner, .list, .sound] : []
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
