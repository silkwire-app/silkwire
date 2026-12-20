import AppKit
import Darwin
import Foundation

// Update holds, round 6: the three failures Outside Codex reproduced against ef08229
// (handoffs/outside-codex/update-holds-review-5, findings 1 to 3), each as that review ran it:
//
// 1. Cancel during a pending automatic registry check. "decision": the window's own decision
//    with its automatic look suspended, Cancel pressed, then the look answers "changed". "gate":
//    the real update gate with a held update; a peer frees the hold with fresh exit proof, the
//    registry is locked across the gate's next automatic look, Cancel is pressed while that
//    look waits, and the lock is let go. The installer body must never run.
// 2. A stale background checker and a newer hold. A second process (B) proves the old hold's
//    exit and pauses at the release write; a peer releases the old hold first; a newer update
//    takes the slot; B goes on. B must never inspect or release the newer hold, and must stop.
// 3. A relaunch whose first registry read hits a lock past its deadline. A first "app" checks
//    a live worker in the background and is killed; the relaunch's first check can't read the
//    locked registry; the lock clears and the worker exits. The relaunch must free the slot by
//    itself. The relaunch runs the Staging app's own startup lines (SilkwireApp.swift: recover,
//    and keep recovering if something is held) in a child process; the built app is never
//    launched.
//
// Uses only APIs that exist on ef08229, so that build fails these checks by behaviour.
// Synthetic registries and processes only.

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
    deinit { release() }
}
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); defer { lock.unlock() }; value = true }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
private final class VerdictBox: @unchecked Sendable {
    private let lock = NSLock()
    private var verdict: StagingInstallWorkload.Verdict = .unprovable("fixture awaited the real scan")
    func save(_ value: StagingInstallWorkload.Verdict) { lock.lock(); verdict = value; lock.unlock() }
    func read() -> StagingInstallWorkload.Verdict { lock.lock(); defer { lock.unlock() }; return verdict }
}

