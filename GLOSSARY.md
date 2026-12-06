# Zwei

Zwei is one never-ending chat with an assistant on iPhone and Mac, backed by a long-term memory it writes for itself.

## Chat and memory

**Chat**:
The single, never-ending conversation between you and Zwei. There is exactly one.
_Avoid_: Conversation, thread, session

**Source**:
The append-only record of everything that has appeared in the Chat: your messages and Reactions, Zwei's replies, Posts, the tool results attached to a turn, and your hand edits to Topic notes. The Chat is a view of Source.
_Avoid_: Transcript, history, log

**Source entry**:
One item in Source, such as a message or a tool result.
_Avoid_: Record, event

**Item**:
One email, calendar event, PR, Reminder or similar thing from a connected service that a tool result brought into Source. Zwei holds its text once, with every version it has seen; forgetting an Item removes all of them.
_Avoid_: Document, record, object

**Topic note**:
A Markdown document on one subject, written by the Writer, whose claims cite Source entries. The unit of memory: what you view, edit and forget.
_Avoid_: Memory, fact, page

**Core**:
The one size-bounded Topic note that is always in Zwei's context; otherwise edited and forgotten like any other.
_Avoid_: Profile, system memory

**Writer**:
The model role that reads Source and creates or revises Topic notes and Core.
_Avoid_: Summariser, memory agent

**Reader**:
The model role that answers in the Chat: it starts each turn from Core, Recent and the list of Topic notes, and recalls more by searching Source and reading notes.
_Avoid_: Retriever, recall agent

**Forget**:
Your act of removing something from memory, started from a Topic note, a line in one, or a message in the Chat. The whole Source entries that held it are redacted, and every line in any Topic note or Core that rests on them goes too.

**Redaction**:
A Source entry whose content has been removed by Forget, leaving a dated marker in its place, visible in the Chat.
_Avoid_: Deletion, tombstone

## Workflows

**Workflow**:
A stored prompt, either a Schedule or a Watch, and the connectors it may use, which Zwei runs on its own.
_Avoid_: Job, task, automation, routine

**Schedule**:
When a Workflow runs: a recurring time, such as every day at 08:00.
_Avoid_: Trigger, cron

**Watch**:
When a Workflow runs in place of a Schedule: whenever new Items, or new versions of Items, that match a filter appear in Gmail, Calendar or GitHub. The filter is the service's own, and you see it when the Workflow is made.
_Avoid_: Trigger, event, hook

**Run**:
One execution of a Workflow. It works out of sight, starting from Core, the Workflow's prompt, its unacknowledged earlier Posts and, for a Watch, the Items matched since its last Run, and recalls more as the Reader does. It ends in at most one Post, and never writes through a connector: it may only propose a write in its Post.
_Avoid_: Execution, job

**Post**:
A message in the Chat that Zwei starts itself: the result of a Run, a notice that a Run failed, or a notice Zwei makes about itself, such as nearing the Budget. A notice about itself belongs to no Workflow.
_Avoid_: Notification, proactive message, workflow message

**Acknowledge**:
Your act of marking a Post as dealt with: reacting to it with any emoji, or sending a message that relates to it straight after. A Post you have not acknowledged is folded into the next Run of its Workflow, if it has one.
_Avoid_: Read, dismiss, seen

**Alert**:
The system notification that tells you about a Post while you are away from the Chat. It only points at the Post: you Acknowledge or Confirm in the Chat, never from the Alert. A Post can have no Alert, and the Alert is never itself part of the Chat.
_Avoid_: Notification (as a domain term), ping, push

**Superseded**:
A Post whose content a later Post of the same Workflow has folded in. Acknowledging the later Post acknowledges every Post it superseded.

**Reaction**:
An emoji you attach to a message in the Chat.
_Avoid_: Like, tapback

## Reminders

**Reminder**:
A one-off or recurring personal task with a due time, kept in Apple Reminders, whose system alarm is the nudge. Code commitments belong in GitHub Issues and blocks of time in Google Calendar, not here.
_Avoid_: Task, to-do, action item

**Zwei list**:
The one Apple Reminders list where Zwei creates Reminders unless you name another. Zwei reads every list.
_Avoid_: Inbox, Zwei tasks

**Default nudge time**:
The time of day Zwei gives a Reminder whose message names a date but no time.
_Avoid_: Default reminder time, alarm time

## Spending

**Spend**:
Zwei's own estimate of what it has cost on Gemini this month, worked out from the tokens each Call used. It is an estimate, not the bill.
_Avoid_: Cost, usage, bill

**Budget**:
The monthly figure you give Zwei to measure Spend against, set to match the spending cap you set at Google. Zwei warns against it but never stops at it.
_Avoid_: Cap, limit, quota

**Call**:
One request Zwei makes to Gemini, to this device's Private model or to a connected service, recorded without its content: what was called, for which Turn, Run or Watch, how much it used, how long it took, and whether it failed.
_Avoid_: Request, audit record, event

**Activity**:
The record of every Call, the same on iPhone and Mac. It is untouched by Forget, because it holds no content.
_Avoid_: Audit log, call log, history

## Turns and brains

**Turn**:
Everything from one message of yours to Zwei's final reply to it, including every tool call and the reasoning between them. One Brain runs the whole Turn.
_Avoid_: Request, call, exchange

**Brain**:
One of the four models that can run a Turn: Lite for quick replies, Hydrogen for most, Neon for hard ones, and Private, the local model chosen only by the Private toggle.
_Avoid_: Model tier, engine

**Routing**:
Choosing the Brain for a Turn from your message and the last few Source entries. You can override it with Force.
_Avoid_: Model selection, dispatch

**Force**:
Your choice of a Brain, overriding Routing. On Mac the Chat keeps your choice between messages. On iPhone it applies to the next message only. A forced Turn never falls back to another Brain.
_Avoid_: Pin, lock, override

**Step-up**:
When the routed Brain fails before the Turn has produced output or called a tool, the Turn moves to the next Brain up and the reply says so.
_Avoid_: Fallback, retry

**Private**:
The per-device toggle that runs every Turn on the Private Brain, bypassing Routing. The reply is generated on the device, but its Source entries are ordinary and still reach Gemini through the Writer and later Turns.
_Avoid_: Local mode, offline mode, incognito

## Writes

**Write**:
Any change Zwei makes at a connected service, such as sending mail, posting, commenting, moving an event, marking mail read or setting a Reminder. Every Write needs your explicit permission: a message that leaves nothing material to guess, or a confirmed Proposal.
_Avoid_: Action, mutation, side effect

**Proposal**:
A card in the Chat showing exactly which Writes Zwei would make, all or nothing. It stays open until you Confirm or cancel it, or a revised Proposal replaces it.
_Avoid_: Approval request, draft, pending action

**Confirm**:
Your act of giving permission for a Proposal's Writes, by tapping Confirm or by a reply that plainly accepts it, on either device.
_Avoid_: Approve, allow

## Derived views

Views rebuilt from Topic notes and Source; neither the Writer nor you write them.

**Recent**:
The latest Source entries and the Topic notes changed most recently.
_Avoid_: Short-term memory, working memory

**Timeline**:
The dated events mentioned across Topic notes, in date order.
_Avoid_: History, log

**Links**:
Which Topic notes refer to which, and which Source entries each note cites.
_Avoid_: Graph, backlinks
