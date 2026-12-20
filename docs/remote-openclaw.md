# Private remote OpenClaw connection

This change extends the existing Eve transport into `NativeOpenClawTransport`.
`NativeEveTransport` remains a type alias. Sending, streaming, Stop, sequence-gap
reconnect, lost-acknowledgement reconciliation and exact-run history recovery
are shared. Local Eve retains its existing settings and Staging session policy.
Remote differences come from a Connections record and `RemoteOpenClawRuntime`.
A second remote needs another name, address, user, local port and approved SSH
asset paths; it uses the same code and gets independent device/session identities.

Build the private candidate, from committed source:

```sh
swift Scripts/build.swift --staging --remote-test
```

While that test app is open, add `--remote-test-candidate` to build
`Silkwire Hedy Test Candidate.app` alongside it without replacing it. The script
refuses to replace a running app. Jason closes the old private app before opening
the candidate; both use the same marked private test library, with no migration.
For another distinct candidate use `--remote-test-candidate=Identity`, producing
`Silkwire Hedy Test Identity.app`. Candidate names accept only letters, digits,
and hyphens. The same running-app guard applies.

The result is `output/staging/Silkwire Hedy Test.app`, bundle ID
`app.silkwire.remote-test`. Its marked, initially empty library is
`output/staging/RemoteTest/Library`. It refuses a moved bundle, linked library,
or missing marker rather than falling back to any installed library. It does
not include an installer helper. Local provider sign-ins, live Builder,
computer control, background job startup, automatic onboarding, and automatic
connection startup are disabled in this build. The app is launched by its exact
path, never installed over another app. No real conversations or grants are seeded.

## Protocol reference

The reference was read from the installed OpenClaw **2026.11.1** package at
`/opt/homebrew/lib/node_modules/openclaw`, matching the reported remote version.
No `.openclaw` configuration, state or credentials were read.

- `dist/device-auth-BT2rF0Jc.mjs`, `packages/gateway-client/src/device-auth.ts`:
  v3 payload order is `v3|deviceId|clientId|clientMode|role|commaJoinedScopes|signedAtMs|token|nonce|normalizedPlatform|normalizedDeviceFamily`.
- `dist/device-identity-CG0yA2L2.mjs` and
  `dist/ed25519-signature-DxLj6ug0.mjs`: device ID is the lowercase SHA-256
  of the raw 32-byte Ed25519 public key. Public key and signature use unpadded
  base64url; the signature covers UTF-8 payload bytes.
- The received challenge's integer `ts`, never a guessed local timestamp, is
  `signedAt`. The nonce is both signed and sent. Invalid or repeated challenges
  are rejected.
- Remote clients use registered `gateway-client` / `ui`, display name
  `Silkwire Remote Test`, platform `darwin`, family `Mac`. The UI mode avoids
  the reserved `gateway-client` / `backend` local-helper pairing bypass in
  `shouldSkipLocalBackendSelfPairing` (`node-connect-reconcile-BYzCiq6C.mjs`).
  Local Eve continues using its existing backend client settings.
- `sessions-subscriptions-DR4AGvLD.mjs`: subscribe uses `{key, agentId}` and
  confirms `{subscribed: true, key}`. It does not opt into approvals.
- `message-handler-D_4tBaZX.mjs`: pairing is `NOT_PAIRED` with
  `error.details.code == PAIRING_REQUIRED`; only a validated UUID
  `error.details.requestId` is surfaced. Other raw error details/prose are hidden.
