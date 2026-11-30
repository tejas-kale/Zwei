# Research: Calendar access on iOS 27 and macOS 27

Issue: [#27](https://github.com/tejas-kale/Zwei/issues/27) · Map: [#24](https://github.com/tejas-kale/Zwei/issues/24) · Researched 30 Nov 2026

## Question

For reading and writing calendar events from Zwei on iOS 27 and macOS 27: what do EventKit and the Google Calendar API each offer (permissions, write access, sync delay, OAuth), and what do they cost to set up? Which would suit a single-user app that already has Gmail OAuth?

## Answer

Use **EventKit with full access** as the Calendar connector. It reads and writes every calendar the device already shows (iCloud, Google, Exchange), with no OAuth, no tokens and no network code. Setup is one Info.plist key, one macOS sandbox entitlement and one permission prompt per device. Reach for the **Google Calendar API** only if Google Calendar is the source of truth and Apple Calendar's fetch delay for Google accounts proves a nuisance. It is still cheap: the existing Personal-mode Google Cloud project needs no verification, and the API is free at this volume.

## EventKit (Apple)

### Permissions

- There are two levels of event access. Write-only access "lets your app create new events but doesn't let it read any events or other calendar information, including events your app created." Full access "lets your app create, view, edit, and delete data." [1]
- **There is no read-only level.** Apple says: "Your app can't request read-only access to either events or reminders. To read events or reminders from the event store, your app needs full access." [1] Zwei reads freely, so it needs full access, and the "writes need a confirmation in the chat" rule has to be enforced in Zwei's own code, not by the OS.
- The APIs are `EKEventStore.requestFullAccessToEvents()` and `requestWriteOnlyAccessToEvents()`, available from iOS 17 and macOS 14 [2][3]. The OS prompts only the first time; later `EKEventStore` instances reuse the grant [2].
- With write-only access, listing calendars returns one virtual calendar, reads return no events, and the person chooses which calendar new events land in [1][3].
- On iOS and Mac Catalyst, `EKEventEditViewController` (EventKitUI) runs out of process from iOS 17. An app can present it without any calendar permission, and it saves to whichever calendar the person picks [1][2]. This is an alternative way to confirm writes, but it shows a system editor rather than an in-chat confirmation, and EventKitUI's editor is not a native macOS (AppKit) API.

### Setup cost

| Item | iOS | macOS |
|---|---|---|
| Info.plist key | `NSCalendarsFullAccessUsageDescription` (or `NSCalendarsWriteOnlyAccessUsageDescription`) [4][5] | same keys, available from macOS 14 [4][5] |
| Entitlement | none | `com.apple.security.personal-information.calendars` (Xcode: App Sandbox, then Calendar) [6]. "All sandboxed macOS apps must include" it [1] |
| Failure if missing | On iOS 17 and later, with no key (or only the old `NSCalendarsUsageDescription`), "iOS automatically denies any access request" [1] | without the entitlement, a sandboxed app has no calendar access [1] |

Zwei today: `App/Zwei-macOS.entitlements` has the App Sandbox enabled and no calendar entitlement, so it would need adding. `project.yml` / `App/Info.plist` would need the usage description.

### Freshness and sync delay

- EventKit reads the device's local Calendar database. Freshness therefore depends on how quickly the OS syncs each account into it. EventKit itself has no delay.
- `EKEventStoreChanged` is posted (on the main actor) whenever the database changes. It does not describe the change, so the app should refetch [7][8].
- For Google accounts in Apple Calendar on a Mac, Google's help says to "use 'Refresh Calendars' to choose how often you want Apple Calendar and Google Calendar to sync" [9]. So a Google event created elsewhere can take up to that interval to appear. (iCloud calendars push.)

### What changes for iOS 27 / macOS 27

I found no EventKit permission changes after iOS 17 / macOS 14. The pages fetched on 30 Nov 2026 list no deprecations of the full-access or write-only APIs and no newer access levels [2][3][4].

## Google Calendar API

### OAuth and scopes

- Narrowest useful scopes for Zwei [10]:
  - `calendar.events`: "View and edit events on all your calendars". Covers read and write.
  - `calendar.events.readonly`: read only.
  - `calendar.events.owned`: create, change and delete events only on calendars you own.
- Google says to "choose the most narrowly focused scope possible" [10].
- **Verification:** Zwei's Gmail connector already uses a Google Cloud project in **Personal mode** (`docs/design/0002`). Google says Personal-mode apps "do not require OAuth app verification, are not subject to the OAuth user cap or 7-day test user token expiration, and do not display the unverified app screen." Only the creator's Google Account can authorise them [11][12]. Adding Calendar scopes to that project costs no verification work.
- By contrast, an External project in Testing status gets refresh tokens "expiring in 7 days" [13]. This is the trap Personal mode avoids.
- 100 refresh tokens per Google Account per client ID. Issuing a new one silently invalidates the oldest [13]. This doesn't matter for one user on two devices.

### Reusing the Gmail OAuth code

`GmailOAuth` (`Packages/ZweiCore/Sources/ZweiDomain/Gmail/GmailOAuth.swift`) hard-codes a single scope, `gmail.readonly`, and stores `GmailTokens` with that scope in the iCloud-synced Keychain. To use Calendar you would:

1. Enable the Calendar API on the same Personal-mode project.
2. Generalise the scope list, either to `gmail.readonly calendar.events` on one consent or to a separate Calendar token.
3. Re-consent once.

PKCE, the `ASWebAuthenticationSession` redirect, the Keychain store and refresh all carry over.

### Quotas and cost

- 10,000 requests per minute per project, and 600 per minute per user per project, on a sliding window [14].
- The Standard Tier is "enabled by default at no cost" and never produces charges. The Scaled Tier has a free daily allowance of 1,000,000 requests, with charges above that from 1 April 2027 [14]. For one user, the cost is nil.

### Freshness and sync delay

- The API is the source of truth, so reads are current.
- Incremental sync: store `nextSyncToken`, then pass `syncToken` on later list calls. These return deletions too. HTTP 410 means wipe and resync. Sync tokens don't combine with most filters [15].
- Push notifications (`watch`) need an HTTPS webhook with a trusted certificate. Channels expire and must be renewed, and Google says notifications "are not 100% reliable" [16]. Zwei has no server, so it would poll with sync tokens rather than use push.

## Comparison

| | EventKit (full access) | Google Calendar API |
|---|---|---|
| Calendars covered | everything the device shows: iCloud, Google, Exchange, subscribed | Google only |
| Read-only option | no; full access or nothing for reads [1] | yes (`calendar.events.readonly`) [10] |
| Auth | one OS prompt per device | OAuth, reusing the Gmail flow; tokens in Keychain |
| Setup | plist key, macOS entitlement | enable API, add scope, re-consent; no verification in Personal mode [11] |
| Freshness | as fresh as the OS account sync; Google accounts poll on Apple's refresh interval [9] | live from the server |
| Offline | reads work offline | needs the network |
| Cost | nil | nil at this volume [14] |
| Google-only features (Meet links, colours, attendee responses) | partial, through EventKit's generic model | full |

## Unverified

- The exact refresh interval for Google accounts in Apple Calendar on iOS 27 (push, fetch or a schedule). Google's help only mentions the Mac "Refresh Calendars" setting [9]; I didn't find an Apple primary source.
- The sensitivity classification (sensitive or restricted) of the Calendar scopes. Google's scopes page doesn't state it [10]. Personal mode makes this moot for Zwei.
- Whether EventKit full access keeps working while Zwei runs in the background on iOS for workflow runs. The docs don't say it stops, but I didn't test it.
- Nothing here was tried on a device; all findings come from documentation.

## Sources

1. Apple, "Accessing the event store": https://developer.apple.com/documentation/eventkit/accessing-the-event-store
2. Apple, `requestFullAccessToEvents(completion:)`: https://developer.apple.com/documentation/eventkit/ekeventstore/requestfullaccesstoevents(completion:)
3. Apple, `requestWriteOnlyAccessToEvents(completion:)`: https://developer.apple.com/documentation/eventkit/ekeventstore/requestwriteonlyaccesstoevents(completion:)
4. Apple, `NSCalendarsFullAccessUsageDescription`: https://developer.apple.com/documentation/bundleresources/information-property-list/nscalendarsfullaccessusagedescription
5. Apple, `NSCalendarsWriteOnlyAccessUsageDescription`: https://developer.apple.com/documentation/bundleresources/information-property-list/nscalendarswriteonlyaccessusagedescription
6. Apple, `com.apple.security.personal-information.calendars`: https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.personal-information.calendars
7. Apple, "Updating with notifications": https://developer.apple.com/documentation/eventkit/updating-with-notifications
8. Apple, `EKEventStoreChanged`: https://developer.apple.com/documentation/foundation/nsnotification/name-swift.struct/ekeventstorechanged
9. Google Calendar Help, "Add Google Calendar events to Apple Calendar": https://support.google.com/calendar/answer/99358
10. Google, "Choose Google Calendar API scopes": https://developers.google.com/workspace/calendar/api/auth
11. Google Cloud Help, "Manage App Audience" (Personal mode): https://support.google.com/cloud/answer/15549945
12. Google Cloud Help, "When is verification not needed": https://support.google.com/cloud/answer/13464323
13. Google, "Using OAuth 2.0 to access Google APIs" (refresh token expiry): https://developers.google.com/identity/protocols/oauth2
14. Google, "Manage quotas" (Calendar API): https://developers.google.com/workspace/calendar/api/guides/quota
15. Google, "Synchronize resources efficiently": https://developers.google.com/workspace/calendar/api/guides/sync
16. Google, "Push notifications": https://developers.google.com/workspace/calendar/api/guides/push
