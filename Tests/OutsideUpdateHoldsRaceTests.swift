import Darwin
import Foundation

private typealias Ownership = PhysicalWorkOwnership
private let files = FileManager.default

private struct Fixture {
    let root: URL
    var registry: URL { root.appendingPathComponent("registry") }
    var resource: URL { root.appendingPathComponent("workspace") }

    init(_ parent: URL, _ name: String) throws {
        root = parent.appendingPathComponent(name)
        for directory in [registry, resource] {
            try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        _ = try disk()
    }

    func disk() throws -> Ownership { try Ownership(directory: registry, capacity: HostOwnershipStorage.capacity) }
    @MainActor func coordinator() -> HostExecutionCoordinator { HostExecutionCoordinator(directory: registry) }
    func journal(_ id: UUID) -> URL { registry.appendingPathComponent("staging-install-\(id.uuidString).json") }
    func record(_ id: UUID) -> [String: Any]? { ledger("records").first { $0["operationID"] as? String == id.uuidString } }
    func queued(_ id: UUID) -> Bool { ledger("exclusiveWaiters").contains { $0["operationID"] as? String == id.uuidString } }
    private func ledger(_ key: String) -> [[String: Any]] {
        // For observing a fixture while its lock is deliberately held. The ledger is replaced atomically.
        guard let bytes = try? Data(contentsOf: registry.appendingPathComponent("ownership.json")),
              let json = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else { return [] }
        return json[key] as? [[String: Any]] ?? []
    }
}

private final class RegistryLock: @unchecked Sendable {
    private var fd: Int32
    private let mutex = NSLock()
    private var released: ContinuousClock.Instant?
    var releasedAt: ContinuousClock.Instant? { mutex.lock(); defer { mutex.unlock() }; return released }
    init(_ fixture: Fixture) throws {
        fd = open(fixture.registry.appendingPathComponent("ownership.lock").path, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { throw nativeFailure("Could not open fixture lock.") }
        let stop = ContinuousClock.now.advanced(by: .seconds(2))
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard ContinuousClock.now < stop else { close(fd); throw nativeFailure("Could not take fixture lock.") }
            usleep(2000)
        }
    }
    func unlock() {
        mutex.lock(); defer { mutex.unlock() }
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN); released = ContinuousClock.now; close(fd); fd = -1
    }
    func unlock(after seconds: Double) { DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { self.unlock() } }
    deinit { unlock() }
}

@main struct OutsideUpdateHoldsRaceTests {
    @MainActor private static var failures = 0
    private static let modeKey = "SILKWIRE_OUTSIDE_R2_RACE_CHILD"
    private static let clock = ContinuousClock()
    @MainActor private static var childTokens: [ObjectIdentifier: HostProcessToken] = [:]

    @MainActor private static func check(_ condition: Bool, _ text: String) {
        print((condition ? "PASS " : "FAIL ") + text)
        if !condition { failures += 1 }
    }

    private static func mark(_ root: URL, _ name: String, _ value: String = "") throws {
        try Data(value.utf8).write(to: root.appendingPathComponent(name), options: .atomic)
    }

    private static func has(_ root: URL, _ name: String) -> Bool { files.fileExists(atPath: root.appendingPathComponent(name).path) }

    private static func waitSynchronously(_ root: URL, _ name: String) throws {
        let end = clock.now.advanced(by: .seconds(40))
        while !has(root, name) {
            guard clock.now < end else { throw nativeFailure("Fixture timed out waiting for \(name).") }
            usleep(2000)
        }
    }

