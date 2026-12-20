# Every column is the same room view

Every open room is drawn by one view, `RoomColumn` (in `SilkwireApp.swift`): header,
conversation and writing space. The room being written in and the rooms beside it differ
only in what the view is handed:

- `ConversationView.openSilo` hands it the open room's own live fields.
- `ConversationView.companionSilo` hands it another room's own session, by room ID.

Shared pieces: `RoomControlsRow` and `RoomRecipientChip` (`RoomPaneControls.swift`), and
`RoomUI`, `RoomScroll`, `RoomTeammateStatus` (`RoomColumn.swift`).

## What belongs to the room

`RoomUI` holds a room's scroll state, whether it follows new replies, how much is drawn,
and which panels are open. It is kept by room ID (`RoomUIBook`), so it follows the room when
the room changes column or becomes the one being written in. Closing a column forgets it;
the room, its draft and its attachments stay in the library.

## Rules

- A column follows new words when "Auto-scroll replies by default" is on and the reader
  has not scrolled up in that column (`RoomScroll.follows`). Each column watches only its
  own room, so a reply in one room never moves another.
- Paste and emoji go to the composer with keyboard focus. A drop lands on the composer it
  is dropped on. (Unchanged; `TwoRoomComposerTests`.)
- Everything that comes and goes (task strips, the rest line with Continue, open panels)
  is laid out above the chips. The chips sit directly on the writing box and the controls
  at its foot, and each chip keeps room for its status and its Stop.
- While other rooms use every reply place, a column's Send is off and the one capacity
  notice is shown in full, at normal size, directly above Pass and Send. It lies over the
  bottom of the writing space and the text is inset by its height (`RoomCapacityNotice`),
  so it takes its room from the text area only: chips, the controls row and the box do not
  move or resize at any column width. The notice is never cut short. A writing space
  dragged smaller than the notice plus one line of text (under about 97 pt for a
  three-line notice; the default is 120) is shown that tall while its room waits, and
  returns to its saved height when the notice goes. It clears by itself; the draft is
  untouched.
- Making a room the one being written in resets nothing of its view state: reading pause,
  scroll place, Find and open panels stay as they were. A room that leaves the screen is
  retired (`RoomUI.retire`), which stops its question jumps and settling scrolls.
- Changing the room being written in gives the keyboard to that room's writing space. A
  column beside it never takes the keyboard just by being mounted (`focusOnMount: false`);
  it takes it for a click, or for a request made while it is on screen.
- A question jump belongs to its room: its ticket names the column's own room, so changing
  the room being written in leaves it running.
- Page Up, Home and Up pause the transcript the key actually scrolls, and no other
  (`ScrollKeyOwner`): each transcript watches its own scroll view for a moment after the
  key and pauses only if it moved back toward older words. The pointer plays no part. With
  the keyboard in no transcript these keys scroll none, so none pauses. A key typed in a
  text editor (a composer) is not watched at all. The wheel pauses the transcript under it.
- A following column stays at its newest words when it changes size: a window resize, or
  another column opening and narrowing it (`RoomScroll.repinsOnResize`). A column being
  read keeps its place.
- The sidebar's connection label reads every live room session (`connectionStates`),
  including a room still replying after its column closed. A closed idle room has no
  session, so a teammate connected nowhere else reads "Not connected".
- A chip says what its teammate is doing in that room: in chat, queued or replying. The
  sidebar's Participants list shows identity, connection and settings only.

## Not the same in every column

- Find (Cmd+F) and the question bar above the columns belong to the room being written in.
  A room beside it shows its own question bar inside its column.
- Background-job and other-room strips, and the "saved by an earlier version" notice, show
  only in the room being written in.
- Context details for a room beside the open one leave out revisions, tasks and the
  supplied-history note, which are read from the open room's session.
- The ‹ n of m › arrows are on the room being written in; a room beside it has its close X.
