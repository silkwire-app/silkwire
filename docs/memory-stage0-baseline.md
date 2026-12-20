# Memory Stage 0 baseline

Date: November 3, 2026
Base revision: c5508f3 (public main)
Status: measured on synthetic fixtures through a fake transport. No provider was contacted and no live library was read.

Run it with:

```
swift Scripts/test.swift MemoryDeliveryBaselineTests
```

The suite reports `BASELINE` rows and `MEASURE` rows. A FAIL row is a measurement of today's behavior, not a broken test. The suite exits nonzero only when the harness itself is invalid.

## Result

9 of 21 rows pass. 12 fail.

| Check | Eve | Claude | Codex |
|---|---|---|---|
| Newest saved note arrives | PASS | PASS | PASS |
| Standing decision older than 288 notes arrives | FAIL | FAIL | FAIL |
| Pinned Decisions page arrives | FAIL | FAIL | FAIL |
| Page matching the question arrives | FAIL | FAIL | FAIL |
| Instructions for saving a note arrive | PASS | PASS | PASS |

| Single checks | Result |
|---|---|
| Newest note survives a long room plus a 12,000-character attachment | PASS |
| At least 2,000 characters of memory survive that pressure | PASS (4,200 delivered) |
| Memory is present in a tool continuation | FAIL |
| Terms under four letters can match a note | FAIL |
| Note list keeps the oldest decision after note 301 | FAIL |
| A preserved decision has its own Alexandria page | PASS |

## Measured sizes

| Component | Normal turn | Pressure turn |
|---|---|---|
| Instructions and capabilities | about 11,500 | 11,508 |
| Saved notes | 4,200 | 4,200 |
| History | 65 | 1,641 |
| Agent briefing | 1,666 | 1,666 |
| Request and attachments | 79 | 12,124 |
| Whole prompt | about 18,130 | 31,757 |

The fixture's joined memory was 10,482 characters, with 3,828 of them in team notes.

## Model invocation paths

NativeRoom has five dispatch sites. Only the first carries memory.

| Path | Line | Carries memory |
|---|---|---|
| Human turn | 701 | Yes |
| Project reader continuation | 768 | No |
| Web inspection continuation | 821 | No, by reading |
| Computer control continuation | 849 | No, by reading |
| Trusted workspace continuation | 877 | No, by reading |

Only the reader path was measured. The other three were read from source.

## Findings that differ from the reviews

- A 12,000-character attachment did not push memory down the 2,000, 500, 0 ladder in this fixture. History absorbed the pressure, and 4,200 characters survived. That ladder step can still happen when instructions are larger. Live prompts in this room have shown about 2,000 characters of memory, and the fixture does not include the Computer Control instructions.
- Provider session identity is stored per conversation, so a session is not shared across rooms or Projects by that path. This comes from reading the source. Eve's own OpenClaw memory files are a separate path and remain unchecked.

## Not measured yet

- Live note and page counts. The diagnostic snapshot was refused with "Diagnostic destination is outside the assigned workspace."
- The blind quiz against real providers, which needs Jason's approval for the usage and a synthetic Project.
- What each provider does on compaction.
- Real prompt sizes on a week of turns.
- The test rebuilds the send payload from the same five sources as ConversationStore line 1135 rather than calling that line. A refactor should expose one function that both use.
