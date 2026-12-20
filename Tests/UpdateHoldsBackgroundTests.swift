import Darwin
import Foundation

// Update holds, round 5: when recovery keeps an update's slot because it couldn't verify the
// exit, Silkwire keeps re-checking in the background (one re-check per held update, with backoff)
// and frees the slot on its own once the exit is verified: no click, no new admission. A process
// the scan positively identifies holds the slot at once, without quick retries, and the slot is
// freed on its own once it exits; an ambiguous one keeps holding too. People are told plainly:
// "Waiting to confirm the last update finished", or that it is still running.
//
// Uses only APIs that already exist on cb36704 (StrandedUpdateRecovery.workload,
// StagingInstallWorkload.ForcedTimeouts, the coordinator's refusal text, the update gate's
// blocker panel), so that build fails these checks by behaviour, not by compilation.
// Synthetic registries, apps and Project folders only.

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
    /// The saved record, read straight from the file (never takes the registry lock).
    func record(_ id: UUID) -> [String: Any]? {
        guard let data = try? Data(contentsOf: registry.appendingPathComponent("ownership.json")),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let records = json["records"] as? [[String: Any]] else { return nil }
        return records.first { ($0["operationID"] as? String)?.uppercased() == id.uuidString }
    }
    func phase(_ id: UUID) -> String? { record(id)?["phase"] as? String }
    func has(_ name: String) -> Bool { files.fileExists(atPath: root.appendingPathComponent(name).path) }
    func mark(_ name: String) throws { try Data().write(to: root.appendingPathComponent(name), options: .atomic) }
}

@main struct UpdateHoldsBackgroundTests {
    @MainActor private static var failed = 0
    private static let modeKey = "SILKWIRE_UPDATE_BACKGROUND_CHILD"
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
    /// Waits up to `seconds` for `done`, touching nothing (no admission, no recovery call).
    @MainActor private static func watch(_ seconds: Double, _ done: () -> Bool) async -> Bool {
        let end = clock.now.advanced(by: .milliseconds(Int(seconds * 1000)))
        while clock.now < end { if done() { return true }; try? await Task.sleep(for: .milliseconds(50)) }
        return done()
    }
    private static func seconds(_ d: Duration) -> String {
        String(format: "%.2f", Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18)
    }
    /// The longest main-thread gap while `body` runs (a 10 ms ticker).
    @MainActor private static func responsiveness<T>(_ body: () async throws -> T) async rethrows -> (T, Duration) {
        var longest = Duration.zero, last = clock.now, ticking = true
        let ticker = Task { @MainActor in
            while ticking { try? await Task.sleep(for: .milliseconds(10)); let now = clock.now; longest = max(longest, now - last); last = now }
        }
        let value = try await body()
        ticking = false; await ticker.value
        return (value, longest)
    }

    // MARK: Child: an update helper that proves its exit, then is killed before it can save the release

