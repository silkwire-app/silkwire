#!/usr/bin/env python3
"""The whole trip in a disposable Staging copy: a room starts a real build, Silkwire closes while
it runs and reopens, and the result comes back. Everything read here is a saved record.

  agent-test-build-trip.py APP REPO REVISION PARENT EVIDENCE --expect passed|timedOut [--close-after SECONDS] [--command ...]

PARENT is an existing folder inside ~/Projects. Exit 0: every check passed. Exit 1: a check failed."""
import argparse, glob, hashlib, importlib.util, json, os, plistlib, shutil, sqlite3, subprocess, time
from pathlib import Path

p = argparse.ArgumentParser()
for name in ["app", "repo", "revision", "parent", "evidence"]: p.add_argument(name)
p.add_argument("--expect", choices=["passed", "timedOut"], required=True)
p.add_argument("--close-after", type=int, default=0)
p.add_argument("--command", default="swift Scripts/build.swift --staging --build-number=7")
p.add_argument("--retries", action="store_true", help="the scripted teammate tries the same build again after the result")
a = p.parse_args()
repo, out = Path(__file__).resolve().parent.parent, Path(a.evidence).resolve(); out.mkdir(parents=True, exist_ok=True)
spec = importlib.util.spec_from_file_location("agent_test", repo / "Scripts/agent-test.py")
driver = importlib.util.module_from_spec(spec); spec.loader.exec_module(driver)
started, checks, timeline = time.time(), [], []

def check(ok, label):
    checks.append({"passed": bool(ok), "check": label}); print(("PASS " if ok else "FAIL ") + label, flush=True)
def note(text):
    timeline.append({"seconds": round(time.time() - started, 1), "at": time.strftime("%H:%M:%S"), "event": text}); print("  %6.0fs %s" % (time.time() - started, text), flush=True)
def save(name, value): (out / name).write_text(value if isinstance(value, str) else json.dumps(value, indent=2, sort_keys=True) + "\n")
def git(folder, *args): return subprocess.run(["/usr/bin/git", "-C", str(folder), *args], check=True, capture_output=True, text=True).stdout

def digest(folder):
    """Every file's path, mode and contents outside .git."""
    result = {}
    for directory, folders, files in os.walk(folder):
        if Path(directory) == folder and ".git" in folders: folders.remove(".git")
        for name in files:
            path = Path(directory) / name; info = path.lstat()
            body = os.readlink(path).encode() if path.is_symlink() else path.read_bytes()
            result[str(path.relative_to(folder))] = [oct(info.st_mode), hashlib.sha256(body).hexdigest()]
    return result

def records(root):
    """The saved library and job ledger, read from disk (never from the running app)."""
    found = {"messages": [], "jobs": {}, "ledgers": {}, "receipts": {}}
    for base in glob.glob(str(root / "Library/SQLite Library/**/*.sqlite"), recursive=True):
        copy = out / "db"; shutil.rmtree(copy, ignore_errors=True); copy.mkdir()
        for suffix in ["", "-wal", "-shm"]:
            if os.path.exists(base + suffix): shutil.copy2(base + suffix, copy / ("x" + suffix))
        db = sqlite3.connect(str(copy / "x")); db.row_factory = sqlite3.Row
        tables = {row[0] for row in db.execute("select name from sqlite_master where type='table'")}
        for table in ["conversations", "messages"]:
            if table not in tables: continue
            for row in db.execute("select * from " + table):
                for value in row:
                    try: body = json.loads(value) if isinstance(value, (str, bytes)) and str(value if isinstance(value, str) else value[:1].decode("utf8", "ignore")).startswith("{") else None
                    except ValueError: body = None
                    if not isinstance(body, dict): continue
                    if table == "conversations":
                        for card in body.get("backgroundJobs") or []: found["jobs"][card["id"].lower()] = card
                    elif "author" in body: found["messages"].append(body)
        db.close(); shutil.rmtree(copy, ignore_errors=True)
    for path in glob.glob(str(root / "Library/Background Jobs/staging/*/ledger/*")):
        if os.path.isfile(path):
            try: found["ledgers"][os.path.relpath(path, root)] = json.loads(Path(path).read_bytes())
            except ValueError: pass
    for path in glob.glob(str(root / "Library/Background Jobs/staging/*/builder-runs/**/receipt.json"), recursive=True):
        found["receipts"][os.path.relpath(path, root)] = json.loads(Path(path).read_bytes())
    found["messages"].sort(key=lambda m: m.get("createdAt", 0)); return found

