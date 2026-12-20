# Independent focused review: full columns 6209285

Date: 2026-11-10 (CST). Reviewer: Codex.

## Disposition

**Changes requested. Do not combine/stage/install this head as cleared.** This is a focused blocking review, not a claim that every line, suite or visual interaction has been independently verified.

Candidate: `62092854da5060b0172b8b1cfad78a7bfcb539e2`, based on `bc732dd342bcd9fb814a4a86e141693b8afff649`.
Bundle: `silkwire/handoffs/claude-code/full-columns/silkwire-full-columns-6209285.bundle` under All Projects.
Host verified the imported bundle SHA-256 `ab961a9440d766499bc7afa38026cdc269395febfe1b610382d84f4900bd9979` and exact revision. Only independent tests and this report were authored; production source is unchanged.

## Blocking findings

1. **Primary-room switches reset existing room-owned reading/panel state.** `SilkwireApp.swift:10–13` selects `RoomUI` using the current conversation ID. Its conversation-ID change handler at line 155 then clears that destination object's pause, reading anchors, Find/context/settings panels, question navigation and shown history limit. The per-room book alone does not preserve state if the integration resets it when the room becomes primary. Two explicit source-integration gates fail. This is code/wiring evidence, not a mounted SwiftUI reproduction. Add a mounted integration check: pause/read older messages and open settings in a side column; promote it to primary and back without resetting either room's state.

2. **Sidebar connection aggregation drops connected off-screen working rooms.** `ConversationStore.swift:1205` filters parked sessions through `paneRooms`. An independent synthetic runtime test on BOTH JSON and SQLite connects Eve in a side room, starts a held reply, and hides that column. Eve's transport remains open and the reply remains in background activities, while `TeammateConnection.label(connectionStates(of: "eve"))` incorrectly reports Not connected. These are two retained failing assertions. Include actual connected parked/background sessions, and genuinely warm cached sessions where applicable, rather than using column visibility as the connection criterion.

3. **Keyboard transcript pause is window-wide, not column-owned.** `ComposerSupport.swift:303–307` installs a monitor per transcript, but the key branch checks only event/window and key code, not which transcript owns the key. Every mounted observer in that window can pause. IMPORTANT qualification: the existing `NSTextView` guard already excludes normal composer caret movement; I have not demonstrated a caret-movement bug. Preserve that guard and scope transcript navigation to the actual receiving transcript, not merely the primary room. This is source-inspected and author-reported; not independently mounted/reproduced here.

4. **Capacity explanation still changes controls geometry.** `RoomPaneControls.swift:92–101` swaps one-line status for a wrapping, up-to-four-line label in the controls HStack without reserving its height. The author explicitly reports the resulting shift. Reserve stable readable space (or an equivalent stable layout); check narrow columns with busy/available transitions. I did not measure pixels independently.

Additional room-ownership review item: question-jump tickets at `SilkwireApp.swift:1371–1378` use `store.conversation.id` even inside a side room's column. The receipt acknowledges primary changes cancel all columns' jumps. Keep side-room navigation owned by its room, and check shared question/job action ownership while changing primary.

## Independently executed checks

`swift -module-cache-path output/review-cache Scripts/test.swift FullColumnsTests TwoRoomComposerTests TwoRoomComposerReviewTests OneOnOneMigrationReviewTests`

Exit 0. Original test files unchanged versus the candidate:
- FullColumnsTests: 583 checks, 0 failures, 0 skips.
- TwoRoomComposerTests: 222 checks, 0 failures, 2 explicit named-pasteboard-service skips; in-memory cases run.
- TwoRoomComposerReviewTests: 11 checks, 0 failures.
- OneOnOneMigrationReviewTests: 54 checks, 0 failures.
- Original routing review SHA-256: `ad8241eabc58b2ac4b07d0676ee05f341e0ea686d9c8ad6100afef975af55811`.
- Original migration review SHA-256: `a666736a8635aaee41a4fcb3b74036be28720f9452148f3d938e96dcfd8da78a`.

`swift -module-cache-path output/review-cache Scripts/test.swift --reuse-core FullColumnsReviewTests`

Corrected independent suite: exit 1, **18 checks, 4 failures**. Two runtime off-screen-working-connection failures (JSON/SQLite) and two source-wiring state-reset failures. Visible connections, continued hidden replies and saved drafts pass. Logs: `output/original-column-gates.log`, `output/independent-column-regressions-corrected.log`. Core fingerprint: `ad3bab127b6fbffe8f3d826d456d7e8b2af9972a6d946e5ca14100970a68ba9b`.

## Honest corrections and failed attempts

- The first independent run had 20 checks/8 failures. Four failures came from MY unsupported assumption that closing an idle column must keep its transport connected. In these fixtures it actually closes, so Not connected is accurate for idle closure. I corrected the test to compare against observed transport state, rather than requiring idle keep-alive. Both original failing runtime WORKING-room cases and both state-reset gates remain failed. The original log is retained as `output/independent-column-regressions.log`.
- One inspection command referenced a nonexistent `ScrollIntentObserver.swift` file and exited 2. The observer was subsequently located and read in `ComposerSupport.swift`; the failed command remains in host evidence.
- Reusing the earlier closed setup task ID was refused by the host. A fresh ordinary bundle-import workspace was accepted. Earlier setup workspace `233DB401-23BA-4873-AC55-4104851AC462` ran zero commands and changed nothing; it is not verification.

## Limits and unresolved evidence

No independent full-suite/base comparison, typecheck, Staging app build, mounted RoomColumn test, accessibility/narrow-width acceptance, live provider test, or hang reproduction was performed. There are already sufficient confirmed blockers to request a revision rather than spend a full release run approving this one. Builder's PracticalReleaseTests failure remains unexplained; isolated passes do not establish a load cause. Require base/candidate comparable-condition evidence before clearance.

Read the complete external `RECEIPT.md` (SHA-256 `3da8e604d32e9fee0c6d61d2681913b4557f174bf0069eefe6cda5ccfc0b60f8`). The reader listed saved hang samples but rejected `hang-once-sample1.txt` as not a regular bounded non-hard-linked UTF-8 file. I did NOT inspect that stack and did NOT use another lane to bypass the refusal. Supply a normal reviewable text copy of the samples. AppKit frames alone do not assign fault to Apple; do not conflate this private candidate hang with older bc732dd provider exits.

## One consolidated builder follow-up

Continue from 6209285; keep the shared full-column design. Preserve each room's existing reading/panel state on primary promotion/demotion; aggregate actual connections including off-screen working rooms; scope keyboard scrolling to its receiving transcript while preserving text-editor exclusions; keep capacity notice geometry stable. Keep question navigation room-owned. Retain original suites and the corrected independent regressions without weakening their intent, adding mounted integration checks for the behaviors the core runner excludes. Provide ordinary readable hang samples and comparable base/candidate evidence for the installer-cleanup failure. Return a new exact head, bundle/hash, full baseline comparison, typecheck/build and visual evidence. No install/push/merge. Reviewer remains Codex.
