import Darwin
import Foundation

private typealias Ownership = PhysicalWorkOwnership
private let files = FileManager.default

private struct Receipt: @unchecked Sendable { let value: [String: Any] }

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); defer { lock.unlock() }; value = true }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

private final class RegistryLock: @unchecked Sendable {
    private let released = DispatchSemaphore(value: 0)
    init(_ registry: URL, seconds: Double) throws {
        let fd = open(registry.appendingPathComponent("ownership.lock").path, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { throw nativeFailure("Fixture could not open its lock.") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw nativeFailure("Fixture could not acquire its lock.")
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [self] in
            flock(fd, LOCK_UN)
            close(fd)
            released.signal()
        }
    }
    func waitUntilReleased() throws {
        guard released.wait(timeout: .now() + 20) == .success else { throw nativeFailure("Fixture lock was not released.") }
    }
}

@main struct OutsideUpdateHoldsReviewTests {
    @MainActor private static var failed = 0

    @MainActor private static func check(_ condition: Bool, _ message: String) {
        print((condition ? "PASS " : "FAIL ") + message)
        if !condition { failed += 1 }
    }

    private static func directory(_ url: URL) throws -> URL {
        try files.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }

    private static func run(_ executable: String, _ args: [String], at path: URL) throws -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.currentDirectoryURL = path
        process.environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_GLOBAL": "/dev/null",
                               "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0"]
        process.standardOutput = output
        try process.run()
        let result = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw nativeFailure("Fixture process failed: " + executable) }
        return String(decoding: result, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func app(_ url: URL, revision: String) throws -> StagingInstaller.Identity {
        let contents = url.appendingPathComponent("Contents")
        let macOS = try directory(contents.appendingPathComponent("MacOS"))
        try files.copyItem(atPath: "/usr/bin/true", toPath: macOS.appendingPathComponent("Silkwire").path)
        let plist = ["CFBundleExecutable": "Silkwire", "CFBundleIdentifier": "app.silkwire.staging",
                     "CFBundlePackageType": "APPL", "SilkwireEnvironment": "staging", "SilkwireGitRevision": revision]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        _ = try run("/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", url.path], at: url)
        return try StagingInstaller.identify(url)
    }

    private static func footprint(_ roots: [URL]) throws -> [String: String] {
        var inventory: [String: String] = [:]
        for root in roots {
            let names = try files.subpathsOfDirectory(atPath: root.path)
            for item in [root] + names.map({ root.appendingPathComponent($0) }) {
                let attributes = try files.attributesOfItem(atPath: item.path)
                let type = attributes[.type] as? FileAttributeType
                let bytes = type == .typeRegular ? StagingInstaller.sha(try Data(contentsOf: item)) : "-"
                inventory[item.path] = "\(type?.rawValue ?? "?") \(attributes[.posixPermissions] ?? "?") "
                    + "\(attributes[.systemFileNumber] ?? "?") \(attributes[.modificationDate] ?? "?") \(bytes)"
            }
        }
        return inventory
    }

    private static func editJSON(_ url: URL, _ change: (inout [String: Any]) -> Void) throws {
        guard var value = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
            throw nativeFailure("Fixture JSON is not a dictionary.")
        }
        change(&value)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: JSONSerialization.data(withJSONObject: value))
    }

    @MainActor private static func failure(_ body: () async throws -> Void) async -> String {
        do { try await body(); return "<unexpected success>" }
        catch { return StagingInstallLane.describe(error) }
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let root = try directory(files.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("silkwire-outside-update-review-" + UUID().uuidString))
        defer { try? files.removeItem(at: root) }
        let registry = try directory(root.appendingPathComponent("registry"))
        let disk = try Ownership(directory: registry, capacity: HostOwnershipStorage.capacity)
        let applications = try directory(root.appendingPathComponent("Applications"))
        let library = try directory(root.appendingPathComponent("Library"))
        try Data("synthetic conversation\n".utf8).write(to: library.appendingPathComponent("conversation.txt"))
        let installer = StagingInstaller(applications: applications, library: library, processPaths: { [] })
        let coordinator = HostExecutionCoordinator(directory: registry)
        let lane = StagingInstallLane(coordinator: coordinator)
        let old = try app(installer.target, revision: String(repeating: "a", count: 40))
        let candidate = root.appendingPathComponent("candidate.app")
        let next = try app(candidate, revision: String(repeating: "b", count: 40))

        // Fresh coordinator and real copy under the exclusive lane, using a pre-existing lock inode.
        let clock = ContinuousClock()
        let brief = try RegistryLock(registry, seconds: 0.65)
        let briefStart = clock.now
        let first = try await lane.run(.install, requester: UUID(), resource: applications) {
            Receipt(value: try installer.install(candidate: candidate, reviewed: next))
        }
        try brief.waitUntilReleased()
        check(clock.now - briefStart >= .milliseconds(500) && first.value["action"] as? String == "install"
              && installer.installed()?.manifestSHA256 == next.manifestSHA256, "short flock is waited out and the reviewed app really replaces the old app")

        let destinationBefore = try footprint([applications, library])
        let registryBefore = try footprint([registry])
        let timeoutCandidate = root.appendingPathComponent("timeout.app")
        let timeoutIdentity = try app(timeoutCandidate, revision: String(repeating: "c", count: 40))
        let timedLane = StagingInstallLane(coordinator: HostExecutionCoordinator(directory: registry))
        let extended = try RegistryLock(registry, seconds: 7)
        let timeoutStart = clock.now
        let timeoutError = await failure {
            _ = try await timedLane.run(.install, requester: UUID(), resource: applications) {
                Receipt(value: try installer.install(candidate: timeoutCandidate, reviewed: timeoutIdentity))
            }
        }
        let timeoutElapsed = clock.now - timeoutStart
        try extended.waitUntilReleased()
        print("Initial registry timeout at \(timeoutElapsed): \(timeoutError)")
        check(timeoutElapsed >= .seconds(4) && timeoutElapsed < .seconds(7)
              && timeoutError.contains("work registry") && timeoutError.contains("did not let go in time"),
              "a registry held past the retry window refuses with a specific plain-English reason")
        check(try footprint([applications, library]) == destinationBefore && footprint([registry]) == registryBefore,
              "initial lock timeout leaves complete synthetic app, library, backups, receipts and registry unchanged")

        // The graphical helper checks blockers before invoking the lane. Exercising
        // that sequence tests whether its retry budget is shared across both steps.
        let guiRoot = try directory(root.appendingPathComponent("graphical-preflight"))
        let guiRegistry = try directory(guiRoot.appendingPathComponent("registry"))
        _ = try Ownership(directory: guiRegistry, capacity: HostOwnershipStorage.capacity)
        let guiApplications = try directory(guiRoot.appendingPathComponent("Applications"))
        let guiLibrary = try directory(guiRoot.appendingPathComponent("Library"))
        try Data("graphical fixture".utf8).write(to: guiLibrary.appendingPathComponent("workspace.txt"))
        let guiInstaller = StagingInstaller(applications: guiApplications, library: guiLibrary, processPaths: { [] })
        let guiOld = try app(guiInstaller.target, revision: String(repeating: "d", count: 40))
        let guiBefore = try footprint([guiApplications, guiLibrary])
        let guiHost = HostExecutionCoordinator(directory: guiRegistry)
        let guiLane = StagingInstallLane(coordinator: guiHost)
        let guiLock = try RegistryLock(guiRegistry, seconds: 7)
        let guiStarted = clock.now
        let guiError = await failure {
            let found = try await UpdateBlockerCheck.inspect(guiHost.storage)
            guard found.isEmpty else { throw nativeFailure("Fixture unexpectedly has blockers.") }
            _ = try await guiLane.run(.install, requester: UUID(), resource: guiApplications) {
                Receipt(value: try guiInstaller.install(candidate: timeoutCandidate, reviewed: timeoutIdentity))
            }
        }
        let guiElapsed = clock.now - guiStarted
        try guiLock.waitUntilReleased()
        print("Graphical preflight and install at \(guiElapsed): \(guiError) Installed revision: \(guiInstaller.installed()?.revision ?? "invalid")")
        let guiAfter = try footprint([guiApplications, guiLibrary])
        check(guiElapsed < .seconds(7) && guiError.contains("did not let go in time")
              && guiInstaller.installed()?.manifestSHA256 == guiOld.manifestSHA256 && guiAfter == guiBefore,
              "graphical preflight refuses a lock longer than the retry window without touching the installation")

        // Stand in for a power loss after the old target was moved and the new copy began.
        // Keep the actual marker format and put a genuinely incomplete app at the target.
        let crashedID = UUID()
        let crashedCandidate = try disk.reserveExclusive(resource: applications, owner: .init(conversationID: UUID(), kind: .exclusiveOperation), operationID: crashedID)
        guard case .admitted(let crashed) = crashedCandidate else { throw nativeFailure("Could not set up interrupted install.") }
        try disk.beginExecution(crashed)
        let retained = try directory(installer.backups.appendingPathComponent("crash-old"))
            .appendingPathComponent("Silkwire Staging.app")
        try files.moveItem(at: installer.target, to: retained)
        let debris = try directory(installer.target.appendingPathComponent("Contents/MacOS")).appendingPathComponent("Silkwire")
        try Data("partial binary".utf8).write(to: debris)
        let marker = StagingInstaller.InterruptedOperation(action: "install", hadPrevious: true, retainedPrevious: retained.path)
        let markerBytes = try JSONEncoder().encode(marker)
        try markerBytes.write(to: installer.interruptedMarker)
        try editJSON(registry.appendingPathComponent("work-notes.json")) { value in
            var notes = value["notes"] as! [String: [String: Any]]
            notes[crashedID.uuidString]?["ownerBoot"] = "synthetic-previous-boot"
            value["notes"] = notes
        }
        let restarted = HostExecutionCoordinator(directory: registry)
        let postRestartLane = StagingInstallLane(coordinator: restarted)
        let blockers = try await UpdateBlockerCheck.inspect(restarted.storage)
        let afterSweep = try disk.snapshot().first { $0.operationID == crashedID }
        let remainingMarker = try Data(contentsOf: installer.interruptedMarker)
        check(blockers.isEmpty && afterSweep?.phase == .abandoned
              && remainingMarker == markerBytes && installer.installed() == nil,
              "the reboot sweep abandons the process hold but leaves the interrupted file state and marker for repair")
        var repairedBeforeNextBackup = false
        let repairing = StagingInstaller(applications: applications, library: library, processPaths: { [] }, progress: { progress in
            if progress.hasPrefix("Checking the installed Staging app") {
                repairedBeforeNextBackup = installer.installed()?.manifestSHA256 == next.manifestSHA256
                    && !installer.hasInterruptedOperation
            }
        })
        let replacement = try await postRestartLane.run(.install, requester: UUID(), resource: applications) {
            Receipt(value: try repairing.install(candidate: timeoutCandidate, reviewed: timeoutIdentity))
        }
        check(repairedBeforeNextBackup && (replacement.value["repairedInterrupted"] as? String ?? "").contains("put back")
              && installer.installed()?.manifestSHA256 == timeoutIdentity.manifestSHA256 && !installer.hasInterruptedOperation,
              "real installer puts the prior signed app back before inspecting it for the new backup and finishes the replacement")
        let retainedDebris = try files.subpathsOfDirectory(atPath: installer.backups.path).contains { path in
            path.contains("incomplete") && path.hasSuffix("Contents/MacOS/Silkwire")
                && (try? Data(contentsOf: installer.backups.appendingPathComponent(path))) == Data("partial binary".utf8)
        }
        let installedBackups = installer.listBackups()
        let libraryBytes = try Data(contentsOf: library.appendingPathComponent("conversation.txt"))
        check(retainedDebris && installedBackups.contains { $0.identity?.manifestSHA256 == next.manifestSHA256 }
              && installedBackups.contains { $0.identity?.manifestSHA256 == old.manifestSHA256 }
              && libraryBytes == Data("synthetic conversation\n".utf8),
              "recovery retains the incomplete copy and signed backups, and preserves the synthetic library")

        // Use WORK_PROJECT begin with a committed synthetic source at a known review head.
        let grantRoot = try directory(root.appendingPathComponent("Projects"))
        let source = try directory(grantRoot.appendingPathComponent("Example"))
        let readme = source.appendingPathComponent("README.md")
        func git(_ args: [String]) throws -> String {
            try run("/usr/bin/git", ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.com"] + args, at: source)
        }
        _ = try git(["init", "-q"])
        try Data("base\n".utf8).write(to: readme)
        _ = try git(["add", "README.md"])
        _ = try git(["commit", "-qm", "base"])
        try Data("delivery\n".utf8).write(to: readme)
        _ = try git(["commit", "-qam", "delivery"])
        let head = try git(["rev-parse", "HEAD"])
        let room = UUID()
        let grant = NativeProjectFolderGrant(id: "projects", name: "Projects", root: grantRoot)
        let workspaces = NativeTrustedWorkspaces(storage: library.appendingPathComponent("Team Workspaces/staging/" + room.uuidString),
            sandbox: WorkspaceEnvironment(staging: true, library: library), ownership: restarted, conversationID: room,
            verifyPhysicalExit: { _ in .verified(evidence: "fixture: all host Git operations joined, no agent or workspace commands ran") },
            receipt: { _, _ in })
        try workspaces.configure(grants: [grant], trustedIDs: [grant.id])
        func beginReview(_ agent: String, reason: String) async {
            do {
                let result = try await workspaces.perform(["action": "begin", "folderId": grant.id, "path": "Example",
                    "paths": [agent + "-fixture"]],
                    agent: agent, task: "Review the fixture delivery")
                let path = result["worktreePath"] as? String ?? ""
                let actual = path.isEmpty ? nil : try? run("/usr/bin/git", ["rev-parse", "HEAD"], at: URL(fileURLWithPath: path))
                check(result["status"] as? String == "active" && actual == head, "private review begins at exact head immediately " + reason)
                _ = try await workspaces.perform(["action": "finish", "summary": "Synthetic review finished"], agent: agent, task: "Finish")
            } catch { check(false, "private review immediately " + reason + ": " + error.localizedDescription) }
        }

        // Genuine installer rejection after lane admission (reviewed signature no longer matches).
        try Data("tampered".utf8).write(to: candidate.appendingPathComponent("Contents/extra"))
        let ordinaryFailure = await failure {
            _ = try await postRestartLane.run(.install, requester: UUID(), resource: applications) {
                Receipt(value: try installer.install(candidate: candidate, reviewed: next))
            }
        }
        check(ordinaryFailure.contains("candidate changed"), "a failed install reaches the real candidate check inside the slot")
        await beginReview("codex", reason: "after ordinary install failure")

        let holderPath = try directory(root.appendingPathComponent("running-work"))
        let holder = try await restarted.admit(operationID: UUID(), conversationID: UUID(), kind: .backgroundJob,
            authorize: { .init(executionRoot: holderPath, conflictRoot: holderPath) }, mayOperate: { true }, wait: false)
        let cancelledID = UUID()
        let cancelled = Task { @MainActor in
            try await postRestartLane.run(.install, operationID: cancelledID, requester: UUID(), resource: applications) { () throws -> Int in
                throw nativeFailure("Fixture cancellation unexpectedly dispatched install.")
            }
        }
        let queuedDeadline = clock.now.advanced(by: .seconds(5))
        var didQueue = false
        while clock.now < queuedDeadline {
            didQueue = try await restarted.admissionState().exclusiveWaiters.contains { $0.operationID == cancelledID }
            if didQueue { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        cancelled.cancel()
        let cancelError = await failure { _ = try await cancelled.value }
        check(didQueue && cancelError.contains("cancelled"), "cancellation withdraws an update that actually queued")
        await beginReview("claude", reason: "after cancellation, while the original job still holds its own slot")
        try await restarted.finish(holder, exit: .verified(evidence: "fixture: no executor was dispatched"))

        // The Stop callback must stay attached to its operation even when the
        // same teammate starts another workspace during the first one's teardown.
        let stopRoom = UUID(), oldExitMayFinish = Flag()
        var heldWorkspaceID: UUID?
        let stopWorkspaces = NativeTrustedWorkspaces(
            storage: library.appendingPathComponent("Team Workspaces/staging/" + stopRoom.uuidString),
            sandbox: WorkspaceEnvironment(staging: true, library: library), ownership: restarted, conversationID: stopRoom,
            verifyPhysicalExit: { subject in
                if subject.builderRunID == heldWorkspaceID {
                    let deadline = clock.now.advanced(by: .seconds(10))
                    while !oldExitMayFinish.isSet && clock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
                }
                return .verified(evidence: "fixture: private workspace's host Git operations joined")
            }, receipt: { _, _ in })
        try stopWorkspaces.configure(grants: [grant], trustedIDs: [grant.id])
        func startStopFixture(_ area: String) async throws -> [String: Any] {
            try await stopWorkspaces.perform(["action": "begin", "folderId": grant.id, "path": "Example", "paths": [area]],
                agent: "codex", task: "Review " + area)
        }
        do {
            let prior = try await startStopFixture("old-review")
            guard let id = (prior["id"] as? String).flatMap(UUID.init(uuidString:)),
                  let priorRecord = try await restarted.admissionState().held.first(where: { $0.workspace.path.hasSuffix(id.uuidString) })
            else { throw nativeFailure("Could not find the previous review's ownership.") }
            heldWorkspaceID = id
            stopWorkspaces.stop("codex")
            let newer = try await startStopFixture("new-review")
            check(newer["status"] as? String == "active" && stopWorkspaces.active("codex"),
                  "the same teammate can begin a different private workspace while the earlier Stop is joining")
            _ = await restarted.stopAndConfirm(priorRecord.operationID, patience: .milliseconds(200))
            check(stopWorkspaces.active("codex"), "Stop for an earlier operation never stops this teammate's replacement workspace")
            oldExitMayFinish.set()
            if stopWorkspaces.active("codex") {
                _ = try await stopWorkspaces.perform(["action": "finish", "summary": "Synthetic review finished"], agent: "codex", task: "Finish")
            }
            let joinDeadline = clock.now.advanced(by: .seconds(5))
            while clock.now < joinDeadline {
                if (try await restarted.admissionState()).held.isEmpty { break }
                try await Task.sleep(for: .milliseconds(25))
            }
        } catch {
            oldExitMayFinish.set()
            check(false, "could not exercise a stale Stop callback: " + error.localizedDescription)
        }

        // A legacy manifest has no boot identity. Its saved audit token can be
        // indistinguishable from the current host's after a restart.
        let legacyURL = try directory(root.appendingPathComponent("legacy-registry"))
        let legacy = try Ownership(directory: legacyURL, capacity: HostOwnershipStorage.capacity)
        let legacyID = UUID()
        let legacyLease = try legacy.reserve(workspace: holderPath,
            owner: .init(conversationID: UUID(), kind: .backgroundJob), operationID: legacyID)
        try legacy.beginExecution(legacyLease)
        try legacy.markUncertain(legacyLease, evidence: "fixture: older host's workers did not confirm exit")
        let legacyRecord = try legacy.snapshot()[0]
        let oldLineage = try StagingInstallWorkload.lineage()
        let bystander = Process()
        bystander.executableURL = URL(fileURLWithPath: "/bin/sleep")
        bystander.arguments = ["30"]
        try bystander.run()
        defer { if bystander.isRunning { bystander.terminate() } }
        let unrelatedWorker = try HostProcessToken.read(bystander.processIdentifier)
        let ownerCollision = try HostProcessToken.read(getpid())
        guard case .live(let rootProcess) = try StagingInstallWorkload.identity(bystander.processIdentifier) else {
            throw nativeFailure("Fixture's unrelated worker did not launch.")
        }
        let manifest = HostPrivateCleanupManifest(identity: .init(legacyRecord), workspaceID: UUID(), jobID: nil,
            tag: UUID(), owner: ownerCollision, lineage: oldLineage,
            roots: [rootProcess], tracked: [unrelatedWorker], sealed: true, bootSession: nil)
        try HostPrivateCleanupStore(directory: legacyURL).save(manifest)
        let inspected = Flag(), signalRequested = Flag()
        let legacyExit = await HostPrivateExecutionCleanup(inspect: { _ in
            inspected.set()
            return [unrelatedWorker]
        }, signal: { _, _ in
            signalRequested.set()
            throw nativeFailure("Fixture intercepted a signal to the unrelated worker.")
        }).recover(legacyRecord, directory: legacyURL)
        print("Legacy Release verdict: \(String(describing: legacyExit))")
        check(legacyExit?.permitsRelease == false && !inspected.isSet && !signalRequested.isSet && bystander.isRunning,
              "a legacy manifest with a colliding host audit token is refused without inspection or signalling")

        // The normal same-boot recovery can verify a returned installer whose release
        // was previously unconfirmed. The helper's blocker gate runs before lane.run.
        let recoveryURL = try directory(root.appendingPathComponent("same-boot-recovery"))
        let recoverableDisk = try Ownership(directory: recoveryURL, capacity: HostOwnershipStorage.capacity)
        let recoverableID = UUID()
        guard case .admitted(let recoverable) = try recoverableDisk.reserveExclusive(resource: applications,
            owner: .init(conversationID: UUID(), kind: .exclusiveOperation), operationID: recoverableID) else {
            throw nativeFailure("Could not create recoverable install record.")
        }
        try recoverableDisk.beginExecution(recoverable)
        try recoverableDisk.markUncertain(recoverable, evidence: "fixture: prior scan could not prove workload exit")
        var lineage = try StagingInstallWorkload.lineage()
        lineage.returnedWatermark = lineage.startWatermark
        let journal = StagingInstallLane.Journal(operationID: recoverableID, action: .install,
            host: ownerCollision, createdAt: Date(), lineage: lineage)
        try StagingInstallLane.save(journal, in: recoveryURL)
        let freshCoordinator = HostExecutionCoordinator(directory: recoveryURL)
        let recoveryLane = StagingInstallLane(coordinator: freshCoordinator, workload: .init(inspect: { _ in
            .ended(evidence: "fixture: a later inspection confirms every process exited")
        }))
        let preflight = try await UpdateBlockerCheck.inspect(freshCoordinator.storage)
        let panel = UpdateBlockerPanel(blockers: preflight, canStop: false)
        let ordinaryRecovery = await recoveryLane.recoverInterrupted()
        let canRecover = ordinaryRecovery.contains { if case .released(let id, _) = $0 { return id == recoverableID }; return false }
        print("Preflight actions: \(panel.actions). Same-boot lane recovery succeeded: \(canRecover).")
        check(!canRecover || preflight.isEmpty || !panel.actions.isEmpty,
              "helper preflight allows a same-boot install hold that the normal lane recovery can clear")

        // Reproduce a late contention failure after physical exit is already proved.
        // Keep the lock longer than the finish transaction's retry period, then retry begin once.
        let lateHold = DispatchSemaphore(value: 0)
        let lateID = UUID()
        let busyLane = StagingInstallLane(coordinator: restarted, workload: .init(inspect: { _ in
            do {
                let lock = try RegistryLock(registry, seconds: 7)
                DispatchQueue.global().async {
                    try? lock.waitUntilReleased()
                    lateHold.signal()
                }
                return .ended(evidence: "fixture: installer joined and launched no children")
            } catch { return .unprovable(error.localizedDescription) }
        }))
        let lateError = await failure {
            _ = try await busyLane.run(.install, operationID: lateID, requester: UUID(), resource: applications) { () throws -> Int in
                throw nativeFailure("Fixture: installer failed and returned.")
            }
        }
        let lockFinished = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: lateHold.wait(timeout: .now() + 15) == .success)
            }
        }
        guard lockFinished else { throw nativeFailure("Late lock fixture failed.") }
        let lateRecord = try disk.snapshot().first { $0.operationID == lateID }
        print("Late registry error: \(lateError) Saved phase after lock release: \(lateRecord?.phase.rawValue ?? "none")")
        check(lateRecord?.holdsResources == false, "verified exit is durably released after lock contention instead of leaving an executing record")
        await beginReview("eve", reason: "after the failed installer and late registry lock have both ended")

        // An unsafe file at the optional audit path must never affect other files.
        let linkedURL = try directory(root.appendingPathComponent("linked-log-registry"))
        let linkedDisk = try Ownership(directory: linkedURL, capacity: HostOwnershipStorage.capacity)
        let linkedLease = try linkedDisk.reserve(workspace: holderPath,
            owner: .init(conversationID: UUID(), kind: .backgroundJob), operationID: UUID())
        let sibling = library.appendingPathComponent("unrelated-fixture.dat")
        let expected = Data(repeating: 0x5A, count: 300_000)
        try expected.write(to: sibling)
        try files.linkItem(at: sibling, to: linkedURL.appendingPathComponent(Ownership.clearedLogFile))
        let fakeRestart = Ownership.BootIdentity(session: "synthetic-second-boot")
        let cleared = try linkedDisk.releaseHoldsFromEarlierBoots(fakeRestart)
        let observed = try Data(contentsOf: sibling)
        print("Unrelated file before/after hold log rotation: \(expected.count)/\(observed.count) bytes")
        check(cleared.map(\.operationID) == [linkedLease.operationID] && observed == expected,
              "rotating a stale-hold audit log never truncates a different file that shares its inode")

        print("OutsideUpdateHoldsReviewTests: \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
