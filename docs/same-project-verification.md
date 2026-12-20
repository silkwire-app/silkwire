# Same-Project room verification

This candidate is based on the prior two-room delivery. No installation, live
library, sign-in or real provider is part of this test.

The private `same-project` scenario uses scripted provider transports to request
real WORK_PROJECT begin/write/checkpoint/run operations. One synthetic Project
has one bookmarked synthetic Git source and five rooms. The real background job
bootstrap, command bridge, durable runner, physical ownership coordinator,
NativeBuilder, sandboxed shell commands and exit verification are used. Separate
branches/worktrees perform non-overlapping a.txt, b.txt, c.txt and queue.txt work.
Commands write an execution marker, wait on a private-worktree gate, append their
result to their assigned file, and exit. The source remains unchanged.

The configured global private capacity is four, with one executing job per room.
A third room should start while A and B run. A further job in B should queue behind
B's executing job even with a global place free. Completion gates, repeated room
switches, Stop in A and repeated host reattachment exercise continuation, labels,
origin routing and result deduplication. Finally two different rooms request the
same overlap.txt assignment with capacity free: refusal is the acceptance criterion.
Failures are recorded, not converted into successful fake-provider behavior.

The extra synthetic workspace is created by the launcher in OS user temporary
storage, with a private leaf, and passed in signed private test metadata. It is
separate from the private app's JSON conversation library. This accommodates the
existing Staging managed-path checks without changing production path permissions.
No normal app or live storage is opened. Real-provider behavior is untested.

Reproduce the launched check from clean committed source:

```
swift Scripts/build.swift --staging
swiftc Scripts/watch-offscreen.swift -o output/watch-offscreen
output/watch-offscreen /absolute/evidence/windows.jsonl /absolute/STOP "$PWD" --kill
python3 Tests/agent-test-same-project.py "$PWD" /absolute/evidence/app
```

Keep the watcher in a separate process; create STOP only after the private app exits.
The Python driver returns 0 for all acceptance checks passing, 1 for a completed
verification containing failures, and 2 for setup/incomplete verification. Its
JSON results and command receipt distinguish those cases. The native counterpart
is `swift Scripts/test.swift --offscreen SameProjectRoomsTests`. The delivery also
records a baseline-core run: the verification source is compiled with @testable
access to the prior delivery's fingerprinted test core. This keeps native baseline
behavior separate from the new private-app scenario wiring.

Scripted provider evidence is not real-provider evidence. No real-provider test
is run or inferred from sandboxed command success. No installation clearance is given.
