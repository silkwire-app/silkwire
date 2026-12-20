# Diagnostic and seed-library source authority

## Scope

The broker's diagnostic copy and the standalone Staging seeder must represent the saved
library, not its pre-SQLite JSON backup. No room switching, provider connection, installer,
source-library migration or live-library changes are part of this slice.

## Runtime entry points and sources

| Path / entry point | Before | Now |
| --- | --- | --- |
| `Sources/Silkwire/StagingDiagnosticCopy.swift` / `create` | Reads `workspace.json` directly; scopes JSON before draft-media restoration | Calls `LibrarySnapshot.read(projectID:)`; SQLite publication wins; same existing `isolatedSnapshot` sanitizer and descriptor-relative exclusive destination writes |
| `Sources/Silkwire/NativeBuilder.swift` / diagnostic action | Calls the above builder inside its current Project authorization and assigned workspace | Same caller, unchanged; inherits reader fix without changing broker authority |
| `Scripts/seed-staging.swift` | Reads `workspace.json` directly, accepts only model JSON versions 1–5 | Compiles a private storage-only helper from this source tree, calls the same reader, accepts its portable snapshot; existing ID replacement / identity and grant stripping / new private Git clone and exact-source grant behavior retained |
| `Tools/LibrarySnapshotMain.swift` | Absent | Small helper for seeder; links only LibraryDatabase, DraftAttachmentStorage and LibrarySnapshot, not the app or providers |
| `Sources/Silkwire/WorkspaceEnvironment.swift` / `isolatedSnapshot` | Sanitizes an already-loaded in-memory workspace; does not select a file | Unchanged; diagnostic copies still pass through it |
| `Scripts/agent-test.py` / launch | Copies candidate app into private session; creates an empty private library, not a source-library clone | Unchanged: no owner-library source read |
| `Sources/Silkwire/AgentTestSession.swift` / start | Generates synthetic messages/rooms in the private store | Unchanged: synthetic in-memory data, not stale JSON import |
| `Sources/Silkwire/StagingDiagnostics.swift`, `TrustedStagingDiagnostics.swift`, `NativeVisualDiagnostics.swift` | Synthetic diagnostic fixtures or views; no source-library seeding reader | Unchanged |
| `Scripts/create-simulator-sample.py` | Generates a synthetic iOS sample project, not a Silkwire library | Unchanged |

The two general-purpose source-library readers above are the only paths needing authority
changes. The generated JSON is a portable snapshot for the private copy; writing JSON in the
**destination** does not mean reading the old source JSON when SQLite is authoritative.

## Selection and consistency

1. An existing, unmarked `SQLite Library` is the published library: read
   `SQLite Library/Library.sqlite` plus its committed WAL and referenced Media. Never fall
   back to JSON if the database, workspace metadata or a required attachment is missing,
   damaged or unsupported.
2. A still-marked `.silkwire-migration-staging` copy has never received app saves. JSON
   remains current. The reader does not remove the marker or finish migration.
3. With no SQLite root, read the JSON-only library through one descriptor. Atomic JSON
   replacement cannot splice two saves. JSON version-6 draft-media manifests are restored
   to portable model JSON; legacy inline model JSON remains supported.
4. SQLite opens with READONLY and NOFOLLOW, no CREATE, no journal-mode changes, no schema
   migration and no `SQLiteWorkspacePersister.load()` (which can externalize drafts).
   A deferred read transaction pins one committed revision for metadata, rooms, messages
   and attachment rows. It sees the previous complete commit during a held writer, not
   half a save. Referenced immutable media is verified using the existing digest loader.
5. A scoped diagnostic filters Project and room ownership **before** restoring draft,
   queued or message media. Another Project's missing media is never read or exported.
6. Read-only means no source content saves, checkpoint, migration, attachment writes or
   normalization. SQLite may use its normal transient SHM reader coordination; the durable
   byte-invariance tests cover main database, WAL, JSON, markers and media, not volatile SHM.
   The snapshot is an independent portable document, not a live mirror or provider session.

