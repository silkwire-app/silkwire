#!/usr/bin/env python3
"""Offline checks for `release-update.swift verify-app` and the release-field checks in
`prepare` and `check` (Beta 15 preparation).

Every app here is a disposable fixture in a temporary folder: an Info.plist, a tiny C executable
(linked to the SDK's Sparkle or not) and the SDK's Sparkle.framework copied in. The public keys
are throwaway CryptoKit keys made for this run; their private halves are never written anywhere.
Nothing is built, signed, notarized, downloaded or read from Keychain. `prepare` and `check` are
only run on fixtures they must refuse, with a missing SDK as a backstop, so they stop before
any lock, download or signature.

Usage: release-fields-check.py <Sparkle-2.10.1/sdk> [<a built Silkwire Beta.app to classify>]
"""
import plistlib
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CHECKER = ROOT / "Scripts/release-update.swift"
FEED = "https://silkwire.si/updates/appcast.xml"
FIELDS = ("Sparkle:", "Public update key:", "Feed:", "Build:", "Oldest macOS:")
passed = failed = 0


def say(ok, label):
    global passed, failed
    print(("PASS " if ok else "FAIL ") + label, flush=True)
    if ok:
        passed += 1
    else:
        failed += 1


def run(args):
    result = subprocess.run([str(a) for a in args], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, check=False)
    # The checker's own lines are indented so its PASS and FAIL never read as this test's results.
    return result.returncode, "".join("    | " + line + "\n" for line in result.stdout.splitlines())


def throwaway_public_keys(count):
    script = "import CryptoKit\nfor _ in 0..<%d { print(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()) }\n" % count
    out = subprocess.run(["/usr/bin/swift", "-"], input=script, stdout=subprocess.PIPE, text=True, check=True).stdout.split()
    assert len(out) == count and all(len(k) == 44 for k in out)
    return out