    @MainActor private static func child(_ spec: String) async throws {
        let args = try JSONDecoder().decode([String].self, from: Data(spec.utf8))
        let fixture = Fixture(existing: URL(fileURLWithPath: args[0])), id = UUID(uuidString: args[1])!, mode = args[2]
        let lane = StagingInstallLane(coordinator: HostExecutionCoordinator(directory: fixture.registry), workload: .init(inspect: { _ in
            try? fixture.mark("joined")
            while !fixture.has("publish") { usleep(2_000) }
            return .ended(evidence: "Fixture helper: its own check says every worker ended.")
        }))
        _ = try? await lane.run(.install, operationID: id, requester: UUID(), resource: fixture.workspace) { () throws -> Int in
            var survivor: pid_t?
            if mode == "worker" {
                // Started and never waited for: it outlives the helper as the installer's child.
                let worker = Process()
                worker.executableURL = URL(fileURLWithPath: "/bin/sleep")
                worker.arguments = ["120"]
                try worker.run()
                survivor = worker.processIdentifier
            } else if mode == "orphan" {
                // Started through a shell that exits at once, with an empty environment: no tag and
                // no living parent link it to the installer, so it only MAY be the installer's.
                let shell = Process(), output = Pipe()
                shell.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                shell.arguments = ["-i", "/bin/sh", "-c", "/bin/sleep 120 </dev/null >/dev/null 2>&1 & echo $!"]
                shell.standardOutput = output
                try shell.run()
                let said = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                shell.waitUntilExit()
                survivor = pid_t(said.trimmingCharacters(in: .whitespacesAndNewlines))
                // `$!` names the forked shell before it has exec'd /bin/sleep, and exec gives the
                // process a new identity version: read its token only once it IS /bin/sleep.
                if let pid = survivor {
                    var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
                    var tries = 0
                    while tries < 400, !(proc_pidpath(pid, &path, UInt32(path.count)) > 0 && String(cString: path) == "/bin/sleep") { tries += 1; usleep(5_000) }
                }
            }
            if let survivor {
                try JSONEncoder().encode(try HostProcessToken.read(survivor)).write(to: fixture.root.appendingPathComponent("worker"), options: .atomic)
            }
            try fixture.mark("running")
            return 21
        }
    }
    /// A held update whose helper saved bound exit proof and was then killed with its release
    /// unsaved (the registry was locked). Returns the surviving process's identity in "worker"
    /// and "orphan" modes.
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
        return mode == "plain" ? nil : try JSONDecoder().decode(HostProcessToken.self, from: Data(contentsOf: fixture.root.appendingPathComponent("worker")))
    }
    /// Ends a fixture's surviving /bin/sleep, after confirming that is what the token names.
    private static func end(_ token: HostProcessToken) {
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(token.pid, &path, UInt32(path.count)) > 0, String(cString: path) == "/bin/sleep" else { return }
        try? token.signal(SIGKILL)
    }
    @MainActor private static func tryPrivate(_ coordinator: HostExecutionCoordinator, _ workspace: URL) async -> String {
        do {
            let room = try await coordinator.admit(operationID: UUID(), conversationID: UUID(), kind: .foregroundBuild,
                authorize: { .init(executionRoot: workspace, conflictRoot: workspace) }, mayOperate: { true }, wait: false)
            try await coordinator.finish(room, exit: .verified(evidence: "fixture: private admission had no executor"))
            return "opened"
        } catch { return StagingInstallLane.describe(error) }
    }
    @MainActor private static func counting(_ timeouts: Int) -> StagingInstallWorkload.ForcedTimeouts {
        let forced = StagingInstallWorkload.ForcedTimeouts(timeouts)
        StrandedUpdateRecovery.workload = StagingInstallWorkload(forcedTimeouts: forced)
        return forced
    }
    /// What the coordinator tells people about the update holding its slot.
    @MainActor private static func told(_ coordinator: HostExecutionCoordinator) async -> String {
        guard let state = try? await coordinator.admissionState() else { return "" }
        return coordinator.updateHoldReason(state) ?? ""
    }

    // MARK: A teammate's private review workspace, opened the way their begin does

    private struct Review {
        let library: URL, grant: NativeProjectFolderGrant
        init(_ root: URL) throws {
            library = root.appendingPathComponent("Library")
            let grantRoot = root.appendingPathComponent("Projects"), source = grantRoot.appendingPathComponent("Example")
            try files.createDirectory(at: library, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try files.createDirectory(at: source, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            for args in [["init", "-q"], ["add", "README.md"], ["commit", "-qm", "base"]] {
                if args[0] == "add" { try Data("base\n".utf8).write(to: source.appendingPathComponent("README.md")) }
                let git = Process()
                git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                git.arguments = ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.com"] + args
                git.currentDirectoryURL = source
                git.environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0"]
                git.standardOutput = FileHandle.nullDevice; git.standardError = FileHandle.nullDevice
                try git.run(); git.waitUntilExit()
                guard git.terminationStatus == 0 else { throw nativeFailure("Fixture git failed") }
            }
            grant = NativeProjectFolderGrant(id: "projects", name: "Projects", root: grantRoot)
        }
        /// "opened", or the refusal the teammate is shown.
        @MainActor func begin(_ coordinator: HostExecutionCoordinator, _ agent: String) async -> String {
            let room = UUID()
            let workspaces = NativeTrustedWorkspaces(storage: library.appendingPathComponent("Team Workspaces/staging/" + room.uuidString),
                sandbox: WorkspaceEnvironment(staging: true, library: library), ownership: coordinator, conversationID: room,
                verifyPhysicalExit: { _ in .verified(evidence: "fixture: all host Git operations joined") }, receipt: { _, _ in })
            do {
                try workspaces.configure(grants: [grant], trustedIDs: [grant.id])
                let result = try await workspaces.perform(["action": "begin", "folderId": grant.id, "path": "Example", "paths": [agent + "-fixture"]],
                                                          agent: agent, task: "Review the fixture")
                guard result["status"] as? String == "active" else { return "not active: \(result)" }
                _ = try await workspaces.perform(["action": "finish", "summary": "Synthetic review finished"], agent: agent, task: "Finish")
                return "opened"
            } catch { return StagingInstallLane.describe(error) }
        }
    }

    // 1. (a) Sustained load: the scan can't verify the exit for a long while (forced timeouts, as
    //    on a busy Mac). The slot stays held and people are told "Waiting to confirm the last update
    //    finished"; ONE background re-check keeps checking with backoff, the 5 s lock limit holds and
    //    the app stays responsive; once the load eases it frees the slot on its own.
    @MainActor private static func sustainedLoad(_ root: URL) async throws {
        let fixture = try Fixture(root, "sustained"), id = UUID(), review = try Review(fixture.root)
        _ = try await stranded(fixture, id)
        let forced = counting(1_000_000)
        let a = HostExecutionCoordinator(directory: fixture.registry), b = HostExecutionCoordinator(directory: fixture.registry)
        let window = StagingInstallLane(coordinator: b, workload: StrandedUpdateRecovery.workload)
        // A teammate's begin, another teammate's admission and the update window, all at once.
        let (answers, firstGap) = await responsiveness { () async -> (String, String, [UpdateBlocker]?) in
            async let teammate = review.begin(a, "codex")
            async let other = tryPrivate(b, fixture.other(1))
            async let shown = try? StagingUpdateGate.blockers(window)
            return await (teammate, other, shown)
        }
        let refusal = answers.0, panel = answers.2.map { UpdateBlockerPanel(blockers: $0, canStop: false) }
        let firstScans = forced.calls
        check(refusal != "opened" && answers.1 != "opened" && fixture.phase(id) == "executing", "under sustained load the slot stays held: \(refusal.prefix(120))")
        check(refusal.contains("Waiting to confirm the last update finished") && refusal.contains("ran out of time"),
              "the teammate is told plainly, with the reason: \(refusal.prefix(320))")
        let blocker = panel?.blockers.first { $0.operationID == id }
        check(panel?.heading == "Waiting to confirm the last update finished." && (blocker?.reason.contains("Waiting to confirm the last update finished") ?? false),
              "the update window says the same: \(panel?.heading ?? "no panel") / \((blocker?.line ?? "").prefix(200))")
        check((await told(a)).hasPrefix("Waiting to confirm the last update finished"), "so does every later refusal: \((await told(a)).prefix(120))")

        // The background re-check, with nobody asking: held throughout, one shared re-check, backoff.
        var everReleased = false
        let holdStarted = clock.now
        let attempt = StagingInstallLane(coordinator: HostExecutionCoordinator(directory: fixture.registry), workload: StrandedUpdateRecovery.workload)
        let ((attemptGaveUp, lockedFor), holdGap) = try await responsiveness { () async throws -> (Bool, Duration) in
            try await Task.sleep(for: .seconds(2))
            let lock = try RegistryLock(fixture.registry)
            lock.release(after: 7)
            // An update attempt while a background check waits on the locked registry: its own
            // 5 s lock allowance still bounds it.
            try await Task.sleep(for: .milliseconds(1500))
            let started = clock.now
            let results = await HostRegistryLock.$deadline.withValue(RegistryLockDeadline()) { await attempt.recoverInterrupted() }
            let took = clock.now - started
            _ = await watch(10.5) { everReleased = everReleased || fixture.phase(id) != "executing"; return false }
            return (results.isEmpty && attempt.lastRecoveryFailure != nil, took)
        }
        let rechecks = forced.calls - firstScans, held = seconds(clock.now - holdStarted)
        check(!everReleased && fixture.phase(id) == "executing", "the slot stayed held for the whole \(held) s while the exit couldn't be verified")
        check(rechecks >= 2 && rechecks <= 4,
              "Silkwire re-checked on its own in the background, with backoff, once for the held update, not once per caller: \(rechecks) scans in \(held) s after the first \(firstScans)")
        check(attemptGaveUp && lockedFor < .milliseconds(5600),
              "with the registry locked while the background waits on it, an update attempt still gives up within its 5 s lock allowance (\(seconds(lockedFor)) s)")
        check(max(firstGap, holdGap) < .milliseconds(250), "the main thread never stalled more than 250 ms (longest \(seconds(max(firstGap, holdGap))) s)")

        // The load eases: the next background check verifies the exit and frees the slot itself.
        forced.set(remaining: 0)
        let eased = clock.now
        let freed = await watch(25) { fixture.phase(id) == "finished" }
        let took = clock.now - eased
        let evidence = fixture.record(id)?["evidence"] as? String ?? ""
        check(freed && !files.fileExists(atPath: fixture.journalURL(id).path) && evidence.contains("Fixture helper"),
              "once the load eased, the slot freed itself from the install's own proof, with no click or new admission (\(seconds(took)) s): \(evidence.prefix(120))")
        check(await review.begin(a, "claude") == "opened", "and the next teammate's workspace opens")
    }

    // 2. (a) The same with real load: synthetic process churn while the slot is held; once the
    //    churn stops, the slot frees itself. A release while churning is fine only from a scan
    //    that verified the exit.
    @MainActor private static func realLoad(_ root: URL) async throws {
        let fixture = try Fixture(root, "real-load"), id = UUID()
        _ = try await stranded(fixture, id)
        _ = counting(0)
        let loops = try (0..<8).map { _ -> Process in
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "end=$(( $(date +%s) + 60 )); while [ $(date +%s) -lt $end ]; do /usr/bin/true; /bin/sh -c /usr/bin/true; done"]
            try p.run(); return p
        }
        defer { for p in loops where p.isRunning { p.terminate() } }
        let coordinator = HostExecutionCoordinator(directory: fixture.registry)
        let ((answer, during), gap) = await responsiveness { () async -> (String, String) in
            let answer = await tryPrivate(coordinator, fixture.other(1))
            let during = await told(coordinator)
            _ = await watch(15) { false }
            return (answer, during)
        }
        let heldUnderLoad = answer != "opened" && fixture.phase(id) == "executing"
        for p in loops where p.isRunning { p.terminate() }
        let stopped = clock.now
        print("Under churn: \(answer.prefix(80)); told: \(during.prefix(200)); phase after 15 s: \(fixture.phase(id) ?? "none")")
        check(gap < .milliseconds(250), "the main thread never stalled more than 250 ms under churn (longest \(seconds(gap)) s)")
        if heldUnderLoad {
            check(during.hasPrefix("Waiting to confirm the last update finished"), "under churn, people are told Silkwire is waiting to confirm: \(during.prefix(200))")
            let freed = await watch(30) { fixture.phase(id) == "finished" }
            check(freed && (fixture.record(id)?["evidence"] as? String ?? "").contains("Fixture helper"),
                  "once the churn stopped, the slot freed itself from proof with no click or new admission (\(seconds(clock.now - stopped)) s)")
        } else {
            check(fixture.phase(id) == "finished" && (fixture.record(id)?["evidence"] as? String ?? "").contains("Fixture helper"),
                  "a scan verified the exit despite the churn, and the slot was released from that proof")
        }
    }

    // 3. (b) A positively identified live worker holds the slot at once (one scan, no quick
    //    retries), is named as still running, never frees early, and frees on its own once it exits.
    @MainActor private static func liveWorker(_ root: URL) async throws {
        let fixture = try Fixture(root, "live-worker"), id = UUID()
        let worker = try await stranded(fixture, id, mode: "worker")!
        defer { end(worker) }
        let scans = counting(0)
        let coordinator = HostExecutionCoordinator(directory: fixture.registry)
        let started = clock.now
        let refused = await tryPrivate(coordinator, fixture.other(1))
        let took = clock.now - started
        let firstScans = scans.calls
        check(refused != "opened" && fixture.phase(id) == "executing" && StagingInstallLane.liveness(worker) == .alive,
              "with the installer's worker alive, the slot is held: \(refused.prefix(100))")
        check(firstScans == 1 && took < .seconds(3), "it is held at once: \(firstScans) scan, \(seconds(took)) s, no quick retries")
        let said = await told(coordinator)
        check(said.hasPrefix("The last update is still running") && said.contains("was started by the installer") && !said.contains("Waiting to confirm"),
              "people are told it is still running, and by what: \(said.prefix(240))")
        let panel = UpdateBlockerPanel(blockers: try await StagingUpdateGate.blockers(StagingInstallLane(coordinator: coordinator, workload: StrandedUpdateRecovery.workload)), canStop: false)
        check(panel.heading == "The last update is still running.", "the update window says so: \(panel.heading)")
        var early = false
        _ = await watch(9) { early = early || fixture.phase(id) != "executing"; return false }
        check(!early && fixture.phase(id) == "executing" && StagingInstallLane.liveness(worker) == .alive && scans.calls > firstScans + 1,
              "re-checked in the background (\(scans.calls - firstScans) scans in all), it never freed while the worker ran")
        try worker.signal(SIGKILL)
        try await until("worker gone") { StagingInstallLane.liveness(worker) != .alive }
        let exited = clock.now
        let freed = await watch(25) { fixture.phase(id) == "finished" }
        check(freed && !files.fileExists(atPath: fixture.journalURL(id).path),
              "once the worker exited, the slot freed itself with no click or new admission (\(seconds(clock.now - exited)) s)")
    }

    // 4. Ambiguous: a process that may be the installer's (an untagged orphan it may have started)
    //    keeps holding, at once and without retries, and the slot frees itself once it exits.
    @MainActor private static func ambiguous(_ root: URL) async throws {
        let fixture = try Fixture(root, "ambiguous"), id = UUID()
        let orphan = try await stranded(fixture, id, mode: "orphan")!
        defer { end(orphan) }
        let scans = counting(0)
        let coordinator = HostExecutionCoordinator(directory: fixture.registry)
        let started = clock.now
        let refused = await tryPrivate(coordinator, fixture.other(1))
        let took = clock.now - started
        let firstScans = scans.calls
        let said = await told(coordinator)
        check(refused != "opened" && fixture.phase(id) == "executing" && StagingInstallLane.liveness(orphan) == .alive,
              "a process that may be the installer's keeps the slot held: \(said.prefix(240))")
        check(firstScans == 1 && took < .seconds(3), "held at once: \(firstScans) scan, \(seconds(took)) s, not ~10 s of retries")
        check(said.hasPrefix("The last update may still be running") && said.contains("may be the installer's"),
              "people are told it may still be running, and why: \(said.prefix(200))")
        var early = false
        _ = await watch(6) { early = early || fixture.phase(id) != "executing"; return false }
        check(!early && fixture.phase(id) == "executing", "it never freed while that process ran")
        end(orphan)
        try await until("orphan gone") { StagingInstallLane.liveness(orphan) != .alive }
        let exited = clock.now
        let freed = await watch(25) { fixture.phase(id) == "finished" }
        check(freed, "once it exited, the slot freed itself with no click or new admission (\(seconds(clock.now - exited)) s)")
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        if let spec = ProcessInfo.processInfo.environment[modeKey] { try await child(spec); exit(0) }
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("silkwire-update-background-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }
        print("Synthetic fixture root: \(root.path)")
        try await sustainedLoad(root)
        try await realLoad(root)
        try await liveWorker(root)
        try await ambiguous(root)
        print("UpdateHoldsBackgroundTests: \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
