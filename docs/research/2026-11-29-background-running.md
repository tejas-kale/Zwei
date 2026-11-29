# Background running on iOS 27 and macOS 27

Research for [#16](https://github.com/tejas-kale/Zwei/issues/16) (child of #15). Checked 2026-11-29 against developer.apple.com docs, WWDC26 lab transcripts, Apple Developer Forums posts by Apple staff, and the macOS 27 man pages and SDK headers on this Mac. Context: [0002 Apple-first private chatbot](../design/0002-apple-first-private-chatbot.md).

**Short answer:** iOS offers no way to run code at a set time. Only the Mac can do "every day at 8 AM", using a sandboxed launch agent with `StartCalendarInterval`, and even then only while the Mac is awake: a sleeping Mac runs the job when it next wakes. The design that follows from this: the Mac runs the workflow and writes the result to CloudKit, and the iPhone shows it. On the iPhone, a local notification at 8 AM that runs the workflow when tapped is the only fallback that hits the time exactly.

## Answer table

| Mechanism | Runs at a set time without opening the app? | Real timing guarantee | On-device Foundation Models | PCC | Network |
|---|---|---|---|---|---|
| iOS `BGAppRefreshTask` | No | Not before `earliestBeginDate`; no upper bound; may never run. Up to 30 s of runtime | Yes, may be rate limited | Not stated by Apple (see [PCC](#private-cloud-compute-in-the-background)) | Yes |
| iOS `BGProcessingTask` | No | Not before `earliestBeginDate`; "typically" overnight; can take minutes | Yes, may be rate limited | Not stated by Apple | Yes (`requiresNetworkConnectivity`) |
| iOS `BGContinuedProcessingTask` (iOS 26+) | No: must be started in the foreground by a user action | Starts immediately, or queued; the user can cancel it | Yes, plus optional background GPU | Not stated by Apple | Yes |
| iOS background push (incl. CloudKit silent push) | Only if something else sends a push at 8 AM; Zwei has no server | Low priority, not guaranteed, throttled above 2–3 per hour; 30 s of runtime | Yes, may be rate limited | Not stated by Apple | Yes |
| iOS local notification (`UNCalendarNotificationTrigger`) | Alert yes, code no | Delivered at the set time; runs no code until the user taps it | Only after the tap (foreground) | Only after the tap | Only after the tap |
| macOS launch agent via `SMAppService.agent` + `StartCalendarInterval` | **Yes, if the Mac is awake** | Fires at the time; if asleep, runs at next wake (missed runs coalesce into one) | Yes; WWDC26 labs disagree on whether background is rate limited on macOS | Unverified; needs the managed entitlement in the agent | Yes (sandbox `network.client` entitlement) |
| macOS login item / `SMAppService.mainApp` + timer in a running (menu-bar) app | Yes, while logged in and awake | Timers subject to App Nap unless the app holds a `ProcessInfo` activity | Yes | Yes (same as the app) | Yes |
| macOS `NSBackgroundActivityScheduler` | No: deferrable work only | A window (interval ± tolerance), chosen by the system | Yes | Yes | Yes |
| Waking a sleeping Mac at a set time | Not from a sandboxed app | `IOPMSchedulePowerEvent` and `pmset schedule` need root | — | — | — |

## iOS

### No general way to run at a given time

Quinn "The Eskimo!" (Apple DTS) in [iOS Background Execution Limits](https://developer.apple.com/forums/thread/685525) (revised January 2026): there is "no general-purpose mechanism for … running code at some specific time in the background" or "periodically at a guaranteed interval". The Background Tasks [updates page](https://developer.apple.com/documentation/updates/backgroundtasks) lists no change since June 2025 (`BGContinuedProcessingTask`), so iOS 27 adds nothing here.

If the user swipes the app away in the app switcher, iOS "sets a flag that prevents the app from being launched in the background" until the user opens it again ([same post](https://developer.apple.com/forums/thread/685525)).

### `BGAppRefreshTask` and `BGProcessingTask`

- `earliestBeginDate`: "the system doesn't guarantee launching the task at the specified date, but only that it won't begin sooner" ([docs](https://developer.apple.com/documentation/backgroundtasks/bgtaskrequest/earliestbegindate)).
- App refresh: "The system decides the best time to launch your background task, and provides your app up to 30 seconds of background runtime" ([Choosing background strategies](https://developer.apple.com/documentation/backgroundtasks/choosing-background-strategies-for-your-app)). Quinn: "there are common scenarios where it won't grant you any background execution time at all" ([post](https://developer.apple.com/forums/thread/685525)).
- Processing: "typically delivered overnight when the user is asleep" ([post](https://developer.apple.com/forums/thread/685525)); for work that "can take minutes" ([`BGProcessingTaskRequest`](https://developer.apple.com/documentation/backgroundtasks/bgprocessingtaskrequest)); can require external power ([`requiresExternalPower`](https://developer.apple.com/documentation/backgroundtasks/bgprocessingtaskrequest/requiresexternalpower)) and network ([`requiresNetworkConnectivity`](https://developer.apple.com/documentation/backgroundtasks/bgprocessingtaskrequest/requiresnetworkconnectivity)).
- Useful for Zwei only as a "best effort, some time after 8 AM" catch-up, not for "at 8 AM".

### `BGContinuedProcessingTask` (iOS 26+)

- "The app submits this request from the foreground. Submission needs to occur as a result of a person's action, such as tapping a button" ([`BGContinuedProcessingTaskRequest`](https://developer.apple.com/documentation/backgroundtasks/bgcontinuedprocessingtaskrequest)). So it cannot start a scheduled workflow.
- Once started it can use the network, heavy CPU and (with the Background GPU Access entitlement, on supported devices) the GPU; progress shows in a Live Activity where the user can cancel it; closing the app in the app switcher cancels it silently ([Performing long-running tasks](https://developer.apple.com/documentation/backgroundtasks/performing-long-running-tasks-on-ios-and-ipados)).
- Fits "I tapped Run and then left the app": a long workflow keeps going.
- Not available on native macOS (iOS, iPadOS and Mac Catalyst only, per the [docs](https://developer.apple.com/documentation/backgroundtasks/bgcontinuedprocessingtask)). The same is true of all of `BGTaskScheduler` ([docs](https://developer.apple.com/documentation/backgroundtasks/bgtaskscheduler)).

### Background push, including CloudKit subscriptions

- Background notifications are low priority: "the system doesn't guarantee their delivery", may be throttled, "don't try to send more than two or three per hour"; only the newest held push is kept; a force-quit discards it; the app gets 30 seconds ([Pushing background updates](https://developer.apple.com/documentation/usernotifications/pushing-background-updates-to-your-app)).
- CloudKit `CKQuerySubscription` can send silent pushes (needs the Background fetch and Remote notifications modes); "the system coalesces notifications, don't rely on them for specific changes" ([docs](https://developer.apple.com/documentation/cloudkit/ckquerysubscription)).
- Zwei has no server to send a push at 8 AM. A CloudKit push fires only when a record changes, so it could fire at 8 AM only if the Mac writes a record then. That is useful for "the Mac finished; refresh the iPhone", not as a timer.
- A Notification Service Extension gets "a limited amount of time" per visible push with `mutable-content` ([docs](https://developer.apple.com/documentation/usernotifications/unnotificationserviceextension)); it still needs a server to send the push.

### Local notification as the honest fallback

`UNCalendarNotificationTrigger` delivers a notification "at the date and time you specify", including repeating daily ([docs](https://developer.apple.com/documentation/usernotifications/uncalendarnotificationtrigger)). It runs no code, so the workflow would run when the user taps it (foreground, no limits). Inference, not from a source: this is the only iOS path that both hits 8 AM and runs reliably.

## macOS

### Launch agent via `SMAppService` (best fit)

- `SMAppService.agent(plistName:)` registers a plist in the app's `Contents/Library/LaunchAgents` ([docs](https://developer.apple.com/documentation/servicemanagement/smappservice/agent(plistname:))); the agent "is immediately bootstrapped … [and] bootstrap[s] on each subsequent login" ([`register()`](https://developer.apple.com/documentation/servicemanagement/smappservice/register())). The user sees and can switch it off in System Settings > Login Items ([Updating helper executables](https://developer.apple.com/documentation/servicemanagement/updating-helper-executables-from-earlier-versions-of-macos)).
- Timing: `StartCalendarInterval` works like crontab, and "unlike cron which skips job invocations when the computer is asleep, launchd will start the job the next time the computer wakes up. If multiple intervals transpire … those events will be coalesced into one event" (`man launchd.plist`, read on macOS 27.2; Apple does not publish this man page on developer.apple.com). The agent runs only while the user is logged in (agents are per-user; inferred from `register()` wording above).
- Sandbox: Mac App Store apps must be sandboxed ([App Sandbox](https://developer.apple.com/documentation/security/app-sandbox)). Quinn, [Getting Started with SMAppService](https://developer.apple.com/forums/thread/802443): "If the app wants to install a launchd agent, that agent must also be sandboxed." If the job uses restricted entitlements "that must be authorised by a provisioning profile … you need an app-like wrapper". The PCC entitlement is a managed entitlement ([PCC docs](https://developer.apple.com/documentation/foundationmodels/privatecloudcomputelanguagemodel)), so an agent calling PCC needs the app-like wrapper (inference). Unverified: whether TestFlight builds on Mac also need the sandbox; assume yes.

### Login item or menu-bar app

- `SMAppService.mainApp` launches the app at each login ([`register()`](https://developer.apple.com/documentation/servicemanagement/smappservice/register())). A `MenuBarExtra` app with `LSUIElement` stays running without a Dock icon; it is "automatically terminated if the user removes the extra from the menu bar" ([docs](https://developer.apple.com/documentation/swiftui/menubarextra)).
- App Nap can lower a background app's priority and throttle its timers and I/O; marking work as user-initiated with `ProcessInfo.beginActivity(options:reason:)` keeps the app out of App Nap ([Extend App Nap](https://developer.apple.com/library/archive/documentation/Performance/Conceptual/power_efficiency_guidelines_osx/AppNap.html), [Prioritize work](https://developer.apple.com/library/archive/documentation/Performance/Conceptual/power_efficiency_guidelines_osx/PrioritizeWorkAtTheAppLevel.html); archived guides). An in-app timer does not fire while the Mac sleeps (inference), so the launch agent is the stronger choice for "at 8 AM".

### `NSBackgroundActivityScheduler`

For deferrable work "in intervals of 10 minutes or more"; the system picks a time inside interval ± tolerance based on energy, thermal state and CPU use ([docs](https://developer.apple.com/documentation/foundation/nsbackgroundactivityscheduler)). Good for "refresh some time this hour", not "at 8 AM".

### Waking a sleeping Mac

- `IOPMSchedulePowerEvent`: "Must be called as root" (`IOPMLib.h`, macOS 27 SDK on this Mac).
- `pmset schedule` / `pmset repeat wakeorpoweron`: "pmset must be run as root in order to modify any settings" (`man pmset`).
- So a sandboxed app cannot wake the Mac. The user can set a daily wake themselves once with `sudo pmset repeat wakeorpoweron MTWRFSU 07:55:00` (a one-off step for the user, not something the app can do).

## Models and network in the background

### On-device Foundation Models

- `GenerationError.rateLimited`: "This error will only happen if your app is running in the background and exceeds the system defined rate limit" ([docs](https://developer.apple.com/documentation/foundationmodels/languagemodelsession/generationerror/ratelimited(_:))).
- WWDC26 [Machine Learning & AI Group Lab](https://developer.apple.com/videos/play/wwdc2026/8016/): the on-device model "can run in the background and in widgets", may be rate limited under load; "On macOS, that rate limiting does not apply at all. Foreground or background".
- WWDC26 [Coding Intelligence, ML & AI Group Lab](https://developer.apple.com/videos/play/wwdc2026/8121/), on BGAppRefreshTask/BGProcessingTask: "In the background, yes, it can run", may be rate limited; "On macOS, you should be good as long as you're in the foreground". **The two labs disagree on macOS background.** Plan for a `rateLimited` retry on both platforms.
- Not stated anywhere I found: behaviour while the iPhone is locked (data protection may block it; unverified).

### Private Cloud Compute in the background

- Apple does not say outright whether `PrivateCloudComputeLanguageModel` is allowed from the background. Asked about background tasks, the [8121 lab](https://developer.apple.com/videos/play/wwdc2026/8121/) said only that with PCC "you may hit rate limiting for other reasons", meaning too many requests in a short time. That suggests PCC works there but does not confirm it. **Unverified.**
- Separate limits: a per-user daily quota tied to the iCloud account ([WWDC26 session 319](https://developer.apple.com/videos/play/wwdc2026/319/), [`QuotaUsage`](https://developer.apple.com/documentation/foundationmodels/privatecloudcomputelanguagemodel/quotausage-swift.struct)) and `rateLimited` for short bursts, which Apple DTS says differs from `quotaLimitReached` ([forum, Ziqiao Chen, DTS](https://developer.apple.com/forums/thread/852651)).
- Needs testing in a Zwei build: call PCC from a `BGAppRefreshTask` (iOS) and from the launch agent (macOS) and record the result.

### Ordinary network calls

Allowed in every background mode above: app refresh and push "initiate downloads from your server" ([Pushing background updates](https://developer.apple.com/documentation/usernotifications/pushing-background-updates-to-your-app)); processing and continued-processing tasks can use the network ([`requiresNetworkConnectivity`](https://developer.apple.com/documentation/backgroundtasks/bgprocessingtaskrequest/requiresnetworkconnectivity), [Performing long-running tasks](https://developer.apple.com/documentation/backgroundtasks/performing-long-running-tasks-on-ios-and-ipados)). On macOS a sandboxed agent needs the outgoing-network (`com.apple.security.network.client`) entitlement (standard App Sandbox; not re-checked for 27). On iOS the 30-second limit is the real constraint: a multi-step agent run (GitHub fetch plus model call) may not finish in it.

## What this means for v2 workflows

1. The Mac is the scheduler: a sandboxed launch agent (app-like wrapper, so it can carry the PCC entitlement) with `StartCalendarInterval` at 08:00 runs the workflow and saves the result to CloudKit.
2. The iPhone gets it through CloudKit sync, by silent push or on next open, and can show a local notification.
3. If the Mac is asleep at 08:00 the run happens at next wake. The user can set a daily `pmset` wake if they want 08:00 exactly.
4. iPhone-only fallback: a repeating local notification at 08:00 that runs the workflow when tapped; `BGAppRefreshTask` as a best-effort run some time later.
5. Every model call in a background run must handle `rateLimited` (on-device and PCC) and `quotaLimitReached` (PCC) by retrying or falling back, as 0002 already does for routing.

## Open questions to test

- Does PCC answer from a `BGAppRefreshTask` on iOS 27 and from a sandboxed launch agent on macOS 27?
- Is the on-device model rate limited in a macOS background agent (the two WWDC26 labs disagree)?
- Does the on-device model work while the iPhone is locked?
