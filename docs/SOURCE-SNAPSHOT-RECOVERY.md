# Embedded current-source snapshot

Staging builds retain only the exact committed file set in
`Contents/Resources/Source/source.snapshot.json`. No `.git`, Git objects, parents,
branches, reflogs, or external archive is required. Tests and documentation remain
part of the snapshot. Files come from the pinned commit's blobs, not `git archive`
(which can apply export-ignore/export-subst), a source cache, or a nearby checkout.

The signed manifest records format, original build revision, full source digest,
and SHA-256 of the exact archive bytes. Each file includes its bytes, SHA-256, and
regular/executable mode. Recovery checks every file, the complete file-set digest,
and archive hash before writing. Unsupported modes (including symlinks/submodules),
unsafe paths, case/Unicode aliases, duplicates, file/directory collisions, extra
schema fields, extra/missing files, and existing/linked destinations fail closed.
The format is bounded to 128 MiB and 100,000 regular files; it has no decompressor
or extraction-time hooks. Old bundle manifests are not silently accepted.

Recovery creates a fresh private Git root with no remotes or alternates and a clean
index of the exact files. `.git/silkwire-source-provenance.json` records the signed
original-build manifest separately from the recovered repository revision. The
original build revision is **not** recovered HEAD. Do not label the new root as the
old commit. Identical snapshots produce one deterministic new root identity so
work branched from that common recovered root can share ancestry.

Builder can use this clean recovered checkout after the usual explicit private-edit
grant. New builds record its actual new revision and retain the original file
digest. Original-history reviews, merges, and teammate transfers are not ancestry
compatible merely because files match. They require a shared recovered root or a
separately authorized original-history repository; existing ancestry checks stay
in force. No history is rewritten or fetched during recovery.

## Focused proof (no install, live provider, owner library, or release packaging)

Commit all intended source/test/doc changes first, then run from that clean checkout:

```sh
Scripts/test-source-snapshot.sh
SILKWIRE_SNAPSHOT_SOURCE_PROOF="$PWD" Scripts/test-source-snapshot.sh
# Broader integration gate (compiles the app core, runs only this suite):
swift Scripts/test.swift ReliabilityAcceptanceTests
```

The standalone runner compiles the production snapshot and installer code unchanged,
with only the app error constructor supplied by the test harness. The first command covers synthetic source recovery, executable modes, retained
export-ignore/export-subst files, distinct identities, no remotes/alternates,
compiling recovered Swift, and refusal cases. The opt-in second command snapshots
only the explicit committed checkout, copies the standalone recovery harness into
OS temporary storage, then runs both recovery into a fresh synthetic Staging library
and a **Preview** build of those recovered files inside a child sandbox. The copied
harness has no checkout-local dynamic-library dependency. It explicitly denies reads of the original checkout,
shared Git directory and real home (including user caches), denies network, and
permits writes only within the synthetic fixture root, the OS atomic-write
item-replacement scratch directory, and the null device. Failed read probes of the
original Package.swift and Git HEAD are required before recovery or building. Module/script
caches and HOME are fresh fixture paths. The build must be signed and identify the
new recovered revision with the original full source digest. There is no repository
search or fallback. Log/artifact paths are reported; this is not a release build.

For an already-built signed Staging candidate, optionally set
`SILKWIRE_CANDIDATE_APP` to its exact path when running SourceArchiveRoundTripTests.
This additionally verifies the signed embedded archive round trip, never discovers
or modifies an installed app. Final integrated packaging must rerun this check with
the final candidate; the implementation checkout's proof does not clear a release.

For the final signed Staging candidate, run both explicit inputs together:

```sh
SILKWIRE_CANDIDATE_APP="/exact/candidate.app" SILKWIRE_SNAPSHOT_SOURCE_PROOF="$PWD" Scripts/test-source-snapshot.sh
```

This mode copies the signed candidate into fresh synthetic storage, reads its actual embedded snapshot (does not regenerate it), and verifies candidate signature/revision/digest against the frozen checkout before isolation. The child again verifies the signature and restores directly from that copied app with origin checkout/shared Git/home/cache reads denied, then builds those exact recovered files under the same sandbox. The copied app is never launched or installed.
