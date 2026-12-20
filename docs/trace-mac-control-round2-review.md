# Codex re-review of 8436859

Verdict: original takeover findings reproduced as fixed; CHANGES REQUESTED for a new jitter-policy regression. No installation clearance.
Candidate 843685911c76c94cdce924b77498786f6d098d5b; broker-verified bundle SHA-256 5e2f61ea4fb0d2407554e26ca5aa8f128fb0624971a95f588534791a95f48d91.

## Verified improvements

The original MacControlFixReviewTests file is byte-identical to my original reproducer: SHA-256 47b0db7f4697ec5f28bfbfb436d4cdb7eac30068519f9809543f3a9900e9e90f. All 9 checks now pass. The blanket 1.5-second idle exclusion is replaced by 0.05-second approval slack. The second post-Allow invitation is removed, avoiding overwriting an intervening takeover. Existing slow-Allow tests and the long-action tests pass: a single Allow releases the approved action without a second button press, and real input at 0.75 seconds stops subsequent synthetic steps and removes the screenshot.

## P2: individually ignored jitter now accumulates into a false takeover

ComputerControlCenter.humanInput adds every pointer delta to graceMotion before DriveArbiter filters sub-2-point events. Thirty 1-point events during grace cross the new 24-point threshold; the center converts an event to nil pointerDelta, bypasses jitter filtering, pauses the action and discards its capture. DriveArbiter still explicitly defines movement below 2 points as sensor jitter. The builder's single-jitter check does not cover repeated jitter.

Independent six-check suite runs against the real center, fake clock, fake driver and fake OS idle source. On 8436859, early monitored key and accumulated deliberate 8-point motion pass; repeated individually sub-jitter movement produces two failed assertions (false interruption and consequent capture loss). On an archived f423125 parent in this workspace, the same suite passes the repeated-jitter case and fails only deliberate-motion assertions. This establishes a policy behavior change, not a claim that physical hardware jitter frequency has been measured. Tiny individual deltas can also represent intentional slow motion; the fix must address that tradeoff rather than silently contradicting the existing jitter contract.

## Recorded runs

- Original eight-suite gate command exits 0: MacControlFixReviewTests 9/9; ComputerApprovalWheelTests 32/32; AskFirstPolicyTests 168/168; DriveArbiterTests 46/46; RoomComputerDeskTests 65/65; RoomComputerStopBoundaryTests 116/116; ComputerHostLaneTests 27/27; ProviderSetupTests passes. output/mac-round2-gates.log.
- MacControlRound2ReviewTests: exit 1, 6 checks/2 failures, both repeated-jitter assertions. output/mac-round2-independent.log.
- Parent comparison: exit 1, 6 checks/2 failures, both deliberate-motion assertions; repeated jitter passes. output/mac-round2-parent/output/round2-parent.log. Initial attempt failed before tests because its output directory was absent; corrected attempt above is the actual comparison.
- No production edits, no independent app build or whole-suite run, no live mouse/keyboard, providers or library access. Only this report and the new synthetic suite are added.

## Limits and release judgment

The inherited 0.5-second idle-fallback blind interval after synthetic events remains. Monitored keys at 0.1 seconds interrupt in my new test, but this does not prove safety if monitors miss them. I would not advertise unconditional immediate takeover or clear unattended driving with missing input monitors on that basis. This is an inherited limitation, separate from the newly reproduced P2; real input-monitor availability and live takeover still need validation. My passing ProviderSetup run does not prove the reported full-run timing failure is harmless; it remains a recorded intermittent result, not a verified new regression.

## One consolidated follow-up for Claude Code #2

Keep the now-passing original 9 checks and long-action/slow-Allow gates. Address repeated sub-jitter motion being promoted to a takeover during grace without restoring blanket suppression of deliberate movement. Use Tests/MacControlRound2ReviewTests.swift from receipt 651E1A52-867A-49CF-B528-93D77F39A89A; preserve real-key and deliberate-motion assertions. If choosing a different jitter policy, document and justify it explicitly with discriminating jitter versus slow-intent tests rather than simply deleting the failing assertions. Retain the half-second missed-monitor limitation in the receipt. Return new exact head, bundle/hash, baseline comparison and Staging build evidence; no install, push or merge.
