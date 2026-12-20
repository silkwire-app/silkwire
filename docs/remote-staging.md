# Remote teammates in normal Staging

Normal Staging loads its own `remote-openclaw-connections.json` and shows remote
Connections cards. Private remote test storage and its disabled Builder/Computer
rules remain separate. Working builds and agent simulation mode do not enable
this setup. No connection is seeded or imported from the Hedy test app.

Save a name and managed Tailscale Serve HTTPS address in Connections. Saving only
adds a catalog record. In each desired room, use Add to this room. Membership is
stored in that Conversation's optional `remoteParticipants`; old rooms have none.
Project membership does not implicitly enroll remotes in any room. Team settings
continues to label OpenClaw teammates Managed by OpenClaw, with no model controls.
The merged Team button, keyboard handling and removed Builder hammer are retained.

The first normal Staging sign-in creates its own Ed25519 identity after explicit
in-process consent. Its Keychain service is
`app.silkwire.remote-openclaw.staging.v1`; private test retains
`app.silkwire.remote-openclaw.private-test.v1`. Neither service reads or migrates
the other. A normal Staging device must satisfy the Gateway's pairing policy; any
pairing approval must be obtained for that exact request. No new key, token or
private key is copied. Connection settings contain no secret. Saving, catalog
loading, room membership and connection inspection perform no Keychain access.

Personal sign-in retains the existing exact `operator.sessions.write`, signed
challenge, Tailscale authentication method, profile-binding capability,
`users.self` verification and origin/person binding checks. No shared-token,
main-session or broad-permission fallback is added. Every room uses a different
session key derived from its room and connection UUIDs.

## Context and authority

Remote teammates added to a room receive that room's conversation (Jason decided
they see earlier history too), this round's teammate replies, the current message,
its explicit text/image attachments, their configured display name and brief
conversation-only instructions. History uses the same size limits as local
teammates, so very long rooms arrive condensed. It is sent to, and kept on, the
teammate's own machine. Project name/brief/paths, source revisions,
Alexandria/shared memory, build receipts and background work details are not
supplied. A teammate offline during a room-wide message is skipped, then catches
up from the room conversation on their next turn. The remote Gateway can retain the messages
already delivered to its own private room session. Removing membership cannot
retract data previously delivered. Explicit attachments are deliberate sharing,
not a Project-file or workspace grant. A long-message attachment is delivered as
text when it fits; remote teammates cannot invoke the host saved-message reader.
Everything above is supplied when a turn starts. A remote teammate does not see
replies or messages that arrive after her turn begins until her next turn, when
they come with the room conversation.

The remote host capability list is fixed to conversation only. READ_PROJECT,
WORK_PROJECT, COMPUTER, INSPECT_WEB, memory/Future updates and ask markers cannot
activate host brokers. A reply that opens with one is refused, nothing runs, and the
teammate stays connected; one quoted later in a reply stays ordinary text everywhere,
and the answer is kept. Host Project
verification also refuses remote agents.
Remote output cannot write shared notes or Future through the store. Existing
local teammate context, brokers and Team key handling are retained. These are
Silkwire host boundaries, not changes to Hedy's own OpenClaw runtime/tool policy.

## Review and verification

Synthetic RemoteStagingTests exercise catalog saving, room opt-in/defaults and
removal, two remotes, factory routing, credential namespace separation and consent,
managed Team presentation, session separation, actual dispatch rejection for an
absent remote, prompt/capability isolation, and forged host requests. Positive
controls verify local teammates still receive their original context/capabilities.
The handoff records mutation checks, exact suite results and any limitations.

Build from committed source with `swift Scripts/build.swift --staging` in the new
checkout. The output is a new `output/staging/Silkwire Staging.app`; it is not
installed or launched by this task. Launching a normal Staging build would use
normal Staging storage and requires a separately reviewed next step. Tests use
only newly created synthetic directories and fixtures.
