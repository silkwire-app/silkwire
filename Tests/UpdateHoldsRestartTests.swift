import Foundation
import Darwin

private typealias Ownership = PhysicalWorkOwnership
private final class Flag: @unchecked Sendable { var value = false }

// update-holds-1: stale holds after a restart, and the update's registry reads.
// Uses only APIs that already exist on 4ec2422, so on that revision these checks fail on
// behaviour, not on compilation. Synthetic registries in a temporary folder only; never the
// app's Host Ownership registry. Every check runs; the suite exits 1 if any failed.
@main struct UpdateHoldsRestartTests {
    @MainActor static var failures: [String] = []
    @MainActor static func check(_ value: Bool, _ label: String) {
        print((value ? "PASS: " : "FAIL: ") + label)
        if !value { failures.append(label) }
    }
    static func directory(_ url: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }
    /// Rewrites a registry JSON file in place (its 0600 mode is kept), or creates it 0600.
    static func editJSON(_ file: URL, _ change: (inout [String: Any]) -> Void) throws {
        var value = (try? JSONSerialization.jsonObject(with: Data(contentsOf: file))) as? [String: Any] ?? [:]
        change(&value)
        let data = try JSONSerialization.data(withJSONObject: value)
        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0); try handle.write(contentsOf: data); try handle.close()
    }
    static func editFirstRecord(_ registry: URL, _ change: (inout [String: Any]) -> Void) throws {
        try editJSON(registry.appendingPathComponent("ownership.json")) { ledger in
            var records = ledger["records"] as! [[String: Any]]
            change(&records[0]); ledger["records"] = records
        }
    }
    /// The boot its owner recorded for this work, as the fixed build saves it (`work-notes.json`).
    /// An older build ignores this file.
    static func recordOwnerBoot(_ registry: URL, _ operation: UUID, _ boot: String) throws {
        try editJSON(registry.appendingPathComponent("work-notes.json")) { notes in
            var entries = notes["notes"] as? [String: Any] ?? [:]
            var entry = entries[operation.uuidString] as? [String: Any] ?? [:]
            entry["ownerBoot"] = boot; entry["seenBoot"] = nil
            entries[operation.uuidString] = entry; notes["notes"] = entries; notes["version"] = 1
        }
    }
    static func setLegacyStamp(_ registry: URL, _ operation: UUID, _ boot: String) throws {
        try editJSON(registry.appendingPathComponent("boot-stamps.json")) { stamps in
            var sessions = stamps["sessions"] as? [String: String] ?? [:]
            sessions[operation.uuidString] = boot; stamps["sessions"] = sessions
        }
    }
    static func spawnSuspended(_ path: String, _ args: [String]) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes); defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_START_SUSPENDED))
        let argv = ([path] + args).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        guard posix_spawn(&pid, path, nil, &attributes, argv, environ) == 0 else { throw CocoaError(.executableLoad) }
        return pid
    }
    static func bystander() throws -> Process {
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/bin/sleep"); process.arguments = ["60"]
        try process.run(); return process
    }
    /// Makes a saved worker identity name `process` instead, as can happen after a restart:
    /// kernel unique IDs, PIDs and PID versions all start over at every boot.
    static func pointManifest(_ registry: URL, attempt: UUID, at process: Process, stripBoot: Bool) throws {
        let pid = process.processIdentifier
        let token = try HostProcessToken.read(pid)
        guard case .live(let identity) = try StagingInstallWorkload.identity(pid) else { throw CocoaError(.fileReadUnknown) }
        let file = registry.appendingPathComponent("private-cleanup-\(attempt.uuidString).json")
        let encoder = JSONEncoder()
        let tokenJSON = try JSONSerialization.jsonObject(with: encoder.encode(token)), rootJSON = try JSONSerialization.jsonObject(with: encoder.encode(identity))
        try editJSON(file) { manifest in
            manifest["tracked"] = [tokenJSON]; manifest["roots"] = [rootJSON]; manifest["sealed"] = true
            if stripBoot { manifest["bootSession"] = nil }
        }
    }
    static func copyFixture(_ name: String, to destination: URL) throws -> URL {
        let source = URL(fileURLWithPath: "Tests/Fixtures/hold-records-6008c72/" + name)
        try FileManager.default.copyItem(at: source, to: destination)
        chmod(destination.path, 0o700)
        for file in try FileManager.default.contentsOfDirectory(atPath: destination.path) { chmod(destination.appendingPathComponent(file).path, 0o600) }
        return destination
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let root = try directory(FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("silkwire-update-holds-restart-" + UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: root) }
        guard let boot = Ownership.currentBoot else { fatalError("FAIL: this Mac must report a boot identity") }
        func workspace(_ name: String) throws -> URL { try directory(root.appendingPathComponent("workspaces/" + name)) }
        var bystanders: [Process] = []
        defer { bystanders.forEach { if $0.isRunning { $0.terminate() } } }

        // 1. A hold rewritten after a restart, about a worker from before it, clears: the decision
        //    follows the boot the worker's owner recorded, not when the hold was last written.
        do {
            let registryURL = try directory(root.appendingPathComponent("rewritten"))
            let registry = try Ownership(directory: registryURL, capacity: 2)
            let operation = UUID()
            let lease = try registry.reserve(workspace: workspace("rewritten"), owner: .init(conversationID: UUID(), kind: .foregroundBuild), operationID: operation)
            try registry.beginExecution(lease)
            try registry.markUncertain(lease, evidence: "No exit witness.")
            let afterRestart = Ownership.BootIdentity(session: UUID().uuidString)
            // After the restart: an older build (or its sweep) leaves boot-stamps.json naming the
            // new boot, and the ledger record itself is rewritten in the new boot.
            try setLegacyStamp(registryURL, operation, afterRestart.session)
            try editFirstRecord(registryURL) { $0["evidence"] = "Rewritten after the restart: no exit witness." }
            let released = (try? registry.releaseHoldsFromEarlierBoots(afterRestart)) ?? []
            check(released.map(\.operationID) == [operation], "a hold written after a restart about a worker from before it clears")
            check((try? registry.snapshot().first?.phase) == .abandoned, "it is recorded as abandoned, not finished")
        }

        // 2. The same through the app's storage, with this Mac's real boot.
        do {
            let registryURL = try directory(root.appendingPathComponent("rewritten-app"))
            let registry = try Ownership(directory: registryURL, capacity: HostOwnershipStorage.capacity)
            let operation = UUID()
            let lease = try registry.reserve(workspace: workspace("rewritten-app"), owner: .init(conversationID: UUID(), kind: .foregroundBuild), operationID: operation)
            try registry.beginExecution(lease)
            try registry.markUncertain(lease, evidence: "No exit witness.")
            try recordOwnerBoot(registryURL, operation, "an-earlier-boot")
            try setLegacyStamp(registryURL, operation, boot.session)
            let held = (try? await HostOwnershipStorage(directory: registryURL).admissionState().held.count) ?? -1
            check(held == 0, "opening the app's storage frees a hold whose worker ran before the restart, though its legacy stamp names this boot (held: \(held))")
        }

        // 3. A worker from an earlier boot whose saved identity now names an unrelated process:
        //    it does not block, and that process is never signalled, even when the job card's
        //    Release asks for a fresh check.
        do {
            let registryURL = try directory(root.appendingPathComponent("reused"))
            let coordinator = HostExecutionCoordinator(directory: registryURL)
            let path = try workspace("reused"), operation = UUID(), run = UUID()
            let admission = try await coordinator.admit(operationID: operation, conversationID: UUID(), kind: .foregroundBuild,
                authorize: { .init(executionRoot: path, conflictRoot: path) }, mayOperate: { true }, wait: false)
            admission.physicalEvidence.enableLocalTracking()
            try admission.physicalEvidence.bind(workspaceID: run, jobID: nil)
            _ = try admission.physicalEvidence.launchEnvironment([:], sandboxedPrivate: true)
            let worker = try spawnSuspended("/bin/sleep", ["30"])
            try admission.physicalEvidence.observeSuspended(pid: worker)
            kill(worker, SIGCONT); kill(worker, SIGKILL)
            var status: Int32 = 0; waitpid(worker, &status, 0)
            _ = try? await coordinator.finish(admission, exit: .unconfirmed(reason: BackgroundJobExitVerification.unconfirmedReason))
            let record = try await coordinator.storage.snapshot().first { $0.operationID == operation }!
            let other = try bystander(); bystanders.append(other)
            try pointManifest(registryURL, attempt: record.executionAttemptID, at: other, stripBoot: false)
            try editFirstRecord(registryURL) { $0["ownerPID"] = Int(other.processIdentifier) }
            try recordOwnerBoot(registryURL, operation, "an-earlier-boot")
            try setLegacyStamp(registryURL, operation, boot.session)
            // A new launch, as after the restart, and the person presses Release.
            let reopened = HostExecutionCoordinator(directory: registryURL)
            let recovery = BackgroundJobHostRecovery(coordinator: reopened, verify: BackgroundJobExitVerification(coordinator: reopened).verifyRecovery)
            if let ticket = try? await recovery.check(operationID: operation) { _ = try? await recovery.reconcile(ticket) }
            usleep(300_000)
            check(other.isRunning, "the unrelated process that now has the old worker's identity and PID is never signalled")
            let held = (try? await reopened.admissionState().held.count) ?? -1
            check(held == 0, "a worker from an earlier boot does not block (held: \(held))")
        }

        // 4. A record written by 6008c72 itself, its saved worker identity now naming an unrelated
        //    process, and no boot of its own: recovery must never inspect or signal it.
        do {
            let registryURL = try copyFixture("as-written", to: root.appendingPathComponent("fixture-recover"))
            let summary = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: "Tests/Fixtures/hold-records-6008c72/fixture.json"))) as! [String: String]
            let attempt = UUID(uuidString: summary["attempt"]!)!, operation = UUID(uuidString: summary["operation"]!)!
            let other = try bystander(); bystanders.append(other)
            try pointManifest(registryURL, attempt: attempt, at: other, stripBoot: true)
            // The 6008c72 record as it would look in this boot (its stamp from a sweep here).
            try setLegacyStamp(registryURL, operation, boot.session)
            let record = try Ownership(directory: registryURL, capacity: HostOwnershipStorage.capacity).snapshot().first { $0.operationID == operation }!
            let answer = await HostPrivateExecutionCleanup().recover(record, directory: registryURL)
            usleep(300_000)
            check(other.isRunning, "recovering a 6008c72 record never signals the process its saved identity now names")
            check(answer?.permitsRelease == false, "and that record is not released on such a check: \(String(describing: answer))")
        }

        // 5. The update's first registry read while Staging holds the lock (Nov 24's
        //    "PhysicalWorkOwnership.Failure error 4", which is registryBusy): it waits for the
        //    lock instead of failing, and no internal code reaches people.
        do {
            let registryURL = try directory(root.appendingPathComponent("busy"))
            _ = try Ownership(directory: registryURL, capacity: HostOwnershipStorage.capacity)
            let locked = DispatchSemaphore(value: 0)
            let lockPath = registryURL.appendingPathComponent("ownership.lock").path
            Thread.detachNewThread {
                let fd = open(lockPath, O_RDWR)
                flock(fd, LOCK_EX); locked.signal()
                usleep(600_000)
                flock(fd, LOCK_UN); close(fd)
            }
            locked.wait()
            let lane = StagingInstallLane(coordinator: HostExecutionCoordinator(directory: registryURL))
            do {
                let value = try await lane.run(.install, requester: UUID(), resource: registryURL) { 42 }
                check(value == 42, "an update whose first registry read meets a held lock waits for it and runs")
            } catch {
                check(false, "an update whose first registry read meets a held lock waits for it and runs (failed: \(StagingInstallLane.describe(error)))")
            }
            let text = StagingInstallLane.describe(Ownership.Failure.registryBusy)
            check(!text.contains("error 4") && !text.contains("Failure error"), "registry contention is described in plain words: \(text)")
        }

        // 6. A real running Silkwire job still blocks the install, and is neither stopped nor freed.
        do {
            let registryURL = try directory(root.appendingPathComponent("running"))
            let coordinator = HostExecutionCoordinator(directory: registryURL)
            let path = try workspace("running"), operation = UUID()
            let job = try await coordinator.admit(operationID: operation, conversationID: UUID(), kind: .backgroundJob,
                authorize: { .init(executionRoot: path, conflictRoot: path) }, mayOperate: { true }, wait: false)
            let lane = StagingInstallLane(coordinator: coordinator)
            let clock = ContinuousClock(), deadline = clock.now.advanced(by: .milliseconds(1500))
            let ran = Flag()
            do { _ = try await lane.run(.install, requester: UUID(), resource: registryURL, mayOperate: { clock.now < deadline }) { ran.value = true; return 1 } } catch {}
            let record = try await coordinator.storage.snapshot().first { $0.operationID == operation }
            check(!ran.value && record?.phase == .executing && record?.stopRequested == false, "a running Silkwire job blocks the install and is not stopped or freed")
            try await coordinator.finish(job, exit: .verified(evidence: "fixture: executor exited"))
        }

        if failures.isEmpty { print("UpdateHoldsRestartTests: all checks passed") }
        else { print("UpdateHoldsRestartTests: \(failures.count) check(s) failed"); exit(1) }
    }
}
