import Foundation
import Darwin

// Silkwire closes while a job runs. The same saved job may carry on once, and only after the old
// run is proved over. The ledger, ownership registry, service and file claims are the real ones;
// "closing" is a copy of their files taken mid-run, opened by a fresh coordinator.
@MainActor private final class Held {
    var entered = 0; private var waiters: [CheckedContinuation<Void, Never>] = []; private var open = false
    func wait() async { entered += 1; if open { return }; await withCheckedContinuation { waiters.append($0) } }
    func release() { open = true; let old = waiters; waiters = []; old.forEach { $0.resume() } }
}
@MainActor private final class Life {
    let folder: URL, coordinator: HostExecutionCoordinator, service: HostBackgroundJobService, gate = Held()
    var ran: [UUID] = [], claimed: [UUID] = []
    private static func storage(_ folder: URL, _ scope: BackgroundWorkScope) async throws -> BackgroundWorkStorageSession {
        try await BackgroundWorkStorageSession.open(directory: folder.appendingPathComponent("ledger"), projectID: scope.projectID, conversationID: scope.conversationID)
    }
    init(_ folder: URL, _ scope: BackgroundWorkScope, proved: Bool = true, provedAfter: (() -> Bool)? = nil, holds: Bool, refuseClaim: Bool = false) async throws {
        self.folder = folder
        let source = folder.appendingPathComponent("source"), gate = self.gate
        final class Box { weak var life: Life? }
        let box = Box()
        coordinator = HostExecutionCoordinator(directory: folder.appendingPathComponent("registry"))
        let execution = HostBackgroundExecution(coordinator: coordinator, resolve: { _ in .init(executionRoot: source, conflictRoot: source) }, cancel: { _ in }, join: { _ in .verified(evidence: "fixture: executor joined") })
        service = try await HostBackgroundJobService.open(storage: Self.storage(folder, scope), execution: execution,
            verifyRecovery: { _ in (provedAfter?() ?? proved) ? .verified(evidence: "fixture: the old run's processes ended") : .unconfirmed(reason: "fixture: can't prove the old run ended") },
            authorize: { _ in true }, execute: { context in
                await MainActor.run { box.life?.ran.append(context.item.id) }
                if holds { await gate.wait() }
                return .completed(checkpoint: "Built.", summary: "Built.")
            }, resumeClaim: { id in if refuseClaim { throw nativeFailure("fixture: its files were taken") }; box.life?.claimed.append(id) })
        box.life = self
    }
    /// Everything on disk as it is right now, as the next opening finds it.
    func closedCopy(_ name: String) throws -> URL {
        let copy = folder.deletingLastPathComponent().appendingPathComponent(name)
        try FileManager.default.copyItem(at: folder, to: copy); return copy
    }
    func end() async { gate.release(); try? await service.shutdown(); await service.joinLocalExecutors() }
}
@main struct JobCarriesOnTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) { checks += 1; if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) } }
        func until(_ predicate: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(15)
            while !predicate() { guard Date() < deadline else { return false }; try? await Task.sleep(for: .milliseconds(10)) }
            return true
        }
        HostBackgroundJobService.resumeWaits = [0, 0.05, 0.05]
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("CarriesOn-" + UUID().uuidString)
        func fresh(_ name: String) throws -> URL {
            let folder = base.appendingPathComponent(name).appendingPathComponent("first")
            for part in ["source", "registry", "ledger"] { try FileManager.default.createDirectory(at: folder.appendingPathComponent(part), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
            return folder
        }
        func scope() -> BackgroundWorkScope { .init(projectID: UUID(), conversationID: UUID(), workspaceID: UUID(), agentID: "codex", sourceRevision: String(repeating: "a", count: 40)) }
        func request(_ scope: BackgroundWorkScope) -> HostJobRequest { .init(operationID: UUID(), scope: scope, workDescription: "Run the Staging build", limits: .init(totalSteps: 2, stepsPerSlice: 1)) }

        // Cut off mid-run: the same job runs again once, from the beginning, and finishes.
        do {
            let s = scope(), job = request(s), first = try await Life(fresh("carries on"), s, holds: true)
            _ = try await first.service.submit(job); _ = await until { first.gate.entered == 1 }
            check(!first.service.mayResume(job.operationID), "a job that is running is never resumed")
            let again = try await Life(first.closedCopy("second"), s, holds: true)
            check(again.service.snapshot(job.operationID)?.state == .needsReview && again.ran.isEmpty, "opening again starts nothing by itself")
            check(again.service.mayResume(job.operationID), "a job cut off by closing may be carried on")
            check(try await again.service.resumeInterrupted(job.operationID), "it carries on once the old run is proved over")
            check([.queued, .running].contains(again.service.snapshot(job.operationID)?.state), "from then on it is waiting or running, never ended in between")
            _ = await until { again.gate.entered == 1 }
            check(again.ran == [job.operationID] && again.claimed == [job.operationID], "the same job ID runs again, with its own file hold back")
            // Cut off a second time: no third run.
            let third = try await Life(again.closedCopy("third"), s, holds: false)
            let more = (try? await third.service.resumeInterrupted(job.operationID)) == true
            check(!third.service.mayResume(job.operationID) && !more && third.ran.isEmpty, "a job cut off twice isn't carried on again")
            again.gate.release()
            check(await until { again.service.snapshot(job.operationID)?.state == .completed }, "the carried-on job finishes as that same job")
            check(again.service.pendingResults.map(\.id) == [job.operationID], "with exactly one result")
            check(try await !again.service.resumeInterrupted(job.operationID), "a finished job never runs again")
            await first.end(); await again.end(); await third.end()
        }
        // After a crash the old compiler may still be finishing: the job waits for it, then carries on.
        do {
            let s = scope(), job = request(s), first = try await Life(fresh("still finishing"), s, holds: true)
            _ = try await first.service.submit(job); _ = await until { first.gate.entered == 1 }
            final class Looks { var count = 0 }
            let looks = Looks()
            let again = try await Life(first.closedCopy("second"), s, provedAfter: { looks.count += 1; return looks.count > 2 }, holds: false)
            check(try await again.service.resumeInterrupted(job.operationID) && looks.count > 2, "it waits until the old run is proved over, then carries on")
            check(await until { again.service.snapshot(job.operationID)?.state == .completed } && again.ran == [job.operationID], "and runs once")
            await first.end(); await again.end()
        }
        // Closing ends what a build started, even in another process group, and nothing else.
        do {
            func alive(_ pid: pid_t) -> Bool { var info = proc_bsdinfo(); let size = Int32(MemoryLayout.size(ofValue: info)); return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size && info.pbi_status != UInt32(SZOMB) }
            func shell(_ script: String, _ file: URL) throws -> Process {
                let process = Process(); process.executableURL = URL(fileURLWithPath: "/bin/bash"); process.arguments = ["-c", script, "x", file.path]; try process.run(); return process
            }
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let file = base.appendingPathComponent("pids"), other = base.appendingPathComponent("other")
            // `set -m` puts each background command in a process group of its own, as Swift's compiler driver does.
            let tree = try shell("set -m; /bin/bash -c '/bin/sleep 300 & echo $! >> \"$1\"; wait' y \"$1\" & echo $! >> \"$1\"; wait", file)
            let bystander = try shell("set -m; /bin/sleep 300 & echo $! >> \"$1\"; wait", other)
            func pids(_ url: URL) -> [pid_t] { ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { pid_t($0) } }
            _ = await until { pids(file).count == 2 && pids(other).count == 1 }
            check(pids(file).count == 2 && pids(file).allSatisfy { alive($0) && getpgid($0) != tree.processIdentifier }, "fixture: a child and grandchild run outside the build's own process group")
            NativeProcess.endDescendants(of: tree.processIdentifier); kill(-tree.processIdentifier, SIGKILL); kill(tree.processIdentifier, SIGKILL)
            check(await until { pids(file).allSatisfy { !alive($0) } }, "closing ends them both")
            check(pids(other).allSatisfy(alive) && bystander.isRunning, "and leaves every other process alone")
            NativeProcess.endDescendants(of: bystander.processIdentifier); kill(bystander.processIdentifier, SIGKILL)
        }
        // The old run can't be proved over: nothing runs and it stays held.
        do {
            let s = scope(), job = request(s), first = try await Life(fresh("unproved"), s, holds: true)
            _ = try await first.service.submit(job); _ = await until { first.gate.entered == 1 }
            let again = try await Life(first.closedCopy("second"), s, proved: false, holds: false)
            let carried = (try? await again.service.resumeInterrupted(job.operationID)) == true
            check(!carried && again.ran.isEmpty && again.claimed.isEmpty, "with no proof the old run ended, nothing runs")
            check(try await again.service.heldPhysicalOperations().count == 1, "and its place stays held")
            await first.end(); await again.end()
        }
        // Its files can't be taken back: nothing runs.
        do {
            let s = scope(), job = request(s), first = try await Life(fresh("files taken"), s, holds: true)
            _ = try await first.service.submit(job); _ = await until { first.gate.entered == 1 }
            let again = try await Life(first.closedCopy("second"), s, holds: false, refuseClaim: true)
            let carried = (try? await again.service.resumeInterrupted(job.operationID)) == true
            try? await Task.sleep(for: .milliseconds(200))
            check(!carried && again.ran.isEmpty, "a job whose files were taken meanwhile doesn't run")
            await first.end(); await again.end()
        }
        // Stop was pressed before closing.
        do {
            let s = scope(), job = request(s), first = try await Life(fresh("stopped"), s, holds: true)
            _ = try await first.service.submit(job); _ = await until { first.gate.entered == 1 }
            first.service.requestStop(job.operationID); _ = try? await first.service.stop(job.operationID)
            let again = try await Life(first.closedCopy("second"), s, holds: false)
            let carried = (try? await again.service.resumeInterrupted(job.operationID)) == true
            check(!again.service.mayResume(job.operationID) && !carried && again.ran.isEmpty, "a stopped job is never carried on")
            await first.end(); await again.end()
        }
        // The real file claims: only this job's own unfinished hold comes back, to the new session.
        do {
            let folder = base.appendingPathComponent("claims"), repository = folder.appendingPathComponent("repository")
            try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
            let before = RepositoryClaims(root: folder.appendingPathComponent("ledger"), session: "before"), after = RepositoryClaims(root: folder.appendingPathComponent("ledger"), session: "after")
            let source = RepositoryClaimSource(repository: "fixture-repository", root: repository.path)
            let task = try before.begin(owner: "codex", folder: "f", title: "Build", paths: ["README.md"], source: source, project: "p", room: "r", roomName: "Room", worker: "agent", taskID: nil)
            let origin = RepositoryClaimFence(task: task.id, generation: task.generation!, worker: "agent"), job = UUID()
            try before.retainJob(origin, id: job)
            check((try? after.resumeJob(UUID())) == nil, "an unknown job holds nothing to take back")
            let early = (try? after.resumeJob(job)) != nil
            check(!early, "while another worker of the same assignment is unfinished, the hold stays where it is")
            try before.complete(origin, status: "review", confirmed: true)
            try after.resumeJob(job)
            let held = try after.tasks().first { $0.workers?["job:" + job.uuidString.lowercased()] != nil }
            check(held?.workers?["job:" + job.uuidString.lowercased()]?.session == "after" && held?.status == "active", "the job's own hold moves to the new session")
            try after.completeJob(job, confirmed: true, status: "review")
            check((try? after.resumeJob(job)) == nil, "a finished hold is never revived")
        }
        print("JobCarriesOnTests: \(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
