import Darwin
import Foundation

// Update holds, round 3: saved exit proof is used only when it is bound to the exact job and
// re-checked live, it is used as soon as it is saved, and a lock that outlasts the allowance
// after real queueing ends the update on time. Uses only APIs that already exist on 8e5181d,
// so that build fails these checks by behaviour. Synthetic registries and workspaces only.

private let files = FileManager.default

/// A real exclusive flock on the registry's lock file, as another Silkwire process holds it.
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
    var isHeld: Bool { lock.lock(); defer { lock.unlock() }; return held }
    deinit { release() }
}

private struct Fixture {
    let root: URL
    var registry: URL { root.appendingPathComponent("registry") }
    var workspace: URL { root.appendingPathComponent("workspace") }
    var other: URL { root.appendingPathComponent("other-workspace") }
    init(_ parent: URL, _ name: String) throws {
        root = parent.appendingPathComponent(name)
        for directory in [registry, workspace, other] {
            try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        _ = try PhysicalWorkOwnership(directory: registry, capacity: HostOwnershipStorage.capacity)
    }
    func journalURL(_ id: UUID) -> URL { registry.appendingPathComponent("staging-install-\(id.uuidString).json") }
    func proof(_ id: UUID) -> String? {
        (try? Data(contentsOf: journalURL(id))).flatMap { (try? JSONDecoder().decode(StagingInstallLane.Journal.self, from: $0))?.verifiedExit }
    }
    /// Read straight from the file: the lock may be held on purpose, and the ledger is replaced by rename.
    private func ledger(_ key: String) -> [[String: Any]] {
        guard let data = try? Data(contentsOf: registry.appendingPathComponent("ownership.json")),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        return json[key] as? [[String: Any]] ?? []
    }
    func phase(_ id: UUID) -> String? { ledger("records").first { ($0["operationID"] as? String)?.uppercased() == id.uuidString }?["phase"] as? String }
    func queued(_ id: UUID) -> Bool { ledger("exclusiveWaiters").contains { ($0["operationID"] as? String)?.uppercased() == id.uuidString } }
    func has(_ name: String) -> Bool { files.fileExists(atPath: root.appendingPathComponent(name).path) }
    func mark(_ name: String, _ value: String = "") throws { try Data(value.utf8).write(to: root.appendingPathComponent(name), options: .atomic) }
    func value(_ name: String) -> String { (try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)) ?? "<missing>" }
}

@main struct UpdateHoldsProofTests {
    @MainActor private static var failed = 0
    private static let modeKey = "SILKWIRE_UPDATE_PROOF_CHILD"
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
    private static func waitSynchronously(_ fixture: Fixture, _ name: String) throws {
        let end = clock.now.advanced(by: .seconds(60))
        while !fixture.has(name) {
            guard clock.now < end else { throw nativeFailure("Fixture timed out waiting for \(name).") }
            usleep(2_000)
        }
    }

    // MARK: Child: a separate update helper process running one lane

    /// mode "orphan": the installer call starts a worker and returns without waiting for it, and
    /// this host's own check (injected) wrongly says everything ended. mode "plain": nothing is started.
    @MainActor private static func child(_ spec: String) async throws {
        let args = try JSONDecoder().decode([String].self, from: Data(spec.utf8))
        let fixture = Fixture(existing: URL(fileURLWithPath: args[0])), id = UUID(uuidString: args[1])!, mode = args[2]
        let lane = StagingInstallLane(coordinator: HostExecutionCoordinator(directory: fixture.registry), workload: .init(inspect: { _ in
            do {
                try fixture.mark("joined")
                try waitSynchronously(fixture, "publish")
                return .ended(evidence: "Fixture helper: its own check says every worker ended.")
            } catch { return .unprovable(error.localizedDescription) }
        }))
        do {
            let value = try await lane.run(.install, operationID: id, requester: UUID(), resource: fixture.workspace) { () throws -> Int in
                if mode == "orphan" {
                    let worker = Process()
                    worker.executableURL = URL(fileURLWithPath: "/bin/sleep")
                    worker.arguments = ["120"]
                    try worker.run()
                    try JSONEncoder().encode(try HostProcessToken.read(worker.processIdentifier))
                        .write(to: fixture.root.appendingPathComponent("worker"), options: .atomic)
                }
                try fixture.mark("running")
                try waitSynchronously(fixture, "return")
                return 21
            }
            try fixture.mark("result", "success \(value)")
        } catch {
            try fixture.mark("result", StagingInstallLane.describe(error))
        }
    }
    @MainActor private static func launch(_ fixture: Fixture, _ id: UUID, mode: String) throws -> (Process, HostProcessToken) {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
        var env = ProcessInfo.processInfo.environment
        env[modeKey] = String(decoding: try JSONEncoder().encode([fixture.root.path, id.uuidString, mode]), as: UTF8.self)
        child.environment = env
        let log = fixture.root.appendingPathComponent("child.log")
        files.createFile(atPath: log.path, contents: nil)
        let output = try FileHandle(forWritingTo: log)
        child.standardOutput = output; child.standardError = output
        try child.run()
        try output.close()
        return (child, try HostProcessToken.read(child.processIdentifier))
    }

