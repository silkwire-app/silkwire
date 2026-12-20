import Darwin
import Foundation

// Update holds, round 2: a failed update always gives the exclusive slot back.
// Uses only APIs that already exist on 61d669e, so that build fails these checks by
// behaviour, not by compilation. Synthetic registries, apps and Project folders only.

private typealias Ownership = PhysicalWorkOwnership
private let files = FileManager.default

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); defer { lock.unlock() }; value = true }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

/// A real exclusive flock on the registry's lock file, as another Silkwire process holds it.
private final class RegistryLock: @unchecked Sendable {
    private let fd: Int32
    private let lock = NSLock()
    private var held = true
    init(_ registry: URL) throws {
        fd = open(registry.appendingPathComponent("ownership.lock").path, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { throw nativeFailure("Fixture could not open its lock.") }
        // Silkwire's own short transactions (a status poll) may hold it for a moment.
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
}

@main struct UpdateHoldsReleaseTests {
    @MainActor private static var failed = 0
    @MainActor private static func check(_ condition: Bool, _ message: String) {
        print((condition ? "PASS " : "FAIL ") + message)
        if !condition { failed += 1 }
    }
    private static func directory(_ url: URL) throws -> URL {
        try files.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }
    private static func waitFor(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
        let clock = ContinuousClock(), end = clock.now.advanced(by: .milliseconds(Int(seconds * 1000)))
        while clock.now < end { if condition() { return true }; try? await Task.sleep(for: .milliseconds(25)) }
        return condition()
    }
    /// The saved record, read straight from the file without the registry lock (the lock may be
    /// held on purpose). The ledger is replaced by rename, so a read never sees half a write.
    private static func rawRecord(_ registry: URL, _ id: UUID) -> [String: Any]? {
        guard let data = try? Data(contentsOf: registry.appendingPathComponent("ownership.json")),
              let ledger = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let records = ledger["records"] as? [[String: Any]] else { return nil }
        return records.first { ($0["operationID"] as? String)?.uppercased() == id.uuidString }
    }
    private static func journalURL(_ registry: URL, _ id: UUID) -> URL { registry.appendingPathComponent("staging-install-\(id.uuidString).json") }
    private static func journal(_ registry: URL, _ id: UUID) -> [String: Any]? {
        (try? Data(contentsOf: journalURL(registry, id))).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
    private static func run(_ executable: String, _ args: [String], at path: URL) throws -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.currentDirectoryURL = path
        process.environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0"]
        process.standardOutput = output
        try process.run()
        let result = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw nativeFailure("Fixture process failed: " + executable) }
        return String(decoding: result, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The update helper, as a separate process: its installer fails and returns, its worker is
    /// proved stopped, the parent then holds the registry so the release can't be saved, and the
    /// helper EXITS. Nothing of it survives to retry.
    @MainActor static func helperChild(_ json: String) async {
        guard let data = json.data(using: .utf8), let spec = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let registry = spec["registry"].map(URL.init(fileURLWithPath:)), let sync = spec["sync"].map(URL.init(fileURLWithPath:)),
              let operation = spec["operation"].flatMap(UUID.init(uuidString:)) else { print("CHILD-BAD-SPEC"); exit(3) }
        let lane = StagingInstallLane(coordinator: HostExecutionCoordinator(directory: registry), workload: .init(inspect: { _ in
            // The kernel scan is done: tell the parent, and let it take the registry first.
            files.createFile(atPath: sync.appendingPathComponent("verified").path, contents: nil)
            let end = Date().addingTimeInterval(30)
            while !files.fileExists(atPath: sync.appendingPathComponent("locked").path), Date() < end { usleep(10_000) }
            return .ended(evidence: "fixture: the installer returned and started no process")
        }))
        do {
            _ = try await lane.run(.install, operationID: operation, requester: UUID()) { () throws -> Int in
                throw nativeFailure("Fixture: installer failed and returned.")
            }
            print("CHILD-UNEXPECTED-SUCCESS")
        } catch { print("CHILD-ERROR " + StagingInstallLane.describe(error)) }
        exit(0)
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        if let child = ProcessInfo.processInfo.environment["SILKWIRE_UPDATE_HOLDS_HELPER_CHILD"] { await helperChild(child); return }
        let root = try directory(files.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("silkwire-update-holds-release-" + UUID().uuidString))
        defer { try? files.removeItem(at: root) }
        let library = try directory(root.appendingPathComponent("Library"))
        let clock = ContinuousClock()

        // A committed synthetic Project to open private review workspaces on.
        let grantRoot = try directory(root.appendingPathComponent("Projects"))
        let source = try directory(grantRoot.appendingPathComponent("Example"))
        func git(_ args: [String]) throws -> String {
            try run("/usr/bin/git", ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.com"] + args, at: source)
        }
        _ = try git(["init", "-q"])
        try Data("base\n".utf8).write(to: source.appendingPathComponent("README.md"))
        _ = try git(["add", "README.md"])
        _ = try git(["commit", "-qm", "base"])
        let head = try git(["rev-parse", "HEAD"])
        let grant = NativeProjectFolderGrant(id: "projects", name: "Projects", root: grantRoot)
        /// Opens a private review workspace the way a teammate's begin does (refusing at once,
        /// never waiting), checks it is at the exact head within `within` (4 s: the original
        /// check, on a quiet Mac), and finishes it.
        func beginReview(_ coordinator: HostExecutionCoordinator, _ agent: String, _ reason: String, within: Duration = .seconds(4)) async {
            let room = UUID()
            let workspaces = NativeTrustedWorkspaces(storage: library.appendingPathComponent("Team Workspaces/staging/" + room.uuidString),
                sandbox: WorkspaceEnvironment(staging: true, library: library), ownership: coordinator, conversationID: room,
                verifyPhysicalExit: { _ in .verified(evidence: "fixture: all host Git operations joined") }, receipt: { _, _ in })
            do {
                try workspaces.configure(grants: [grant], trustedIDs: [grant.id])
                let started = clock.now
                let result = try await workspaces.perform(["action": "begin", "folderId": grant.id, "path": "Example", "paths": [agent + "-fixture"]],
                                                          agent: agent, task: "Review the fixture")
                let waited = clock.now - started
                let path = result["worktreePath"] as? String ?? ""
                let actual = path.isEmpty ? nil : try? run("/usr/bin/git", ["rev-parse", "HEAD"], at: URL(fileURLWithPath: path))
                check(result["status"] as? String == "active" && actual == head && waited < within, "a new private workspace opens immediately " + reason + " (\(waited))")
                _ = try await workspaces.perform(["action": "finish", "summary": "Synthetic review finished"], agent: agent, task: "Finish")
            } catch { check(false, "a new private workspace opens immediately " + reason + ": " + StagingInstallLane.describe(error)) }
        }

        /// One begin, as a teammate's: "opened" (then finished), or the refusal they are shown.
        func openOnce(_ coordinator: HostExecutionCoordinator, _ agent: String) async -> String {
            let room = UUID()
            let workspaces = NativeTrustedWorkspaces(storage: library.appendingPathComponent("Team Workspaces/staging/" + room.uuidString),
                sandbox: WorkspaceEnvironment(staging: true, library: library), ownership: coordinator, conversationID: room,
                verifyPhysicalExit: { _ in .verified(evidence: "fixture: all host Git operations joined") }, receipt: { _, _ in })
            do {
                try workspaces.configure(grants: [grant], trustedIDs: [grant.id])
                _ = try await workspaces.perform(["action": "begin", "folderId": grant.id, "path": "Example", "paths": [agent + "-fixture"]],
                                                 agent: agent, task: "Review the fixture")
                _ = try await workspaces.perform(["action": "finish", "summary": "Synthetic review finished"], agent: agent, task: "Finish")
                return "opened"
            } catch { return StagingInstallLane.describe(error) }
        }

        /// The helper proves its install worker stopped, can't save that, then EXITS with the
        /// registry still locked, so its release is unsaved. Returns once the lock is let go.
        func strandedHelper(_ name: String) async throws -> (registry: URL, operation: UUID) {
            let registry = try directory(root.appendingPathComponent(name))
            _ = try Ownership(directory: registry, capacity: HostOwnershipStorage.capacity)
            let sync = try directory(root.appendingPathComponent(name + "-sync"))
            let operation = UUID()
            let child = Process()
            child.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
            var environment = ProcessInfo.processInfo.environment
            environment["SILKWIRE_UPDATE_HOLDS_HELPER_CHILD"] = String(decoding: try JSONSerialization.data(withJSONObject: [
                "registry": registry.path, "sync": sync.path, "operation": operation.uuidString]), as: UTF8.self)
            child.environment = environment
            let output = Pipe(); child.standardOutput = output; child.standardError = output
            try child.run()
            defer { if child.isRunning { child.terminate() } }
            let verified = await waitFor(30) { files.fileExists(atPath: sync.appendingPathComponent("verified").path) }
            check(verified, "the helper's installer returned and its worker was proved stopped")
            let lock = try RegistryLock(registry)
            lock.release(after: 60) // Safety net only; released as soon as the helper has exited.
            files.createFile(atPath: sync.appendingPathComponent("locked").path, contents: nil)
            let exited = await waitFor(45) { !child.isRunning }
            let said = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            print("Helper said: " + said.trimmingCharacters(in: .whitespacesAndNewlines))
            let phase = rawRecord(registry, operation)?["phase"] as? String
            check(exited && lock.isHeld && said.contains("CHILD-ERROR") && phase == "executing",
                  "the helper exited while the registry was still locked, with its release unsaved (saved phase: \(phase ?? "none"))")
            check(journal(registry, operation) != nil, "its install journal is kept, so the release can be finished from it")
            lock.release()
            return (registry, operation)
        }

        // 1. The helper proves its install worker stopped, can't save that, then EXITS. Once the
        //    lock clears, Silkwire frees that exact slot on its own and a new workspace opens: on a
        //    quiet Mac, within the original 4 s.
        do {
            let (registry, operation) = try await strandedHelper("helper-exits")
            // Silkwire, a different process from the helper, opens a workspace: nothing else ran.
            let silkwire = HostExecutionCoordinator(directory: registry)
            await beginReview(silkwire, "codex", "after the helper exited with its release unsaved")
            let after = rawRecord(registry, operation)
            check(after?["phase"] as? String == "finished" && (after?["evidence"] as? String ?? "").contains("fixture: the installer returned"),
                  "that exact slot was released from the helper's own proof: \((after?["evidence"] as? String ?? "none").prefix(160))")
            check(journal(registry, operation) == nil, "and its journal is gone once the release is saved")
        }

        // 1b. The same on a loaded Mac (round 5): Silkwire's scans can't verify the exit for longer
        //     than its quick retries last (10 forced timeouts, as when the scan keeps running out of
        //     time). The first teammate is told the Staging install needs recovery; the
        //     slot then frees itself in the background, with no click, and the next workspace opens.
        //     The 25 s allowance applies to this loaded case only.
        do {
            let (registry, operation) = try await strandedHelper("helper-exits-loaded")
            let forced = StagingInstallWorkload.ForcedTimeouts(10)
            let real = StrandedUpdateRecovery.workload
            StrandedUpdateRecovery.workload = StagingInstallWorkload(forcedTimeouts: forced)
            defer { StrandedUpdateRecovery.workload = real }
            let silkwire = HostExecutionCoordinator(directory: registry)
            let started = clock.now
            let refusal = await openOnce(silkwire, "codex")
            check(refusal.contains("Staging install needs recovery") && refusal.contains("Retry when Silkwire confirms its processes have exited")
                  && rawRecord(registry, operation)?["phase"] as? String == "executing",
                  "on a loaded Mac the first teammate is told which operation needs recovery and when to retry: \(refusal.prefix(240))")
            let freed = await waitFor(25) { rawRecord(registry, operation)?["phase"] as? String == "finished" }
            check(freed && (rawRecord(registry, operation)?["evidence"] as? String ?? "").contains("fixture: the installer returned") && journal(registry, operation) == nil,
                  "the slot then freed itself from the helper's own proof, with no click or new admission (\(clock.now - started) after the first try, \(forced.calls) scans)")
            await beginReview(silkwire, "claude", "on a loaded Mac once the exit is verified", within: .seconds(25) - (clock.now - started))
        }

        // 2. Admission fails after the exclusive slot was reserved (the update is withdrawn just
        //    then and the registry is locked), so it can't be given back at once.
        do {
            let registry = try directory(root.appendingPathComponent("after-reservation"))
            _ = try Ownership(directory: registry, capacity: HostOwnershipStorage.capacity)
            let coordinator = HostExecutionCoordinator(directory: registry)
            let lane = StagingInstallLane(coordinator: coordinator)
            let operation = UUID(), ran = Flag()
            var lock: RegistryLock?
            let mayOperate: @MainActor () -> Bool = {
                if lock == nil, rawRecord(registry, operation)?["phase"] as? String == "reserved" {
                    lock = try? RegistryLock(registry); lock?.release(after: 7); return false
                }
                return lock == nil
            }
            var refusal = ""
            do {
                _ = try await lane.run(.install, operationID: operation, requester: UUID(), mayOperate: mayOperate) { () throws -> Int in ran.set(); return 1 }
            } catch { refusal = StagingInstallLane.describe(error) }
            print("Withdrawn after reservation: " + refusal)
            check(lock != nil && !ran.isSet && !refusal.isEmpty, "the update was withdrawn after its slot was reserved; the installer never ran")
            _ = await waitFor(15) { !(lock?.isHeld ?? false) }
            await beginReview(coordinator, "claude", "after an admission that failed once its slot was reserved")
            check(rawRecord(registry, operation)?["phase"] as? String == "abandoned", "the reserved slot was given back, not left held")
        }

        // 3. The final recheck can't read the registry: the install never starts, the recovery
        //    record (journal) is kept until the release is saved, and the slot comes back.
        do {
            let registry = try directory(root.appendingPathComponent("final-recheck"))
            _ = try Ownership(directory: registry, capacity: HostOwnershipStorage.capacity)
            let coordinator = HostExecutionCoordinator(directory: registry)
            let lane = StagingInstallLane(coordinator: coordinator)
            let operation = UUID(), ran = Flag()
            var lock: RegistryLock?
            // Taken the moment the lane has begun (just before the final recheck), long enough
            // for every retry window to run out.
            let mayOperate: @MainActor () -> Bool = {
                if lock == nil, rawRecord(registry, operation)?["phase"] as? String == "executing" { lock = try? RegistryLock(registry); lock?.release(after: 24) }
                return true
            }
            var refusal = ""
            let started = clock.now
            do {
                _ = try await lane.run(.install, operationID: operation, requester: UUID(), mayOperate: mayOperate) { () throws -> Int in ran.set(); return 1 }
            } catch { refusal = StagingInstallLane.describe(error) }
            print("Final recheck could not read the registry (\(clock.now - started)): " + refusal)
            check(lock != nil && !ran.isSet, "a final recheck that couldn't read the registry never lets the install start")
            check(refusal.contains("couldn't read its work registry") && refusal.contains("Nothing was installed"), "it says so in plain words")
            let kept = journal(registry, operation)
            check(lock?.isHeld == true && kept != nil && kept?["verifiedExit"] != nil, "while the release can't be saved, the journal is kept, recording that nothing ran")
            _ = await waitFor(30) { !(lock?.isHeld ?? false) }
            await beginReview(coordinator, "eve", "after the final recheck failed and the lock cleared")
            check(rawRecord(registry, operation)?["phase"] as? String == "finished" && journal(registry, operation) == nil,
                  "the slot was released with its nothing-ran evidence, and the journal went with it")
        }

        print("UpdateHoldsReleaseTests: \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
