# Two rooms side by side, both live (Staging setting)

The toggle was labelled "Let one other room keep working" until the two-room composer fixes.
It is the same setting and the same saved preference (`backgroundRoom`); only the words changed.

Room wiring steps 4 and 5. Settings → General → Conversation, Staging only, off by default.

**Off:** the one-live-room lock, unchanged. A room with replies in flight can't be left
(`canChangeConversation`), and `RoomOwners.backgroundSlots` is 0.

**On:** the room on screen plus at most one other room may have replies in flight.

- Leaving a working room moves its whole live session (NativeRoom, generation, seats,
  messages in flight, Stop state, deltas, relay fields) into `backgroundSession`. Nothing
  is stopped, closed, resent or moved. The new room connects on its own transport.
- The background room's events, delta flushes, queued commands, saved-send continuation and
  Stop run through `inSession(token)`, which swaps that session in and back out. Every
  write already goes through the room-addressed paths from wiring steps 2–4.
- Any room can be opened to read and write (Codex R2). Capacity is decided at Send: while
  two other rooms reply, a room's Send waits with a plain message (`roomCapacityNotice`).
  A question's answer and Pass in a quiet room are sends too and wait the same way
  (`answerCapacityNotice`, `canPass`); nothing is reserved or queued, the question stays
  open, and Jason answers or passes again once a room is free (Codex 0325760C).
  Exactly two rooms ever have replies in flight. A room whose message is still being saved
  can't be left until that save dispatches (a moment).
- Sessions are kept per room (`parkedSessions`), not in slots; the indicator lists every
  background room with its own Stop (`stopBackgroundRoom(id)`).
- Opening the background room brings its session back on screen as it is. Switching from
  a working room to the background room swaps the two.
- When the background room has nothing left in flight, its connection is parked like any
  idle room (or closed) and the slot frees. Pass, chime-in and task continuations for an
  off-screen room wait for it to be shown (`RoomFollowUps` deferral), as before.
- The indicator above the composer (`BackgroundRoomStrip`) names each room, with Open and
  its own Stop (`stopBackgroundRoom(id)`). The on-screen Stop never reaches the background
  room, and the background Stop never reaches the room on screen.
- While it works, that room can't be archived or deleted, and its Project can't be edited.
  Revoking that Project's Staging access closes it. Locking a remote sign-in reaches it too.
- Quit (`shutdown`) closes it exactly like the room on screen: in-flight replies become
  "Outcome unconfirmed — nothing resent." in their own room. After a crash, startup
  marks every room's pending messages unconfirmed (unchanged). Nothing is ever resent.

- Renaming the local OpenClaw teammate, and global remote sign-in changes, wait until every
  room is idle (`everyRoomIdle`): live replies are matched by author name (Codex R1).

## Step 5: two side-by-side rooms, both live

- The room beside the open one (the deck's companion) is a live pane: its own composer,
  Send/Stop, Pass, recipient chips and settings drawer (`RoomPaneControls`). Every control
  names the pane's room ID (`send(in:)`, `stop(in:)`, `pass(in:)`, `toggleRecipient(_:in:)`,
  `stopTeammate(_:in:)`, `escapePressed(in:)`, `setTeamSetting(_:for:in:)`). None reads
  keyboard focus; clicking in a pane no longer makes it the open room.
- `inRoom(id)` puts that room's conversation and session in the store's fields for one
  action; the room that was there waits in `parkedSessions` and comes back as it was.
  Events for a pane run the same way, so its Pass, chime-in and task turns are not
  deferred (it is on screen). Rooms behind the open one still defer them.
- `showPanes(ids)` is reported by the window. A pane keeps a live session while shown, even
  idle. A third pane is one more ID.
- Model, effort and speed are captured on Jason's message when Send is pressed
  (`Message.settings`, also in the send payload); later changes affect the next message only.
- With live panes, Cmd+Return and Esc act in the composer being typed in (its own room);
  the main Send button drops its window-wide Cmd+Return so it can't send the other room.
- Cmd+Z: each composer has its own undo history, cleared whenever the app puts a draft in.
- A question in a pane is answered, dismissed or reopened in that pane, as that room
  (`answerAsk(_:with:in:)`, `answerAskInOwnWords(_:in:)`, `dismissAsk(_:in:)`,
  `reopenAsk(_:in:)`). Something else starts the answer in the pane's own composer.

Acceptance: `swift Scripts/test.swift BackgroundRoomAcceptanceTests`, `LivePanesAcceptanceTests`,
`ComposerUndoTests`, `PaneQuestionTests`; Codex's review suites `BackgroundRoomReviewTests`
and `LivePanesReviewTests`.