    @MainActor private static func tryPrivate(_ coordinator: HostExecutionCoordinator, _ workspace: URL) async -> String {
        do {
            let room = try await coordinator.admit(operationID: UUID(), conversationID: UUID(), kind: .foregroundBuild,
                authorize: { .init(executionRoot: workspace, conflictRoot: workspace) }, mayOperate: { true }, wait: false)
            try await coordinator.finish(room, exit: .verified(evidence: "fixture: private admission had no executor"))
            return "opened"
        } catch { return StagingInstallLane.describe(error) }
    }

    // MARK: 1. A bound proof is still re-checked live: a surviving install worker keeps the lane held

    @MainActor private static func liveRecheck(_ parent: URL) async throws {
        let fixture = try Fixture(parent, "live-recheck"), id = UUID()
        let (writer, writerToken) = try launch(fixture, id, mode: "orphan")
        defer { if writer.isRunning { try? writerToken.signal(SIGKILL) } }
        try await until("installer running") { fixture.has("running") }
        let worker = try JSONDecoder().decode(HostProcessToken.self, from: Data(contentsOf: fixture.root.appendingPathComponent("worker")))
        defer { try? worker.signal(SIGKILL) }
        try fixture.mark("return")
        try await until("installer returned") { fixture.has("joined") }
        let lock = try RegistryLock(fixture.registry)
        try fixture.mark("publish")
        try await until("proof saved") { fixture.proof(id) != nil }
        // The helper's own release can't be saved while the lock is held; it dies before it can.
        try writerToken.signal(SIGKILL)
        try await until("helper gone") { !writer.isRunning }
        lock.release()
        let first = await StagingInstallLane(coordinator: HostExecutionCoordinator(directory: fixture.registry)).recoverInterrupted()
        let workerAlive = StagingInstallLane.liveness(worker) == .alive
        print("Recovery with the worker still running: \(first)")
        let retained = first.contains { if case .retained(let named, _) = $0 { return named == id }; return false }
        check(workerAlive && retained && fixture.phase(id) == "executing" && fixture.proof(id) != nil,
              "a proof bound to this exact job is not enough while a process the installer started still runs: the lane stays held, with a reason")
        let blocked = await tryPrivate(HostExecutionCoordinator(directory: fixture.registry), fixture.other)
        check(blocked != "opened" && fixture.phase(id) == "executing", "a new private workspace stays refused meanwhile: \(blocked)")
        try worker.signal(SIGKILL)
        try await until("worker gone") { StagingInstallLane.liveness(worker) != .alive }
        let opened = await tryPrivate(HostExecutionCoordinator(directory: fixture.registry), fixture.other)
        check(opened == "opened" && fixture.phase(id) == "finished" && !files.fileExists(atPath: fixture.journalURL(id).path),
              "once that worker has exited, the next private workspace finishes the release from the saved proof and opens: \(opened)")
    }

    // MARK: 2. Newly saved proof is used at once by a host that was refused moments earlier

