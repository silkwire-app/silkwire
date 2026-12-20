# Test isolation

Tests must never open the owner's real data. That means the Staging or working library, Team
Workspaces, Repository Claims, Host Ownership, background ledgers, About You, Setup, Runtime, logs,
preferences, browser stores, sign-ins or Projects. The design is in
`handoffs/openclaw-eve/architecture-discovery-3/REPORT.md` §2.

## Inside every test process (`Sources/Silkwire/TestIsolation.swift`)

### The fresh synthetic root

`Scripts/test.swift` gives each suite process a fresh synthetic root under the OS temporary folder:
- **Permissions:** mode 0700.
- **Contents:** only `SILKWIRE-SYNTHETIC-ROOT` (a marker carrying this run's token), `Home` and `tmp`.
- **Environment:** `HOME`, `CFFIXED_USER_HOME` and `TMPDIR` point inside it.

### The gate

The runner inserts `TestIsolation.gate()` as the suite's first line. The gate validates the root
before anything else runs. It STOPS the process (exit 70) unless all of these hold:
- the root is canonical and exists;
- no component of its path is a link;
- it is inside `/private/tmp` or `/private/var/folders`;
- it overlaps none of the protected places (compared by component, as text only, never opened):
  - the real Silkwire storage and the rest of the account's Application Support;
  - preferences, containers, keychains and caches;
  - `~/Projects`, the source checkout and `SILKWIRE_FORBIDDEN_ROOTS`;
  - provider homes;
- it is private and carries the marker with this run's token;
- it is fresh;
- the process's home and temporary folders are inside it.

Nothing falls back to real storage.

### Where things go in a test build (`SILKWIRE_TEST_HARNESS`)

- **Libraries:**
  - `WorkspaceEnvironment.current` is `<root>/Library`.
  - `WorkspaceEnvironment.stagingSandbox` is `<root>/Staging Library`. A default argument can never
    name the real Staging library.
- **Explicit destinations** go through `TestIsolation.admit`. They must be inside the root with no
  link below it, or the process STOPS. This covers:
  - every `ConversationStore`'s library, environment and workspace sandbox;
  - Repository Claims;
  - Host Ownership (one private registry, which is also `HostExecutionCoordinator.application`);
  - provider runtime folders.
- **Temporary workspaces and helpers:** `NativeTemporaryDirectory.createWorkspace` uses `<root>/tmp`,
  and provider helpers get `<root>/Home` as HOME.
- **Preferences:** `SilkwireDefaults.store` is `IsolatedDefaults`, an in-memory store. Every
  `@AppStorage` and every former `UserDefaults.standard` use goes through it.
- **WebKit:** `NativeWebInspector.inspect` is refused before WebKit starts, because WebKit's helpers
  launch outside the process and can't be confined. The runner reports `WebInspectionWorkerTests`,
  `WebInspectionLiveTests` and `TeammateRoomTests` as **unavailable** (exit 77) instead of running them.

A suite that writes a library outside its root (for example under the checkout's `output/tests`)
now STOPS with the path it tried. Move that fixture under `FileManager.default.temporaryDirectory`.

## The OS boundary (`Scripts/isolated-test.sh`, `Scripts/isolated-test.sb`)

The second, independent layer runs the selected toolchain's `swift` directly (never through `xcrun`):
- with `env -i`;
- with a run-private HOME, CFFIXED_USER_HOME, TMPDIR and module cache;
- with an explicit `SDKROOT`;
- inside `sandbox-exec`.

The sandbox covers the whole command, every child included. File reads and writes are allow-lists:
- **Reads:** only this checkout, the selected developer tools (the Xcode.app bundle or
  CommandLineTools), `/System`, `/usr/lib`, `/usr/share`, the dyld and time-zone data, the toolchain
  selection link, the run-private folder and `/dev`. The folders above those may be read for
  metadata only.
- **Writes:** only the run-private folder (HOME, TMPDIR and module caches), this checkout's
  `output/` and `/dev`.
- **Also denied:** the keychain daemons, WebKit and URL-session daemons, the preferences service
  (`cfprefsd`), Apple Events and all networking. A blocked preferences lookup may silently return
  defaults rather than fail, so a passing run doesn't prove that nothing asked.

If the build or a test needs anything else, the run fails and the log names it. The wrapper writes
the exact filled-in lists to `command.txt`. It runs no credential probes, and it exits with the
runner's own status: 0 only when everything passed, 77 when something was skipped or unavailable,
anything else a failure.

```
Scripts/isolated-test.sh <empty-log-folder> <SuiteTests> [...]
```

## Throwaway diagnostic runs of the app

When either LaunchGuard switch (`SILKWIRE_UNINSTALLED_RUN`, `SILKWIRE_THROWAWAY_LIBRARY`) is set,
that is an explicit diagnostic request.
- **Library missing, not allowed, or this is the installed copy:** the run gets
  `/invalid-silkwire-throwaway-library`, which `validateLibrary` refuses. It no longer falls back to
  the Staging library.
- **A valid throwaway run** is marked `diagnostic`. Its Team Workspaces, Host Ownership, Repository
  Claims, preferences (in memory) and compiled browser rules stay in its own library.
- **Provider sign-ins** stay where they are and are approved separately (design §2.5).

Run the work-folder copy with a fresh library and AppKit state restoration disabled.

```sh
review_library="$(mktemp -d /tmp/silkwire-review.XXXXXX)"
SILKWIRE_UNINSTALLED_RUN=1 SILKWIRE_THROWAWAY_LIBRARY="$review_library" \
  "/path/to/Silkwire Staging.app/Contents/MacOS/Silkwire" -ApplePersistenceIgnoreState YES
```

## Regression test

`Tests/TestIsolationTests.swift` uses a destination-opener spy and synthetic canary folders inside
its own root. It covers:
- cases (a)–(g) from the design;
- the no-fallback rule for diagnostic runs;
- a positive control: every write lands under the fresh marked root.

`SILKWIRE_ISOLATION_FORCE_FAILURE=1` adds one failing check, to prove a failure exits non-zero.
