# Memory track (Staging, Nov 15)

Built on pass-4 `2b19f18` plus the parked correction candidate `7aff2ca` (see
`shared-memory-corrections-staging.md`). Not installed or merged.

## Corrections win

A correction made in Settings › Memory supersedes the original everywhere a teammate is
briefed: the per-request memory, Memory / Recent, Memory / Index (listed only as
"outdated, history only"), lexical recall and both searches. Two additions on top of the
candidate:

- **No silent comeback.** A teammate whose transcript still has the old words cannot save
  them back as a current note. A REMEMBER with the exact text of an explicitly corrected
  note is dropped, and the reply's notice says "not saved: Jason corrected it earlier".
  Plain "Mark as outdated" keeps its old behaviour (the same words saved again are new).
- **Forget means gone.** Forget on any note in a correction chain removes every version,
  their record pages and their briefing entries, and tells a running turn to drop them. The
  candidate refused to forget linked notes, which left old versions in place.

## One-on-one notes stay private

Pass-4 tells the person "Your one-on-one history stays private to that conversation". Before
this change a REMEMBER saved in a one-on-one went into Project memory, got a shared Alexandria
page and reached every teammate's briefing in every room.

Now a note saved in a one-on-one (a room with `focusedAgent`) records `privateRoom`:

- it travels only with requests from that conversation;
- it never gets an Alexandria page, so Recent, Index, recall and search cannot reach it;
- Settings › Memory labels it "Private to “<conversation>”"; Forget and Correct work on it,
  and its correction stays private to the same conversation;
- it can't be picked as the "Replaced by" note for a shared note (that would copy its words
  onto a shared page).

Explicit Alexandria writes from a one-on-one are unchanged (they are deliberate shared pages).
Notes saved in one-on-ones **before** this change stay shared; nothing is migrated.

## Daily team page

Jason's decision: one short shared page per day, Markdown, readable in Alexandria.

- Title `Daily / yyyy-MM-dd` (local calendar) in Shared; body is a dated heading, one intro
  line and bullet lines `- text — Author`.
- Lines come from teammates in group conversations via
  `<<UPDATE_ALEXANDRIA {"mode":"today","body":"one short line"}>>`, and from the user through the
  Today button and Add line field in Alexandria. The user can also edit the page like any other.
- At most 10 lines a day, 200 characters each, no repeats. Teammates cannot replace or create
  daily pages any other way, so it cannot turn into a work log.
- A one-on-one never adds lines on its own (the page is shared). It can still read the page.
  The user can put one chosen line from any message there with **Share to Today…** (hover
  actions on a message); that is the only way anything from a one-on-one reaches it.
- Each request carries today's current lines (when they fit the memory budget), marked as
  dated history.
- Daily pages are searchable later with alexandria_search.

### Corrected and forgotten facts on the daily page (pass 5)

Automatic briefings never deliver an obsolete or forgotten version through Today, and the
diary keeps its history:

- Correcting a note, marking it outdated, or forgetting it strikes every daily-page line that
  restates it and labels it, e.g.
  `- ~~Picked TEAL for charts — Eve~~ _(not in briefings: corrected in Project memory)_`.
  The page gets a new revision and the old revision stays in Alexandria Recovery. Nothing is
  deleted.
- Today's block leaves out struck lines, and also any line that restates a note that is no
  longer current (for example one typed back in by hand), and says how many it left out.
- Neither a teammate's `mode:"today"` line nor a shared line can put a corrected fact back.
- Putting an outdated note back releases the lines it held. Forgotten and corrected lines stay
  struck.
- A teammate's line that repeats a struck line is refused ("only the user can put it back"),
  so a teammate still holding a forgotten fact in an old transcript cannot bring it back through
  Today. Only the struck line's distinctive words count: two of them, or its only one; words that
  live lines or current notes still use don't (`DailyPage.echoesHeld`). The user's own Add line and
  Share to Today can still restore it.
- Matching is word-based (`DailyPage.restates`): for a correction, the words it changed next to
  some of the old note's context; otherwise at least half of the note's terms.

### Names

A teammate's lines and notes carry its own name ("Eve", "Hedy"). "OpenClaw" names the app a
teammate runs on, never the teammate: a fresh library calls its unnamed local seat "Your teammate",
and an author stored as "OpenClaw" reads "Your teammate" on memory surfaces. The
user's lines and corrections show the profile's preferred name ("User" when it has none). Stored
authors are unchanged; existing notes are left exactly as they are.

## Tests

`Tests/MemoryRecallTrackTests.swift` runs the whole flow on a fresh disposable library, for
JSON and SQLite: save in room A, quit and reopen, a different teammate recalls it in new room
B with no shared transcript, correct it, only the new version is used (in B, in a new room C,
after another reopen), re-saving the old words is refused, Forget removes the chain, and a
one-on-one's note never reaches room B or any page. Fake transports only.
