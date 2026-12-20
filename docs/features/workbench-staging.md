# Workbench in Staging

Workbench is a Project inventory. The host task board still owns claims, the Builder still owns commands and receipts, the review ledger still owns independent approval, and the originating room still owns the conversation, job and result. The Workbench can refer to those records across rooms in the same Project. Selecting an item cannot claim work, grant access, run a command, merge, install or approve a review.

## Work and priority

Park and Resume only change whether the item participates in the active queue. They preserve workflow stage and all linked records, including any underlying workspace claim. An older board decodes with active, Normal-priority items. Workbench separates actionable and waiting work and orders each by High, Normal, then Low priority. A blocked dependency, a pending approval or verification, or a missing owner can explain why work is waiting. Ready means Jason approved work on the item. It does not confer execution permissions or imply that a candidate passed review.

A local teammate’s per-turn briefing shows a bounded queue including approved Ready work and actionable blockers. It names omitted actionable and waiting counts. Read the complete Project inventory with `READ_PROJECT {"action":"features","startLine":1,"lineCount":10}` and continue at `nextStartLine`. Filter with `query` set to `actionable`, `waiting` or `parked`. Use `{"action":"feature","query":"F000001"}` for a specific item and its history. The byte budget counts headers and retrieval text. Remote seats retain their existing narrower Project boundary.

## Receiving an outside bundle

1. In Workbench, add or edit the work and choose the delivered Git bundle. Saving records the filename, advertised SHA-1 revision and SHA-256 of the selected bytes. This is **Received—not yet verified**. Workbench neither retains the selected path nor grants the Builder access to it.
2. With the file in an already authorized Project import folder, use the existing trusted workspace bundle import in its originating room. An immutable outside review additionally supplies `reviewBase`, the exact ancestor from the handoff or agreed comparison. The host verifies the existing grant, complete bundle, checksum, revision and ancestry. Workbench does not initiate this operation.
3. Checkpoint and run named build and test checks at the unchanged imported head. Finish in the same room. The workspace’s checkout base is the imported head. Its finished review diff and transfer compare the explicitly agreed ancestor against that head. Editing or committing a different head in this review workspace invalidates the outside verification.
4. Select the originating room, existing task/workspace and finished revision in Workbench. A matched hash, imported revision and finished comparison receipt move the delivery badge to **Needs review** when no approval is linked.
5. A different teammate reads every page of the host’s finished diff and records a review through the existing ledger. Select that approval and the existing checks. Promotion to Ready to test or Done requires exact-head independent approval, passing exact-head build and test evidence, and resolved blockers and dependencies. Done also requires Jason’s acceptance.

Choosing different bundle bytes clears the workspace, candidate, check and approval references even when the advertised revision is the same. It also clears acceptance confirmation. Prior history remains readable. If the prior work was at a build, review or completion stage, the replacement returns it to Review with an unverified receipt badge. The same bundle bytes and revision do not reset evidence.

## Evidence contracts

- Origin room and discussion links come from existing saved conversations and messages. The task selector uses the room’s ledger. Job verification uses the job’s saved workspace ID and physical cleanup state, then its Builder receipt. The evidence view renders results in plain English and shows existing origin-room job state.
- Build and test checks add `verifiedHead` only when both before and after Git checks report the same clean head. Earlier check receipts without this field cannot establish exact-revision evidence. These snapshots do not prove semantic test quality.
- An outside receipt retains `bundleImport.revision`, `sha256` and `reviewBase` from the successful trusted import. Outside revision comparison and finish preserve the normal bundle hash, source-preservation, conflict-scan and review-ledger requirements. No review or check is inferred from a stage label, owner selection or agent text.
- Agent update permissions remain constrained to an unassigned proposal and the agent’s own permitted progress. Priority, parking, assignment, outside intake and acceptance remain Jason’s decisions. The board rejects stale revisions.
