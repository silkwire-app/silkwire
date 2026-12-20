#!/usr/bin/env python3
"""Room clicks acceptance (Rooms round, item 1: swallowed room clicks, Jason, live).

Launches a private offscreen copy of a committed Staging candidate (synthetic teammates
that take a while to connect), and clicks sidebar rows with real mouse clicks:

  a. 4 rooms within 2 s, each still connecting when the next click lands: 4 new columns,
     the last one clicked is open, highlighted and holds the keyboard; every draft intact.
  b. A room whose teammates take 3 s to connect (standing in for Grok), then Eve's room
     0.5 s later: Eve's column opens and keeps the highlight and keyboard when the slow
     room finishes connecting.
  c. A reply streaming in the first room, then another room: the reply keeps streaming in
     its own column, the new column is open and focused, both drafts intact.

Usage: Tests/agent-test-room-clicks.py <repo> <candidate.app> <report.json>. Exit 0 = pass.
"""
import json, os, shutil, subprocess, sys, time

repo, candidate, report_path = sys.argv[1:4]
agent_test = f"{repo}/Scripts/agent-test.py"

def run(*args):
    out = subprocess.run(["/usr/bin/python3", agent_test, *args], capture_output=True, text=True, cwd=repo)
    try:
        return json.loads(out.stdout)
    except json.JSONDecodeError:
        raise SystemExit(f"agent-test failed: {out.stdout}\n{out.stderr}")

def launch():
    session = run("launch", candidate, "--offscreen")
    root = session["root"]
    for _ in range(100):
        try:
            if run("command", root, json.dumps({"action": "status"})).get("ok"): break
        except SystemExit:
            pass
        time.sleep(0.2)
    # A Project with synthetic Codex and Claude (the default rooms have no teammates).
    run("command", root, json.dumps({"action": "roomDemo", "operation": "configure", "setupProject": True}))
    time.sleep(1.5)
    return root

def settle(root, rooms):
    time.sleep(1.0)  # the sidebar lays out the new rows
    for r in rooms: cmd(root, {"action": "revealSidebarRow", "room": r})
    time.sleep(0.4)

def cmd(root, request):
    return run("command", root, json.dumps(request))

def status(root):
    return cmd(root, {"action": "status"})["state"]

def click_row(root, room, state=None):
    if state is None:
        # Scroll the row into view right before the click: a replying room's row grows a line
        # and can push the rows below it out of the visible sidebar.
        cmd(root, {"action": "revealSidebarRow", "room": room}); time.sleep(0.3)
        state = status(root)
    x, y, w, h, visible = state["sidebarRows"][room][:5]
    if not visible: raise SystemExit(f"row {room} is not visible in the sidebar")
    return cmd(root, {"action": "computer", "marker": "<<COMPUTER " + json.dumps({"action": "click", "x": round(x + w / 2), "y": round(y + h / 2)}) + ">>"})

def columns(state):
    return [state["openRoom"]] + state["paneRooms"]

def wait_connected(root, seconds=15):
    end = time.time() + seconds
    while time.time() < end:
        s = status(root)
        if not s["connectingRooms"]: return s
        time.sleep(0.3)
    return status(root)

def message_text(state, room):
    rooms = {r["id"]: r for r in state["roomDemo"]}
    msgs = rooms.get(room, {}).get("messages", [])
    return " ".join(m["text"] for m in msgs if m["author"] != "Jason")

def shot(root, name):
    target = os.path.join(os.path.dirname(os.path.abspath(report_path)), name)
    shutil.copy(root + "/screenshot.png", target)
    return target

report = {}

# a. Four rooms within 2 s.
root = launch()
cmd(root, {"action": "roomDemo", "operation": "configure", "connectDelayMs": {"*": 1500}})
rooms = cmd(root, {"action": "roomDemo", "operation": "seedRooms", "titles": [f"Quick {n}" for n in range(1, 5)], "members": ["codex", "claude"], "drafts": True})["result"]["rooms"]
settle(root, rooms)
cmd(root, {"action": "paste", "text": "Draft in the first room"})
start = status(root); first = start["openRoom"]
frames = start
times = []; clicks = []
for r in rooms:
    times.append(time.time())
    clicks.append(click_row(root, r, frames).get("ok"))
    frames = status(root)
    clicks[-1] = {"clickOK": clicks[-1], "openAfter": frames["openRoom"] == r, "connectingWhenClickedNext": frames["connectingRooms"][:]}
