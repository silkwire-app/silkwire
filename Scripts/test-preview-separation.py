#!/usr/bin/env python3
"""Check a built Preview ZIP on macOS. Launch its executable twice without installing."""
import hashlib
import json
import os
import pwd
import signal
import stat
from pathlib import Path, PurePosixPath
import plistlib
import subprocess
import sys
import tempfile
import time
import uuid
import zipfile

APP = "Silkwire Preview.app"
ID = "app.silkwire.native.preview"
PROFILE = Path(__file__).with_name("isolated-test.sb")


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def guid():
    return str(uuid.uuid4())


def write(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value))


def seed(home, name):
    root = home / "Library/Application Support" / name
    folder = home / "Projects" / name
    folder.mkdir(parents=True)
    project_id, room_id = guid(), guid()
    message = dict(id=guid(), author="Claude", text=name + " sample", state="complete")
    grant = dict(id=guid(), name="Sample folder", path=str(folder), bookmark="AQ==", builderAllowed=True)
    project = dict(id=project_id, name=name, participants=["claude"], color="violet", icon="spider",
                   expanded=True, folders=[grant], trustedStaging=True)
    room = dict(id=room_id, title=name + " room", projectID=project_id, messages=[message],
                identities={"claude": {"id": guid(), "started": True}})
    workspace = dict(version=5, activeID=room_id, projects=[project], conversations=[room], preferences={})
    if name.endswith("Staging"):
        workspace["environment"] = "staging"
    write(root / "workspace.json", workspace)
    write(root / "Setup/setup-state.json", dict(dismissed=True, teammates=["claude"], folderChosen=True,
                                                firstMessageSent=True, completed=True))
    write(root / "remote-openclaw-connections.json", [dict(id=guid(), name="Sample seat", host="sample.invalid",
          user="sample", localPort=51877, privateKeyPath=str(folder / "fake-key"),
          knownHostsPath=str(folder / "fake-hosts"))])
    return root


def snapshot(root):
    return {str(p.relative_to(root)): (p.stat().st_mtime_ns, hashlib.sha256(p.read_bytes()).hexdigest()
            if p.is_file() else None) for p in [root, *sorted(root.rglob("*"))]}


def sandbox(private, others):
    # Reuse the native test suite's Keychain, preferences, Apple Events and network exclusions.
    # The only user files admitted are in the throwaway directory. The app needs no toolchain.
    profile = PROFILE.read_text().replace("@PRIVATE@", str(private)).replace("@SRC@", str(private))
    profile = profile.replace("@TOOLROOT@", str(private)).replace("@METADATA@", '(literal "/") (literal "/private") (literal "/private/tmp")')
    profile += '\n(deny process-exec)\n(allow process-exec (literal ' + json.dumps(str(private / APP / "Contents/MacOS/Silkwire")) + '))\n'
    for other in others:
        profile += '(deny file-read* file-write* (with send-signal SIGKILL) (subpath ' + json.dumps(str(other)) + '))\n'
    return profile


def launch(private, home, others, state, ready):
    sb = private / "fixture.sb"
    sb.write_text(sandbox(private, others))
    tmp = private / "tmp"
    tmp.mkdir(exist_ok=True)
    env = dict(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(tmp) + "/", PATH="/usr/bin:/bin",
               SILKWIRE_DEV_DATA=str(home / "Library/Application Support/Silkwire Native Development"))
    exe = private / APP / "Contents/MacOS/Silkwire"
    with subprocess.Popen(["/usr/bin/sandbox-exec", "-f", str(sb), str(exe)], env=env, cwd=private) as proc:
        try:
            for _ in range(240):
                require(proc.poll() is None, f"Preview exited early ({proc.returncode})")
                if state.is_file():
                    value = json.loads(state.read_text())
                    if ready(value):
                        # Let the window and onboarding tasks settle before checking the guard.
                        time.sleep(3)
                        require(proc.poll() is None, "Preview exited during startup")
                        return json.loads(state.read_text())
                time.sleep(.25)
            raise RuntimeError("Preview did not persist the expected state in 60 seconds")
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    proc.kill()