macOS note: Foundation can normalize /private/var to /var. SQLite NOFOLLOW refuses that
system symlink, so the read-only database open uses realpath after rejecting a linked or
non-regular database leaf. Snapshot source validation checks linked parents and media paths.

## Receipts

`sourceKind` identifies `sqlite` or `json`. For JSON the source hash continues to identify
exact original manifest bytes. For SQLite it hashes canonical logical JSON from the chosen
committed revision (and selected Project for diagnostics), not the main SQLite file, which
may omit newer WAL commits. The seeder additionally records `snapshotDataSHA256` for the
portable input bytes and observes the same authoritative source again after importing.

## Other storage copies, deliberately not changed

- `LibraryLayout.exportProject` already snapshots its **split-layout SQLite Project DB**
  via VACUUM INTO and copies referenced media. It is not the app's single-library diagnostic
  builder or test-library seeder; its existing writable source open is outside this slice.
- `LibraryLayout.exportLibrary` and import/match verification are split-layout storage
  tooling, not source selection for diagnostics. No layout migration is introduced here.
- `StagingInstaller.swift` and `Scripts/promote-working.swift` make full library backups
  for stopped-app installation/promotion under their existing locks. They are not seeds or
  diagnostic exports; no installer/promotion actions run in this slice.
- `RoomCaptures.swift` records view/draft state; it does not clone a persisted library.

## Synthetic fixture paths

The explicit existing JSON-to-new-library copies are intentionally JSON-only fixtures:
`Tests/ComputerRoomTests.swift`, `TeamMemoryTests.swift`,
`BackgroundJobEndToEndTests.swift`, `BackgroundJobRoomTests.swift`,
`FocusedParticipantRemovalTests.swift`, `BackgroundRoomAcceptanceTests.swift` and
`MemoryManifestTests.swift`. They create synthetic workspaces, use the CLI test store's
JSON default (no installed Staging bundle / SQLite opt-in), and copy their own saved JSON
into independent restart fixtures. They are not a license to copy JSON from an arbitrary
real or SQLite-backed library. Their byte-level JSON persistence assertions stay intact.

`Tests/StagingTests.swift` builds a sanitized synthetic model snapshot and encodes it to
a fresh JSON fixture. `ReliabilityAcceptanceTests.swift` and `DraftMediaRecoveryTests.swift`
exercise the actual diagnostic builder from synthetic JSON/JSON-media sources and now
also guard backward compatibility with the new reader. `SQLiteRestartAcceptanceTests.swift`
copies a whole synthetic SQLite library in its crash/restart matrix, not workspace.json
in place of SQLite. LibraryDatabase/Layout tests' optional LIBRARY_SAMPLE inputs explicitly
accept a **private JSON sample file** to test import equivalence; they are not current-library
readers. Live-provider history tests generate synthetic provider transcripts, not app-library
seeds, and are not run.

The delivery's `workspace-json-inventory.txt` lists every tracked Scripts/Sources/Tests
workspace.json reference with line numbers, including pure fixture writers, expected-failure
backup reads and persistence assertions; these are not silently reclassified as live readers.

## Regression coverage and limitations

`DiagnosticSnapshotTests` migrates a synthetic library through the real import path,
then adds SQLite-only messages, a room, message/draft/queued media and a foreign Project.
It calls the real diagnostic builder and seed CLI, including while a real writer is held
uncommitted; checks current content, scope, independent ownership, no replay and durable source
invariance; covers SQLite with no JSON backup, JSON-only external media and corrupt SQLite.

`LibrarySnapshotReaderTests` commits an actual second connection during attachment
restoration and checks that every query stays on the earlier revision, then verifies the
next snapshot sees the entire newer commit. It checks rejected writes, no schema migration,
missing published DB failure, migration-marker authority and missing foreign media isolation.

Only synthetic libraries and offscreen CLI suites are used. Building Staging does not install
or launch it. No live-provider, owner-library, interactive UI or installation result is claimed.
Actual suite/build exit statuses and inherited failures belong in the handoff receipt.
