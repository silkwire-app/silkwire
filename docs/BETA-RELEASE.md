# Releasing Silkwire Beta 17

Beta uses **Silkwire Beta.app**, bundle ID **app.silkwire.mac**. Staging remains local. It does not use Sparkle, this feed or this packaging script. Local test success cannot authorize a production release.

| Stable component | Value |
| --- | --- |
| Library | `~/Library/Application Support/app.silkwire.mac/` |
| Caches | `~/Library/Caches/app.silkwire.mac/` |
| Update backups | `~/Library/Application Support/app.silkwire.mac Updates/` |
| Keychain services | `app.silkwire.mac.openrouter.v1`, `app.silkwire.mac.remote-openclaw.v1` |
| Feed | `https://silkwire.si/updates/appcast.xml` |
| Sparkle channel | `mac-sqlite-3-workspace-5` |
| Update ZIP | `Silkwire-<build>.zip` |
| Helper | `Contents/Helpers/silkwire-update-helper` |

## Jason's approval checklist and commands

Run each phase separately in the approved release session. Stop on any error. Replace the example inputs first. The marketing label Beta 17 does not determine the build number. Choose a number greater than all distributed, prepared and published builds. Use the same release root every time.

- [ ] Confirm the final source commit, clean checkout, build number, target architecture, library compatibility, exact Sparkle 2.10.1 SDK, and rollback plan. Review the local results and gaps. Confirm that the previous manual Beta has no updater. For that transition, instruct testers to quit and back up both the app and library before manually replacing the app in Applications. Keep the same name and identity. Verify existing data on opening. Do not open a newer library with an older app.
- [ ] Approve access to the existing Sparkle account `silkwire`, Developer ID Application identity and Team ID, timestamp service, and stored notary profile. Verify the release public key against a separately trusted record. No private key export, key rotation or test key. If a credential is missing, stop for Jason.

```sh
SDK=/absolute/path/to/Sparkle-2.10.1/sdk
ROOT=/absolute/path/to/persistent-release-folder
KEY="$ROOT/silkwire-update-public-key.txt"
N=REPLACE_WITH_APPROVED_BUILD
LAST=REPLACE_WITH_LAST_DISTRIBUTED_BUILD
REPO=OWNER/REPOSITORY
TAG="beta-17-build-$N"
ASSET="https://github.com/$REPO/releases/download/$TAG/Silkwire-$N.zip"
TEAM=REPLACE_WITH_TEAM_ID
IDENTITY="Developer ID Application: REPLACE_WITH_NAME ($TEAM)"
PROFILE=REPLACE_WITH_NOTARY_PROFILE
APP="output/beta/Silkwire Beta.app"
REL="$ROOT/build-$N"
git rev-parse HEAD
git status --porcelain
# Only if the trusted public file needs to be created, with approval and no overwrite.
( set -C; umask 022; "$SDK/bin/generate_keys" --account silkwire -p > "$KEY" )
```

- [ ] Approve the candidate. Compare its key fingerprint, feed, build, edition, framework version and loading path. A plain `--beta` development build can omit Sparkle. The explicit release candidate requires a numbered Beta with the SDK and public key. The verifier and packaging checks require the expected key file and build for every real release.

```sh
swift Scripts/build.swift --beta --release-candidate --build-number="$N" \
  --sparkle-sdk="$SDK" --sparkle-public-key="$(cat "$KEY")"
swift Scripts/release-update.swift verify-app --app "$APP" \
  --expected-build "$N" --public-key-file "$KEY"
```

- [ ] Choose a public GitHub Release with a fixed tag containing a version number. Use the exact asset URL above for all three commands. Avoid latest links, expiring storage URLs and query parameters. The generator puts the URL in the enclosure before signing. Never edit the signed XML. Omitting the option retains the legacy same-directory layout.
- [ ] Authorize **all** steps inside prepare before running it. It reads the current feed, signs nested code and the app with Developer ID and hardened runtime, submits to Apple, waits for Accepted, staples, packages, and uses Sparkle's release account to sign the ZIP and feed. Append `--first-release` only for a confirmed first feed where HTTP 404 is expected. Keep the Apple submission ID.

