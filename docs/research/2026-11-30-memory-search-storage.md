# Research: local search and CloudKit storage for memory

Issue: [#28](https://github.com/tejas-kale/Zwei/issues/28), child of map [#24](https://github.com/tejas-kale/Zwei/issues/24). Date: 30 November 2026.

## Answer

Keep one local SQLite database per device as the memory store and search it with **FTS5 (BM25) plus a regex scan**; sync through CloudKit with **one small record per Source message and per Topic note, and the Core file as one record**, all text in `encryptedValues`. Leave embeddings out of the first build: they cost an hour of indexing and 200 MB per device at 100K messages, and neither SoMem's lexical index nor GrepMem needs them.

At about 100K messages (roughly 100–150 MB of text):

| Option | Index build | Extra size on disk | Query |
| --- | --- | --- | --- |
| FTS5, `porter unicode61`, BM25 top 20 | 2.2 s | 44 MB (about 30% of text) | 0.4–29 ms |
| FTS5, `trigram` (substring and indexed `LIKE`) | 12 s | 410 MB (about 2.75× text) | under 1 ms |
| Regex over plain text, no index | none | none | 0.1–1 s per pattern |
| `NLEmbedding` sentence vectors, brute-force cosine | about 1 hour (35 ms per message) | 205 MB (512 floats per message) | 1.2 ms |

Measured on this Mac (Apple silicon, macOS 27.2.1, system SQLite 3.54.0) over 100K synthetic messages; an iPhone will be slower. See [Method](#method).

## What Zwei stores today, and why it will not scale to one chat

- `JSONFileChatStore` writes **one JSON file per chat**, re-encoding the whole chat on every save (`Packages/ZweiCore/Sources/ZweiDomain/ChatStore.swift`). With a single never-ending chat, every new message rewrites the whole history: about 150 MB at 100K messages.
- `SyncedChatStore.save` rebuilds a `CloudRecord` for **every** message in the chat and compares each with its `known` dictionary to find what changed (`SyncedChatStore.swift`, `ChatRecords.records(for:)`). That is O(history) work and memory per message, and `known` holds a copy of every record.
- CloudKit mapping (`ChatRecords.swift`, `CloudKitDatabase.swift`): one `Chat` record per chat and one `Message` record per settled message in a custom zone `Chats` in the private database. Metadata (ids, dates, role, status, model) is in plain fields; title, text, failure detail and tool results are in `encryptedValues`. Saves use `savePolicy: .allKeys` (last writer wins); pulls use `recordZoneChanges` with a stored change token.
- `CloudKitDatabase` batches modifies at **400** items per request. Apple's `CKSyncEngine` documentation states a per-request limit of **250** records (saves plus deletes) that fails with `limitExceeded`; Zwei does not split on `limitExceeded`. See [Unverified](#unverified).
- PiDurableKit already links the system `sqlite3` library (`linkerSettings: [.linkedLibrary("sqlite3")]` in its `Package.swift`), and Zwei keeps working state in `working-state.sqlite` (`App/AppModel.swift`). A SQLite memory store adds no new dependency.

The per-message record shape suits an append-only Source log. The local store and the save path have to change: append rows, push only new rows.

## Local search options

### SQLite FTS5

- **Available on Apple platforms without a custom build.** The macOS system SQLite reports `ENABLE_FTS5` in `PRAGMA compile_options` (3.54.0 on macOS 27.2.1), and the iOS 27.2 SDK header declares SQLite 3.54.0 with the FTS5 API. GRDB enables FTS5 by default against system SQLite since 6.7.0 ([GRDB README](https://github.com/groue/GRDB.swift/blob/master/README.md), "Enabling FTS5 Support"; changelog #1336). The system build also has `OMIT_LOAD_EXTENSION`, so a vector extension such as sqlite-vec cannot be loaded at run time; it would have to be compiled in.
- **BM25 is built in.** `bm25()` returns lower values for better matches, so `ORDER BY bm25(fts)` gives best first ([FTS5 §5.1](https://sqlite.org/fts5.html)). SoMem's own index is lexical BM25 too: `rank_bm25.BM25Plus` over Topic and Source files, "no embedding model or vector store" (`code/src/retrieval/bm25.py` in [Qi202/SoMem](https://github.com/Qi202/SoMem)).
- **External-content tables** index text kept in an ordinary table without storing it twice; keeping the two in step is the app's job, usually with triggers ([FTS5 §4.4](https://sqlite.org/fts5.html)).
- **Trigram tokenizer** gives substring matching and indexed `LIKE`/`GLOB`, but substrings under 3 characters match nothing ([FTS5 §4.3.4](https://sqlite.org/fts5.html)). It made the index 9× larger than `porter` here.
- **Size levers:** `detail=column` or `detail=none` shrink the index (SQLite's own test: 743 → 340 → 134 MiB) but lose phrase and `NEAR` queries ([FTS5 §4.6](https://sqlite.org/fts5.html)). `optimize` merges segments; `automerge` (default 4) does it gradually ([FTS5 §6.1, §6.9](https://sqlite.org/fts5.html)).
- **Measured:** appending one message and its index row, with commit, took 0.14 ms. BM25 top-20 took 0.4 ms (phrase), 1.6 ms (rarer word), 3.6–3.8 ms (prefix, two-word AND) and 29 ms (a very common word, where every match is ranked).

### Regex over plain text (GrepMem)

- GrepMem keeps "an append-only plain-text log of the agent's complete history" and gives the agent a regular-expression search tool; it needs no embeddings or index ([arXiv 2611.25123](https://arxiv.org/abs/2611.25123), abstract).
- **Measured:** scanning 149 MB with a simple pattern took about 0.1–0.15 s (Python `re`, line by line or whole file). A pattern with word boundaries and a gap (`\bA\b.{0,40}\bB\b`) took about 1 s; `/usr/bin/grep -E` took about 1 s too. A `LIKE '%…%'` full scan of the SQLite table took 0.15 s.
- Fine for a model tool call (seconds are acceptable next to a Gemini round trip), and it degrades linearly. In Zwei it can run over the SQLite text column: register a `REGEXP` function with `sqlite3_create_function_v2` backed by `NSRegularExpression`, or scan rows in Swift. No separate log file is needed.

### On-device embeddings

- `NLEmbedding.sentenceEmbedding(for:)` (iOS 14+, macOS 11+) gave **512-dimensional** vectors here. Embedding 1,000 messages took 35 s (35 ms each), so 100K messages is about an hour of one-off work per device. Vectors at float32 take 205 MB; a brute-force dot product over all 100K with Accelerate took 1.2 ms.
- `NLContextualEmbedding` (iOS 17+, macOS 14+) is a per-token model whose assets may need `requestAssets` first; Apple points to `NLEmbedding` for semantic similarity and to Create ML for classifiers ([NLContextualEmbedding](https://developer.apple.com/documentation/naturallanguage/nlcontextualembedding)). Here it reported dimension 512 and a maximum of 256 tokens, then failed to load in the sandbox, so no timing.
- SoMem's optional embedding index uses `sentence-transformers/all-MiniLM-L6-v2` and rebuilds it in memory (`code/src/retrieval/embedding.py`). A Core ML port of that model is the alternative to `NLEmbedding`; not measured.
- Do not sync vectors: they are derivable, large and would count against the user's iCloud quota. If embeddings come later, embed **Topic notes and Core** (hundreds to a few thousand short texts) rather than every message; that takes seconds, not an hour.

## CloudKit storage

### Limits that matter

- **Record size:** a record's data "must not exceed 1 MB. Assets don't count toward this limit" ([CKRecord](https://developer.apple.com/documentation/cloudkit/ckrecord)). Strings "can be any length", but Apple advises a `CKAsset` "to store large amounts of text" and for any value "more than a few kilobytes" ([CKAsset](https://developer.apple.com/documentation/cloudkit/ckasset)).
- **Encryption:** `encryptedValues` covers strings, numbers, dates, data and arrays; encrypted fields "can't have indexes" ([Encrypting User Data](https://developer.apple.com/documentation/cloudkit/encrypting-user-data)). Assets are always encrypted, chunk by chunk, with the key kept in an encrypted field in the private database (same page). Search therefore has to be local: the server cannot search encrypted text.
- **Assets:** stored apart from the record; fetched data lands in a staging area the system clears, so copy it out; no delta updates — changing an asset uploads a new file, and the old one is orphaned and deleted later ([CKAsset](https://developer.apple.com/documentation/cloudkit/ckasset)).
- **Quota:** "Data in the private database counts toward the user's iCloud storage quota" ([privateCloudDatabase](https://developer.apple.com/documentation/cloudkit/ckcontainer/privateclouddatabase)); a full quota returns `quotaExceeded`, and the user must free space ([quotaExceeded](https://developer.apple.com/documentation/cloudkit/ckerror/code/quotaexceeded)). 100K messages are about 100–150 MB of text: small next to a typical iCloud plan, but not nothing.
- **Request size and rate:** the server "may reject large operations" with `limitExceeded`; split into smaller batches ([CKModifyRecordsOperation](https://developer.apple.com/documentation/cloudkit/ckmodifyrecordsoperation)). `requestRateLimited` and other errors carry `CKErrorRetryAfterKey`, the seconds to wait ([requestRateLimited](https://developer.apple.com/documentation/cloudkit/ckerror/code/requestratelimited)).
- **`CKSyncEngine`** (iOS 17+, macOS 14+) schedules pushes and pulls, batches sends within the per-request limit and keeps unsent changes pending, but leaves `serverRecordChanged` conflicts to the app ([CKSyncEngine](https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5)).

### Records or assets for each kind of memory

| Memory | Shape | CloudKit mapping | Why |
| --- | --- | --- | --- |
| Source (transcript) | Immutable, append-only, about 1 KB per message, 100K+ | Keep today's `Message` record per message: plain metadata, `text` in `encryptedValues` | Written once, never conflicts; a new device pulls them through the zone change feed; each is far under 1 MB. |
| Topic notes | Model-written Markdown, a few KB each, rewritten often, hundreds to low thousands | One `TopicNote` record per note: plain `slug`, `updatedAt`, `revision`; encrypted `title`, `body` | A record re-save sends only that small record; the change feed delivers only the latest version, so 20 rewrites between syncs cost one download. An asset would upload a whole new file per edit and orphan the old one. Switch a single note to an asset only if it nears 1 MB. |
| Core | One bounded file; SoMem caps it at 3,000 tokens (`core_max_tokens` in `code/src/management/config.py`), about 12 KB | One `Core` record with an encrypted `body` | Well under 1 MB. |

**Conflicts.** Topic notes and Core are the only memory both devices may rewrite. `.allKeys` would silently drop one device's edit. Save them with `.ifServerRecordUnchanged` and, on `serverRecordChanged`, re-run the writer on the server copy (or merge by Markdown section) before saving again. Source messages need no conflict handling, as today.

**Many small, frequent writes.** CloudKit coalesces naturally if Zwei batches: queue note changes locally, push one modify per turn (or let `CKSyncEngine` schedule), and keep each batch under 250 records. Rate-limit errors carry a retry delay; honour it.

**First sync of a new device.** About 100K `Message` records arrive through `recordZoneChanges` in pages; the local store then builds FTS5 in about 2 s. If the record count proves slow to pull, closed months of Source could later be packed into one compressed JSONL asset per month; not needed to start.

## Recommendation

1. Replace `JSONFileChatStore` for memory with a local SQLite database: `message` table (append-only Source), `topic_note`, `core`, and an external-content FTS5 table (`porter unicode61`, `detail=full`) kept in step by triggers.
2. Give the model two tools: `search(query)` (FTS5 BM25, top N with snippets, over Source and Topic notes) and `grep(pattern)` (regex over the same text, capped matches). Skip the trigram index; its 410 MB buys only substring speed that regex already covers.
3. Sync with one record per message, per Topic note and for Core, content in `encryptedValues`; push only new or changed rows, not the whole chat.
4. Use `.ifServerRecordUnchanged` for notes and Core, and split batches at 250 or on `limitExceeded`.
5. Defer embeddings; if added, embed Topic notes and Core only, locally, never synced.

## Method

- 100K synthetic messages from `/usr/share/dict/words` with Zipf-weighted word choice, alternating user (10–80 words) and assistant (80–400 words) turns: 149 MB of text. Real English words are shorter, so real data at 100K messages is likely nearer 100 MB; long assistant replies push it up.
- FTS5 and regex timings: Python 3 `sqlite3` (SQLite 3.54.0) and `re`, WAL mode, after `optimize`; query times averaged over 20 runs; sizes from `dbstat`.
- Embedding timings: a compiled Swift program using `NaturalLanguage` and Accelerate `cblas_sgemv`, run inside a sandbox that blocked the `naturallanguaged` XPC service, which may have slowed `NLEmbedding`.
- Hardware: this Mac (Apple silicon, macOS 27.2.1); exact model not readable in the sandbox. No iPhone measurements.

## Unverified

- **iOS system SQLite has FTS5:** inferred from the iOS 27.2 SDK header (FTS5 API declared, SQLite 3.54.0) and GRDB enabling FTS5 by default; `PRAGMA compile_options` was not run on an iPhone or simulator (the simulator service was unavailable in the sandbox).
- **iPhone speed:** all timings are from a Mac; expect slower, especially `NLEmbedding` indexing.
- **Request limit 250 versus 400:** the `CKSyncEngine` page states 250 records per request; `CloudKitDatabase` assumes 400. Not tested against real CloudKit.
- **Pull speed for 100K records and per-record storage overhead:** no Apple figure found; not measured.
- **`NLContextualEmbedding` speed** and **`NLEmbedding` retrieval quality** on real chat text: not measured.
- **Swift `NSRegularExpression` speed** compared with Python `re`: not measured.
