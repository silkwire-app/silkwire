# Shared memory corrections in Staging

Base: `16295b1439ee1abb9ae484304db0525d0ccd955d`, recovered from the memory audit's installed Staging source bundle. This candidate lives on a private branch/worktree. It is not installed or merged.

In Staging, Settings → Memory → Correct lets the user enter a correction and explicitly choose its statement type. “Supersede original and save” creates a new note, marks the original as superseded and links both pages by stable IDs. There is no automatic supersession based on disagreement, matching text or an agent's REMEMBER marker.

The original keeps its text, author, creation time, room/request provenance and prior Alexandria revision. Correction chains keep immediate links in both directions; the agent reader also supplies the current end of the chain. Settings can navigate the retained notes without changing rooms or Projects. Ordinary Alexandria page links resolve only within the open Project.

Default memory selection, Recent, lexical recall, user search and agent search exclude superseded notes/pages. An explicit read by original page ID remains available and labels the response as history, with correction IDs even when the caller requests a later line offset. The default search does not return history; find it in Settings or the retained Memory / Index and read it explicitly.

## Statement types

The correction form defaults to Unclassified note. The user may instead choose Jason's decision, Agent proposal or Estimate. A statement label describes the claim; it does not independently verify it. Author identifies who recorded it, and the source page records that the correction came from Jason's explicit Settings action.

Agents can save proposal and estimate note kinds. A decision note saved by an agent remains unclassified, even if its prose says Jason approved something. Agent markers cannot set the structured Jason-decision label or correction relationship.

Notes and labels never grant permissions, dispatch work, replace a task receipt or constitute test evidence. This change adds no private per-agent memory, account identity or seat ownership mechanism.

## Existing data and compatibility

All new stored properties are optional. Existing notes, including historical decision notes authored by Jason, open with no invented decision confirmation or correction relationship. Existing page bodies are not rewritten merely to add classification. A legacy note without a source page gets a page with explicitly unknown original room/request provenance when the user corrects it.

If a missing source page is backfilled, the note's already saved outdated status and replacement ID are honored. Rebuilding a page must not turn historical content back into a current search result.

Existing Mark as outdated and Put back remain available for notes outside an explicit correction chain. Linked correction history cannot be put back independently, since that could silently restore an old fact. Correct the current end to revise it again. Forget on any note in a chain removes the whole chain (every version, its record pages and its briefing entries), so no earlier version is left behind to resurface (memory track, Nov 15; see `docs/memory-track-staging.md`).

These additive fields are intended for this candidate and later compatible builds. Older writers do not understand all correction metadata; do not use an older app to round-trip a corrected test library. No existing live library was opened or migrated for this candidate.

## Active replies and persistence

A correction is accepted only in Staging, with healthy storage, while that Project has no reply connecting, saving or running. This includes hidden and pane sessions. The form explains that the user should finish or stop those replies first. Other Projects’ notes and grants remain unchanged. This avoids changing in-flight memory capsules or permission/session routing.

After a successful save, future turns compose fresh memory. Previously supplied provider context and transcript history cannot be retracted. This is a correction to default memory retrieval, not a rewrite of historical conversations.

The operation checks the original note and page revision, constructs changes on a copy, saves recovery revisions and persists the note/page graph together through the existing persister. Stale edits fail without partial changes. A failed durable save rolls the in-memory graph back; recovery copies may already exist but never become current memory.

## Validation

`SharedMemoryCorrectionTests` uses disposable JSON and SQLite libraries and fake transports. It covers explicit correction chains, original provenance/history, classified and legacy notes, default retrieval/search, explicit historical reads, unrelated notes, Project boundaries, stale edits, save failure, reopening, busy hidden rooms and the non-Staging mutation guard. Existing memory and Alexandria suites provide regression coverage.

Build only the private candidate with `swift Scripts/build.swift --staging`. The script writes under this worktree's output directory; it does not install or launch the app. The candidate must be committed and clean before that build so its embedded revision and source bundle match.

Keep this change separate from the active onboarding, permission, background-task and MCP fixes. No grant, task-board, provider transport or onboarding code is changed.
