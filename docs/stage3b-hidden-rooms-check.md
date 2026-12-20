# Stage 3b: rooms working out of sight, app check

**Status: blocked, needs a real click.**

Closing a column asks "Close this column?" (`CloseColumnConfirmation`). The private test
controller (`AgentTestSession`) clicks only inside the main window, and it can't press that
alert's button. While the alert is open it also blocks the controller's later clicks, and the
copy won't quit. The source is deliberately not changed to get past the dialog. One real click
on your Mac does it; everything else can be driven from the terminal.

The suites cover the same behaviour: FiveRoomsTests checks 1 and 6, BackgroundRoomAcceptanceTests,
BackgroundRoomReviewTests and SidebarReplyingTests.

## Setup (done by the agent before handing over)

1. `swift Scripts/build.swift --staging` on the head under test.
2. `python3 Scripts/agent-test.py launch "output/staging/Silkwire Staging.app"` makes a private
   copy under `/private/tmp/Silkwire-AgentTest-*`, with its own bundle ID, a throwaway library
   and synthetic teammates only.
3. The handoff's driver `hr.py seed` writes six rooms into that private library: Team (Eve,
   Claude, Codex), Eve · one on one, Claude · one on one, Codex · one on one, Claude · second
   room, and Spare. It also turns on "Two rooms side by side, both live". `hr.py relaunch`
   then starts the private copy on that library.

## Steps

1. **Start the five replies** (terminal): `hr.py start`.
   - For Team, Eve, Claude, Codex and Claude · second room in turn, it opens the room, pastes
     "please hold this reply (…)" and sends.
   - Opening each room adds it as a column, so all five end up side by side, each replying.
   - Synthetic replies containing "hold this reply" stay open until released or stopped.
2. **Close a replying column (the real click).**
   - Bring "Silkwire Agent Test" to the front.
   - In the **Codex · one on one** column, click the small **✕** at the right end of that
     column's chip row. Its tooltip starts "Close this column."
   - The dialog "Close this column?" appears. Click **Close column**.
3. **Look** (terminal: `hr.py status`, and a screenshot with `hr.py shot <name>`):
   - The Codex column is gone, and Codex's reply keeps going.
   - Above the open room's chips, a strip says "“Codex · one on one” is still working in the
     background", with Open and Stop.
   - Codex's sidebar row says "Replying in the background…". The other four still reply.
4. **Close a second one:** repeat step 2 on the **Team room** column (the leftmost). Two
   strips are shown, and Claude keeps replying in both Claude rooms. Close side columns only:
   the open room's own ✕ ("Close this silo") closes that room as a whole, a different path.
5. **Stop one out of sight:** click **Stop** on the "Team room" strip.
   - Only that room stops; its queued Codex and OpenClaw turns become "Not sent".
   - Codex's strip stays, and the other rooms keep replying.
6. **Release:** `hr.py release`.
   - The remaining held replies finish, each in its own room.
   - The Codex strip goes away when its reply ends.
   - Nothing is resent: `hr.py disk` shows each room's last messages.
7. **Done:** `hr.py quit`. If a dialog is still open, click Cancel first; otherwise the copy
   won't quit.

Never open the installed Staging or stable app, or the original library, for this check.
