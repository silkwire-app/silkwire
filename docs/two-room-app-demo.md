# Private offscreen two-room app demonstration

`Tests/agent-test-two-rooms.py REPO EVIDENCE_DIR` launches the committed Staging
candidate at `REPO/output/staging/Silkwire Staging.app` through the existing
`Scripts/agent-test.py --offscreen` packaging/validation path. Build first from
clean committed source with `swift Scripts/build.swift --staging`. Nothing is
installed. The private copy has its own identity, HOME, preferences and synthetic
library under `/private/tmp/Silkwire-AgentTest-*`.

Before launching either native AppKit tests or the app, compile and run the watcher:

```sh
swiftc Scripts/watch-offscreen.swift -o output/offwatch
output/offwatch /absolute/evidence/windows.jsonl /absolute/evidence/STOP "$PWD" --kill
```

Leave the watcher running in another process until all private test apps exit;
then create the STOP file. It scopes monitoring to this checkout's native test
executables and private agent-test copies whose marker identifies a candidate in
this checkout. It never kills an unrelated Silkwire instance. A visible overlapping
window or activation is a violation. Inspect the final summary for nonzero monitored
window/process counts and zero violations.

The native runner accepts `--offscreen`, installing the existing window rules
before the `@MainActor static func main` suite body. It does not alter assertions:

```sh
swift Scripts/test.swift --offscreen TwoRoomComposerTests TwoRoomComposerReviewTests FiveRoomsTests BackgroundRoomIsolationReviewTests BackgroundJobRoomTests BackgroundJobEndToEndTests BackgroundJobHostTests BackgroundWorkCapacityRegressionTests RoomTests RoomOwnerTests RoomWiringAcceptanceTests ReplyScrollTests ReplyScrollBatchTests NativeComposerSyncTests ComposerIsolationTests ComposerFilesTests BackgroundWorkRunnerTests BackgroundJobNativeBridgeTests AgentTestFixtureStorageTests
```

The app extension is private-test infrastructure, not an application behavior fix.
The app never creates its application job bootstrap in private-test mode. After
normal private-session/library validation, the store selects only the hard-coded
`AgentTestRoomDemo` wiring. This opens real `HostBackgroundJobService`, `BackgroundWorkRunner`, and
`HostBackgroundExecution` instances with per-room durable ledgers and a shared
private D2 coordinator inside the synthetic library. Only the slow in-process
executor is synthetic; its actual active tasks and start/end audit are required
by the proof. No caller can inject a real host
into private-test mode. Normal environments cannot open demo hosts; remote-test
mode keeps jobs disabled. Normal application wiring retains its previous path.

The demonstration uses real mounted SwiftUI room/composer views. Typing goes to
the app's own NSEvent queue; paste uses the mounted native text view. The private
endpoint invokes the same store methods as room, attachment, reply Stop, job Stop
and disconnect controls. Job submission enters BackgroundJobDesk directly, and
its real durable host runs only the synthetic executor, which starts no process. This is an in-app integration
demonstration, not an external accessibility or hardware click-through test, nor
another test of the WORK_PROJECT authorization/executor bridge (covered by the
existing job suites).

Fake transports record complete prompt/request/room evidence, stream every 250ms,
hold until released, and fail on demand. A teammate's identity is independent per
room. Distinct phrases are echoed from the actual current prompt. Closed fake
transports remain in the private process's evidence list for connection/dispatch
auditing. No real provider is constructed.

The product's default simultaneous reply limit is five. The driver first queues
a third synthetic work request on its room's one-slot real host while both rooms
have running replies/jobs. It separately lowers the existing test-only room limit
to two to exercise the capacity explanation and retained third-room draft. That
lowered limit is not a claim about the default setting.

The driver records message IDs, request IDs, text, attachment IDs/hashes, drafts,
job IDs/states and transport sends before and after a real quit/relaunch. The real host ledger recovers unfinished jobs as Needs
review, with no executor replay. No separate fake-host persistence is used. An interrupted streaming message may gain a final suffix
between the last snapshot and shutdown; its full earlier text must survive.

Memory receipts contain process RSS and per-room serialized bytes at several
stages, alongside live per-room connections. Serialized bytes are not per-room
heap attribution. These snapshots do not establish an absence of memory leaks.

Fixture preconditions have dedicated coverage in `AgentTestFixtureStorageTests`:
the durable storage API rejects a missing ledger, and accepts the existing `0700`
ledger created by the app fixture. Driver waits distinguish reservation, transport
dispatch and durable Stop acknowledgement. A no-op room selection is skipped,
and the failure fixture reconnects through the ordinary room switch path before
sending again. The app demonstration exercises each corrected driver sequence.