def main():
    if len(sys.argv) not in (2, 3):
        sys.exit(__doc__)
    sdk = Path(sys.argv[1]).resolve()
    real_app = Path(sys.argv[2]).resolve() if len(sys.argv) == 3 else None
    framework_info = plistlib.loads((sdk / "Sparkle.framework/Resources/Info.plist").read_bytes())
    assert framework_info["CFBundleShortVersionString"] == "2.10.1", "Expected the Sparkle 2.10.1 SDK"

    with tempfile.TemporaryDirectory(prefix="silkwire-release-fields-") as scratch:
        scratch = Path(scratch)
        release_key, other_key = throwaway_public_keys(2)
        key_file = scratch / "fixture-release-public-key.txt"
        key_file.write_text(release_key + "\n")
        print(f"Fixture keys are throwaway, made for this run only (never a release key).", flush=True)

        source = scratch / "main.c"
        source.write_text("int main(void) { return 0; }\n")
        with_sparkle = scratch / "with-sparkle"
        without_sparkle = scratch / "without-sparkle"
        subprocess.run(["/usr/bin/clang", "-arch", "arm64", "-mmacosx-version-min=14.0", "-F", sdk, "-framework", "Sparkle",
                        "-Wl,-rpath,@executable_path/../Frameworks", source, "-o", with_sparkle], check=True)
        subprocess.run(["/usr/bin/clang", "-arch", "arm64", "-mmacosx-version-min=14.0", source, "-o", without_sparkle], check=True)

        counter = [0]

        def fixture(build="15", feed=FEED, key=release_key, executable=with_sparkle, sparkle=True, edit=None):
            counter[0] += 1
            folder = scratch / f"case-{counter[0]:02d}"
            app = folder / "Silkwire Beta.app"
            contents = app / "Contents"
            (contents / "MacOS").mkdir(parents=True)
            (contents / "Resources").mkdir()
            shutil.copy2(executable, contents / "MacOS/Silkwire")
            (contents / "Resources/LICENSE").write_text("fixture license\n")
            (contents / "Resources/NOTICE").write_text("fixture notice\n")
            if sparkle:
                (contents / "Frameworks").mkdir()
                subprocess.run(["/usr/bin/ditto", "--norsrc", sdk / "Sparkle.framework", contents / "Frameworks/Sparkle.framework"], check=True)
            info = {"CFBundleExecutable": "Silkwire", "CFBundleIdentifier": "app.silkwire.mac", "CFBundleName": "Silkwire Beta",
                    "CFBundleDisplayName": "Silkwire Beta", "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "2026.12.14",
                    "LSMinimumSystemVersion": "14.0", "SilkwireEdition": "beta", "SilkwireLibraryFormat": "sqlite-3-workspace-5",
                    "SURequireSignedFeed": True, "SUVerifyUpdateBeforeExtraction": True,
                    "SUEnableAutomaticChecks": True, "SUAllowsAutomaticUpdates": False}
            if build is not None:
                info["CFBundleVersion"] = build
            if feed is not None:
                info["SUFeedURL"] = feed
            if key is not None:
                info["SUPublicEDKey"] = key
            (contents / "Info.plist").write_bytes(plistlib.dumps(info))
            if edit:
                edit(app)
            return app

        def verify(app, expected="15", keys=key_file):
            return run(["/usr/bin/swift", CHECKER, "verify-app", "--app", app, "--expected-build", expected, "--public-key-file", keys])

        def accepts(label, app, expected="15"):
            code, out = verify(app, expected)
            print(out, end="")
            say(code == 0 and "PASS release fields" in out and "is ready for prepare" in out, f"accepted: {label}")

        def refuses(label, app, message, field, expected="15", keys=key_file):
            code, out = verify(app, expected, keys)
            print(out, end="")
            others = [f for f in FIELDS if f != field and f in out]
            say(code != 0 and message in out and not others,
                f"refused: {label} · {message!r}" + (f" (also named {others})" if others else ""))

        print("== valid fixtures", flush=True)
        accepts("Beta fixture, build 15, release key, published feed, Sparkle 2.10.1", fixture())
        accepts("the expected build is an argument, not 15: build 16 expecting 16", fixture(build="16"), expected="16")
        accepts("build 9 expecting 9", fixture(build="9"), expected="9")

        print("== Sparkle framework", flush=True)
        refuses("no Sparkle.framework in the app", fixture(sparkle=False), "Sparkle: Contents/Frameworks/Sparkle.framework is missing", "Sparkle:")

        def old_sparkle(app):
            path = app / "Contents/Frameworks/Sparkle.framework/Versions/B/Resources/Info.plist"
            info = plistlib.loads(path.read_bytes()); info["CFBundleShortVersionString"] = "2.9.0"
            path.write_bytes(plistlib.dumps(info))
        refuses("Sparkle 2.9.0 instead of 2.10.1", fixture(edit=old_sparkle), "Sparkle: framework is 2.9.0, expected the pinned 2.10.1", "Sparkle:")
        refuses("Sparkle binary missing", fixture(edit=lambda app: (app / "Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle").unlink()),
                "Sparkle: Versions/B/Sparkle is missing", "Sparkle:")
        refuses("the executable doesn't load Sparkle", fixture(executable=without_sparkle),
                "Sparkle: Contents/MacOS/Silkwire doesn't load Sparkle", "Sparkle:")

        print("== oldest macOS", flush=True)
        def helper(needs):
            def add(app):
                folder = app / "Contents/Helpers"; folder.mkdir()
                subprocess.run(["/usr/bin/clang", "-arch", "arm64", f"-mmacosx-version-min={needs}", source, "-o", folder / "silkwire-update-helper"], check=True)
            return add
        accepts("an update helper that runs on macOS 14", fixture(edit=helper("14.0")))
        refuses("an update helper that needs macOS 27.2 (builds 18 and 19)", fixture(edit=helper("27.2")),
                "Oldest macOS: Contents/Helpers/silkwire-update-helper needs macOS 27.2, but the app says 14.0", "Oldest macOS:")
        def no_minimum(app):
            path = app / "Contents/Info.plist"
            info = plistlib.loads(path.read_bytes()); del info["LSMinimumSystemVersion"]
            path.write_bytes(plistlib.dumps(info))
        refuses("no LSMinimumSystemVersion", fixture(edit=no_minimum), "Oldest macOS: LSMinimumSystemVersion is missing", "Oldest macOS:")

        print("== public update key", flush=True)
        refuses("no SUPublicEDKey", fixture(key=None), "Public update key: SUPublicEDKey is missing", "Public update key:")
        refuses("a different (wrong) key", fixture(key=other_key), "isn't the release key in", "Public update key:")
        refuses("SUPublicEDKey isn't a 32-byte key", fixture(key="bm90IGEga2V5"), "Public update key: SUPublicEDKey isn't a base64 Ed25519 public key", "Public update key:")

        print("== feed", flush=True)
        refuses("no SUFeedURL", fixture(feed=None), "Feed: SUFeedURL is missing", "Feed:")
        refuses("another feed", fixture(feed="https://silkwire.si/updates/beta.xml"),
                "Feed: SUFeedURL is https://silkwire.si/updates/beta.xml, expected " + FEED, "Feed:")
        refuses("loopback rehearsal feed", fixture(feed="http://127.0.0.1:8080/appcast.xml"), "Feed: SUFeedURL is http://127.0.0.1:8080/appcast.xml", "Feed:")

        print("== build number", flush=True)
        refuses("plain build number 1 (a --beta build without --build-number)", fixture(build="1"), "Build: CFBundleVersion is 1, expected 15", "Build:")
        refuses("build 15 expecting 16", fixture(), "Build: CFBundleVersion is 15, expected 16", "Build:", expected="16")
        refuses("no CFBundleVersion", fixture(build=None), "Build: CFBundleVersion is missing", "Build:")

        print("== the key file itself", flush=True)
        private_like = scratch / "not-a-public-key.txt"
        private_like.write_text("A" * 86 + "==\n")
        code, out = verify(fixture(), keys=private_like); print(out, end="")
        say(code != 0 and "must hold only the release's base64 Ed25519 public key" in out, "refused: a key file that isn't one public key")
        code, out = verify(fixture(), keys=scratch / "missing.txt"); print(out, end="")
        say(code != 0 and "The public key file is missing" in out, "refused: no key file")

        print("== everything wrong at once (an ordinary development --beta build)", flush=True)
        code, out = verify(fixture(build="1", feed=None, key=None, sparkle=False, executable=without_sparkle)); print(out, end="")
        say(code != 0 and all(f in out for f in FIELDS[:4]), "refused, naming all four release fields")

        print("== prepare and check refuse before any lock, download, Keychain or signature", flush=True)
        missing_sdk = scratch / "no-sdk"
        release_root = scratch / "release-root"
        team, identity = "ABCDE12345", "Developer ID Application: Fixture Only (ABCDE12345)"

        def prepare(app, *extra):
            return run(["/usr/bin/swift", CHECKER, "prepare", "--app", app, "--sdk", missing_sdk, "--release-root", release_root,
                        "--previous-build", "14", "--identity", identity, "--team-id", team, "--notary-profile", "fixture-only", *extra])
        code, out = prepare(fixture(), "--public-key-file", key_file); print(out, end="")
        say(code != 0 and "Missing --expected-build" in out, "prepare without --expected-build is refused")
        code, out = prepare(fixture(), "--expected-build", "15"); print(out, end="")
        say(code != 0 and "Missing --public-key-file" in out, "prepare without --public-key-file is refused")
        code, out = prepare(fixture(), "--expected-build", "14", "--public-key-file", key_file); print(out, end="")
        say(code != 0 and "Expected build 14 must be greater than 14" in out, "prepare refuses an expected build that isn't newer than the previous one")
        for label, app, message in [("wrong key", fixture(key=other_key), "isn't the release key in"),
                                    ("wrong feed", fixture(feed="https://silkwire.si/updates/beta.xml"), "Feed: SUFeedURL is"),
                                    ("build 1", fixture(build="1"), "Build: CFBundleVersion is 1, expected 15"),
                                    ("no Sparkle", fixture(sparkle=False), "Sparkle: Contents/Frameworks/Sparkle.framework is missing")]:
            code, out = prepare(app, "--expected-build", "15", "--public-key-file", key_file); print(out, end="")
            say(code != 0 and message in out and not release_root.exists(), f"prepare refuses {label} before making a release folder")

        def release_folder(app):
            folder = app.parent
            (folder / "updates").mkdir()
            return folder
        code, out = run(["/usr/bin/swift", CHECKER, "check", "--release", release_folder(fixture(build="1")), "--previous-build", "14",
                         "--expected-build", "15", "--public-key-file", key_file, "--team-id", team]); print(out, end="")
        say(code != 0 and "Build: CFBundleVersion is 1, expected 15" in out, "check refuses the packaged app's wrong build")
        code, out = run(["/usr/bin/swift", CHECKER, "check", "--release", release_folder(fixture()), "--previous-build", "14",
                         "--team-id", team]); print(out, end="")
        say(code != 0 and "Missing --expected-build" in out, "check without --expected-build is refused")
        code, out = run(["/usr/bin/swift", CHECKER, "check", "--release", release_folder(fixture()), "--previous-build", "14",
                         "--rehearsal", "--expected-build", "15", "--public-key-file", key_file]); print(out, end="")
        say(code != 0 and "A rehearsal uses its throwaway key" in out, "a rehearsal can't take release fields")

        if real_app:
            print(f"== an existing app, read only: {real_app}", flush=True)
            code, out = verify(real_app)
            print(out, end="")
            print(f"(exit {code}; recorded, not counted)", flush=True)

    print(f"release fields: {passed + failed} checks, {failed} failed", flush=True)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