def ledger_ids(found):
    ids = set()
    def walk(value):
        if isinstance(value, dict):
            if "scope" in value and "id" in value and "state" in value: ids.add(value["id"].lower())
            for child in value.values(): walk(child)
        elif isinstance(value, list):
            for child in value: walk(child)
    walk(found["ledgers"]); return ids

def ask(root, step, **extra):
    reply = driver.command(str(root), json.dumps(dict(extra, action="buildTrip", step=step)))
    if not reply.get("ok"): raise RuntimeError(step + ": " + str(reply.get("error")))
    return reply["result"]
def until(label, seconds, body):
    deadline = time.time() + seconds
    while time.time() < deadline:
        value = body()
        if value: return value
        time.sleep(1)
    raise TimeoutError(label)
def builders(root):
    """Processes of this test's own job (their command line names its private folder)."""
    rows = subprocess.run(["/bin/ps", "-axo", "pid=,command="], capture_output=True, text=True).stdout.splitlines()
    return [row.strip()[:200] for row in rows if str(root) in row and "/Background Jobs/" in row]
def turns(root):
    file = root / "turns.jsonl"
    return [json.loads(line) for line in file.read_text().splitlines()] if file.exists() else []

marker = driver.launch(a.app, True, "build-trip", a.parent)
root = Path(marker["root"]); process = None
save("session.json", marker); note("opened the disposable copy " + root.name)
try:
    source = root / "Library/Sources/Silkwire"; source.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["/usr/bin/git", "clone", "-q", "--no-hardlinks", a.repo, str(source)], check=True)
    git(source, "remote", "remove", "origin"); git(source, "checkout", "-q", "-B", "build-trip", a.revision)
    revision = git(source, "rev-parse", "HEAD").strip(); before = digest(source)
    note("private clone at " + revision)
    ask(root, "prepare", source=str(source), command=a.command, retries=a.retries)
    until("room connected", 60, lambda: ask(root, "look")["connected"])
    ask(root, "ask"); note("asked the room for the build")
    card = until("the job runs", 120, lambda: next((c for c in ask(root, "look")["room"].get("backgroundJobs") or [] if c["phase"] == "running"), None))
    job, begun = card["id"].lower(), time.time(); note("job " + job + " is running: " + card["title"])
    look = until("the teammate's turn ends", 60, lambda: (lambda v: v if not v["busy"] else None)(ask(root, "look"))); save("01-running.json", look)
    check(look["cardWords"] == ["Waiting for build"] and [t["label"] for t in look["tasks"]] == ["Waiting for build"], "while it runs, the room and the teammate's task both say Waiting for build")
    first = None
    if a.close_after:
        time.sleep(a.close_after)
        busy = builders(root); first = records(root); save("02-before-close.json", first)
        check(bool(busy), "the real build is running when Silkwire closes"); save("02-build-processes.txt", "\n".join(busy) + "\n")
        pid = marker["pid"]; driver.command(str(root), '{"action":"quit"}')
        os.waitpid(pid, 0); note("Silkwire closed (process %d ended)" % pid)
        time.sleep(3); check(not builders(root), "closing Silkwire leaves no build process behind")
        closed = records(root); save("03-while-closed.json", closed)
        check(ledger_ids(closed) == {job} and set(closed["jobs"]) == {job}, "while closed, the saved library and ledger hold exactly this one job")
        process = driver.start(root, "app-reopened.log"); begun = time.time(); note("Silkwire reopened (process %d)" % process.pid)
        # The saved card already says "running" when the app opens, so ask the operating system and the ledger too.
        look = until("the same job runs again", 700, lambda: (lambda v: v if builders(root) and any(i["attempts"] == 2 for l in records(root)["ledgers"].values() for i in l.get("snapshot", {}).get("items", [])) else None)(ask(root, "look")))
        save("04-reopened.json", look)
        check([c["id"].lower() for c in look["room"]["backgroundJobs"]] == [job] and look["room"]["backgroundJobs"][0]["phase"] == "running", "after reopening, the same saved job ID is running; there is no second job")
        check(look["cardWords"] == ["Waiting for build"], "the room still says Waiting for build")
        note("the same job is running again")
    ended = until("the job ends", 1500, lambda: (lambda v: v if all(c["phase"] in ("completed", "failed", "needsReview", "unknown", "notAccepted") for c in v["room"]["backgroundJobs"]) else None)(ask(root, "look")))
    seconds = round(time.time() - begun); note("the job ended after %d s" % seconds)
    until("the teammate has read the result", 90, lambda: any(t["kind"] == "job result" for t in turns(root)) and not ask(root, "look")["busy"])
    time.sleep(45)  # room for anything that would wrongly start by itself
    look = ask(root, "look"); save("05-ended.json", look)
    if a.close_after:
        driver.command(str(root), '{"action":"quit"}'); process.wait(timeout=60)
        process = driver.start(root, "app-third.log"); note("closed and opened once more")
        until("connected again", 60, lambda: ask(root, "look")["connected"]); time.sleep(15)
    driver.command(str(root), '{"action":"quit"}')
    if process: process.wait(timeout=60)
    else: os.waitpid(marker["pid"], 0)
    note("closed for the last time")
    final, log = records(root), turns(root); save("06-final-records.json", final); save("turns.json", log)
    lines = [m for m in final["messages"] if m["author"] == "Background job"]; text = lines[0]["text"] if lines else ""
    save("room-lines.txt", "\n\n---\n\n".join(m["text"] for m in lines) + "\n")
    given = [t for t in log if t["kind"] == "job result"]
    check(ledger_ids(final) == {job} and set(final["jobs"]) == {job}, "from the saved records: one job ID all the way through, and no second job")
    check(len(lines) == 1, "its result is in the room exactly once (%d)" % len(lines))
    check(len(given) == 1 and given[0]["agent"] == "codex", "its teammate was given exactly one turn with it (%d)" % len(given))
    notes = [t for t in log if t["kind"] == "automatic task note"]
    check(not notes, "no automatic keep-working note was sent, though the teammate's task was open while it waited (%d)" % len(notes))
    check(digest(source) == before and not git(source, "status", "--porcelain", "--ignored").strip() and git(source, "rev-parse", "HEAD").strip() == revision, "the source is exactly as it was: no new or changed files")
    saved = final["jobs"][job]
    if a.expect == "passed":
        check(saved["phase"] == "completed" and "Completed" in text, "the job passed, and the line says so")
        app = next((l[len("App ready: "):].split(" · revision ") for l in text.splitlines() if l.startswith("App ready: ")), None)
        check(app is not None, "the line hands over an app")
        if app:
            info = plistlib.loads((Path(app[0]) / "Contents/Info.plist").read_bytes())
            check(app[1] == revision == info["SilkwireGitRevision"] and info["SilkwireSourceStatus"] == "clean", "that app was built from exactly " + revision)
            check(subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app[0]]).returncode == 0, "the app on disk is complete (its ad hoc signature verifies)")
            check(app[0] in given[0]["prompt"], "the teammate was told the same app")
            save("app.json", {"path": app[0], "executableSHA256": hashlib.sha256((Path(app[0]) / "Contents/MacOS/Silkwire").read_bytes()).hexdigest(), "revision": info["SilkwireGitRevision"], "build": info.get("CFBundleVersion"), "buildSecondsInsideSandbox": seconds})
        check(app and seconds < 900, "the whole Staging build finished inside the private sandbox within the 15-minute limit (%d s)" % seconds)
    else:
        check("Timed out after 15 minutes" in text and a.command[:40] in text and "Last output: Packing the source" in text and "No app is ready" in text, "the line says it timed out, that it stopped while packing the source, and that no app is ready")
        if a.retries: check("just timed out" in json.dumps(log) , "the teammate tried the same build again and was told why not")
        check([t["label"] for t in look["tasks"]] in (["Paused"], ["Done"]), "its open task is paused, not restarted, and doesn't claim to need Jason")
    result = all(c["passed"] for c in checks)
finally:
    save("result.json", {"allPassed": bool(checks) and all(c["passed"] for c in checks), "checks": checks, "timeline": timeline, "root": str(root)})
    for name in ["app.log", "app-reopened.log", "app-third.log"]:
        if (root / name).exists(): shutil.copy2(root / name, out / name)
    if process and process.poll() is None: process.terminate()
    try:  # only while it is still this script's own unreaped child
        if os.waitpid(marker["pid"], os.WNOHANG)[0] == 0: os.kill(marker["pid"], 15)
    except ChildProcessError: pass
print("%d/%d checks passed" % (sum(c["passed"] for c in checks), len(checks)))
raise SystemExit(0 if result else 1)
