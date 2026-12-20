#!/bin/sh
# Bounded production-code recovery proof, without compiling unrelated UI/provider suites.
set -eu
cd "$(dirname "$0")/.."
mkdir -p output/snapshot-tests/ModuleCache
/usr/bin/xcrun swiftc -parse-as-library -swift-version 5 \
  -D SILKWIRE_SNAPSHOT_STANDALONE \
  -module-cache-path output/snapshot-tests/ModuleCache \
  Sources/Silkwire/SourceSnapshot.swift Sources/Silkwire/StagingSourceArchive.swift \
  Sources/Silkwire/StagingInstaller.swift Sources/Silkwire/StagingInstallLane.swift \
  Sources/Silkwire/StagingUpdateProgress.swift Sources/Silkwire/StagingUpdateHolds.swift \
  Sources/Silkwire/StagingInstallWorkload.swift Sources/Silkwire/HostExecutionCoordinator.swift \
  Sources/Silkwire/PhysicalWorkOwnership.swift Sources/Silkwire/HostLocalExecutionEvidence.swift \
  Sources/Silkwire/HostPrivateExecutionCleanup.swift Tests/SourceArchiveRoundTripTests.swift \
  -o output/snapshot-tests/SourceArchiveRoundTripTests
exec output/snapshot-tests/SourceArchiveRoundTripTests
