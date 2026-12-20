# Independent review: rooms step 4, 0df1d01

Reviewer: Codex. Decision: **changes requested**. No app source changed, integration, installation, real provider connection, external send or original-library access in this review. Deliverables are this report and Tests/BackgroundRoomReviewTests.swift only.

## Exact input

- Candidate: 0df1d012da5da8b7b29a730d979cce1e44a9dedf.
- Bundle: silkwire/handoffs/claude-code/rooms-step4/silkwire-rooms-step4-0df1d01.bundle, All Projects grant.
- Bundle SHA-256: 19f9b4049841c51e9a64747d00a950f1e381937222e14a77c1ca78f9f7a9d514, independently verified by WORK_PROJECT import.
- Base production: f354374845af7650100e83eed0a71e45f58830b0.
- Commit order: 444b0fa tests, 4a621e9 routing fixes, 0df1d01 feature.
- Eve's unchanged Step4 test blob is 7e231f69b5c53e8582c90fa7b14d8164c503aead, matching her recorded delivery. No upstream test assertion was edited.

## R1 — P2: fence a local OpenClaw rename while a background reply uses the old author

ConversationStore.swift:597–608 and 2224–2232 (candidate line numbers).

`setLocalOpenClawDisplayName` only checks `canChangeConversation`, which reflects the on-screen session. Once Eve's reply is in `backgroundSession` and the visible room is idle, renaming is accepted. It changes the global `names["eve"]` immediately, without changing the author of the existing reply card. `updateReply` subsequently searches for the NEW name on that OLD card, so later deltas and the terminal state are silently discarded. The outgoing request still settles and the background indicator disappears. This is lost reply content, not just a cosmetic label mismatch. Reopening SQLite cannot recover the missing tail from its saved transcript.

Reproduction, synthetic transport through the real store, Staging enabled and `sqlite: true`:

1. Start a held Eve reply in A, receive `Before rename.`.
2. Control: trying to rename while A is visible is refused.
3. Switch to idle B; A genuinely continues in the background.
4. Rename to `Review Renamed Seat` through the store API; returns true.
5. A emits ` After rename.` and finishes completed.
6. The original card remains under its original author, but lacks the tail and does not become completed. The missing completed text also fails after SQLite reopen.

The three regression assertions reproduce in the first full run, an isolated repeat and a second full run. No app source was modified between these runs. The foreground refusal control passes. The test accepts either a refused rename or a safe rename that preserves the existing author, full text and terminal state; it does not require rewriting historical authors.

Requested repair: make global identity mutations account for all live sessions, or bind reply updates to an immutable request/seat author captured at dispatch. Keep the independent assertions unchanged. Audit related global operations for the same foreground-only-idle assumption; a background session is live even when `store.busy` is false on screen.

## R2 — P2 product contract gap: capacity blocks browsing, not just a third send

ConversationStore.swift:859–870 and selectConversation:716–755.

With A and B replying, opening idle C with `reconnect: false` is refused. This reproduces the limitation Claude identified. Both running requests are preserved; this is NOT evidence of cancellation or cross-room writes. Importantly, A and B CAN still be swapped at capacity: it is not literally impossible to switch any room.

The approved request was a third SEND waiting, not a third conversation becoming inaccessible to read. My `third-room-browsing` scenario has one failing product assertion and passing no-stop/no-reconnect/live-room-swap controls.

There is a real architectural reason for the present behavior: the implementation holds one foreground live session and one background live session. Opening C as the foreground would require retaining both live sessions off screen, or separating the read-only presentation from the live writing session. Simply removing the refusal or increasing the send limit is not safe: `moveSessionToBackground` has only one slot and must never overwrite another live session.

Requested resolution: preserve read-only access to an idle third conversation while retaining exactly two active sessions and independently addressable Stop controls; continue refusing a third dispatch. Alternatively, obtain explicit product acceptance of the narrower browsing restriction and describe it accurately. Do not quietly broaden concurrency to three active requests.

## User-facing explanation

The Settings caption in MemorySettings.swift describes a room as keeping working, but does not say Pass, chime-ins and task continuations wait until the room is reopened. docs/one-other-room.md does disclose it. Put that limitation in the actual setting explanation as Eve requested. This review is NOT asking for autonomous off-screen follow-ups as an unapproved feature expansion.

Turning the setting off while work exists currently drains existing work rather than cancelling it; the background Stop remains available. My lifecycle scenario passes. That sensible behavior also deserves a short explanation; off does not abruptly kill a running background reply.

## Independently reproduced evidence

All execution requests are direct host checks: no Python/bash subprocess orchestration, absorbed failing statuses or expected-red-as-green wrapper.

- Seven upstream suites, runner exit 0: RoomWiringAcceptanceTests **113/113**; RoomWiringLeftoverTests **198/198**; RoomWiringStep4Tests **300/300**; RoomRouteRestTests; RoomFollowUpWiringTests; BackgroundJobRoomTests; BackgroundRoomAcceptanceTests **80/80**.
- Default gate, direct runner exit 0 (six suites).
- Seven storage/planner/name suites, direct runner exit 0: SQLiteStoreSwitchTests (31/31), SQLitePersisterTests, SQLiteReviewFixTests, SQLiteDurabilityReviewTests, SQLiteRestartAcceptanceTests, RoomFollowUpsTests, LocalOpenClawIdentityTests.
- Independent suite first version: 38 checks, 4 failures, runner exit 1.
- Added foreground-rename control without changing the assertions: **39 checks, 4 failures**, runner exit 1. Three R1 assertions plus one R2 product assertion.
- Isolated R1 repeat: **8 checks, 3 failures**, runner exit 1. These failures remain failures in the host receipt.
- JSON AND SQLite failure-isolation scenarios pass: background transport failure preserves partial text, the other room keeps streaming, its unsent draft/file bytes are unchanged, retired callbacks are ignored, no request replays, and both histories reopen independently.
- Background Project revocation closes only the matching session; the foreground continues; live background archive/delete/Project-edit fences pass.
- Disabling the setting retains independent background Stop; no third room is admitted; idle switching returns once replies finish.

The upstream acceptance suite already proves same-provider concurrent transports, interleaved replies, both Stops, session swaps, receipts, unread/chime, restart and setting-off defaults. These are substantial improvements and are not invalidated by the two findings.

Final committed-head test/build commands and their exact exits are recorded with this workspace receipt after the checkpoint. The private Staging build is requested through the documented build script; no build is claimed before its host-produced result.

## Limits and truthfulness

- TalkAnyTime's 480-second timeout on all three upstream revisions is reported in the delivered RECEIPT.md. It is a failure, not a green suite. I did not repeat the eight-minute run or independently establish a performance equivalence in this review.
- I did not repeat the upstream mutation campaigns here. Their deliberately red results are not production failures or passes; the delivered receipt distinguishes the baseline mutation-application error from a real caught mutant.
- This is synthetic store/transport integration, not a running-app screenshot or live concurrent provider acceptance. No remote sign-in, remote approval, real Computer Control operation or real Builder process was exercised.
- Known background follow-up deferral remains a documented limit, not proof of autonomous background work.
- The actual Jason library was never read or migrated by these tests. SQLite fixtures are new synthetic libraries only.
- Some large command outputs were shortened/truncated by the host; exact gate totals were subsequently read from the saved per-suite logs using bounded matching lines. Runner exit codes are retained independently of those display limits.

Before installation, R1 must be fixed and independently rechecked. Resolve R2's product contract and clarify the setting. No blanket approval of 0df1d01 is given.