    @MainActor private static func freshProof(_ parent: URL) async throws {
        let fixture = try Fixture(parent, "fresh-proof"), id = UUID()
        let (writer, writerToken) = try launch(fixture, id, mode: "plain")
        defer { if writer.isRunning { try? writerToken.signal(SIGCONT); try? writerToken.signal(SIGKILL) } }
        try await until("installer running") { fixture.has("running") }
        try fixture.mark("return")
        try await until("installer returned") { fixture.has("joined") }
        let host = HostExecutionCoordinator(directory: fixture.registry)
        let primed = clock.now
        let refused = await tryPrivate(host, fixture.other)
        check(refused != "opened" && fixture.phase(id) == "executing", "a different workspace is refused while the update holds the lane: \(refused)")
        let lock = try RegistryLock(fixture.registry)
        try fixture.mark("publish")
        try await until("proof saved") { fixture.proof(id) != nil }
        try writerToken.signal(SIGSTOP)
        lock.release()
        let opened = await tryPrivate(host, fixture.other)
        let gap = clock.now - primed
        check(opened == "opened" && fixture.phase(id) == "finished",
              "the same host opens that workspace from the newly saved proof right away, \(gap) after its refusal: \(opened)")
        try writerToken.signal(SIGCONT)
        try await until("helper finished", seconds: 40) { fixture.has("result") }
        check(fixture.value("result") == "success 21" && fixture.phase(id) == "finished" && !files.fileExists(atPath: fixture.journalURL(id).path),
              "the helper, resumed, reports the update succeeded and leaves no journal: \(fixture.value("result"))")
    }

    // MARK: 3. After real queueing, a lock that outlasts the allowance ends the update on time

    @MainActor private static func queuedDeadline(_ parent: URL) async throws {
        let fixture = try Fixture(parent, "queued-deadline"), id = UUID()
        let coordinator = HostExecutionCoordinator(directory: fixture.registry)
        let job = try await coordinator.admit(operationID: UUID(), conversationID: UUID(), kind: .backgroundJob,
            authorize: { .init(executionRoot: fixture.workspace, conflictRoot: fixture.workspace) }, mayOperate: { true }, wait: false)
        let lane = StagingInstallLane(coordinator: HostExecutionCoordinator(directory: fixture.registry),
                                      workload: .init(inspect: { _ in .ended(evidence: "fixture: nothing was started") }))
        let task = Task { @MainActor () -> String in
            do { return "installed \(try await lane.run(.install, operationID: id, requester: UUID(), resource: fixture.workspace) { 21 })" }
            catch { return StagingInstallLane.describe(error) }
        }
        try await until("update queued behind the running job") { fixture.queued(id) }
        try await Task.sleep(for: .seconds(1))
        let lock = try RegistryLock(fixture.registry)
        let started = clock.now
        lock.release(after: 9)
        let reason = await task.value, elapsed = clock.now - started
        check(elapsed >= .seconds(4) && elapsed < .milliseconds(6500) && reason.contains("did not let go in time") && lock.isHeld,
              "a 9 s lock after a second of real queueing stops the update at \(elapsed), while the lock is still held: \(reason)")
        try await until("lock let go", seconds: 10) { !lock.isHeld }
        let freed = clock.now
        try await until("queue entry withdrawn after the lock let go", seconds: 5) { !fixture.queued(id) }
        check(fixture.phase(id) == nil && !fixture.queued(id), "its queue entry is gone \(clock.now - freed) after the lock let go, and it never held the lane")
        try await coordinator.finish(job, exit: .verified(evidence: "fixture: the running job finished"))
        let opened = await tryPrivate(coordinator, fixture.workspace)
        try await until("journal dropped", seconds: 5) { !files.fileExists(atPath: fixture.journalURL(id).path) }
        check(opened == "opened", "the workspace opens afterwards, and the update left no journal behind: \(opened)")
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        if let spec = ProcessInfo.processInfo.environment[modeKey] { try await child(spec); exit(0) }
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("silkwire-update-proof-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }
        print("Synthetic fixture root: \(root.path)")
        try await liveRecheck(root)
        try await freshProof(root)
        try await queuedDeadline(root)
        print("UpdateHoldsProofTests: \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}

private extension Fixture {
    init(existing root: URL) { self.root = root }
}
