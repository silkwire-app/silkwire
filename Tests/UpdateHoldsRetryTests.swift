import Darwin
import Foundation

// Update holds, round 4: when the helper of an update ended without saving its release, the
// recovery a private admission runs is retried while the process scan's answer is transient
// (it ran out of time, as on a busy Mac), a bounded number of times, shared by every admission
// in the process. A live install worker always keeps the slot. Synthetic registries only.
// Uses StrandedUpdateRecovery and StagingInstallWorkload.ForcedTimeouts, which are new.

private let files = FileManager.default

private final class RegistryLock: @unchecked Sendable {
    private let fd: Int32
    private let lock = NSLock()
    private var held = true
    init(_ registry: URL) throws {
        fd = open(registry.appendingPathComponent("ownership.lock").path, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { throw nativeFailure("Fixture could not open its lock.") }
        var tries = 0
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard tries < 400 else { close(fd); throw nativeFailure("Fixture could not acquire its lock.") }
            tries += 1; usleep(5_000)
        }
    }
    func release() {
        lock.lock(); defer { lock.unlock() }
        guard held else { return }
        held = false; flock(fd, LOCK_UN); close(fd)
    }
    func release(after seconds: Double) { DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [self] in release() } }
    deinit { release() }
}

private struct Fixture {
    let root: URL
    var registry: URL { root.appendingPathComponent("registry") }
    var workspace: URL { root.appendingPathComponent("workspace") }
    func other(_ n: Int) -> URL { root.appendingPathComponent("other-\(n)") }
    init(_ parent: URL, _ name: String) throws {
        root = parent.appendingPathComponent(name)
        for directory in [registry, workspace] + (1...6).map(other) {
            try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        _ = try PhysicalWorkOwnership(directory: registry, capacity: HostOwnershipStorage.capacity)
    }
    init(existing root: URL) { self.root = root }
    func journalURL(_ id: UUID) -> URL { registry.appendingPathComponent("staging-install-\(id.uuidString).json") }
    func proof(_ id: UUID) -> String? {
        (try? Data(contentsOf: journalURL(id))).flatMap { (try? JSONDecoder().decode(StagingInstallLane.Journal.self, from: $0))?.verifiedExit }
    }
    func phase(_ id: UUID) -> String? {
        guard let data = try? Data(contentsOf: registry.appendingPathComponent("ownership.json")),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let records = json["records"] as? [[String: Any]] else { return nil }
        return records.first { ($0["operationID"] as? String)?.uppercased() == id.uuidString }?["phase"] as? String
    }
    func has(_ name: String) -> Bool { files.fileExists(atPath: root.appendingPathComponent(name).path) }
    func mark(_ name: String) throws { try Data().write(to: root.appendingPathComponent(name), options: .atomic) }
}

@main struct UpdateHoldsRetryTests {
    @MainActor private static var failed = 0
    private static let modeKey = "SILKWIRE_UPDATE_RETRY_CHILD"
    private static let clock = ContinuousClock()
    @MainActor private static func check(_ condition: Bool, _ message: String) {
        print((condition ? "PASS " : "FAIL ") + message)
        if !condition { failed += 1 }
    }
    @MainActor private static func until(_ what: String, seconds: Double = 30, _ done: () -> Bool) async throws {
        let end = clock.now.advanced(by: .milliseconds(Int(seconds * 1000)))
        while !done() {
            guard clock.now < end else { throw nativeFailure("Fixture timed out waiting for \(what).") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    private static func seconds(_ d: Duration) -> Double { Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18 }

    // MARK: Child: an update helper that proves its exit, then is killed before it can save the release

    @MainActor private static func child(_ spec: String) async throws {
        let args = try JSONDecoder().decode([String].self, from: Data(spec.utf8))
        let fixture = Fixture(existing: URL(fileURLWithPath: args[0])), id = UUID(uuidString: args[1])!, mode = args[2]
        let lane = StagingInstallLane(coordinator: HostExecutionCoordinator(directory: fixture.registry), workload: .init(inspect: { _ in
            // Its own check passes once the test has locked the registry, so the release can't be saved.
            try? fixture.mark("joined")
            while !fixture.has("publish") { usleep(2_000) }
            return .ended(evidence: "Fixture helper: its own check says every worker ended.")
        }))
        _ = try? await lane.run(.install, operationID: id, requester: UUID(), resource: fixture.workspace) { () throws -> Int in
            if mode == "worker" {
                // Started and never waited for: it outlives the helper as the installer's child.
                let worker = Process()
                worker.executableURL = URL(fileURLWithPath: "/bin/sleep")
                worker.arguments = ["120"]
                try worker.run()
                try JSONEncoder().encode(try HostProcessToken.read(worker.processIdentifier))
                    .write(to: fixture.root.appendingPathComponent("worker"), options: .atomic)
            }
            try fixture.mark("running")
            return 21
        }
    }
    /// A held update whose helper saved bound exit proof and was then killed with its release
    /// unsaved (the registry was locked). Returns the worker's identity in "worker" mode.
    @MainActor private static func stranded(_ fixture: Fixture, _ id: UUID, mode: String = "plain") async throws -> HostProcessToken? {
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
        var env = ProcessInfo.processInfo.environment
        env[modeKey] = String(decoding: try JSONEncoder().encode([fixture.root.path, id.uuidString, mode]), as: UTF8.self)
        helper.environment = env
        helper.standardOutput = FileHandle.nullDevice; helper.standardError = FileHandle.nullDevice
        try helper.run()
        let token = try HostProcessToken.read(helper.processIdentifier)
        try await until("installer returned") { fixture.has("running") && fixture.has("joined") }
        let held = try RegistryLock(fixture.registry)
        try fixture.mark("publish")
        try await until("proof saved") { fixture.proof(id) != nil }
        try token.signal(SIGKILL)
        try await until("helper gone") { !helper.isRunning }
        held.release()
        guard fixture.phase(id) == "executing" else { throw nativeFailure("Fixture: the helper's release was saved after all.") }
        return mode == "worker" ? try JSONDecoder().decode(HostProcessToken.self, from: Data(contentsOf: fixture.root.appendingPathComponent("worker"))) : nil
    }
    @MainActor private static func tryPrivate(_ coordinator: HostExecutionCoordinator, _ workspace: URL) async -> String {
        do {
            let room = try await coordinator.admit(operationID: UUID(), conversationID: UUID(), kind: .foregroundBuild,
                authorize: { .init(executionRoot: workspace, conflictRoot: workspace) }, mayOperate: { true }, wait: false)
            try await coordinator.finish(room, exit: .verified(evidence: "fixture: private admission had no executor"))
            return "opened"
        } catch { return StagingInstallLane.describe(error) }
    }
    @MainActor private static func forcing(_ timeouts: Int) -> StagingInstallWorkload.ForcedTimeouts {
        let forced = StagingInstallWorkload.ForcedTimeouts(timeouts)
        StrandedUpdateRecovery.workload = StagingInstallWorkload(forcedTimeouts: forced)
        return forced
    }

    // 1. Forced timeouts, then the real scan: the admission waits on the retries and opens.
    @MainActor private static func retriesThenOpens(_ root: URL) async throws {
        let fixture = try Fixture(root, "retries"), id = UUID()
        _ = try await stranded(fixture, id)
        let forced = forcing(3)
        let started = clock.now
        let opened = await tryPrivate(HostExecutionCoordinator(directory: fixture.registry), fixture.other(1))
        let took = clock.now - started
        check(opened == "opened" && fixture.phase(id) == "finished" && !files.fileExists(atPath: fixture.journalURL(id).path) && forced.calls == 4,
              "three scans that ran out of time are retried; the fourth proves the exit and the workspace opens (\(forced.calls) scans, \(String(format: "%.2f", seconds(took))) s): \(opened)")
        check(took >= .milliseconds(1700) && took < .seconds(8), "the retries paused 0.25 s, 0.5 s and 1 s between scans: \(String(format: "%.2f", seconds(took))) s")
    }

    // 2. A live install worker keeps the slot: the series stops at the first definite answer.
    @MainActor private static func liveWorkerKept(_ root: URL) async throws {
        let fixture = try Fixture(root, "live-worker"), id = UUID()
        let worker = try await stranded(fixture, id, mode: "worker")!
        defer { try? worker.signal(SIGKILL) }
        let forced = forcing(2)
        let coordinator = HostExecutionCoordinator(directory: fixture.registry)
        let refused = await tryPrivate(coordinator, fixture.other(1))
        let reason = coordinator.updateHoldReasons[id] ?? ""
        check(refused != "opened" && fixture.phase(id) == "executing" && StagingInstallLane.liveness(worker) == .alive && forced.calls == 3,
              "with the installer's worker alive: two timed-out scans are retried, the third finds the worker, and the slot is kept (\(forced.calls) scans): \(refused)")
        check(reason.contains("was started by the installer") && !reason.contains("checked"), "the recorded reason names the worker, not the retries: \(reason.prefix(220))")
        try worker.signal(SIGKILL)
        try await until("worker gone") { StagingInstallLane.liveness(worker) != .alive }
        let opened = await tryPrivate(HostExecutionCoordinator(directory: fixture.registry), fixture.other(2))
        check(opened == "opened" && fixture.phase(id) == "finished", "once the worker has exited, the next workspace opens: \(opened)")
    }

    // 3. Retries stop at their bound with a plain reason, then a later check succeeds.
    @MainActor private static func boundedRetries(_ root: URL) async throws {
        let fixture = try Fixture(root, "bounded"), id = UUID()
        _ = try await stranded(fixture, id)
        let forced = forcing(1000)
        let coordinator = HostExecutionCoordinator(directory: fixture.registry)
        let started = clock.now
        let refused = await tryPrivate(coordinator, fixture.other(1))
        let took = clock.now - started
        let reason = coordinator.updateHoldReasons[id] ?? ""
        check(refused != "opened" && fixture.phase(id) == "executing" && forced.calls == StrandedUpdateRecovery.maximumAttempts,
              "a scan that always runs out of time is tried \(forced.calls) times, then the slot stays held: \(refused)")
        check(took < StrandedUpdateRecovery.budget && took >= .seconds(8), "the retries end within their \(StrandedUpdateRecovery.budget) bound: \(String(format: "%.2f", seconds(took))) s")
        check(reason.contains("Silkwire checked \(StrandedUpdateRecovery.maximumAttempts) times") && reason.contains("ran out of time"),
              "the reason says so in plain words: \(reason.prefix(260))")
        forced.set(remaining: 0)
        let opened = await tryPrivate(HostExecutionCoordinator(directory: fixture.registry), fixture.other(2))
        check(opened == "opened" && fixture.phase(id) == "finished", "when the scan can finish again, the next workspace opens: \(opened)")
    }

    // 4. Simultaneous admissions share one series.
    @MainActor private static func shared(_ root: URL) async throws {
        let fixture = try Fixture(root, "shared"), id = UUID()
        _ = try await stranded(fixture, id)
        let forced = forcing(2)
        let before = StrandedUpdateRecovery.seriesStarted
        let a = HostExecutionCoordinator(directory: fixture.registry), b = HostExecutionCoordinator(directory: fixture.registry)
        let tasks = [(a, 1), (a, 2), (b, 3), (b, 4)].map { coordinator, n in Task { @MainActor in await tryPrivate(coordinator, fixture.other(n)) } }
        var answers: [String] = []
        for task in tasks { answers.append(await task.value) }
        let series = StrandedUpdateRecovery.seriesStarted - before
        check(answers.allSatisfy { $0 == "opened" } && fixture.phase(id) == "finished",
              "four teammates opening workspaces at once (two coordinators) all open: \(answers)")
        check(series == 1 && forced.calls == 3, "they shared one recovery series of \(forced.calls) scans (\(series) series started), not one each")
    }

    // 5. A locked registry ends a pass within the usual 5 s, and the series stops there.
    @MainActor private static func lockedRegistry(_ root: URL) async throws {
        let fixture = try Fixture(root, "locked"), id = UUID()
        _ = try await stranded(fixture, id)
        let forced = forcing(1000)
        let coordinator = HostExecutionCoordinator(directory: fixture.registry)
        let first = Task { @MainActor in await tryPrivate(coordinator, fixture.other(1)) }
        try await until("first pass ran") { forced.calls >= 1 }
        let lock = try RegistryLock(fixture.registry)
        let locked = clock.now
        lock.release(after: 7)
        let second = Task { @MainActor in await tryPrivate(HostExecutionCoordinator(directory: fixture.registry), fixture.other(2)) }
        try await until("the series ended", seconds: 15) { !StrandedUpdateRecovery.isRunning(for: fixture.registry) }
        let ended = clock.now - locked
        let scansDuringLock = forced.calls
        check(ended < .milliseconds(6500), "with the registry locked, the series' next pass gave up after the 5 s lock allowance and the series stopped: \(String(format: "%.2f", seconds(ended))) s after the lock")
        check(scansDuringLock <= 2, "no process scan ran while the registry couldn't be read (\(scansDuringLock) scans in all)")
        let answers = [await first.value, await second.value]
        check(answers.allSatisfy { $0 != "opened" } && fixture.phase(id) == "executing", "the slot was kept, never released without a scan: \(answers)")
        forced.set(remaining: 0)
        try await until("lock let go", seconds: 10) { clock.now - locked > .seconds(7) }
        let opened = await tryPrivate(HostExecutionCoordinator(directory: fixture.registry), fixture.other(3))
        check(opened == "opened" && fixture.phase(id) == "finished", "after the lock is gone, the next workspace opens: \(opened)")
    }

    // 6. Real scans on a busy Mac: the main thread stays responsive throughout.
    @MainActor private static func responsive(_ root: URL) async throws {
        let fixture = try Fixture(root, "responsive"), id = UUID()
        _ = try await stranded(fixture, id)
        StrandedUpdateRecovery.workload = StagingInstallWorkload()
        // Synthetic churn: 8 shell loops starting short-lived processes, stopped afterwards.
        let loops = try (0..<8).map { _ -> Process in
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "end=$(( $(date +%s) + 40 )); while [ $(date +%s) -lt $end ]; do /usr/bin/true; done"]
            try p.run(); return p
        }
        defer { for p in loops where p.isRunning { p.terminate() } }
        var longest = Duration.zero, last = clock.now, ticking = true
        let ticker = Task { @MainActor in
            while ticking { try? await Task.sleep(for: .milliseconds(10)); let now = clock.now; longest = max(longest, now - last); last = now }
        }
        let started = clock.now
        let answer = await tryPrivate(HostExecutionCoordinator(directory: fixture.registry), fixture.other(1))
        let took = clock.now - started
        ticking = false; await ticker.value
        print("Under churn: \(answer) after \(String(format: "%.2f", seconds(took))) s; longest main-thread gap \(String(format: "%.3f", seconds(longest))) s")
        check(longest < .milliseconds(250), "the main thread never stalled more than 250 ms while recovery scanned a busy Mac (longest \(String(format: "%.3f", seconds(longest))) s)")
        check(took <= StrandedUpdateRecovery.budget + .seconds(4), "recovery's answer came within its bound: \(String(format: "%.2f", seconds(took))) s, \(answer)")
        for p in loops where p.isRunning { p.terminate() }
        if answer != "opened" {
            try await Task.sleep(for: .seconds(2))
            let later = await tryPrivate(HostExecutionCoordinator(directory: fixture.registry), fixture.other(2))
            check(later == "opened" && fixture.phase(id) == "finished", "once the churn stops, the next workspace opens: \(later)")
        } else {
            check(fixture.phase(id) == "finished", "the slot was released from proof under churn")
        }
    }

    // 7. Every recovery entry retries, not only workspace admission: the update window, launch
    // and the terminal installer call the lane's `recoverInterrupted` directly, and so does the
    // race suite. Simultaneous direct callers and an admission share one series.
    @MainActor private static func directCallers(_ root: URL) async throws {
        let fixture = try Fixture(root, "direct"), id = UUID()
        _ = try await stranded(fixture, id)
        let forced = forcing(3)
        let before = StrandedUpdateRecovery.seriesStarted
        let lane = StagingInstallLane(coordinator: HostExecutionCoordinator(directory: fixture.registry), workload: StrandedUpdateRecovery.workload)
        let other = StagingInstallLane(coordinator: HostExecutionCoordinator(directory: fixture.registry), workload: StrandedUpdateRecovery.workload)
        let started = clock.now
        let direct = Task { @MainActor in await lane.recoverInterrupted() }
        try await until("first scan") { forced.calls >= 1 }
        let joined = Task { @MainActor in await other.recoverInterrupted() }
        let admitted = Task { @MainActor in await tryPrivate(HostExecutionCoordinator(directory: fixture.registry), fixture.other(1)) }
        let results = await direct.value, joinedResults = await joined.value, opened = await admitted.value
        let took = clock.now - started
        func releases(_ list: [StagingInstallLane.Recovery]) -> Int { list.filter { if case .released(let r, _) = $0 { return r == id }; return false }.count }
        check(releases(results) == 1 && fixture.phase(id) == "finished" && forced.calls == 4,
              "a direct recovery call retries three timed-out scans and releases on the fourth (\(forced.calls) scans, \(String(format: "%.2f", seconds(took))) s)")
        check(releases(joinedResults) == 0 && !joinedResults.contains { if case .retained(let r, _) = $0 { return r == id }; return false },
              "a second lane that joined that series reports no release of its own (exactly one is reported) and no hold: \(joinedResults)")
        check(opened == "opened" && StrandedUpdateRecovery.seriesStarted - before == 1,
              "an admission at the same time shared that one series and opened (\(StrandedUpdateRecovery.seriesStarted - before) series): \(opened)")
    }

    // 8. An update attempt's 5 s lock allowance: the pauses between retries don't use it up, so
    // the attempt still has a full allowance afterwards; a series stopped by a locked registry
    // leaves the allowance spent.
    @MainActor private static func allowance(_ root: URL) async throws {
        let fixture = try Fixture(root, "allowance"), id = UUID()
        _ = try await stranded(fixture, id)
        let forced = forcing(4)
        let lane = StagingInstallLane(coordinator: HostExecutionCoordinator(directory: fixture.registry), workload: StrandedUpdateRecovery.workload)
        let deadline = RegistryLockDeadline()
        let started = clock.now
        let results = await HostRegistryLock.$deadline.withValue(deadline) { await lane.recoverInterrupted() }
        let left = deadline.instant - clock.now
        check(results.contains { if case .released = $0 { return true }; return false } && forced.calls == 5,
              "four timed-out scans in an update attempt, then the release (\(String(format: "%.2f", seconds(clock.now - started))) s)")
        check(left > .milliseconds(4500), "the attempt still has its 5 s lock allowance after the retries: \(String(format: "%.2f", seconds(left))) s left")

        let held = try RegistryLock(fixture.registry)
        defer { held.release() }
        let spent = RegistryLockDeadline()
        let lockedStart = clock.now
        let lockedResults = await HostRegistryLock.$deadline.withValue(spent) { await lane.recoverInterrupted() }
        let lockedTook = clock.now - lockedStart
        check(lockedResults.isEmpty && lane.lastRecoveryFailure != nil && lockedTook < .milliseconds(6000) && spent.instant < clock.now,
              "with the registry locked, recovery gives up within the 5 s allowance and leaves it spent (\(String(format: "%.2f", seconds(lockedTook))) s)")
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        if let spec = ProcessInfo.processInfo.environment[modeKey] { try await child(spec); exit(0) }
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("silkwire-update-retry-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }
        print("Synthetic fixture root: \(root.path)")
        try await retriesThenOpens(root)
        try await liveWorkerKept(root)
        try await boundedRetries(root)
        try await shared(root)
        try await lockedRegistry(root)
        try await responsive(root)
        try await directCallers(root)
        try await allowance(root)
        print("UpdateHoldsRetryTests: \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
