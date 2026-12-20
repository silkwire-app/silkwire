# Connecting SQLite to Silkwire's saving (stage 1b)

Base: the running app's source 32787b0, with the approved storage layer (16e9e70) ported as ef61a61.
The storage suites (SQLiteReviewFixTests, LibraryDatabaseTests, LibraryLayoutTests, LibraryCrashTests,
SQLiteDurabilityReviewTests) and StorageTests pass on this base.

## Approach: keep the app's save rules, change only what a save writes
ConversationStore already has the ordering and safety rules outside Codex's checklist depends on: one serial
persistence queue, a durable save before a message goes to a teammate, coalesced background checkpoints, and
Stop/request guards. Those stay exactly as they are. What changes is the work done inside each save:

- Today: encode the whole library to JSON (about 2.2 s) and rewrite workspace.json.
- New: compare the snapshot with what was last written and upsert only the conversations and messages that
  changed, in one SQLite transaction, on the same serial queue.

Change detection must not re-encode everything (that is the 2.2 s). Plan: make Message and Conversation
Equatable and keep the last written value per message on the persistence queue, so an unchanged message costs
a comparison, not an encode. To be measured with the existing signposts before anything ships.

## Stale writes (checklist point 3)
Every message row gets a revision number from the store's persistenceRevision. An upsert carrying an older
revision than the stored row is refused by the database itself, not only by queue order.

## First launch (checklist point 4)
After the library lock is held: import workspace.json with LibraryLayout.importLibrary (lock, hidden staging
folder, exact verification, durable publication). workspace.json is never rewritten again and stays as the
backup. Later launches load from SQLite. A failed import reports an error and leaves the app on the JSON file,
with nothing sent.

## Non-message data (Eve's point)
Projects, preferences, drafts, room membership and job state are saved with the conversation or app records
they belong to, and get a restart test each.

## Order of work
1. Equatable models and the change detector, measured.
2. Revision-checked upserts in LibraryDatabase, with the stale-write test outside Codex specified.
3. Swap the three save paths to the incremental writer behind one switch; JSON path kept as fallback.
4. First-launch import and load from SQLite, with the failure-and-retry test.
5. The four checklist acceptance tests, then outside Codex review before any install.
