import Foundation
import CryptoKit

enum HostJobState: String, Codable, Sendable { case queued, running, stopping, completed, failed, needsReview }
struct HostJobRequest: Codable, Sendable {
    let operationID: UUID
    let scope: BackgroundWorkScope
    let workDescription: String // bounded by runner to 240 UTF-8 bytes
    let limits: BackgroundWorkLimits
}
struct HostJobSnapshot: Sendable, Equatable {
    let jobID: UUID
    let originatingConversationID: UUID
    let revision: UInt64
    let state: HostJobState
    let progress: String
    let note: String
    let pendingOperationID: UUID?
    let completionID: UUID?
    let resultID: UUID?
    let resultAcknowledged: Bool
}
struct HostJobStopAcknowledgement: Sendable { let jobID: UUID; let stopRequested: Bool }

/// Production caller adapter around the durable runner. No turn or observer owns
/// execution. Host adapters supply grants, execution and independent join evidence.
@MainActor final class HostBackgroundJobService: BackgroundJobHost {
    var physicalCoordinator: HostExecutionCoordinator { execution.coordinator }
    static let contractVersion = 1
    static let maximumQueuedJobs = 64
    private let recovery: BackgroundJobHostRecovery
    private let runner: BackgroundWorkRunner
    private let execution: HostBackgroundExecution
    private let authorize: BackgroundWorkEngine.Authorize
    private var pump: Task<Void, Never>?
    private var observers: [UUID: AsyncStream<HostJobSnapshot>.Continuation] = [:]
    private var accepting = 0
    private let retainClaim: (HostJobRequest) throws -> Void
    private let resumeClaim: (UUID) throws -> Void
    /// Interrupted jobs proved ended and waiting for the pump to run them again.
    private var resuming: Set<UUID> = []
    private let stopClaim: (UUID) throws -> Void
    private let undispatchedStop: (UUID) throws -> Void
    private var closed = false
    private init(runner: BackgroundWorkRunner, execution: HostBackgroundExecution, verifyRecovery: @escaping BackgroundJobHostRecovery.Verify, authorize: @escaping BackgroundWorkEngine.Authorize, retainClaim: @escaping (HostJobRequest) throws -> Void, resumeClaim: @escaping (UUID) throws -> Void, stopClaim: @escaping (UUID) throws -> Void, undispatchedStop: @escaping (UUID) throws -> Void) {
        self.retainClaim = retainClaim; self.resumeClaim = resumeClaim; self.stopClaim = stopClaim; self.undispatchedStop = undispatchedStop
        recovery = BackgroundJobHostRecovery(coordinator: execution.coordinator, verify: verifyRecovery)
        self.runner = runner; self.execution = execution; self.authorize = authorize
        runner.onChange = { [weak self] in self?.changed() }
    }
    static func open(storage: BackgroundWorkStorageSession, execution: HostBackgroundExecution,
                     verifyRecovery: @escaping BackgroundJobHostRecovery.Verify = { _ in .unconfirmed(reason: "No independent host physical-exit verifier is configured; ownership remains held.") },
                     authorize: @escaping BackgroundWorkEngine.Authorize,
                     execute: @escaping BackgroundWorkEngine.Execute, retainClaim: @escaping (HostJobRequest) throws -> Void = { _ in }, resumeClaim: @escaping (UUID) throws -> Void = { _ in }, stopClaim: @escaping (UUID) throws -> Void = { _ in }, undispatchedStop: @escaping (UUID) throws -> Void = { _ in }) async throws -> HostBackgroundJobService {
        let runner = try await BackgroundWorkRunner.open(storage: storage, maxConcurrent: 1, hostExecution: execution, authorize: authorize, execute: execute)
        // Restored items are paused, never scheduled here. The room may ask for one that closing
        // Silkwire cut off to be carried on (resumeInterrupted); nothing else ever runs again.
        return HostBackgroundJobService(runner: runner, execution: execution, verifyRecovery: verifyRecovery, authorize: authorize, retainClaim:retainClaim, resumeClaim:resumeClaim, stopClaim:stopClaim, undispatchedStop:undispatchedStop)
    }
    func submit(_ request: HostJobRequest) async throws -> UUID {
        guard !closed, accepting + runner.snapshot.items.filter({ [.queued, .running].contains($0.state) }).count < Self.maximumQueuedJobs else { throw BackgroundWorkError.busy }
        accepting += 1; defer { accepting -= 1 }
        guard await authorize(request.scope) else { throw HostExecutionCoordinator.Failure.permissionChanged }
        // Pure validation precedes the durable identity claim.
        let validation = BackgroundWorkItem(id: request.operationID, scope: request.scope, sessionID: UUID(), title: request.workDescription, limits: request.limits)
        try BackgroundWorkEngine.validateSnapshot(.init(version: 1, items: [validation]))
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let fingerprint = SHA256.hash(data: try encoder.encode(request)).map { String(format: "%02x", $0) }.joined()
        let claimed = try await execution.coordinator.storage.claimJob(request.operationID, fingerprint: fingerprint)
        if !claimed {
            guard let existing = runner.item(request.operationID), existing.hostRevision != nil else { throw BackgroundWorkError.reconciliationRequired }
            return existing.id
        }
        try retainClaim(request)
        let id = try await runner.enqueue(scope: request.scope, title: request.workDescription, limits: request.limits, operationID: request.operationID, hostManaged: true)
        schedule()
        return id // No executor await. Acceptance is the completed durable enqueue.
    }
    func snapshot(_ jobID: UUID) -> HostJobSnapshot? {
        guard let item = runner.item(jobID), let revision = item.hostRevision else { return nil }
        // Proved over and about to run again: it is waiting, not ended.
        let state = resuming.contains(item.id) && item.state == .paused ? .queued : item.hostState ?? .needsReview
        return HostJobSnapshot(jobID: item.id, originatingConversationID: item.scope.conversationID,
            revision: revision, state: state, progress: item.checkpoint, note: item.note,
            pendingOperationID: item.pendingStepID, completionID: item.hostCompletionID,
            resultID: item.resultID, resultAcknowledged: item.resultAcknowledged)
    }
    /// Bounded per-observer buffers; revision gaps tell an adapter to refresh snapshot.
    /// Termination merely removes the observer. It cannot stop work.
    func events() -> AsyncStream<HostJobSnapshot> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            observers[id] = continuation
            for item in runner.snapshot.items { if let value = snapshot(item.id) { continuation.yield(value) } }
            continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.observers.removeValue(forKey: id) } }
        }
    }
    func requestStop(_ id: UUID) { try? stopClaim(id); _ = runner.requestCancel(id) }
    func stop(_ id: UUID) async throws -> HostJobStopAcknowledgement {
        requestStop(id)
        let stopped = try await runner.cancel(id)
        if let item = runner.item(id), item.state == .cancelled, item.attempts == 0, item.pendingStepID == nil { try undispatchedStop(id) }
        return HostJobStopAcknowledgement(jobID: id, stopRequested: stopped || runner.stopRequested(id))
    }
    var pendingResults: [BackgroundWorkItem] { runner.pendingResults }
    func acknowledgeResult(_ id: UUID, resultID: UUID) async throws -> Bool {
        try await runner.acknowledgeResult(id, resultID: resultID)
    }
    func heldPhysicalOperations() async throws -> [HostHeldPhysicalOperation] { try await recovery.held() }
    func checkPhysicalExit(operationID: UUID) async throws -> HostPhysicalExitCheck { try await recovery.check(operationID: operationID) }
    func reconcilePhysicalExit(_ check: HostPhysicalExitCheck) async throws -> HostPhysicalRelease {
        let answer = try await recovery.reconcile(check)
        if case .released = answer {
            // Only this fresh host proof can settle an uncertain job's claim.
            for item in runner.snapshot.items where item.pendingStepID == check.operationID { try undispatchedStop(item.id) }
        }
        return answer
    }
    /// How long to keep looking for that proof: about ten minutes, longer than one compile.
    static var resumeWaits: [Double] = [0, 1, 2, 4] + Array(repeating: 5, count: 120)
    func mayResume(_ id: UUID) -> Bool { !closed && runner.interrupted(id) }
    /// These jobs are isolated, network-denied commands on one exact commit in a private copy that is
    /// made fresh for every run, so running the cut-off step again repeats no outside effect.
    func resumeInterrupted(_ id: UUID) async throws -> Bool {
        guard mayResume(id), let item = runner.item(id), await authorize(item.scope) else { return false }
        if let step = item.pendingStepID {
            // Quitting ends them, but after a crash a compiler can still be finishing. Wait for it;
            // fresh host proof that the old run ended, or nothing runs.
            for pause in Self.resumeWaits {
                if pause > 0 { try await Task.sleep(for: .seconds(pause)) }
                guard mayResume(id) else { return false }
                guard try await recovery.held().contains(where: { $0.operationID == step }) else { break }
                if case .released = try await recovery.reconcile(try await recovery.check(operationID: step)) { break }
            }
            guard mayResume(id), !(try await recovery.held().contains { $0.operationID == step }) else { return false }
        }
        do {
            try resumeClaim(id)
            if let step = item.pendingStepID {
                try await runner.reconcile(id, stepID: step, permit: .init(scope: item.scope, limits: item.limits),
                    outcome: .checkpoint("Silkwire closed while this ran. The same job is starting again from the beginning."))
            }
        } catch {
            // Its processes are proved gone, so its files are free even though it can't go on.
            try? undispatchedStop(id)
            throw error
        }
        resuming.insert(id); schedule()
        return true
    }
    func joinLocalExecutors() async { await runner.joinLocalExecutors() }
    func shutdown() async throws {
        closed = true
        // Runner fences all workers but retains their owning tasks until joins end.
        try await runner.shutdown()
        await pump?.value; pump = nil
        for observer in observers.values { observer.finish() }; observers.removeAll()
    }
    private func changed() {
        for item in runner.snapshot.items {
            if let value = snapshot(item.id) { for observer in observers.values { observer.yield(value) } }
        }
    }
    private func schedule() {
        guard pump == nil, !closed else { return }
        pump = Task { @MainActor in
            // This strong host lifetime survives submit return, room switches and observers.
            while !self.closed && !self.runner.storageFailed {
                self.resuming.formIntersection(self.runner.snapshot.items.filter { $0.state == .paused && !self.runner.stopRequested($0.id) }.map(\.id))
                for item in self.runner.snapshot.items where item.state == .queued || self.resuming.contains(item.id) {
                    do { _ = try await self.runner.start(item.id, permit: .init(scope: item.scope, limits: item.limits)) }
                    catch { // Durable runner failure/hold stays visible, never replayed.
                        if self.resuming.remove(item.id) != nil { self.changed() }
                        break
                    }
                }
                let pending = self.runner.snapshot.items.contains { $0.state == .queued || self.resuming.contains($0.id) && $0.state == .paused }
                if !pending && self.runner.activeWorkerCount == 0 { break }
                try? await Task.sleep(for: .milliseconds(25))
            }
            self.pump = nil
        }
    }
}
