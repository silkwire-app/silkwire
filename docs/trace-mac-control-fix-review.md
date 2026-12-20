# Codex review: f423125 Mac-control fixes

2026-11-10. Verdict: CHANGES REQUESTED. Do not combine or install yet.

Candidate f42312572074dc78adad4a4bcba9abfcc968f81b on ef59166. Broker-verified bundle SHA-256: b326ff193fc55263323bdcbc55a5075b60000ed3ceb1f5aa87b43163ed1815b8. Only this report and Tests/MacControlFixReviewTests.swift were added in this private review. No production source changed.

## P1: invitation grace suppresses genuine takeover evidence

ComputerControlCenter.swift pollSystemIdle, around lines 241-250: the new return for input timestamps at or before invitedAt + inviteGrace suppresses ALL idle-fallback input during that interval, not just the approval button's mouse-up or harmless hand-off motion. If monitors miss a genuine key or click at 0.75 seconds, fallback never withdraws the invitation. Later polling does not repair it: the hardware event timestamp remains inside the ignored interval.

Independent reproduction uses the real ComputerControlCenter, arbiter and action/capture path with synthetic clock, idle source and driver. Explicit Let them drive establishes the same invitation/grace used by Allow. Hardware input is injected 0.75 seconds after a synthetic step, beyond the separate 0.5-second synthetic-event exclusion. With no monitor callback, the result is not interrupted and a follow-up screenshot is retained. Identical unmonitored input at 2 seconds interrupts and discards the screenshot. A monitored key at 0.75 seconds also interrupts correctly. The underlying unchanged DriveArbiter accepts idle-only takeover during grace; suppression is in the new center guard.

The test also reproduces a deliberate 40-point monitored pointer move during grace being ignored with its screenshot retained. Blanket pointer grace already exists in the parent DriveArbiter: that is an inherited acceptance gap, not a newly attributed f423125 change. This patch additionally records dismissed motion as judgedInput and prevents fallback from acting on it. Claude's requested check of deliberate takeover during grace therefore does not pass.

The builder's ComputerApprovalWheelTests check genuine input only at 2 seconds, outside the 1.5-second grace. Their hand-off test intentionally treats a 12-point early move as harmless; it does not distinguish that from deliberate takeover.

## Actual verification

Original targeted command exited 0. ComputerApprovalWheelTests 19/19, AskFirstPolicyTests 168/168, DriveArbiterTests 46/46, RoomComputerDeskTests 65/65, RoomComputerStopBoundaryTests 116/116, ComputerHostLaneTests 27/27. Log: output/mac-review-original.log.

Independent MacControlFixReviewTests exited 1: nine checks, four failures. Failed checks are interruption and screenshot-discard assertions for early unmonitored input and deliberate early motion. Log: output/mac-review-adversarial.log. These failures are not suppressed or called passes.

Inspected all production changes in AskFirstPolicy.swift, ComputerControlCenter.swift and ComputerDriver.swift, and the added tests. Stable-app identification now uses native bundle IDs and observed install location while retaining requested-name/library checks. Its 168-check original policy suite passes here; no separate blocking issue established there.

## One builder follow-up for Claude Code #2

Changes requested on f423125. Keep the stable-app identity fix and successful slow-Allow/Let-them-drive behavior. Narrow the approval-input exception instead of ignoring every idle-event timestamp for 1.5 seconds. Preserve prompt takeover for genuine keys/clicks even when monitors miss them; distinguish deliberate pointer movement from small hand-off jitter. Use Tests/MacControlFixReviewTests.swift in Codex receipt 03379ED4-ECBC-410B-BCCB-F5FF22731B4D. Cover input at 0.75 seconds, beyond synthetic exclusion but within invitation grace, including a missed-monitor case and a long action that must post no further events after takeover. Preserve screenshot invalidation and original slow-approval, synthetic-event and jitter tests. Do not weaken failing assertions to accept ignored takeover. Return a new verified bundle/head with original gates and baseline comparisons; no installation or merge.

## Limits

No real mouse, keyboard, app, live library, provider, sign-in or network used. Builder's full-suite comparison remains supplied evidence, not an independent full rerun here. Six original suites were independently rerun. No additional private app build was performed: the reproduced safety blocker is sufficient to request changes. Composer fixes and pending migration are separate, not judged here. No clearance to integrate, combine or install.
