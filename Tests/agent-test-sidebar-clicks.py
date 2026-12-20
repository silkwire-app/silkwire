#!/usr/bin/env python3
"""Sidebar click acceptance (Settings redesign 4, review round 2, item 4: Jason, live).

Launches a private offscreen copy of a committed Staging candidate (synthetic teammates),
seeds rooms that aren't open, puts the cursor in the message box with a draft typed, then
clicks each of 5 sidebar rooms ONCE and records how many columns are open after each click
and whether the draft survived. Writes a JSON report.

Usage: Tests/agent-test-sidebar-clicks.py <repo> <candidate.app> <report.json> [edges|center|left|right|x1,x2,...]
"edges" clicks 2 pt in from the left, right, top and bottom edges of the visible row, then the
middle; then clicks an already-open room once (it must focus, closing nothing). Exit 0 = pass.
"""
import json, subprocess, sys, time

repo, candidate, report_path = sys.argv[1:4]
# Where on each row to click: "center", "left" (8 pt in from the row's left edge), "right" (8 pt in from its right edge).
where = sys.argv[4] if len(sys.argv) > 4 else "center"
agent_test = f"{repo}/Scripts/agent-test.py"

def run(*args):
    out = subprocess.run(["/usr/bin/python3", agent_test, *args], capture_output=True, text=True, cwd=repo)
    try:
        return json.loads(out.stdout)
    except json.JSONDecodeError:
        raise SystemExit(f"agent-test failed: {out.stdout}\n{out.stderr}")

session = run("launch", candidate, "--offscreen")
root = session["root"]

def cmd(request):
    return run("command", root, json.dumps(request))

def status():
    return cmd({"action": "status"})["state"]

# Wait for the controller.
for _ in range(100):
    try:
        if cmd({"action": "status"}).get("ok"): break
    except SystemExit:
        pass
    time.sleep(0.2)

log = {"session": root, "steps": []}
cfg = cmd({"action": "roomDemo", "operation": "configure"})
log["configure"] = cfg.get("ok"), cfg.get("error")
seed = cmd({"action": "roomDemo", "operation": "seedRooms", "titles": [f"Room {n}" for n in range(1, 7)], "members": ["codex", "claude"]})
seeded = seed["result"]["rooms"]
time.sleep(1.0)
draft = "Draft typed before clicking rooms"
paste = cmd({"action": "paste", "text": draft})
log["paste"] = paste.get("ok"), paste.get("error")
start = status()
start_room = start["openRoom"]
log["start"] = {"openRoom": start_room, "paneRooms": start["paneRooms"], "columns": 1 + len(start["paneRooms"]), "focusedRoom": start["focusedRoom"],
                "draft": start["drafts"].get(start_room), "rowsFound": len(start["sidebarRows"])}

# "edges": 2 pt in from the left, right, top and bottom edges of the visible row, then the middle.
edges = [("left", 2, None), ("right", -2, None), ("top", None, 2), ("bottom", None, -2), ("middle", None, None)]
offsets = [float(v) for v in where.split(",")] if "," in where else None
for index, target in enumerate(seeded[:5]):
    cmd({"action": "revealSidebarRow", "room": target})
    time.sleep(0.4)
    before = status()
    frame = before["sidebarRows"].get(target)
    if not frame:
        log["steps"].append({"target": target, "error": "row not found"}); continue
    x, y, w, h = frame[:4]
    if where == "edges":
        name, dx, dy = edges[index]
        cx = x + (w / 2 if dx is None else (dx if dx >= 0 else w + dx))
        cy = y + (h / 2 if dy is None else (dy if dy >= 0 else h + dy))
    else:
        name = where
        cx = x + ((offsets[index] if offsets[index] >= 0 else w + offsets[index]) if offsets else (8 if where == "left" else w - 8 if where == "right" else w / 2))
        cy = y + h / 2
    click = cmd({"action": "computer", "marker": "<<COMPUTER " + json.dumps({"action": "click", "x": round(cx), "y": round(cy)}) + ">>"})
    time.sleep(1.2)
    after = status()
    log["steps"].append({
        "target": target, "where": name, "clickOK": click.get("ok"), "clickError": click.get("error"),
        "openRoomAfter": after["openRoom"], "targetIsOpenRoom": after["openRoom"] == target,
        "targetInColumns": after["openRoom"] == target or target in after["paneRooms"],
        "columns": 1 + len(after["paneRooms"]),
        "startDraft": after["drafts"].get(start_room),
        "rowYBefore": y, "rowYAfter": (after["sidebarRows"].get(target) or [None, None])[1], "rowVisible": frame[4] if len(frame) > 4 else None,
        "rowOrderAfter": [k[:4] for k, v in sorted(after["sidebarRows"].items(), key=lambda kv: kv[1][1])],
        "status": after.get("status", ""),
    })

# A room that is already open: one click focuses it, and nothing closes.
again = seeded[0]
cmd({"action": "revealSidebarRow", "room": again}); time.sleep(0.4)
before = status(); fx, fy, fw, fh = before["sidebarRows"][again][:4]
cmd({"action": "computer", "marker": "<<COMPUTER " + json.dumps({"action": "click", "x": round(fx + fw / 2), "y": round(fy + fh / 2)}) + ">>"})
time.sleep(1.2)
after = status()
log["alreadyOpen"] = {"focused": after["openRoom"] == again, "columnsBefore": 1 + len(before["paneRooms"]), "columnsAfter": 1 + len(after["paneRooms"])}
final = status()
log["final"] = {"columns": 1 + len(final["paneRooms"]), "openRoom": final["openRoom"], "paneRooms": final["paneRooms"],
                "startDraft": final["drafts"].get(start_room), "nativeDrafts": final.get("nativeDrafts")}
log["pass"] = (all(s.get("targetIsOpenRoom") and s.get("targetInColumns") for s in log["steps"]) and len(log["steps"]) == 5
               and [s["columns"] for s in log["steps"]] == list(range(log["start"]["columns"] + 1, log["start"]["columns"] + 6))
               and log["alreadyOpen"]["focused"] and log["alreadyOpen"]["columnsAfter"] == log["alreadyOpen"]["columnsBefore"]
               and log["final"]["startDraft"] == draft and (log["final"]["nativeDrafts"] or {}).get(start_room) == draft)
cmd({"action": "quit"})
json.dump(log, open(report_path, "w"), indent=2)
print(json.dumps(log, indent=2))
raise SystemExit(0 if log["pass"] else 1)