def main(archive):
    with zipfile.ZipFile(archive) as package:
        for entry in package.infolist():
            path = PurePosixPath(entry.filename)
            require(not path.is_absolute() and ".." not in path.parts
                    and not stat.S_ISLNK(entry.external_attr >> 16), "Unsafe ZIP entry")
        payload = [n for n in package.namelist() if not n.startswith("__MACOSX/")]
        require(payload and all(n == APP + "/" or n.startswith(APP + "/") for n in payload), "Unexpected ZIP root")
        require(not any("source.bundle" in n.lower() or "/resources/source/" in n.lower()
                        or "/contents/helpers/" in n.lower() for n in package.namelist()), "Staging payload in ZIP")
        info = plistlib.loads(package.read(APP + "/Contents/Info.plist"))
        require(info["CFBundleIdentifier"] == ID and info["CFBundleDisplayName"] == "Silkwire Preview"
                and "SilkwireEnvironment" not in info, "Wrong edition")
        print("ZIP:", archive, "revision:", info["SilkwireGitRevision"], "source status:", info["SilkwireSourceStatus"])
        print("\n".join(payload))
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="silkwire-preview-") as scratch:
        private = Path(scratch)
        subprocess.run(["/usr/bin/ditto", "-x", "-k", archive, scratch], check=True)
        home = private / "sample-home"
        others = [seed(home, n) for n in ("Silkwire Staging", "Silkwire Native Development")]
        before = [snapshot(p) for p in others]
        state = home / "Library/Application Support/Silkwire Preview/workspace.json"
        account_files = [home / n for n in (".codex/auth.json", ".claude/.credentials.json",
                                             ".grok/sample-account.json", ".openclaw/openclaw.json")]
        for path in account_files:
            write(path, {"account": "fixture only"})
        apps = []
        for name, bundle_id in [("Silkwire Staging", "app.silkwire.staging"),
                                ("Silkwire Updated Preview", "app.silkwire.native.contextaccess.preview")]:
            app = home / "Applications" / (name + ".app")
            (app / "Contents").mkdir(parents=True)
            (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": bundle_id}))
            apps.append(app)
        blocked = others + apps + [path.parent for path in account_files]
        # LaunchGuard constructs liveStagingLibrary even for Preview. Trap metadata
        # reads as well as data reads so a URL-construction lstat fails this test.
        account_home = Path(pwd.getpwuid(os.getuid()).pw_dir)
        blocked.append(account_home / "Library/Application Support/Silkwire Staging")
        # Verify the read trap independently. A silent EPERM could hide an attempted lookup.
        control = sandbox(private, blocked) + '\n(allow file-read* process-exec (literal "/bin/cat"))'
        for other in others:
            probe = subprocess.run(["/usr/bin/sandbox-exec", "-p", control, "/bin/cat", str(other / "workspace.json")],
                                   cwd=private, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            require(probe.returncode == -signal.SIGKILL, "Missing sandbox read trap for " + other.name)
        print("PASS negative controls: attempted reads of each foreign library killed the probe")
        first = launch(private, home, blocked, state, lambda _: True)
        project, = first["projects"]
        room, = first["conversations"]
        require(room["title"] == "Get started" and not room["messages"] and not room["identities"]
                and project.get("autoPlaceholder") and not project.get("trustedStaging")
                and not any(project.get(k) for k in ("folders", "folderPath", "folderBookmark", "accessVerifications"))
                and not first["preferences"].get("openRouterSeats"), "Preview inherited state")
        require(not (state.parent / "remote-openclaw-connections.json").exists(), "Inherited connections")
        require(before == [snapshot(p) for p in others], "Other edition changed on first launch")
        print("PASS fresh launch: one empty placeholder, no identities, seats, grants or paths; both fixtures intact")
        # An interrupted fixture message changes state only if the production store loads and saves it.
        room["title"] = "Preview sample room"
        marker = dict(id=guid(), author="Claude", text="Sample lantern invitation", state="streaming")
        room["messages"].append(marker)
        write(state, first)
        reopened = launch(private, home, blocked, state, lambda w: bool(w["conversations"][0]["messages"])
                          and w["conversations"][0]["messages"][0]["state"] == "unconfirmed")
        saved, = reopened["conversations"]
        message, = saved["messages"]
        require(saved["id"] == room["id"] and saved["title"] == room["title"] and uuid.UUID(message["id"]) == uuid.UUID(marker["id"])
                and message["text"] == marker["text"] and reopened["activeID"] == room["id"], "Wrong reopened room")
        for p, original in zip(others, before):
            require(snapshot(p) == original, "Other edition changed: " + p.name)
            print("PASS unchanged:", p.name, "files and directory entries:", len(original),
                  "manifest:", hashlib.sha256(json.dumps(original, sort_keys=True).encode()).hexdigest())
        print("PASS reopened Preview-only room and recovered its message with other libraries denied")


if __name__ == "__main__":
    main(str(Path(sys.argv[1]).resolve(strict=True)))
