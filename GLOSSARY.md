# Zwei

Zwei is one never-ending chat with an assistant on iPhone and Mac, backed by a long-term memory it writes for itself.

## Chat and memory

**Chat**:
The single, never-ending conversation between you and Zwei. There is exactly one.
_Avoid_: Conversation, thread, session

**Source**:
The append-only record of everything that has appeared in the Chat: your messages, Zwei's replies, messages Zwei starts itself, workflow posts, the tool results attached to a turn, and your hand edits to Topic notes. The Chat is a view of Source.
_Avoid_: Transcript, history, log

**Source entry**:
One item in Source, such as a message or a tool result.
_Avoid_: Record, event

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
