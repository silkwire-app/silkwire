# Codex independent joint review: e838fce

## Verdict: changes requested before the combined install

Candidate: e838fce76971f7ec5b38dacfbf1859bc9107e0fb (step-4 fixes, composer Undo, step-5 live panes). Reviewer changes are confined to Tests/LivePanesReviewTests.swift and this report; production source is unchanged. This is not an installation or integration receipt.

## Findings

### P2 — Question answers bypass the new two-working-room limit

Locations: Sources/Silkwire/ConversationStore.swift:397,854,1250–1260,1960.

Reproduction: start synthetic replies in A and B; open and connect C, which already has a completed teammate question. C's normal Send is correctly blocked by roomCapacityNotice. Click a question choice (answerAsk). That path calls dispatchMessage directly without the capacity check added to canSubmit/send. C starts a third reply despite the two-room limit.

Independently reproduced with both JSON and SQLite libraries: C transport sends=1, new C messages=2, C busy=true, while A and B retain their active requests. These are actual synthetic transport dispatches, not just a disabled-button inference. The new suite fails one expectation for each storage backend.

Bounded correction: enforce the room-start capacity rule at every dispatch entry point, including choice answers, without requiring a draft for non-draft answers. Keep the question open and show the capacity explanation when blocked; do not reserve or silently queue its answer. Recheck automatic and explicit continuation paths against the same rule. Existing busy rooms may still accept talk-any-time messages.

### P2 — The live companion's question stripe is still read-only

Locations: Sources/Silkwire/SilkwireApp.swift:542–565,1432–1433; Sources/Silkwire/JasonAsks.swift:160.

companionSilo constructs TranscriptMessageRow without askActions. Its default is nil, explicitly documented as read-only for companion rooms. JasonAskStripe only renders choices, Something else and Dismiss when actions exist, and Reopen likewise needs actions. Thus a room described as fully live can receive a question but cannot answer or dismiss it in that pane; Jason must promote it with Open first. Expanding its question does not reveal usable answer controls.

This is verified by source tracing and a failing source-wiring assertion, not by a claimed end-to-end GUI click test. It predates the live-pane change as a read-only-companion limitation, but remains an incomplete path in the newly fully-live pane.

Bounded correction: supply question actions bound explicitly to the pane's room ID, including own-words composer focus and pending-draft flush behavior. Do not reuse foreground-only callbacks without inRoom/room-ID scoping. Test answer/dismiss/reopen in B while A stays open, including blocked capacity and unrelated drafts.

## Verified improvements and passing controls

- Original independent BackgroundRoomReviewTests is unchanged: SHA-256 a11f949523bd189efc720078626f3feea3f2cf5c0533a3831b9d10276cc10b5d. All 39 checks now pass, including the prior rename-in-flight and third-room-navigation regressions. No new baseline execution is claimed here; the original failing baseline is in the earlier step-4 review.
- New independent runtime controls pass on JSON and SQLite: normal C Send at full capacity reserves no message and preserves its draft; stopping A does not stop B; freeing capacity does not secretly dispatch C; a subsequent explicit Send is necessary.
- Author LivePanesAcceptanceTests: 70 checks, zero failures. Includes room-scoped sends/stops, persisted setting snapshots, visible-pane Pass continuation, Esc and promotion of an already-working pane.
- Author ComposerUndoTests: 23 checks, zero failures. Mounts real AppKit composers and routes Undo/Redo via menu key equivalents, including owner switches, equal empty drafts, separate composers and clearing after Send. Reviewed the implementation and test assertions; no additional independent Undo suite was added.
- BackgroundRoomAcceptanceTests: 84 checks, zero failures.
- RoomWiringAcceptanceTests: 113 checks, zero failures.
- RoomWiringLeftoverTests: 198 checks, zero failures.
- RoomWiringStep4Tests: suite pass.
- Default gate: all six suites pass (Storage, Project, Refinement, Workroom, Performance, Room).

## Settings and continuation claims: limits, not new regressions

Message.settings and the store payload capture room settings at Send. However NativeRoom never consumes teamSettings, its Turn has no such snapshot, and NativeAgentTransport.send has no settings parameter. Claude's launch and Codex's turn/start still use their existing provider defaults. The panel explicitly says these settings are preview/not applied. Preserve that honest label: these tests prove snapshot isolation, not actual selected-model/effort/speed execution. Provider settings wiring is separate work, not silently approved by this review.

RoomFollowUps.swift and NativeRoom.swift are unchanged versus 0df1d01. The visible-pane session path now permits continuations for that room. Hidden background rooms still only finish already-started replies; Pass/chime-in/task continuations wait until reopened, as the settings copy says. No real-provider continuation or model-selection claim is made.

## Evidence and reproducibility

Use the documented runner, with a compiled matching core before --reuse-core:

- swift -module-cache-path output/panes-review-cache Scripts/test.swift BackgroundRoomReviewTests LivePanesAcceptanceTests ComposerUndoTests BackgroundRoomAcceptanceTests RoomWiringAcceptanceTests RoomWiringLeftoverTests RoomWiringStep4Tests
- swift -module-cache-path output/panes-review-cache Scripts/test.swift --reuse-core
- swift -module-cache-path output/panes-review-cache Scripts/test.swift --reuse-core LivePanesReviewTests

The last command intentionally remains red on this candidate: 17 checks, 3 failures (two runtime capacity failures, one source-wiring failure), reproduced twice. It compiled and executed normally, without fixture errors or deadlines. Logs: output/panes-core-gates.log, output/panes-default.log, output/panes-independent.log and output/panes-independent-confirmed.log. Host receipts record actual exits; logs are ignored build output, not source changes.

The final private Staging build is requested after checkpoint; its actual outcome belongs to the host command receipt, not an assumed success in this report. A passing build cannot clear the two findings.

## Verification limits and unsuccessful probes

Some exploratory searches returned no matches (exit 1), and initial guesses for NativeTransport.swift, LocalOpenClawIdentity.swift and TranscriptMessageRow.swift were wrong (missing-file errors). Correct definitions were subsequently read in AgentTransport.swift, LocalOpenClawSeat.swift and SilkwireApp.swift. These failed/unconfirmed inspection commands are not failed runtime gates and are not reported as passing commands. AppKit spelling/grammar XPC warnings occurred during the passing Undo suite.

No complete test-suite sweep or TalkAnyTime timeout-baseline rerun was performed; the author's timeout report remains unverified here. No live providers, original library, accounts, sign-ins, installs, stable app, merge, push, or deployment were used. Review tests exercise synthetic transports and private fixture libraries; the question-pane UI finding is source-level verification only.