private struct Fixture {
    let root: URL
    var registry: URL { root.appendingPathComponent("registry") }
    var resource: URL { root.appendingPathComponent("resource") }
    init(_ parent: URL, _ name: String) throws {
        root = parent.appendingPathComponent(name)
        for directory in [root, registry, resource] {
            try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        _ = try PhysicalWorkOwnership(directory: registry, capacity: HostOwnershipStorage.capacity)
    }
    init(existing root: URL) { self.root = root }
    func url(_ name: String) -> URL { root.appendingPathComponent(name) }
    func has(_ name: String) -> Bool { files.fileExists(atPath: url(name).path) }
    func mark(_ name: String, _ text: String = "") throws { try Data(text.utf8).write(to: url(name), options: .atomic) }
    func text(_ name: String) -> String { (try? String(contentsOf: url(name), encoding: .utf8)) ?? "" }
    func journal(_ id: UUID) -> Bool { files.fileExists(atPath: registry.appendingPathComponent("staging-install-\(id.uuidString).json").path) }
    /// The saved record, read straight from the file (never takes the registry lock).
    func record(_ id: UUID) -> [String: Any]? {
        guard let data = try? Data(contentsOf: registry.appendingPathComponent("ownership.json")),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let records = json["records"] as? [[String: Any]] else { return nil }
        return records.first { ($0["operationID"] as? String)?.uppercased() == id.uuidString }
    }
    func phase(_ id: UUID) -> String? { record(id)?["phase"] as? String }
    func released(_ id: UUID) -> Bool { phase(id) == "finished" && !journal(id) }
}

@main struct UpdateHoldsRound6Tests {
    @MainActor private static var failed = 0
    private static let modeKey = "SILKWIRE_UPDATE_ROUND6_CHILD"
    private static let clock = ContinuousClock()
    @MainActor private static func check(_ condition: Bool, _ message: String) {
        print((condition ? "PASS " : "FAIL ") + message)
        if !condition { failed += 1 }
    }
    @MainActor private static func until(_ what: String, seconds: Double = 20, _ done: () -> Bool) async throws {
        let end = clock.now.advanced(by: .milliseconds(Int(seconds * 1000)))
        while !done() {
            guard clock.now < end else { throw nativeFailure("Fixture timed out waiting for \(what).") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    /// Waits up to `seconds` for `done`, touching nothing (no admission, no recovery call).
    @MainActor private static func watch(_ seconds: Double, _ done: () -> Bool) async -> Bool {
        let end = clock.now.advanced(by: .milliseconds(Int(seconds * 1000)))
        while clock.now < end { if done() { return true }; try? await Task.sleep(for: .milliseconds(20)) }
        return done()
    }
    private static func seconds(_ d: Duration) -> String {
        String(format: "%.2f", Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18)
    }

    // MARK: Children (each its own process, like the review's harness)

    @MainActor private static func child(_ spec: String) async throws -> Int32 {
        let args = try JSONDecoder().decode([String].self, from: Data(spec.utf8))
        let mode = args[0], fixture = Fixture(existing: URL(fileURLWithPath: args[1])), id = UUID(uuidString: args[2])!
        let side = args.count > 3 ? args[3] : ""
        let registry = fixture.registry
        switch mode {
        case "seed":
            // An installer that began an exclusive install, started a worker that outlives it,
            // and then died without saving its release.
            let disk = try PhysicalWorkOwnership(directory: registry, capacity: HostOwnershipStorage.capacity)
            let lineage = try StagingInstallWorkload.lineage()
            guard case .admitted(let lease) = try disk.reserveExclusive(resource: fixture.resource, owner: .init(conversationID: UUID(), kind: .exclusiveOperation), operationID: id) else { return 4 }
            try StagingInstallLane.save(.init(operationID: id, action: .install, host: try HostProcessToken.read(getpid()), createdAt: Date(), lineage: lineage), in: registry)
            try disk.beginExecution(lease)
            let worker = Process()
            worker.executableURL = URL(fileURLWithPath: "/bin/sleep")
            worker.arguments = ["150"]
            try worker.run()
            let token = try HostProcessToken.read(worker.processIdentifier)
            try JSONEncoder().encode(token).write(to: fixture.url("worker-\(id).json"), options: .atomic)
            guard StagingInstallLane.liveness(token) == .alive else { return 5 }
            print("seeded executing \(id) with worker PID \(token.pid)")
            return 0
        case "recover":
            // A peer (another Silkwire process) checks once and releases from fresh proof.
            let results = await StagingInstallLane(coordinator: HostExecutionCoordinator(directory: registry)).recoverInterrupted()
            print("peer recovery results: \(results)")
            return 0
        case "fenced":
            // The review's two-checker fixture: the real scan, paused at the release write once it
            // has proved the old hold's exit, until the parent says go.
            let real = StagingInstallWorkload()
            let lane = StagingInstallLane(coordinator: HostExecutionCoordinator(directory: registry), workload: .init(inspect: { scope in
                let ready = DispatchSemaphore(value: 0), box = VerdictBox()
                Task.detached { box.save(await real.verify(scope)); ready.signal() }
                guard ready.wait(timeout: .now() + 10) == .success else { return .unprovable("fixture real scan timed out") }
                let checked = box.read()
                if scope.tag == id.uuidString, case .ended = checked {
                    try? fixture.mark("proof-ready-\(side)")
                    let deadline = Date().addingTimeInterval(25)
                    while !fixture.has("release-\(side)") && Date() < deadline { usleep(5_000) }
                }
                print("side \(side) checked operation \(scope.tag): \(checked)")
                return checked
            }))
            _ = await lane.recoverInterrupted()
            try fixture.mark("armed-\(side)", "\(StrandedUpdateRecovery.isRechecking(for: registry))")
            let started = clock.now
            while StrandedUpdateRecovery.isRechecking(for: registry), clock.now - started < .seconds(40) { try await Task.sleep(for: .milliseconds(10)) }
            print("side \(side) recheck active=\(StrandedUpdateRecovery.isRechecking(for: registry)), passes=\(StrandedUpdateRecovery.recheckPasses), elapsed=\(seconds(clock.now - started))")
            return 0
        case "startup":
            // The Staging app's launch, as SilkwireApp.swift runs it: recover once, and keep
            // recovering if something is still held. Then it just stays open.
            let lane = StagingInstallLane(coordinator: HostExecutionCoordinator(directory: registry))
            if await lane.recoverInterrupted().contains(where: { if case .retained = $0 { return true }; return false }) {
                lane.keepRecovering()
            }
            print("startup check done; failure: \(lane.lastRecoveryFailure ?? "none")")
            try fixture.mark("started-\(side)")
            let started = clock.now
            while !fixture.has("quit-\(side)"), clock.now - started < .seconds(70) { try await Task.sleep(for: .milliseconds(20)) }
            return 0
        default:
            return 9
        }
    }
    private static func command(_ mode: String, _ fixture: Fixture, _ id: UUID, _ side: String = "", log: String? = nil) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
        var environment = ProcessInfo.processInfo.environment
        environment[modeKey] = String(decoding: try JSONEncoder().encode([mode, fixture.root.path, id.uuidString, side]), as: UTF8.self)
        process.environment = environment
        if let log {
            files.createFile(atPath: fixture.url(log).path, contents: nil)
            let handle = try FileHandle(forWritingTo: fixture.url(log))
            process.standardOutput = handle; process.standardError = handle
        }
        try process.run()
        return process
    }
    @MainActor private static func run(_ mode: String, _ fixture: Fixture, _ id: UUID) async throws {
        let process = try command(mode, fixture, id, log: "\(mode)-\(id.uuidString.prefix(8)).log")
        while process.isRunning { try await Task.sleep(for: .milliseconds(5)) }
        guard process.terminationStatus == 0 else { throw nativeFailure("Fixture child \(mode) exited \(process.terminationStatus).") }
    }
    private static func worker(_ fixture: Fixture, _ id: UUID) throws -> HostProcessToken {
        try JSONDecoder().decode(HostProcessToken.self, from: Data(contentsOf: fixture.url("worker-\(id).json")))
    }
    @MainActor private static func end(_ fixture: Fixture, _ id: UUID) async throws {
        let token = try worker(fixture, id)
        if StagingInstallLane.liveness(token) == .alive { try token.signal(SIGKILL) }
        try await until("worker \(token.pid) to exit", seconds: 3) { StagingInstallLane.liveness(token) == .gone }
    }
    @MainActor private static func stop(_ process: Process) async {
        if process.isRunning { process.terminate() }
        _ = await watch(3) { !process.isRunning }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        if let spec = ProcessInfo.processInfo.environment[modeKey] {
            do { exit(try await child(spec)) } catch { print("child failure: \(StagingInstallLane.describe(error))"); exit(1) }
        }
        NSApplication.shared.setActivationPolicy(.accessory)
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("silkwire-update-round6-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }

        // 1a. The window's decision: Cancel pressed while its automatic look is suspended, then
        //     that look answers "changed". (Review: logs/focused/decision-unit.log.)
        do {
            let window = StagingUpdateWindow(feed: StagingUpdateFeed())
            window.showBlockers(UpdateBlockerPanel(blockers: [], canStop: false))
            var polling = false
            var resume: CheckedContinuation<Bool, Never>?
            let result = Task { @MainActor in
                await window.blockerDecision {
                    polling = true
                    return await withCheckedContinuation { resume = $0 }
                }
            }
            try await until("the automatic look to start", seconds: 5) { polling && resume != nil }
            window.press("Cancel update")
            resume?.resume(returning: true)
            let decision = await result.value
            window.close()
            print("decision after Cancel during a pending look: \(decision)")
            check(decision == .cancel, "1a. Cancel pressed while the automatic look waits is the decision, not Check again")
        }

        // 1b. The real gate: Cancel pressed while its automatic look waits on the locked registry,
        //     after a peer freed the old hold. (Review: logs/focused/gate-cancel-in-flight.log.)
        //     The scenario needs the peer's release to land between two automatic looks; if a
        //     look sees it first (the update then rightly goes on before any Cancel), it is
        //     set up again, at most 4 times.
        do {
            var reproduced = false
            for attempt in 1...4 where !reproduced {
                let f = try Fixture(root, "gate-cancel-\(attempt)")
                let old = UUID(), requested = UUID()
                try await run("seed", f, old)
                let lane = StagingInstallLane(coordinator: HostExecutionCoordinator(directory: f.registry))
                let window = StagingUpdateWindow(feed: StagingUpdateFeed()), body = Flag()
                let gate = Task { @MainActor () -> String in
                    do {
                        _ = try await StagingUpdateGate.run(lane, action: .install, operationID: requested, excluding: nil, checked: false,
                                                            window: window, resource: f.resource, mayOperate: { true }, status: { _ in },
                                                            cancelled: { nativeFailure("Fixture: the update was cancelled.") }) { body.set(); return true }
                        return "went on"
                    } catch { return StagingInstallLane.describe(error) }
                }
                try await until("the blocker panel", seconds: 20) { window.renderedBlockers.contains("Cancel update") }
                let panelAt = clock.now
                try await end(f, old)
                try await run("recover", f, old)
                let peerReleased = f.released(old)
                let lock = try RegistryLock(f.registry)
                let lockedAfter = clock.now - panelAt
                if body.isSet || window.isShowingProgress || !peerReleased || lockedAfter > .milliseconds(900) {
                    lock.release()
                    print("attempt \(attempt): not reproduced (peer released \(peerReleased), locked after \(seconds(lockedAfter)) s, went on before Cancel \(body.isSet)); setting up again")
                    _ = await gate.value; window.close()
                    continue
                }
                reproduced = true
                // Past the next automatic look (about 1 s after the panel), which now waits on the lock.
                try await Task.sleep(until: panelAt.advanced(by: .milliseconds(1350)), clock: clock)
                window.press("Cancel update")
                let pressedAt = clock.now - panelAt
                try await Task.sleep(for: .milliseconds(180))
                lock.release()
                let outcome = await gate.value
                _ = await watch(2) { body.isSet }
                window.close()
                print("attempt \(attempt): peer released the old hold \(seconds(lockedAfter)) s after the panel; Cancel at +\(seconds(pressedAt)) s with the registry locked; gate: \(outcome)")
                check(peerReleased, "1b. the peer freed the old hold from fresh exit proof before the next automatic look")
                check(outcome.contains("cancelled"), "1b. the gate ends with the cancellation, not by going on")
                check(!body.isSet, "1b. after Cancel the installer never reaches its install step")
                check(f.record(requested) == nil, "1b. after Cancel the update holds no slot in the registry")
            }
            check(reproduced, "1b. the review's timing was reproduced (peer release between two automatic looks)")
        }

        // 2. A stale background checker never takes over a newer hold. (Review:
        //    logs/focused/fence-newer.log and fencing-newer-B.log.)
        do {
            let f = try Fixture(root, "stale-checker")
            let old = UUID(), newer = UUID()
            try await run("seed", f, old)
            let b = try command("fenced", f, old, "B", log: "checker-B.log")
            try await until("B's background check to start", seconds: 20) { f.text("armed-B") == "true" }
            try await end(f, old)
            try await until("B to prove the old hold's exit", seconds: 20) { f.has("proof-ready-B") }
            try await run("recover", f, old)
            check(f.released(old), "2. a peer released the old hold while B waited at its release write")
            try await run("seed", f, newer)
            check(f.phase(newer) == "executing", "2. a newer update took the slot with a live worker")
            try f.mark("release-B")
            let started = clock.now
            let stopped = await watch(12) { !b.isRunning }
            let stoppedIn = clock.now - started
            let bLog = f.text("checker-B.log")
            print("B " + (stopped ? "stopped \(seconds(stoppedIn)) s after its stale write" : "still checking after 12 s"))
            check(bLog.contains("Release failed"), "2. B's stale release write for the old hold was refused")
            check(stopped, "2. B's background check stopped once the hold it was started for was gone")
            check(!bLog.contains("checked operation \(newer.uuidString)"), "2. B never inspected the newer hold")
            check(f.phase(newer) == "executing", "2. the newer hold stays held while its worker runs")
            try await end(f, newer)
            // If B were still going, this is when it would release the newer hold (review: it did).
            if b.isRunning { _ = await watch(20) { !b.isRunning } }
            await stop(b)
            check(!f.text("checker-B.log").contains("recovery released install \(newer.uuidString)"), "2. B never released the newer hold")
            if !f.released(newer) { try await run("recover", f, newer) }
        }

        // 3. A relaunch whose first registry read hits a lock past its deadline resumes recovery on
        //    its own once the lock clears. (Review: logs/focused/actual-app-restart-locked.log.)
        do {
            let f = try Fixture(root, "relaunch-locked")
            let old = UUID()
            try await run("seed", f, old)
            let first = try command("startup", f, old, "first", log: "first.log")
            try await until("the first launch's background pass", seconds: 20) { f.text("first.log").contains("background check 1: still held (running)") }
            kill(first.processIdentifier, SIGKILL)
            _ = await watch(5) { !first.isRunning }
            check(!first.isRunning && first.terminationReason == .uncaughtSignal, "3. the first launch was killed while it waited on a live worker")
            let lock = try RegistryLock(f.registry)
            let second = try command("startup", f, old, "second", log: "second.log")
            try await until("the relaunch's registry read to time out", seconds: 14) { f.text("second.log").contains("recovery could not read the work registry") }
            check(f.phase(old) == "executing", "3. held while the relaunch couldn't read the registry")
            lock.release()
            let unlocked = clock.now
            let heldWhileAlive = await watch(3) { f.phase(old) != "executing" }
            check(!heldWhileAlive, "3. after the lock clears, the slot stays held while its worker is alive")
            try await end(f, old)
            let exited = clock.now
            let freed = await watch(30) { f.released(old) }
            let log = f.text("second.log")
            print("relaunch: " + (freed ? "freed itself \(seconds(clock.now - exited)) s after the worker exited (\(seconds(clock.now - unlocked)) s after the lock cleared)" : "still held 30 s after the worker exited"))
            check(freed, "3. once the lock clears, the relaunch frees the slot on its own, with no click and no other caller")
            check(log.contains("recovery released install \(old.uuidString)"), "3. the relaunched process itself released it from fresh proof")
            try? f.mark("quit-second")
            await stop(second)
            if !f.released(old) { try await run("recover", f, old) }
        }

        print(failed == 0 ? "PASS UpdateHoldsRound6Tests" : "FAIL UpdateHoldsRound6Tests: \(failed) checks failed")
        exit(failed == 0 ? 0 : 1)
    }
}
