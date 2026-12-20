#!/usr/bin/env python3
"""Check release fixtures made with `release-update.swift rehearse`. Use throwaway keys only."""
import argparse
import http.server
import plistlib
import subprocess
import tempfile
import threading
import urllib.parse
from pathlib import Path

CHECKER = Path(__file__).resolve().parents[1] / "Scripts/release-update.swift"
APP = "Silkwire Beta.app"


def app_info(release):
    with (release / APP / "Contents/Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    if info["CFBundleIdentifier"] != "app.silkwire.mac.updater-test" or info["SilkwireEdition"] != "beta":
        raise ValueError("Only disposable Beta updater builds are accepted.")
    return info


def run(args, expected_error=None):
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, check=False)
    print(result.stdout, end="", flush=True)
    if expected_error is None:
        result.check_returncode()
    elif result.returncode == 0 or expected_error not in result.stdout:
        raise RuntimeError(f"Expected a failed check containing {expected_error!r}")
    else:
        print(f"PASS expected failure: {expected_error}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("older", type=Path)
    parser.add_argument("newer", type=Path)
    parser.add_argument("sparkle_sdk", type=Path)
    parser.add_argument("wrong_throwaway_key", type=Path)
    parser.add_argument("--fixture-key", type=Path, help="Matching disposable key for signed negative feeds")
    args = parser.parse_args()
    older = app_info(args.older)
    newer = app_info(args.newer)
    previous = older["CFBundleVersion"]
    current = newer["CFBundleVersion"]
    feed = urllib.parse.urlsplit(newer["SUFeedURL"])
    if (feed.scheme, feed.hostname, feed.path) != ("http", "127.0.0.1", "/appcast.xml"):
        raise ValueError("Expected a loopback appcast.")
    if older["SUFeedURL"] != newer["SUFeedURL"] or int(previous) >= int(current):
        raise ValueError("Expected two ascending builds with a shared feed.")
    zip_pattern = "Silkwire-{}.zip"
    zip_name = zip_pattern.format(current)
    current_feed = args.newer / "updates/appcast.xml"
    current_zip = args.newer / "updates" / zip_name
    old_feed = args.older / "updates/appcast.xml"
    old_zip = args.older / "updates" / zip_pattern.format(previous)

    def check(release, *, live=False, floor=previous, error=None):
        run(["/usr/bin/swift", CHECKER, "check-live" if live else "check", "--edition", "beta", "--release",
             release, "--previous-build", floor, "--rehearsal"], error)

    class FeedHandler(http.server.BaseHTTPRequestHandler):
        routes = {}

        def do_GET(self):
            path = self.routes.get(self.path)
            if path is None:
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header("Content-Length", str(path.stat().st_size))
            self.end_headers()
            with path.open("rb") as stream:
                while chunk := stream.read(128 * 1024):
                    self.wfile.write(chunk)

    check(args.newer)
    check(args.newer, floor=current, error=f"Build {current} must be greater than {current}")
    with tempfile.TemporaryDirectory(prefix="silkwire-release-negatives-") as scratch:
        fixture = Path(scratch) / "negative"
        run(["/usr/bin/ditto", args.newer, fixture])
        feed_copy = fixture / "updates/appcast.xml"
        run([args.sparkle_sdk / "bin/sign_update", "--ed-key-file", args.wrong_throwaway_key, feed_copy])
        check(fixture, error="Appcast length or Ed25519 signature failed")
        target = fixture / APP / "Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate"
        run(["/usr/bin/codesign", "--remove-signature", target])
        check(fixture, error="code object is not signed at all")
    run(["/usr/bin/swift", CHECKER, "check", "--edition", "staging", "--release", args.newer,
         "--previous-build", previous, "--rehearsal"], "Staging is local only")
    with tempfile.TemporaryDirectory(prefix="silkwire-beta-contents-") as scratch:
        fixture = Path(scratch) / "negative"
        run(["/usr/bin/ditto", args.newer, fixture])
        (fixture / "updates/extra.zip").touch()
        check(fixture, error="Expected just one Beta ZIP")

    if args.fixture_key:
        with tempfile.TemporaryDirectory(prefix="silkwire-beta-feed-") as scratch:
            fixture = Path(scratch) / "negative"
            run(["/usr/bin/ditto", args.newer, fixture])
            feed_copy = fixture / "updates/appcast.xml"
            original = current_feed.read_text()
            for element, error in [
                    ("<description>Silkwire Staging</description>", "Staging metadata"),
                    ("<sparkle:channel>mac-other</sparkle:channel>", "exactly one Beta channel"),
                    ("<sparkle:deltas><enclosure/></sparkle:deltas>", "additional enclosure")]:
                edited = original.replace("</item>", element + "</item>", 1)
                assert edited != original
                feed_copy.write_text(edited)
                run([args.sparkle_sdk / "bin/sign_update", "--ed-key-file", args.fixture_key, feed_copy])
                check(fixture, error=error)
            feed_copy.write_text(original)
            archive = fixture / "updates" / zip_name
            with archive.open("r+b") as stream:
                byte = stream.read(1)[0]
                stream.seek(0)
                stream.write(bytes([byte ^ 1]))
            check(fixture, error="ZIP Ed25519 signature failed")

    def broken(change):
        with tempfile.TemporaryDirectory(prefix="silkwire-beta-negatives-") as scratch:
            fixture = Path(scratch) / "negative"
            run(["/usr/bin/ditto", args.newer, fixture])
            change(fixture / APP)
            check(fixture, error="Refused Silkwire Beta bundle")

    def plist_edit(key, value):
        def change(app):
            path = app / "Contents/Info.plist"
            info = plistlib.loads(path.read_bytes())
            info[key] = value
            path.write_bytes(plistlib.dumps(info))
        return change
    broken(plist_edit("CFBundleGetInfoString", "Silkwire Staging"))
    def binary_plist(app):
        plist_edit("CFBundleGetInfoString", "Silkwire Staging")(app)
        path = app / "Contents/Info.plist"
        path.write_bytes(plistlib.dumps(plistlib.loads(path.read_bytes()), fmt=plistlib.FMT_BINARY))
    broken(binary_plist)
    broken(plist_edit("SilkwireAgentTestProtocol", 2))
    broken(lambda app: (app / "Contents/Resources/Source").mkdir())
    broken(lambda app: (app / "Contents/Resources/NOTICE").unlink())
    broken(lambda app: (app / "Contents/Resources/LICENSE").unlink())
    broken(lambda app: (app / "Contents/Resources/notes.txt").write_text("built in /Users/someone/Projects\n"))

    with http.server.ThreadingHTTPServer(("127.0.0.1", feed.port), FeedHandler) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            FeedHandler.routes = {"/appcast.xml": current_feed, f"/{zip_name}": current_zip}
            check(args.newer, live=True)
            FeedHandler.routes = {"/appcast.xml": old_feed, f"/{zip_name}": current_zip}
            check(args.newer, live=True, error=f"Appcast doesn't offer exactly build {current}")
            FeedHandler.routes = {"/appcast.xml": current_feed, f"/{zip_name}": old_zip}
            error = "enclosure length differs" if old_zip.stat().st_size < current_zip.stat().st_size else "failed (63)"
            if old_zip.stat().st_size == current_zip.stat().st_size:
                error = "ZIP Ed25519 signature failed"
            check(args.newer, live=True, error=error)
        finally:
            server.shutdown()
            thread.join()


if __name__ == "__main__":
    main()
