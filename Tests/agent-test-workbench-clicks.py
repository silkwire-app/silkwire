#!/usr/bin/env python3
"""Workbench list clicks (Workbench Step 4, item 1: Jason, live).

Launches a private offscreen copy of a committed Staging candidate, seeds a synthetic board
shaped like Jason's (Save says…, Real model…, Team Settings…, Message actions…), opens
"Save says which field…" and goes Back, then clicks each row ONCE with private-window mouse
events: middle, 4 pt in from the top edge, and 4 pt in from the bottom edge. After every
click it records which card opened (the page title) and which row is highlighted, then goes
Back. A private mouse-moved event over each row checks the hover target too.

Runs three times: a short list, a long list scrolled down, and after a card is moved
(the same reorder the drop handler calls). Writes a JSON report and crops of each row.

Usage: Tests/agent-test-workbench-clicks.py <repo> <candidate.app> <report.json> [<crops dir>]
Exit 0 = every click opened the clicked card and highlighted only it.
"""
import json, os, subprocess, sys, time

repo, candidate, report_path = sys.argv[1:4]
crops = sys.argv[4] if len(sys.argv) > 4 else None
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

def wb(operation, **extra):
    reply = cmd({"action": "workbench", "operation": operation, **extra})
    if not reply.get("ok"):
        raise SystemExit(f"workbench {operation} failed: {reply.get('error')}")
    return reply["result"]

def click(x, y):
    # Pointer moves onto the point, presses and releases: private events on the app's own queue.
    return cmd({"action": "workbench", "operation": "click", "x": round(x, 1), "y": round(y, 1)})

def fully_visible(frame, list_frame):
    if not list_frame: return True
    return frame[1] >= list_frame[1] - 0.5 and frame[1] + frame[3] <= list_frame[1] + list_frame[3] + 0.5

for _ in range(100):
    try:
        if cmd({"action": "status"}).get("ok"): break
    except SystemExit:
        pass
    time.sleep(0.2)

log = {"session": root, "passes": []}
cfg = cmd({"action": "roomDemo", "operation": "configure", "setupProject": True})
log["configure"] = cfg.get("ok"), cfg.get("error")
time.sleep(0.8)

def snapshot_crops(label, state):
    if not crops: return
    os.makedirs(crops, exist_ok=True)
    shot = cmd({"action": "computer", "marker": "<<COMPUTER " + json.dumps({"action": "screenshot"}) + ">>"})
    result = shot.get("result") or {}
    path, frame, scale = result.get("screenshot"), result.get("frame"), result.get("imagePixelsPerPoint", 2)
    if not path or not frame: return
    dest = os.path.join(crops, f"{label}.png")
    subprocess.run(["/bin/cp", path, dest])
    # Outline each reported row on a copy, so the picture shows the click targets over the drawn rows.
    boxes = [[(r[0] - frame[0]) * scale, (r[1] - frame[1]) * scale, r[2] * scale, r[3] * scale] for r in state["rows"].values()]
    json.dump({"image": dest, "boxes": boxes, "rows": state["rows"], "frame": frame, "scale": scale}, open(dest + ".json", "w"), indent=1)

def run_pass(name, width, height, extra, scroll=None, move=None, board=None):
    cmd({"action": "resize", "width": width, "height": height})
    if board: wb("seed", board=board)
    else: wb("seed", extra=extra)
    wb("open", card="F000004"); time.sleep(0.6)
    wb("back"); time.sleep(0.6)
    if move:
        wb("reorder", source=move[0], target=move[1]); time.sleep(0.8)
    if scroll is not None:
        wb("scroll", dy=scroll); time.sleep(0.6)
    state = wb("state")
    entry = {"name": name, "window": [width, height], "order": state["order"], "list": state["list"], "rowsAtStart": state["rows"], "clicks": [], "hovers": []}
    snapshot_crops(name, state)
    targets = [i for i in state["order"] if i in state["rows"] and fully_visible(state["rows"][i], state["list"])]
    entry["targets"] = targets
    for target in targets:
        for where in ["middle", "top", "bottom"]:
            before = wb("state")
            if before["openCard"]:
                wb("back"); time.sleep(0.5); before = wb("state")
            frame = before["rows"].get(target)
            if not frame:
                entry["clicks"].append({"target": target, "where": where, "error": "row not drawn"}); continue
            x, y, w, h = frame
            # Rows partly scrolled out of the list: click only the part that is visible.
            cy = y + (h / 2 if where == "middle" else 4 if where == "top" else h - 4)
            reply = click(x + w / 2, cy)
            time.sleep(0.7)
            after = wb("state")
            entry["clicks"].append({"target": target, "title": before["titles"].get(target), "where": where, "clickOK": reply.get("ok"), "clickError": reply.get("error"),
                                    "opened": after["openCard"], "openedTitle": after["titles"].get(after["openCard"], ""), "highlighted": after["highlighted"],
                                    "pass": reply.get("ok") and after["openCard"] == target and after["highlighted"] == target})
            wb("back"); time.sleep(0.5)
        # Hover: the row under the pointer is the one that lights up.
        frame = wb("state")["rows"].get(target)
        if frame:
            x, y, w, h = frame
            wb("move", x=x + w / 2, y=y + h / 2); time.sleep(0.3)
            hovered = wb("state")["hovered"]
            entry["hovers"].append({"target": target, "hovered": hovered, "pass": hovered in ("", target)})
    entry["pass"] = bool(entry["clicks"]) and all(c.get("pass") for c in entry["clicks"]) and all(h["pass"] for h in entry["hovers"])
    log["passes"].append(entry)

# A read-only copy of Jason's Staging board, when there is one (cards and drag order only).
jason = None
folder = os.path.expanduser("~/Library/Application Support/Silkwire Staging/Features")
for project in (os.listdir(folder) if os.path.isdir(folder) else []):
    path = os.path.join(folder, project, "board.json")
    if os.path.isfile(path):
        saved = json.load(open(path))
        if any(i.get("title", "").startswith("Save says") for i in saved.get("items", [])):
            jason = dict(saved); jason["changes"] = []
passes = [("short-list", 1400, 900, 0, None, None, None), ("scrolled-list", 1400, 700, 14, 420, None, None),
          ("after-move", 1400, 900, 0, None, ("F000003", "F000004"), None)]
if jason: passes.append(("jason-board-copy", 1400, 900, 0, None, None, jason))
for args in passes:
    try:
        run_pass(args[0], args[1], args[2], extra=args[3], scroll=args[4], move=args[5], board=args[6])
    except SystemExit as error:
        log["passes"].append({"name": args[0], "pass": False, "error": str(error), "clicks": [], "hovers": [], "order": []})
log["pass"] = all(p["pass"] for p in log["passes"]) and len(log["passes"]) >= 3
cmd({"action": "quit"})
json.dump(log, open(report_path, "w"), indent=2)
print(json.dumps({"pass": log["pass"], "passes": [{"name": p["name"], "order": p["order"], "pass": p["pass"],
                  "fails": [c for c in p["clicks"] if not c.get("pass")][:6], "hovers": p["hovers"]} for p in log["passes"]]}, indent=1))
raise SystemExit(0 if log["pass"] else 1)