    @MainActor private static func until(_ name: String, seconds: Int = 20, _ done: () -> Bool) async throws {
        let end = clock.now.advanced(by: .seconds(seconds))
        while !done() {
            guard clock.now < end else { throw nativeFailure("Fixture timed out waiting for \(name).") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor private static func launch(_ fixture: Fixture, _ id: UUID, mode: String, label: String) throws -> Process {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
        var env = ProcessInfo.processInfo.environment
        env[modeKey] = String(decoding: try JSONEncoder().encode([fixture.root.path, id.uuidString, mode, label]), as: UTF8.self)
        child.environment = env
        let log = fixture.root.appendingPathComponent(label + ".log")
        files.createFile(atPath: log.path, contents: nil)
        let output = try FileHandle(forWritingTo: log)
        child.standardOutput = output
        child.standardError = output
        try child.run()
        childTokens[ObjectIdentifier(child)] = try HostProcessToken.read(child.processIdentifier)
        try output.close()
        return child
    }

    @MainActor private static func stopChild(_ process: Process) {
        if let token = childTokens.removeValue(forKey: ObjectIdentifier(process)), process.isRunning {
            try? token.signal(SIGKILL)
        }
    }

    @MainActor private static func child(_ spec: String) async throws {
        let args = try JSONDecoder().decode([String].self, from: Data(spec.utf8))
        let root = URL(fileURLWithPath: args[0]), id = UUID(uuidString: args[1])!, mode = args[2], label = args[3]
        let registry = root.appendingPathComponent("registry"), resource = root.appendingPathComponent("workspace")
        let coordinator = HostExecutionCoordinator(directory: registry)
        if mode == "peer" {
            try mark(root, label + "-ready")
            try await until("peer barrier") { has(root, "peers-go") }
            let recovered = await StagingInstallLane(coordinator: coordinator).recoverInterrupted()
            let released = recovered.filter { if case .released(let named, _) = $0 { return named == id }; return false }.count
            print("peer released \(released): \(recovered)")
            try mark(root, label + "-result", String(released))
            return
        }
        let lane = StagingInstallLane(coordinator: coordinator, workload: .init(inspect: { _ in
            do {
                try mark(root, label + "-joined")
                try waitSynchronously(root, label + "-publish")
                return .ended(evidence: "Independent fixture: \(label) returned and every worker joined.")
            } catch { return .unprovable(error.localizedDescription) }
        }))
        do {
            let value = try await lane.run(.install, operationID: id, requester: UUID(), resource: resource) { () throws -> Int in
                var worker: Process?
                defer {
                    if let worker {
                        if worker.isRunning { worker.terminate() }
                        worker.waitUntilExit()
                    }
                }
                if mode == "with-worker" {
                    let job = Process()
                    job.executableURL = URL(fileURLWithPath: "/bin/sleep")
                    job.arguments = ["60"]
                    try job.run()
                    worker = job
                    let workerToken = try HostProcessToken.read(job.processIdentifier)
                    try JSONEncoder().encode(workerToken).write(to: root.appendingPathComponent(label + "-worker"), options: .atomic)
                }
                try mark(root, label + "-running")
                try waitSynchronously(root, label + "-return")
                return 21
            }
            try mark(root, label + "-result", "success \(value)")
        } catch {
            try mark(root, label + "-result", StagingInstallLane.describe(error))
        }
    }

    private static func value(_ fixture: Fixture, _ file: String) -> String {
        (try? String(contentsOf: fixture.root.appendingPathComponent(file), encoding: .utf8)) ?? "<missing>"
    }

    private static func proof(_ fixture: Fixture, _ id: UUID) -> String? {
        (try? Data(contentsOf: fixture.journal(id)))
            .flatMap { (try? JSONDecoder().decode(StagingInstallLane.Journal.self, from: $0))?.verifiedExit }
    }

    @MainActor private static func tryPrivate(_ coordinator: HostExecutionCoordinator, _ fixture: Fixture) async -> String {
        do {
            let room = try await coordinator.admit(operationID: UUID(), conversationID: UUID(), kind: .foregroundBuild,
                 authorize: { .init(executionRoot: fixture.resource, conflictRoot: fixture.resource) }, mayOperate: { true }, wait: false)
            try await coordinator.finish(room, exit: .verified(evidence: "fixture: private admission had no executor"))
            return "opened"
        } catch { return StagingInstallLane.describe(error) }
    }

    @MainActor private static func overlap(_ root: URL) async throws -> String {
        let fixture = try Fixture(root, "overlap")
        let a = UUID(), b = UUID()
        let owner = try launch(fixture, a, mode: "with-worker", label: "first")
        defer { stopChild(owner) }
        try await until("first installer active") { has(fixture.root, "first-running") }
        let firstWorker = try JSONDecoder().decode(HostProcessToken.self, from: Data(contentsOf: fixture.root.appendingPathComponent("first-worker")))
        // Prime the private admission recovery throttle before positive proof exists.
        let reviewingHost = fixture.coordinator()
        let earlierRefusal = await tryPrivate(reviewingHost, fixture)
        check(earlierRefusal != "opened" && fixture.record(a)?["phase"] as? String == "executing",
              "private admission stays blocked while the first installer is still running")
        try mark(fixture.root, "first-return")
        try await until("first installer joined") { has(fixture.root, "first-joined") }
        check(StagingInstallLane.liveness(firstWorker) == .gone && proof(fixture, a) == nil,
              "the first install joined its real worker before the positive release proof is published")
        let lock = try RegistryLock(fixture)
        defer { lock.unlock() }
        try mark(fixture.root, "first-publish")
        try await until("first verified certificate") { proof(fixture, a) != nil }
        let donor = proof(fixture, a)!
        let ownerToken = try HostProcessToken.read(owner.processIdentifier)
        try ownerToken.signal(SIGSTOP)
        defer { if owner.isRunning { try? ownerToken.signal(SIGCONT) } }
        check(fixture.record(a)?["phase"] as? String == "executing",
              "the first certificate is durable while the held registry still prevents release")
        lock.unlock()
        let earlyReview = await tryPrivate(reviewingHost, fixture)
        check(earlyReview == "opened", "a new private workspace can use newly saved proof immediately on the same reviewing host: \(earlyReview)")
        if earlyReview != "opened" {
            let peer = try launch(fixture, a, mode: "peer", label: "overlap-peer")
            defer { stopChild(peer) }
            try mark(fixture.root, "peers-go")
            try await until("peer release result") { has(fixture.root, "overlap-peer-result") }
            check(value(fixture, "overlap-peer-result") == "1" && owner.isRunning, "a different process finished the first release while its writer was still alive")
        }

        let next = try launch(fixture, b, mode: "owner", label: "second")
        defer { stopChild(next) }
        try await until("second update runs") { has(fixture.root, "second-running") }
        let before = try Data(contentsOf: fixture.journal(b))
        try ownerToken.signal(SIGCONT)
        try await until("original writer's late cleanup") { has(fixture.root, "first-result") }
        let secondJournal = try? Data(contentsOf: fixture.journal(b))
        let overlapSafe = fixture.record(a)?["phase"] as? String == "finished" && fixture.record(b)?["phase"] as? String == "executing"
        check(overlapSafe && secondJournal == before && value(fixture, "first-result") == "success 21",
              "late cleanup for the first update leaves the successor's exclusive slot and exact journal intact")
        try mark(fixture.root, "second-return"); try mark(fixture.root, "second-publish")
        try await until("second release") { has(fixture.root, "second-result") }
        check(fixture.record(b)?["phase"] as? String == "finished" && !files.fileExists(atPath: fixture.journal(b).path)
              && value(fixture, "second-result") == "success 21",
              "the successor releases exactly its own update and removes exactly its journal")
        return donor
    }

    @MainActor private static func race(_ root: URL) async throws {
        var owningWins = 0, peerWins = 0
        for i in 1...10 {
            let fixture = try Fixture(root, "race-\(i)"), id = UUID()
            let writer = try launch(fixture, id, mode: "owner", label: "writer")
            defer { stopChild(writer) }
            try await until("race writer running") { has(fixture.root, "writer-running") }
            let peerA = try launch(fixture, id, mode: "peer", label: "peer-a")
            let peerB = try launch(fixture, id, mode: "peer", label: "peer-b")
            defer { stopChild(peerA); stopChild(peerB) }
            try await until("both peer processes ready") { has(fixture.root, "peer-a-ready") && has(fixture.root, "peer-b-ready") }
            try mark(fixture.root, "writer-return")
            try await until("race writer joined") { has(fixture.root, "writer-joined") }
            let lock = try RegistryLock(fixture)
            defer { lock.unlock() }
            try mark(fixture.root, "writer-publish")
            try await until("race proof on disk") { proof(fixture, id) != nil }
            let heldWhileLocked = fixture.record(id)?["phase"] as? String == "executing"
            try mark(fixture.root, "peers-go")
            // Rotate the start order while all three contend for the same real lock inode.
            try await Task.sleep(for: .milliseconds(i * 3))
            lock.unlock()
            try await until("all three finishers report") {
                ["writer", "peer-a", "peer-b"].allSatisfy { has(fixture.root, $0 + "-result") }
            }
            let peerCount = ["peer-a", "peer-b"].compactMap { Int(value(fixture, $0 + "-result")) }.reduce(0, +)
            let record = fixture.record(id)
            let byPeer = (record?["evidence"] as? String ?? "").contains("saved it later from that evidence")
            if byPeer { peerWins += 1 } else { owningWins += 1 }
            let exactEvidence = (record?["evidence"] as? String ?? "").contains(id.uuidString)
            check(heldWhileLocked && value(fixture, "writer-result") == "success 21" && peerCount == (byPeer ? 1 : 0)
                  && record?["phase"] as? String == "finished" && exactEvidence && !files.fileExists(atPath: fixture.journal(id).path),
                  "race \(i): three competing processes, one durable release, peer wins \(peerCount), exact tombstone retained")
        }
        print("Race totals: writing helper won \(owningWins), external peer won \(peerWins).")
    }

    @MainActor private static func proofBoundary(_ root: URL, donor: String) async throws {
        for variant in ["missing-journal", "missing-proof", "incomplete-lineage", "wrong-owner", "empty-proof", "foreign-proof", "bootless-proof"] {
            let fixture = try Fixture(root, variant), id = UUID()
            let writer = try launch(fixture, id, mode: "with-worker", label: "writer")
            defer { stopChild(writer) }
            try await until("genuine worker started") { has(fixture.root, "writer-running") }
            let token = try JSONDecoder().decode(HostProcessToken.self, from: Data(contentsOf: fixture.root.appendingPathComponent("writer-worker")))
            defer { try? token.signal(SIGKILL) }
            let journalURL = fixture.journal(id)
            var journal = try JSONDecoder().decode(StagingInstallLane.Journal.self, from: Data(contentsOf: journalURL))
            let matchingButUnfinished = journal
            let baseline = await StagingInstallLane(coordinator: fixture.coordinator()).recoverInterrupted()
            let heldWithLiveWriter = fixture.record(id)?["phase"] as? String == "executing" && journal.verifiedExit == nil
            if variant == "missing-journal" {
                try files.moveItem(at: journalURL, to: fixture.root.appendingPathComponent("withheld-journal"))
            } else {
                switch variant {
                case "missing-proof": break
                case "incomplete-lineage": journal.lineage = nil; journal.verifiedExit = donor
                case "wrong-owner": journal = .init(operationID: id, action: .install, host: try HostProcessToken.read(getpid()),
                                                     createdAt: journal.createdAt, lineage: journal.lineage, verifiedExit: donor)
                case "empty-proof": journal.verifiedExit = ""
                case "foreign-proof": journal.verifiedExit = donor
                case "bootless-proof": journal.bootSession = nil; journal.verifiedExit = donor
                default: break
                }
                try StagingInstallLane.save(journal, in: fixture.registry, replacing: true)
            }
            stopChild(writer)
            try await until("writer killed while worker remained") { !writer.isRunning }
            let recovered = await StagingInstallLane(coordinator: fixture.coordinator()).recoverInterrupted()
            let workerIsLive = StagingInstallLane.liveness(token) == .alive
            let stillHeld = fixture.record(id)?["phase"] as? String == "executing"
            print("Proof variant \(variant): writer dead, worker alive \(workerIsLive), recovery \(recovered)")
            check(heldWithLiveWriter && !baseline.isEmpty && workerIsLive && stillHeld,
                  "\(variant): recovery refuses release while the install worker survives its helper")
            // A genuine kernel proof after the orphan exits is a separate recovery path.
            // Restore the exact original journal only if it was still held and test that path.
            if stillHeld {
                try token.signal(SIGKILL)
                try await until("orphan's exact identity exited") { StagingInstallLane.liveness(token) != .alive }
                try StagingInstallLane.save(matchingButUnfinished, in: fixture.registry,
                                             replacing: files.fileExists(atPath: journalURL.path))
                let clean = await StagingInstallLane(coordinator: fixture.coordinator()).recoverInterrupted()
                check(fixture.record(id)?["phase"] as? String == "finished" && !clean.isEmpty && !files.fileExists(atPath: journalURL.path),
                      "\(variant): the exact job releases once its genuine exit can be proved")
            }
        }
    }

    @MainActor private static func deadlines(_ root: URL) async throws {
        for blocksOnLock in [false, true] {
            let fixture = try Fixture(root, blocksOnLock ? "queue-timeout" : "real-work"), id = UUID()
            let coordinator = fixture.coordinator()
            let originalJob = try await coordinator.admit(operationID: UUID(), conversationID: UUID(), kind: .backgroundJob,
                authorize: { .init(executionRoot: fixture.resource, conflictRoot: fixture.resource) }, mayOperate: { true }, wait: false)
            let lane = StagingInstallLane(coordinator: fixture.coordinator(), workload: .init(inspect: { _ in .ended(evidence: "fixture: no child was started") }))
            let task = Task { @MainActor () -> String in
                do {
                    let completed = try await lane.run(.install, operationID: id, requester: UUID(), resource: fixture.resource) { 21 }
                    return "installed \(completed)"
                } catch { return StagingInstallLane.describe(error) }
            }
            defer { task.cancel() }
            try await until("real queued update") { fixture.queued(id) }
            if blocksOnLock {
                let lock = try RegistryLock(fixture)
                defer { lock.unlock() }
                let started = clock.now
                lock.unlock(after: 7.5)
                let reason = await task.value, elapsed = clock.now - started
                check(elapsed >= .seconds(4) && elapsed < .milliseconds(6500) && reason.contains("did not let go in time"),
                      "five-second deadline after real queueing: returned at \(elapsed) with \(reason)")
                // Preserve the update deadline; cleanup has a separate fixed budget from actual unlock.
                try await until("fixture lock actually released", seconds: 10) { lock.releasedAt != nil }
                let releasedAt = lock.releasedAt!
                let cleanupDeadline = releasedAt.advanced(by: .seconds(5))
                while (fixture.queued(id) || fixture.record(id) != nil) && clock.now < cleanupDeadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                let cleanupElapsed = clock.now - releasedAt
                check(!fixture.queued(id) && fixture.record(id) == nil && clock.now < cleanupDeadline,
                      "timed-out queued update leaves no waiter or held record within 5 s of actual registry unlock: \(cleanupElapsed)")
                let review = await tryPrivate(coordinator, fixture)
                // Release the original job before using its same synthetic workspace path for the private check.
                try await coordinator.finish(originalJob, exit: .verified(evidence: "fixture: original job finished"))
                let after = await tryPrivate(coordinator, fixture)
                check(after == "opened" && !review.contains("exclusive operation"), "private admission is available after the timed-out update: \(after)")
            } else {
                try await Task.sleep(for: .seconds(6))
                let queuedAfterSix = fixture.queued(id) && fixture.record(id) == nil
                let lock = try RegistryLock(fixture)
                defer { lock.unlock() }
                lock.unlock(after: 0.65)
                try await coordinator.finish(originalJob, exit: .verified(evidence: "fixture: original job finished"))
                let result = await task.value
                check(queuedAfterSix && result == "installed 21", "six seconds waiting for real work preserve the lock allowance and the update proceeds: \(result)")
            }
        }
        let fixture = try Fixture(root, "twelve-second-release"), id = UUID()
        let writer = try launch(fixture, id, mode: "owner", label: "writer")
        defer { stopChild(writer) }
        try await until("12 s fixture body running") { has(fixture.root, "writer-running") }
        try mark(fixture.root, "writer-return")
        try await until("12 s fixture body joined") { has(fixture.root, "writer-joined") }
        let lock = try RegistryLock(fixture)
        defer { lock.unlock() }
        let started = clock.now
        try mark(fixture.root, "writer-publish")
        try await until("release retry budget", seconds: 18) { has(fixture.root, "writer-result") }
        let elapsed = clock.now - started
        check(elapsed >= .seconds(11) && elapsed < .seconds(14) && proof(fixture, id) != nil
              && fixture.record(id)?["phase"] as? String == "executing",
              "release retried for about 12 s and handed off with durable proof and the exact record still held: \(elapsed)")
        try await until("release writer exited") { !writer.isRunning }
        lock.unlock()
        let path = await tryPrivate(fixture.coordinator(), fixture)
        check(path == "opened" && fixture.record(id)?["phase"] as? String == "finished"
              && !files.fileExists(atPath: fixture.journal(id).path),
              "after the 12 s handoff, a fresh private admission finishes the saved release without manual cleanup: \(path)")
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        if let spec = ProcessInfo.processInfo.environment[modeKey] { try await child(spec); return }
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("silkwire-independent-r2-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }
        let donor = try await overlap(root)
        try await race(root)
        try await proofBoundary(root, donor: donor)
        try await deadlines(root)
        print("OutsideUpdateHoldsRaceTests: \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
