# 0004: Reminders

Status: decided, 2026-12-03, from a grilling session on "How can Zwei support task management?". Builds on 0003 and lands after it: it reuses 0003's connectors, Writes, Proposals and Workflows unchanged. Terms are as defined in `GLOSSARY.md`.

## In one paragraph

Zwei manages **Reminders**: one-off, time-sensitive personal tasks that you want a nudge for. They live in Apple Reminders, reached through EventKit on iPhone and Mac, and the system alarm on each Reminder is the nudge. Zwei reads every list but creates Reminders only in the **Zwei list**. Adding, completing, rescheduling and deleting a Reminder are **Writes** under 0003's rules: a message that leaves nothing material to guess runs at once, anything else becomes a **Proposal**. Zwei also suggests Reminders, always as a Proposal, when it spots a commitment in a Turn or a Run. Reminders that a tool result reads become **Items**. Workflows may use the Reminders connector, so a Schedule can Post what is overdue. Project commitments stay in GitHub Issues and time blocking stays in Google Calendar: Reminders is not a project manager.

## 1. Scope

1. **What a Reminder is for:** things you have said you will do that have a date and need a nudge ("renew the passport Friday", "call Anna back at 4"). Not code work (GitHub Issues), not blocks of time (Google Calendar).
2. **First version supports:** title, due date and time with an alarm, recurrence (EventKit `EKRecurrenceRule`), completing, rescheduling and deleting.
3. **Out for now:** location alarms, priority, flags, tags and subtasks. Tags and subtasks are not fully exposed through EventKit anyway.

## 2. Where Reminders live

1. **Apple Reminders is canonical** for Reminders. Zwei keeps no task store of its own. This matches ADR 0002 in spirit: the service holds the thing, Source holds what Zwei has seen of it.
2. **Access:** EventKit on both devices, with full Reminders access (`requestFullAccessToReminders`). iCloud syncs Reminders between devices, so either device can serve a Turn, a Run or a Confirm.
3. **Connector:** Reminders joins Gmail, Google Calendar, GitHub and X in **Settings → Connectors**. Connecting it asks for access and creates the Zwei list in the iCloud account if it is missing. The connector page holds the **default nudge time** (09:00 unless changed) and which list is the Zwei list.

## 3. Lists

1. **Read:** every list, so Zwei knows everything you have on.
2. **Create:** only in the Zwei list, unless your message names another list.
3. **Change elsewhere:** Zwei completes, reschedules or deletes a Reminder in another list only when your message names it, or under a Proposal.

## 4. Nudges

1. **The system alarm is the nudge.** Every Reminder Zwei creates with a date gets an alarm at its due time. iOS and macOS fire it reliably even when Zwei is closed, so Zwei adds no notification machinery of its own.
2. **No double ping:** Zwei never Posts because a Reminder fell due. Context on top of the alarm comes only from Workflows you make (§7).

## 5. Writes

1. **Same rules as 0003 §4.** Creating, completing, un-completing, rescheduling, editing and deleting a Reminder are Writes. Reads are free.
2. **Permission by message:** "Remind me to call Anna on Friday at 9" runs at once.
3. **Default time:** a date with no time is not material to guess. Zwei uses the default nudge time. A message with no date at all ("remind me to renew the passport") becomes a Proposal with Zwei's suggested date.
4. **Recurrence:** a plainly stated rule ("every first Monday at 10") runs at once. A vague one ("regularly") becomes a Proposal.
5. **Afterwards:** a short result entry ("Reminder set: call Anna, Fri 09:00"). Undo for a few minutes for every Reminders Write. Undoing a delete recreates the Reminder from the Item Zwei holds, so it comes back as a new Reminder with the same contents.
6. **Either device:** as 0003, the first device to Confirm claims the Proposal and makes the Writes against its own EventKit store. iCloud carries them to the other device.

## 6. Capture and suggestions

1. **You ask:** "remind me to…", "I need to… by…", or any message that names a Reminders action.
2. **Zwei suggests:** when a Turn or a Run spots a commitment with a time attached (in the Chat, an email, a PR or an event), it may offer a Reminder. A suggestion is always a Proposal and never added silently.
3. **In a Turn:** the suggestion joins the Turn's Proposal, which stays all or nothing as in 0003.
4. **In a Run:** the Post may end with a Proposal holding the suggested Reminders, as 0003 §5.5 already allows. A Gmail Watch that sees "can you send this by Thursday" may therefore propose a Reminder.
5. **Restraint:** Zwei suggests only for commitments that are yours and dated. It does not turn every to-do-shaped sentence into a Proposal.

## 7. Overdue and Workflows

1. **Workflows may use Reminders** as one of their connectors. A typical one is a daily 08:00 Schedule that Posts what is overdue or due today, with a Proposal to reschedule.
2. **Reminders is not a Watch source.** Watches stay Gmail, Calendar and GitHub. A Workflow that reacts to Reminders runs on a Schedule.

## 8. Link back

1. **Every Reminder Zwei creates carries its origin:** the email, PR or event link, or a `zwei://` link to the Chat message it came from.
2. **Where it goes:** the link sits in the Reminder's notes, followed by one line of context ("From Anna's email of 2 Dec: wants the draft by Thursday"). It also goes in the `url` field. The notes copy is there because the Reminders app may not show `url` (see "Needs a test build").
3. **`zwei://` links** open Zwei at that Source entry on either device.

## 9. Memory

1. **Reminders are Items.** A tool call that reads Reminders makes one Source entry per Reminder, as 0003 §1.8 does for emails and events. Each version Zwei sees is kept: title, notes, due date, recurrence, list and completion state.
2. **Identity:** an Item's service reference is the Reminder's `calendarItemExternalIdentifier`, with `calendarItemIdentifier` as a local hint, because the external identifier is the one meant to be stable across devices. A version is keyed by `lastModifiedDate`.
3. **Topic notes and Timeline:** Topic notes may cite Reminder Items, and dated Reminders appear on the Timeline like any dated event.
4. **Forget leaves Apple Reminders alone.** Forgetting a Reminder Item redacts it from Source and memory only, as forgetting an email leaves Gmail untouched. Deleting the Reminder itself is a separate Write. Zwei sees it again only if a later tool result reads it.

## 10. Activity

1. **Every EventKit read and write is a Call** in Activity, with service "Reminders", the Turn or Run, latency and outcome. Its quota cost is zero.

## Needs a test build

- Whether the Reminders app on iOS and macOS shows a Reminder's `url` field set through EventKit; §8 keeps the link in notes as well until this is known.
- Whether `calendarItemExternalIdentifier` stays stable for iCloud Reminders across iPhone and Mac, and after edits in the Reminders app.
- Full Reminders access prompts and their wording, on first connect and from the Mac menu-bar app when a Run is the first to need it.
- Creating the Zwei list in the iCloud source, and what happens on a device signed into iCloud without Reminders sync on.
- Undo of a delete by recreation: what recurrence and completion history survive.

## Not settled here

- None. Location alarms, priority, flags, tags and subtasks are deliberately out of the first version (§1.3).