```sh
swift Scripts/release-update.swift prepare --app "$APP" --sdk "$SDK" \
  --release-root "$ROOT" --asset-url "$ASSET" --previous-build "$LAST" --expected-build "$N" \
  --public-key-file "$KEY" --identity "$IDENTITY" --team-id "$TEAM" --notary-profile "$PROFILE"
swift Scripts/release-update.swift check --release "$REL" --asset-url "$ASSET" --previous-build "$LAST" \
  --expected-build "$N" --public-key-file "$KEY" --team-id "$TEAM"
shasum -a 256 "$REL/updates/Silkwire-$N.zip" "$REL/updates/appcast.xml"
```

- [ ] Confirm Developer ID, Team ID, secure timestamps, designated requirements, stapled ticket, Gatekeeper distribution assessment, and signatures of the final archive and appcast. Confirm the ZIP expands to the single checked Beta. Require one full enclosure on the Beta channel, no deltas, test keys, source copies, private paths, Staging metadata or other packages. Keep the exact bytes. Retain the previous signed feed and package for recovery.
- [ ] Separately approve the publication destination, credentials and change window. Upload the exact `$REL/updates/Silkwire-$N.zip` to the approved GitHub release first. Verify public availability, length and SHA-256 against the local ZIP. Publish only `appcast.xml` at `https://silkwire.si/updates/appcast.xml` atomically, last. No Staging package or metadata belongs on either service. Keep the feed on a direct HTTPS response. The checker allows at most five ZIP redirects, each to HTTPS on exactly `github.com`, `release-assets.githubusercontent.com` or `objects.githubusercontent.com`. It verifies the signed feed, pinned URL, archive length, Ed25519 signature, exact bytes and expanded code signatures. A blocked hop, changed asset or failed verification stops rollout.
- [ ] Approve live verification. Require the signed live offer, URL, size, ZIP digest and expanded code signatures to match. On a clean authorized test Mac confirm manual adoption, then a subsequent genuinely higher signed update, relaunch, durable data and recovery. If checks fail, halt rollout and use the approved feed restoration plan. Restoring an old feed does not downgrade installed clients.

```sh
swift Scripts/release-update.swift check-live --release "$REL" --asset-url "$ASSET" --previous-build "$LAST" \
  --expected-build "$N" --public-key-file "$KEY" --team-id "$TEAM"
```

## Private testing

`Tests/release-fields-check.py <sdk>` uses offline inert fixtures. For a manual starting fixture use `--beta --updater-test --updater-test-manual` with an explicit build number and `--updater-test-version=17.0.17`. Use `--beta --updater-test` for the two Sparkle builds with ascending numbers, versions, a shared loopback appcast and a throwaway CryptoKit key. Only launch these in fresh marked disposable folders. Never reset a host preference domain or use accounts. Use the provided `rehearse` and `check --rehearsal` commands with file keys and the disposable ID. The packaging suite is `Tests/release-update-rehearsal.py <older> <newer> <sdk> <wrong-throwaway-key>`. Ad-hoc code and loopback results leave Apple trust, production credentials, real delivery and live recovery unproven.

## How an update proves itself

The old version (A) and the new one (B) hand over through Sparkle and the update helper:

- A waits for running Silkwire work for at most 5 minutes (30 s in a rehearsal), then stops and
  names what it was waiting for. Nothing is installed.
- A makes a verified backup, records which library it has (its room IDs), and starts the helper,
  which must outlive A.
- Before installing, A checks the unpacked update: same bundle ID and edition, same library
  format, its helper present and runnable. Otherwise it refuses, names the missing piece, and A
  stays as it was.
- A closes open sheets before restarting (macOS refuses to quit with a sheet attached). If one
  stays open, A asks the person to close it.
- B checks its library files (owner, lock flags, read and write) before claiming the library,
  then opens it, finds the same rooms and saves. Only then does the helper mark the update
  complete. If B can't, the update stays pending, A is put back and says "Update paused. Silkwire
  is checking your library." A says the library is safe only after its own check passes.
- Jobs that were running when the update began show "Needs review" afterwards. They are never
  restarted, and nothing is sent again.
- The helper stops within the wait limit if A never quits. If the helper stops while A is still
  running, A stops Sparkle's waiting installer, so nothing installs unwatched on a later quit.

## A nightly channel later

The channel is the edition's prefix plus the library format. A nightly would be another prefix (for
example `mac-nightly-sqlite-3-workspace-5`) that only a nightly build lists in its allowed channels;
Beta's allowed set stays exactly `mac-<library format>`. Nothing for nightly exists in the app yet.
