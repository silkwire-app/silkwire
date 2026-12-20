# Connector discovery handoff — Eve/OpenClaw

Base: `65e99f2f7778f1faa716bd7005e5f296ef4d81dd` (supplied bundle SHA-256 `b8143eab97387ec4f849d8f4e795e733c2c7de6fd02e760e28a3925e1a8e3eb4`).
Branch: `eve/connector-discovery`. Independent reviewer: Claude (handoff; review not performed here).

## Shared resolver

`ProviderPaths.discover(.claude/.codex, locations:)` returns an optional absolute launcher and `missing` or `notChecked`. It never launches a tool. Constructors, Connections and NativeRoom's error fallback use this resolver, not desktop application presence. `Locations` injects home, PATH, system/extra bins, version-directory enumeration and executable checks.

Precedence is intentional: Claude native `~/.local/bin` then Apple/Intel Homebrew; Codex preserves Apple/Intel Homebrew then `~/.local/bin`. Next: absolute PATH entries in order, explicit environment prefix bins, common user npm/Volta/asdf/mise locations, then known nvm/fnm installation directories in deterministic order. Empty/relative PATH entries and duplicates are ignored; no login shell, recursive home scan, shell configuration or credential inspection. Working package-manager symlinks are accepted, directories/broken/nonexecutable launchers rejected. A found launcher is not a version or runtime-health guarantee.

GUI launches with a minimal PATH still find known native/Homebrew/user npm/version-manager locations. Child PATH includes the resolved launcher's directory so npm's env-node shebang can find its sibling interpreter. Only the existing provider environment allowlist is retained. Custom prefixes absent from both PATH and the supported environment variables require caller-supplied `extraBins`; arbitrary shell aliases/functions and arbitrary app-bundled executables are intentionally unsupported. Active version-manager shell state is not inferred from private files. Desktop Claude/ChatGPT presence is deliberately irrelevant.

Installation references checked 2026-11-08: https://code.claude.com/docs/en/setup (native launcher and Homebrew), https://developers.openai.com/codex/cli (redirects to https://learn.chatgpt.com/docs/codex/cli). User npm/version-manager paths are conventional launcher locations, not an assertion that every historical installer/runtime version is supported. No version or authentication command was run against installed tools.

## Exact minimal hook for the onboarding builder

**Onboarding.swift and ConversationStore.swift are byte-for-byte unchanged.**

Replace Onboarding's Boolean account helper and teammate-row switch (base lines 292–307) with a status helper:

	a. If a ConnectionDetail exists, use detail.connectorStatus.
	b. Otherwise use ProviderPaths.discover(provider).status.
	c. Switch missing / notChecked / signedOut / confirmed / unavailable / unsupportedAccount separately.

Use `confirmed` only to indicate the official connector reported the expected account type. Use `signedOut` only for an explicit official logged-out response. Show retry/check for `notChecked` and `unavailable`, not “signed out.” Missing gets the official installation guide; unsupportedAccount gets “no API fallback.” Keep sign-in an explicit user action. Do not claim subscription entitlement or room connectivity from this status.

The existing optional Codable field `ConnectionDetail.accountStatus` carries the distinction through current event payloads; no ConversationStore routing change is required. `connectorStatus` conservatively maps old `signedIn: false` payloads to unavailable (or missing when not installed), never signedOut. Existing legacy consumers of signedIn must migrate their display logic; the Boolean remains only for compatibility. This patch does not wire the owned onboarding UI or change its sign-in flow.

## Account checks and scope

Claude uses its existing official `auth status` JSON; explicit loggedIn=false with documented status exits 0/1 is signedOut. Unknown/malformed/truncated responses, failing exits, missing fields and process failures are unavailable. Codex uses existing app-server `account/read` with refreshToken=false; explicit account=null is signedOut. API account types are separate, never silently accepted. A later model/config/usage failure does not erase a previously confirmed account. Owned Codex inspection processes close even when initialize fails.

No tokens, credential files, Keychain, browser cookies, desktop private data, real accounts or owner libraries were inspected/copied. New tests use injected fake homes/locations, synthetic executables and fake official responses. Existing live/installed/saved-account suites are intentionally excluded. Build only: no app launch, installation, deployment, push or stable/library access. Sign-in implementation is unchanged except shared launcher resolution and child PATH.

Run: `swift Scripts/test.swift ProviderPathsTests ConnectorStatusTests ProviderSetupTests NativeTransportTests ConnectionLifecycleTests`, then `swift Scripts/test.swift --reuse-core` for the default gate. Commit clean sources before `swift Scripts/build.swift --staging`. The external delivery receipt records exact head, actual exits, baseline comparisons and artifact hashes.
