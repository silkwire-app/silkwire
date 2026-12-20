# Native scoped access and Builder fixture gate

From a clean checkout **under your home directory**, on the native Mac host:

```sh
swift Scripts/test.swift NativeAccessBuilderTests
```

No installation, live provider, app launch, sign-in, or personal library is involved.
The test runner supplies synthetic storage and a private ownership registry. The
home-directory location is required to exercise the unrelated-home-read boundary.
A complete successful suite exits 0; assertions, compilation errors, and crashes
remain nonzero. A restricted command sandbox cannot validate the full suite.

The original `status == "review"` assertion is unchanged. Each witnessed
`FixtureBuilderTransport` sends its protocol reply through an actual
`/usr/bin/sandbox-exec ... /usr/bin/printf` worker and uses that worker's output.
`NativeProcess` starts it suspended, registers the native process observer before
resume, tracks its kernel audit identity/lineage, and joins its output and exit.
The fixture uses `HostLocalExecutionEvidence` and the native private cleanup
scanner, the same mechanisms used for real sandboxed local Builder commands.
Every witness is bound to the actual durable operation/attempt and Builder run.

Production deliberately marks arbitrary providers as lacking complete exit
coverage. The fixture uses the existing `verifyPhysicalExit` injection to compose
the independently witnessed local response workers with the Builder's actual
command-tree cleanup. It first seals and checks the normal product evidence; only
the exact provider-coverage refusal can be covered by this fixture-specific proof.
The original sealed manifest and its disabled reason are never cleared or
rewritten. All other refusals remain refusals. There is no fabricated positive
verdict, injected empty inspector, fake audit token, or product policy change.
Cleanup is the existing **practical private-work policy**, not a claim of kernel
proof for an entire arbitrary provider workload.

The positive case still requires an actual diff, unchanged source, both exact
commands passing, and final `review`. It also checks three joined witnessed
workers, released ownership, and refusal of a mismatched Builder run. The delayed
acknowledgment and summary-only cases use genuine witnesses as well, so their
intentional execution failures cannot poison later scenarios' ownership slots.
Their original failure assertions are retained and worker-execution checks ensure
they cannot pass merely because admission failed.

The negative case executes the same successful edit and commands with real local
response workers **without a physical-exit witness**, and supplies no custom exit
verifier. It requires `executionStatus == "review"`, `editingVerified == true`,
`sourceUnchanged == true`, two passed steps, final `status == "needs-review"`,
the exact provider-witness refusal, and the exact ownership admission still held.
It has a separate private registry so the intentionally held fence cannot block
other scenarios. Both final receipts and the real provider cleanup evidence are
printed for host review.

This gate exercises fixtures only. It does not demonstrate real-provider editing,
and it must not be run with live-provider opt-in flags for this review.