- Official references: [authentication](https://docs.openclaw.ai/gateway/protocol/auth),
  [handshake](https://docs.openclaw.ai/gateway/protocol/handshake),
  [scopes](https://docs.openclaw.ai/gateway/operator-scopes),
  [session methods](https://docs.openclaw.ai/gateway/protocol/rpc-session-control),
  [device approval](https://docs.openclaw.ai/cli/devices).

The request is always role `operator`, scopes **only** `operator.sessions.write`.
`hello-ok.auth.scopes` must be exactly that set; both missing and additional scopes
fail closed. There is no broader-scope fallback. A fresh connection's Ed25519
identity is saved in a connection-specific, non-synchronizing Keychain item,
bound to its immutable endpoint/SSH settings. The Gateway token stays in memory
until pairing succeeds; the issued device token then replaces it. Keychain
reads/writes and tunnel startup are gated by explicit in-app consent for the
current process. Reconnect uses the same signed identity and issued token.
No OpenClaw credential/configuration file or SSH agent is used.
The secure input keeps its dots during pairing failures and clears after an issued
device credential is saved or the screen closes. A blank retry can reuse the
approved token still held in memory; locking sign-in or quitting clears it.
Pasted leading/trailing whitespace is removed. A token mismatch asks for the
current Gateway token without automatically retrying or broadening permissions.

The remote session key remains:
`agent:main:subagent:silkwire-staging-remote-<connection>-<conversation>-e<epoch>`.
The connector requests ordinary `sessions.create` for that exact key, subscribes,
and reads `chat.history`. Sending uses `chat.send`; Stop uses `chat.abort` with
the owned run ID. Full replies are fetched through `chat.message.get` using a
message ID previously returned by history. No `agent`, `sessions.patch`,
`tools.effective`, `system-presence` or main-session fallback is used remotely.
The Gateway's ownership checks for this exact subagent-shaped key are still a
live-test question. A refusal at any stage stops that flow with its exact method
and a sanitized code. No Gateway policy, version or service change is attempted.
The conversation prompt asks for text-only testing; it is not a tool sandbox.

## Personal sign-in through managed Tailscale Serve

The authorized SSH live test reached the Gateway, accepted the signed device and
exact `operator.sessions.write` grant, and saved the issued device credential.
It then stopped at `sessions.create: FORBIDDEN`. Remote inspection identified the
missing verified personal profile; a Shared owner profile named Jason does not
provide one. Session-key ownership and a completed live reply remain unproven.

The optional personal endpoint on the same Connections record retains the seat,
device identity and conversation namespace. Saving it requires the user to verify
that it is the same Gateway's managed Serve address. Save closes private test
connections, clears the old runtime and saves only the address. It performs no
network or Keychain operation. Live connection and Keychain access require the
personal-mode consent checkbox. No mini configuration changes are performed by
the app.

Only HTTPS/WSS `host.tailnet.ts.net` origins on port 443 are accepted. Paths,
credentials, queries, fragments, encoded characters and alternate ports are
rejected. The client uses direct WSS with system TLS validation, no redirects,
cookies or ambient HTTP credentials, and no SSH fallback. It sends an empty auth
object: no shared token, password, device token or bootstrap token. The existing
device signs the v3 challenge with the absent-token field represented as an empty
string, matching the 2026.11.1 payload builder for `token: null`.

The hello must report authentication method `tailscale`, exactly the narrow grant,
and the `profile-binding-v1` capability. `users.self` must return a personal profile
before any session operation. The first verified profile and exact WSS origin are
bound to the existing connection's Keychain identity; the old device token is
removed from that item. Subsequent requests carry frame-level `expectedProfileId`.
Reconnect verifies the same person before reading history. A changed person,
origin, downgraded authentication method, missing capability or broader grant
stops setup. Returned device tokens are ignored in this mode. The green personal
identity checkmark is distinct from the seat's Connected status.
Authenticated events must carry the same `recipientProfileId` before sequence
handling or rendering. Missing or different recipients stop the socket. Profile
mismatch responses preserve the original pending run even when this attempt is
classified `not_started`; they never imply rollback of an earlier effect. An
explicit reconnect as the original person can recover history without replay.

Version-matched references additionally include `auth-_GVzkYPd.mjs`,
`node-connect-reconcile-BYzCiq6C.mjs`, `message-handler-D_4tBaZX.mjs`,
`server-capabilities-y64LHoys.mjs`, `users-BMnHdI5I.mjs` and installed
`docs/gateway/protocol/transport.md`. Shared `auth.token` / password suppress the
Tailscale identity path; signing or visiting the dashboard does not upgrade a
different socket. The installed `tailscale-C5CmZpNB.mjs` checks
`/Applications/Tailscale.app/Contents/MacOS/Tailscale` even if absent from PATH.

Before a live personal test, Jason must approve the exact mini configuration
change and restart: merge `gateway.tailscale.mode = "serve"` and
`gateway.auth.allowTailscale = true`, preserving loopback binding, token mode,
the token value and all other settings. No Funnel or broad scope is requested.
The reported MagicDNS, HTTPS certificate eligibility and intended hostname are
ready; permission for the OpenClaw account to manage Serve remains unknown.
If permission changes are needed, stop for review. Preserve prior field values
for rollback and remove only a route demonstrably owned by this change; never
reset unrelated Serve configuration.

After the approved change is verified on the mini, save its exact HTTPS address
in the existing Hedy card, approve personal-mode access and connect. If pairing
is required, approve only the displayed exact request and narrow scope. Then
perform the one-message/completed-reply/reconnect-history checks below. The app
still stops on a session permission refusal. Until these observations exist,
personal sign-in and chat are only synthetically verified.

## SSH ownership

Only private IPv4 home-network ranges and Tailscale CGNAT addresses are accepted.
The default local port is 18790; 18789 is rejected because Eve uses it.
SSH receives argument arrays, no shell command, with `-F /dev/null`, no agent,
strict host-key checking, no automatic trust updates, a dedicated known-hosts
file, no shared master, no password/askpass, no remote command, and a loopback-only
forward to `127.0.0.1:18789`. A busy local port fails before launch. Health requires
the owned SSH child, its PID owning the exact loopback listener, and TCP reachability; the Gateway handshake
confirms the remote end. Stopping terminates only the owned child and verifies
its exit before restarting. Multiple rooms lease the same connection's tunnel.
SSH stderr is not surfaced because it can contain uncontrolled diagnostics.

## Synthetic verification

```sh
mkdir -p work/test-home/Library
env -u SILKWIRE_GATEWAY_LIVE -u SILKWIRE_GATEWAY_STAGING_LIVE \
  CFFIXED_USER_HOME="$PWD/work/test-home" SILKWIRE_TEST_DEADLINE_SECONDS=300 \
  swift Scripts/test.swift RemoteOpenClawTests RemoteOpenClawTransportTests \
  NativeEveTransportTests NativeEveSocketTests EveStreamRoomTests EveStreamResetTests \
  ConnectionLifecycleTests StorageTests RoomTests
node Scripts/check-remote-signature.mjs
```

All remote fixtures use in-memory Gateway/tunnel/credential adapters. Tunnel
lifecycle tests own harmless local `sleep` children and a synthetic loopback TCP listener, never SSH servers. The
Keychain-denial test returns before calling Security. The signing fixture is
synthetic and is independently checked against the installed OpenClaw crypto
verifier, rather than requiring signature byte equality between crypto providers.
The local socket Eve regression uses a synthetic loopback Gateway, not Eve.
Test results and compiler output must accompany the review; this document alone
is not a claim that any command passed.

## Original SSH live-test procedure

The original test stopped after pairing, at session creation as described above.
Steps 1–4 below document that route; the personal-mode test uses the managed Serve
setup above, then the same steps 5–7 for message and history acceptance.

1. Confirm the SSH private-key and verified known-hosts paths. None was found
   for Hedy in the local `.ssh` filename inventory; the Eve-labelled key is not
   reused. If necessary, create a new dedicated key under this checkout's
   `work/live/ssh/`, with Jason's approval. Jason or the remote Codex can add its
   **public** key on the mini and supply/verify the mini's public SSH host key.
   Never relay a private key, password, Gateway token, or device token in chat.
2. Jason approves use of the Gateway token, Keychain access, and the first live
   Hedy connection. He enters the Gateway token privately in the app, after
   enabling the consent checkbox. Do not paste it into chat or shell history.
3. In Connections, save Hedy with `openclaw`, `192.0.2.89` (or
   `192.0.2.213`), local port `18790`, and the approved SSH asset paths.
   This creates a separate Hedy Project and conversation without connecting.
4. Connect. If `PAIRING_REQUIRED` appears, Jason compares the displayed exact
   request ID and requested `operator.sessions.write` scope with
   `openclaw devices list` on the mini. He approves only that request with
   `openclaw devices approve <exact-request-id>`, then reconnects in the app.
   Never approve `--latest` blindly. No service restart is needed or permitted.
   If the existing Gateway policy auto-approves a direct-loopback device, record
   that fact honestly; do not claim a manual approval occurred or change policy.
5. Check the granted narrow scope, then send one synthetic prompt in Hedy's own
   conversation, e.g. "Connection test: reply with HEDY_CONNECTION_OK. No tools."
   Capture completion from exact run history, not just a streamed final event.
6. Disconnect/reconnect the same Hedy seat. Confirm the same saved reply reads
   "Recovered the original reply." and no new send or transcript row occurs.
   Keep the exact session and run identities for the receipt, without credentials.
7. Stop immediately if session ownership or any required permission is refused.
   Report the exact method and sanitized code. Do not broaden scopes, change the
   session key to `agent:main:main`, or treat an unrelated diagnostic as chat proof.

Signed SSH pairing and the issued-token save were observed. A fresh-process
Keychain readback, personal sign-in, Hedy session ownership, a completed reply,
and reconnect/history recovery remain unproven live.