elapsed = times[-1] - times[0]  # first click to last click
time.sleep(0.3)  # the new column's writing box takes the keyboard as it appears
after = status(root)
done = wait_connected(root)
a = {
    "elapsedSeconds": round(elapsed, 2), "clicks": clicks,
    "newColumns": [r for r in rooms if r in columns(after)], "columnsAfter": len(columns(after)), "columnsAtStart": len(columns(start)),
    "lastIsOpen": after["openRoom"] == rooms[-1], "lastHighlighted": after["highlightedRows"] == [rooms[-1]], "lastHasKeyboard": after["focusedRoom"] == rooms[-1],
    "stillLastAfterConnecting": done["openRoom"] == rooms[-1] and done["highlightedRows"] == [rooms[-1]] and done["focusedRoom"] == rooms[-1],
    "connectingAfter": done["connectingRooms"],
    "drafts": {r: done["drafts"].get(r) for r in [first] + rooms},
}
a["draftsIntact"] = done["drafts"].get(first) == "Draft in the first room" and all(done["drafts"].get(r, "").startswith("Draft in Quick") for r in rooms)
a["pass"] = (elapsed < 2.0 and all(c["clickOK"] and c["openAfter"] for c in clicks) and len(a["newColumns"]) == 4
             and a["columnsAfter"] == a["columnsAtStart"] + 4 and a["lastIsOpen"] and a["lastHighlighted"] and a["lastHasKeyboard"]
             and a["stillLastAfterConnecting"] and not a["connectingAfter"] and a["draftsIntact"])
cmd(root, {"action": "screenshot"})
a["screenshot"] = shot(root, "a-four-rooms.png")
report["a"] = a
cmd(root, {"action": "quit"})

# b. A slow room (3 s, standing in for Grok), then Eve's room.
root = launch()
slow, eve = cmd(root, {"action": "roomDemo", "operation": "seedRooms", "titles": ["Slow to connect (stands in for Grok)", "Eve room"], "members": ["codex", "claude"], "drafts": True})["result"]["rooms"]
cmd(root, {"action": "roomDemo", "operation": "configure", "connectDelayMs": {"*": 3000}})
settle(root, [slow, eve])
click_row(root, slow); time.sleep(0.5)
mid = status(root)
click_row(root, eve); time.sleep(0.3)
opened = status(root)
done = wait_connected(root)
b = {"slowConnectingWhenEveClicked": slow in mid["connectingRooms"], "eveOpen": opened["openRoom"] == eve, "slowStillColumn": slow in columns(opened),
     "eveHighlighted": opened["highlightedRows"] == [eve], "eveHasKeyboard": opened["focusedRoom"] == eve,
     "afterSlowConnected": {"open": done["openRoom"] == eve, "highlighted": done["highlightedRows"] == [eve], "keyboard": done["focusedRoom"] == eve, "connecting": done["connectingRooms"]},
     "draftsIntact": done["drafts"].get(slow) == "Draft in Slow to connect (stands in for Grok)" and done["drafts"].get(eve) == "Draft in Eve room"}
b["pass"] = (b["slowConnectingWhenEveClicked"] and b["eveOpen"] and b["slowStillColumn"] and b["eveHighlighted"] and b["eveHasKeyboard"]
             and all(v for k, v in b["afterSlowConnected"].items() if k != "connecting") and not b["afterSlowConnected"]["connecting"] and b["draftsIntact"])
report["b"] = b
cmd(root, {"action": "quit"})

# c. A reply streaming in the first room, then another room.
root = launch()
other = cmd(root, {"action": "roomDemo", "operation": "seedRooms", "titles": ["Another room"], "members": ["codex", "claude"], "drafts": True})["result"]["rooms"][0]
settle(root, [other])
first = status(root)["openRoom"]
cmd(root, {"action": "paste", "text": "Please hold this reply and keep streaming."})
sent = cmd(root, {"action": "send"})
time.sleep(1.0)
cmd(root, {"action": "paste", "text": "Draft kept while it replies"})
before = status(root)
click_row(root, other); time.sleep(0.3)
opened = status(root)
time.sleep(1.5)
later = status(root)
c = {"sendOK": sent.get("ok"), "sendError": sent.get("error"), "replyingBefore": "chunk-" in message_text(before, first),
     "otherOpen": opened["openRoom"] == other, "firstStillColumn": first in opened["paneRooms"],
     "otherHighlighted": opened["highlightedRows"] == [other], "otherHasKeyboard": opened["focusedRoom"] == other,
     "replyLengthAtClick": len(message_text(opened, first)), "replyLengthLater": len(message_text(later, first)),
     "otherRoomGotNoReplyText": "chunk-" not in message_text(later, other),
     "draftsIntact": later["drafts"].get(first) == "Draft kept while it replies" and later["drafts"].get(other) == "Draft in Another room"}
c["keptStreaming"] = c["replyLengthLater"] > c["replyLengthAtClick"]
c["pass"] = (c["sendOK"] and c["replyingBefore"] and c["otherOpen"] and c["firstStillColumn"] and c["otherHighlighted"] and c["otherHasKeyboard"]
             and c["keptStreaming"] and c["otherRoomGotNoReplyText"] and c["draftsIntact"])
cmd(root, {"action": "screenshot"})
c["screenshot"] = shot(root, "c-reply-streaming.png")
report["c"] = c
cmd(root, {"action": "releaseHeld"})
cmd(root, {"action": "quit"})

report["pass"] = all(report[k]["pass"] for k in "abc")
json.dump(report, open(report_path, "w"), indent=2)
print(json.dumps(report, indent=2))
raise SystemExit(0 if report["pass"] else 1)
