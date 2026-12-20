import Foundation

/// Host evidence, never a provider reply, Stop ACK, PID test or elapsed timeout.
/// Strict verification covers the whole executor. The separate privateCleanup
/// case carries the approved sandboxed private-work policy and exact identity.
enum HostPhysicalExit: Sendable, Equatable {
    case verified(evidence: String)
    case privateCleanup(HostPrivateCleanupResult)
    var permitsRelease: Bool { if case .unconfirmed = self { return false }; return true }
    case unconfirmed(reason: String)
}

/// Compatibility name: the subject now includes the runtime evidence and attempt identity.
typealias HostExitSubject = HostExitRequest

/// Runtime host input. Resolving a UUID or accepting an agent path is not a grant.
struct HostAuthorizedWorkspace: Sendable, Equatable {
    let executionRoot: URL
    let conflictRoot: URL
}

/// All synchronous registry I/O executes on this actor, outside MainActor.
actor HostOwnershipStorage {
    let directory: URL
    private var value: PhysicalWorkOwnership?
    private var earlierBootHoldsReleased = false
    /// Independent private workspaces run side by side (e.g. three teammates plus one
    /// background job); the registry still refuses two operations on the same or
    /// overlapping workspace, and exclusive operations wait for, and block, all of them.
    static let capacity = 4
    init(directory: URL) { self.directory = directory }
    /// How long a call keeps retrying a registry lock that another process holds. The lock
    /// is held only for one short transaction, so contention is momentary; it used to reach
    /// people as "PhysicalWorkOwnership.Failure error 4" when Staging and the update helper
    /// happened to read the registry at the same instant.
    static let lockPatience: TimeInterval = 5
    /// `registryBusy` is thrown before the ledger is even read, so nothing was committed and
    /// the same call is always safe to repeat. Inside an update attempt every call shares that
    /// attempt's one deadline (`HostRegistryLock.deadline`); otherwise each call gets its own.
    private func patiently<T>(_ body: () throws -> T) throws -> T {
        let clock = ContinuousClock()
        let own = clock.now.advanced(by: .seconds(Self.lockPatience))
        var pause: useconds_t = 2_000
        while true {
            do { return try body() }
            catch PhysicalWorkOwnership.Failure.registryBusy {
                guard clock.now < (HostRegistryLock.deadline?.instant ?? own) else { throw PhysicalWorkOwnership.Failure.registryBusy }
                usleep(pause); pause = min(pause * 2, 25_000)
            }
        }
    }
    private func registry() throws -> PhysicalWorkOwnership {
        if let value { releaseEarlierBootHolds(value); return value }
        // Provision only a host-selected location. Existing permissions are never repaired.
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let result = try patiently { try PhysicalWorkOwnership(directory: directory, capacity: Self.capacity) }
        value = result; releaseEarlierBootHolds(result); return result
    }
    /// Succeeds once per launch, before any admission reads the ledger. The boot cannot
    /// change while this process lives, so there is nothing to repeat after that. Failure
    /// leaves holds in place, the safe default, and is retried on the next use.
    private func releaseEarlierBootHolds(_ registry: PhysicalWorkOwnership) {
        guard !earlierBootHoldsReleased, let boot = PhysicalWorkOwnership.currentBoot else { return }
        if (try? patiently({ try registry.releaseHoldsFromEarlierBoots(boot) })) != nil { earlierBootHoldsReleased = true }
    }
    func claimJob(_ id: UUID, fingerprint: String) throws -> Bool { try patiently { try registry().claimHostJob(operationID: id, fingerprint: fingerprint) } }
    func reserve(_ workspace: HostAuthorizedWorkspace, owner: PhysicalWorkOwnership.Owner, operationID: UUID) throws -> PhysicalWorkOwnership.Lease {
        let value = try registry()
        try patiently { try value.registerHostAlias(workspace.executionRoot, conflictRoot: workspace.conflictRoot) }
        return try patiently { try value.reserve(workspace: workspace.executionRoot, owner: owner, operationID: operationID) }
    }
    func reserveExclusive(resource: URL, owner: PhysicalWorkOwnership.Owner, operationID: UUID) throws -> PhysicalWorkOwnership.ExclusiveReservation {
        try patiently { try registry().reserveExclusive(resource: resource, owner: owner, operationID: operationID) }
    }
    func withdrawExclusive(_ operationID: UUID) throws { try patiently { try registry().withdrawExclusive(operationID: operationID) } }
    func admissionState() throws -> PhysicalWorkOwnership.AdmissionState { try patiently { try registry().admissionState() } }
    func alias(_ alias: URL, source: URL) throws { try patiently { try registry().registerHostAlias(alias, conflictRoot: source) } }
    func begin(_ lease: PhysicalWorkOwnership.Lease) throws { try patiently { try registry().beginExecution(lease) } }
    func stop(_ lease: PhysicalWorkOwnership.Lease) throws { try patiently { try registry().requestStop(lease) } }
    func abandon(_ lease: PhysicalWorkOwnership.Lease) throws { try patiently { try registry().abandonBeforeExecution(lease) } }
    func finish(_ lease: PhysicalWorkOwnership.Lease, exit: HostPhysicalExit) throws {
        switch exit {
        case .verified(let evidence): try patiently { try registry().finishAfterPhysicalExit(lease, evidence: evidence) }
        case .privateCleanup(let result):
            guard let record = try patiently({ try registry().snapshot() }).first(where: { $0.operationID == lease.operationID }), !record.owner.kind.isExclusive, HostExecutionIdentity(record) == result.identity else { throw PhysicalWorkOwnership.Failure.invalidInput }
            try patiently { try registry().finishAfterPhysicalExit(lease, evidence: result.evidence) }
        case .unconfirmed(let reason): try patiently { try registry().markUncertain(lease, evidence: reason) }
        }
    }
    func sameExecutionRoot(_ first: URL, _ second: URL) throws -> Bool {
        try PhysicalWorkOwnership.Workspace.canonical(first) == PhysicalWorkOwnership.Workspace.canonical(second)
    }
    func sameConflictRoot(_ workspace: URL, _ source: URL) throws -> Bool {
        try patiently { try registry().hostConflictRoot(workspace) == registry().hostConflictRoot(source) }
    }
    func snapshot() throws -> [PhysicalWorkOwnership.Record] { try patiently { try registry().snapshot() } }
    func holdEvidence() throws -> PhysicalWorkOwnership.HoldEvidence { try patiently { try registry().holdEvidence() } }
    func label(_ operationID: UUID, who: String, what: String) { (try? registry())?.label(operationID, who: who, what: what) }
    /// Runs the restart sweep now (it also runs once per launch on first use).
    func releaseEarlierBootHolds(_ boot: PhysicalWorkOwnership.BootIdentity) throws -> [PhysicalWorkOwnership.Record] {
        try patiently { try registry().releaseHoldsFromEarlierBoots(boot) }
    }
    func releaseUnstarted(_ record: PhysicalWorkOwnership.Record, boot: PhysicalWorkOwnership.BootIdentity, evidence: String) throws {
        try patiently { try registry().releaseUnstartedReservation(record, boot: boot, evidence: evidence) }
    }
    /// Gives back a slot whose work was never dispatched: a reservation is abandoned, a begun
    /// record is finished with `evidence`. Nothing ran, so nothing needs proving. A record that
    /// no longer holds anything is left as it is.
    func giveBackUndispatched(_ lease: PhysicalWorkOwnership.Lease, evidence: String) throws {
        try patiently {
            let value = try registry()
            guard let record = try value.snapshot().first(where: { $0.operationID == lease.operationID }), record.holdsResources else { return }
            if record.phase == .reserved { try value.abandonBeforeExecution(lease) }
            else { try value.finishAfterPhysicalExit(lease, evidence: evidence) }
        }
    }
    /// True only when the registry was read and the record no longer holds anything.
    func released(_ operationID: UUID) throws -> Bool {
        try patiently { try registry().snapshot().first(where: { $0.operationID == operationID })?.holdsResources != true }
    }
    /// Privileged evidence seam for the recovery lane. No replay or logical reconciliation.
    func reconcile(_ record: PhysicalWorkOwnership.Record, evidence: String) throws {
        try patiently { try registry().reconcileAfterPhysicalExit(record, evidence: evidence) }
    }
}

/// How long one update attempt may wait on the registry LOCK, shared by every registry call
/// the attempt makes (its blocker check, admission and final recheck), so retries can't add
/// up past the advertised limit. Waiting for real work to finish, or for a person to choose,
/// is not lock contention: `rearm` gives contention after that a fresh allowance.
final class RegistryLockDeadline: @unchecked Sendable {
    private let lock = NSLock()
    private var end: ContinuousClock.Instant
    let patience: Duration
    init(patience: Duration = .seconds(HostOwnershipStorage.lockPatience)) {
        self.patience = patience; end = ContinuousClock.now.advanced(by: patience)
    }
    var instant: ContinuousClock.Instant { lock.lock(); defer { lock.unlock() }; return end }
    func rearm() { lock.lock(); defer { lock.unlock() }; end = max(end, ContinuousClock.now.advanced(by: patience)) }
}
enum HostRegistryLock {
    /// The current update attempt's lock deadline, if any. Cleanup that gives a slot back
    /// runs outside it: a release must never be cut short by the attempt's lock budget.
    @TaskLocal static var deadline: RegistryLockDeadline?
}

@MainActor final class HostExecutionAdmission {
    let operationID: UUID
    let kind: PhysicalWorkOwnership.Kind
    let conversationID: UUID
    let workspace: HostAuthorizedWorkspace
    fileprivate let lease: PhysicalWorkOwnership.Lease
    let coordinator: HostExecutionCoordinator
    let physicalEvidence: HostLocalExecutionEvidence
    private(set) var fenced = false
    fileprivate var stopTask: Task<Void, Error>?
    fileprivate var retired = false
    fileprivate(set) var finishing = false
    fileprivate var localJoinComplete = false
    private var securityScopes: [URL] = []
    func retainSecurityScope(_ root: URL) {
        if root.startAccessingSecurityScopedResource() { securityScopes.append(root) }
    }
    fileprivate func releaseSecurityScopes() {
        for root in securityScopes { root.stopAccessingSecurityScopedResource() }; securityScopes.removeAll()
    }
    private(set) var sequentialChild = false
    private(set) var childExitUnconfirmed = false
    private var childExitReason: String?
    func beginSequentialChild() throws {
        try check(); guard !sequentialChild else { throw HostExecutionCoordinator.Failure.queueFull }; sequentialChild = true
    }
    func endSequentialChild(exit: HostPhysicalExit) {
        sequentialChild = false
        if case .unconfirmed(let reason) = exit { childExitUnconfirmed = true; childExitReason = reason; fence() }
    }
    fileprivate var unresolvedChildReason: String { childExitReason ?? "host: nested executor exit unconfirmed" }
    fileprivate init(operationID: UUID, workspace: HostAuthorizedWorkspace, lease: PhysicalWorkOwnership.Lease, coordinator: HostExecutionCoordinator, record: PhysicalWorkOwnership.Record) {
        self.operationID = operationID; self.kind = record.owner.kind; self.conversationID = record.owner.conversationID
        self.workspace = workspace; self.lease = lease; self.coordinator = coordinator
        physicalEvidence = HostLocalExecutionEvidence(identity: .init(record), directory: coordinator.storage.directory, executionRoot: workspace.executionRoot)
    }
    func fence() { fenced = true }
    /// How the subsystem that admitted this work stops it for real (cancels its executor),
    /// for "Stop it and continue" in the update window. Without one, only the durable Stop
    /// intent and the fence are set.
    var onStop: (@MainActor () -> Void)?
    func check() throws { guard !fenced, !retired, !Task.isCancelled else { throw CancellationError() } }
    /// Call after creation, before publishing a private worktree to any caller.
    func registerPrivateAlias(_ root: URL) async throws {
        try check(); try await coordinator.storage.alias(root, source: workspace.conflictRoot); try check()
    }
}

enum HostExecutionScope {
    /// Sequential nested work inherits this runtime capability. Never encoded in agent input.
    @TaskLocal static var admission: HostExecutionAdmission?
}

/// Process-lifetime owner. No observer/deinit/timeout release; one durable slot across hosts.
@MainActor final class HostExecutionCoordinator {
    enum Failure: Error, LocalizedError {
        case queueFull, permissionChanged, physicalExitUnconfirmed, foreignAdmission
        var errorDescription: String? {
            switch self {
            case .queueFull: return "Too much Silkwire work is already waiting to start. Try again when some of it has run."
            case .permissionChanged: return "Access to that folder changed or the work was stopped before it could start. Nothing ran."
            case .physicalExitUnconfirmed: return "The work ended, but Silkwire couldn't prove that all of its processes exited, so its place stays held."
            case .foreignAdmission: return "This work belongs to a different Silkwire process or was already finished."
            }
        }
    }
    // Deliberately independent of library, profile, conversation and workspace IDs, except in a
    // test build (the process's synthetic root, the same registry as HostOwnershipDefault) and a
    // throwaway diagnostic run (its own library).
    static let application: HostExecutionCoordinator = {
        #if SILKWIRE_TEST_HARNESS
        return HostOwnershipDefault.coordinator
        #else
        #if !SILKWIRE_INSTALLER_HELPER
        if WorkspaceEnvironment.current.diagnostic { return HostExecutionCoordinator(directory: WorkspaceEnvironment.current.library.appendingPathComponent("Host Ownership")) }
        // Silkwire Beta keeps its work registry inside its own library, so it shares nothing with
        // Staging or any other Silkwire app on the Mac (beta job 1, §2). So does a disposable
        // updater rehearsal: it never touches the shared registry a real app uses.
        if AppEdition.isBeta || StagingInstaller.isUpdaterTestBuild { return HostExecutionCoordinator(directory: WorkspaceEnvironment.current.library.appendingPathComponent("Host Ownership")) }
        #else
        if AppEdition.isBeta { return HostExecutionCoordinator(directory: AppEdition.beta.liveLibrary(home: FileManager.default.homeDirectoryForCurrentUser).appendingPathComponent("Host Ownership")) }
        #endif
        return HostExecutionCoordinator(directory: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Silkwire Host Ownership"))
        #endif
    }()
    let storage: HostOwnershipStorage
    private var admitted: [UUID: HostExecutionAdmission] = [:]
    private var uncertain: [UUID: HostExecutionAdmission] = [:]
    private var waiting = 0
    static let maximumWaiting = 64
    init(directory: URL) { storage = HostOwnershipStorage(directory: directory) }
    var activeOperationIDs: Set<UUID> { Set(admitted.keys) }
    func hasOutstandingLocalJoin(_ id: UUID) -> Bool {
        admitted[id].map { !$0.localJoinComplete } ?? false
    }

    /// Pending operation identity MUST already be durable in the caller's ledger.
    /// Authorization runs again after every admission await and immediately before dispatch.
    /// Private workspace work only. `wait: false` refuses at once (with the registry's
    /// reason: limitReached, workspaceBusy, exclusiveHeld, exclusivePending) instead of
    /// waiting, for callers such as a teammate's begin that must not wait inside a turn.
    func admit(operationID: UUID, conversationID: UUID, kind: PhysicalWorkOwnership.Kind,
               authorize: @escaping @MainActor () async throws -> HostAuthorizedWorkspace,
               mayOperate: @escaping @MainActor () -> Bool, wait: Bool = true) async throws -> HostExecutionAdmission {
        guard !kind.isExclusive else { throw PhysicalWorkOwnership.Failure.invalidInput }
        guard waiting < Self.maximumWaiting else { throw Failure.queueFull }
        waiting += 1; defer { waiting -= 1 }
        var lockRetries = 0
        while true {
            try Task.checkCancellation()
            guard mayOperate() else { throw CancellationError() }
            let workspace = try await authorize()
            guard mayOperate(), !Task.isCancelled else { throw CancellationError() }
            let lease: PhysicalWorkOwnership.Lease
            do {
                lease = try await storage.reserve(workspace, owner: .init(conversationID: conversationID, kind: kind), operationID: operationID)
            } catch let failure as PhysicalWorkOwnership.Failure where Self.retryable.contains(failure) {
                // An update that ended without its release being saved (its helper may have quit)
                // is freed here, from its install journal's evidence, then admission is retried.
                // Its hold can also be what makes this workspace busy (an update holds the
                // workspace it was started from).
                if failure == .exclusiveHeld || failure == .exclusivePending || failure == .workspaceBusy,
                   await recoverStrandedExclusive() { continue }
                // A held lock is momentary; only the registry's answer is a refusal.
                if !wait, failure != .registryBusy { throw failure }
                if !wait { lockRetries += 1; guard lockRetries < 200 else { throw failure } }
                try await Task.sleep(for: .milliseconds(25)); continue
            }
            guard let record = try await storage.snapshot().first(where: { $0.operationID == operationID }) else { throw Failure.foreignAdmission }
            let admission = HostExecutionAdmission(operationID: operationID, workspace: workspace, lease: lease, coordinator: self, record: record)
            admitted[operationID] = admission // Retain through every subsequent await and teardown.
            do {
                let fresh = try await authorize()
                guard fresh == workspace, mayOperate(), !Task.isCancelled else { throw Failure.permissionChanged }
            } catch {
                admission.fence(); admission.localJoinComplete = true
                // No physical dispatch has happened. A failed abandon still retains disk ownership.
                do { try await storage.abandon(lease); admitted.removeValue(forKey: operationID) } catch { throw error }
                throw error
            }
            do { try await storage.begin(lease) }
            catch {
                admission.fence(); admission.localJoinComplete = true
                // begin may have committed before reporting I/O failure. Never guess that it did not.
                throw error
            }
            // Stop during begin persistence cannot dispatch work after its fence.
            guard mayOperate(), !Task.isCancelled else {
                admission.fence()
                try await finish(admission, exit: .verified(evidence: "host: begin committed, dispatch fenced; no executor created"))
                throw CancellationError()
            }
            do {
                guard try await authorize() == workspace, mayOperate(), !Task.isCancelled else { throw Failure.permissionChanged }
            } catch {
                admission.fence()
                try await finish(admission, exit: .verified(evidence: "host: authorization refused before dispatch; no executor created"))
                throw error
            }
            return admission
        }
    }
    /// How long cleanup after a lock timeout waits on the lock before handing itself to the background.
    nonisolated static let briefLockTry: Duration = .milliseconds(100)
    private static let retryable: [PhysicalWorkOwnership.Failure] = [.limitReached, .workspaceBusy, .registryBusy, .exclusiveHeld, .exclusivePending]
    nonisolated static func isLockTimeout(_ error: Error) -> Bool {
        if case PhysicalWorkOwnership.Failure.registryBusy? = error as? PhysicalWorkOwnership.Failure { return true }
        return false
    }
    private var lastExclusiveRecovery: (at: ContinuousClock.Instant, journals: [StagingInstallLane.JournalStamp])?
    /// Runs the install lane's evidence-based recovery (`StrandedUpdateRecovery`): it releases an
    /// exclusive hold only with proof, such as a saved, verified exit whose release didn't land.
    /// Every admission in this process shares one series per registry, which checks again after
    /// a pause while the scan's answer is transient. A new series starts at once whenever an
    /// install journal has changed (newly saved proof is used straight away), and otherwise at
    /// most every 2 s. With no install journal there is nothing it could release. True if it
    /// released one.
    private func recoverStrandedExclusive() async -> Bool {
        // This process's own unsaved releases first: they need no proof beyond what they hold.
        var freed = false
        for id in Self.pendingReleases.keys where await Self.retryPending(id) { freed = true }
        let journals = StagingInstallLane.journalStamps(in: storage.directory)
        guard !journals.isEmpty else { return freed }
        // A series already running is joined; otherwise this coordinator doesn't repeat one that
        // ended less than 2 s ago while the journals are unchanged.
        if !StrandedUpdateRecovery.isRunning(for: storage.directory), let last = lastExclusiveRecovery,
           last.journals == journals, ContinuousClock.now < last.at.advanced(by: .seconds(2)) { return freed }
        // Shared by every admission in this process, retried while the scan's answer is transient.
        let outcome = await StrandedUpdateRecovery.recover(self)
        lastExclusiveRecovery = (ContinuousClock.now, StagingInstallLane.journalStamps(in: storage.directory))
        note(outcome.results)
        return freed || outcome.released
    }
    /// Why the last recovery here kept each held update's slot, for the refusal people see.
    private(set) var updateHoldReasons: [UUID: String] = [:]
    private func note(_ results: [StagingInstallLane.Recovery]) {
        for result in results {
            switch result {
            case .retained(let id, let reason): updateHoldReasons[id] = reason
            case .released(let id, _): updateHoldReasons[id] = nil
            }
        }
    }
    /// What people are told about an update that still holds its slot, if that update is what
    /// refuses new work in `state` (it holds the lane, or the refused workspace): its kind in plain
    /// words ("Waiting to confirm the last update finished: …") and the recorded reason. The newest
    /// answer for this registry wins, the background re-check's included.
    func updateHoldReason(_ state: PhysicalWorkOwnership.AdmissionState) -> String? {
        let held = state.held.filter(\.exclusive).map(\.operationID) + [state.exclusiveHeld?.operationID].compactMap { $0 }
        return held.lazy.compactMap { id in
            StrandedUpdateRecovery.hold(id, in: self.storage.directory)?.text
                ?? self.updateHoldReasons[id].map { StagingInstallLane.holdText(.unresolved, $0) }
        }.first
    }

    /// Exclusive work on shared, machine-wide resources (see docs/safe-parallel-ownership.md).
    /// Queues durably at once, so no NEW private work is admitted from this call on; waits
    /// until every held record (including uncertain ones) is gone; then holds the registry
    /// alone until `finish`. Cancellation or `mayOperate() == false` while waiting withdraws
    /// the queue entry. `resource` is the existing directory it touches (diagnostic).
    func admitExclusive(operationID: UUID, requester: UUID, resource: URL,
                        mayOperate: @escaping @MainActor () -> Bool) async throws -> HostExecutionAdmission {
        guard waiting < Self.maximumWaiting else { throw Failure.queueFull }
        waiting += 1; defer { waiting -= 1 }
        let owner = PhysicalWorkOwnership.Owner(conversationID: requester, kind: .exclusiveOperation)
        let lease: PhysicalWorkOwnership.Lease
        do {
            var granted: PhysicalWorkOwnership.Lease?
            while granted == nil {
                try Task.checkCancellation()
                guard mayOperate() else { throw CancellationError() }
                // A lock held past the patience window ends the attempt with its plain reason
                // (registryBusy); only waiting for real work goes round again.
                switch try await storage.reserveExclusive(resource: resource, owner: owner, operationID: operationID) {
                case .admitted(let value): granted = value; continue
                case .waiting: HostRegistryLock.deadline?.rearm()
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            lease = granted!
        } catch {
            // The queue entry holds no physical work; a failed withdraw only delays new
            // admissions until it is pruned (PhysicalWorkOwnership.waiterLifetime).
            let storage = storage
            let withdraw: @MainActor () async -> Bool = { (try? await storage.withdrawExclusive(operationID)) != nil }
            // After a lock timeout the lock is still held: one brief try, then the background
            // keeps trying, so the attempt ends when its deadline says, not when the lock lets go.
            let patience: Duration = Self.isLockTimeout(error) ? Self.briefLockTry : .seconds(HostOwnershipStorage.lockPatience)
            if !(await HostRegistryLock.$deadline.withValue(RegistryLockDeadline(patience: patience)) { await withdraw() }) { keepTrying(operationID, withdraw) }
            throw error
        }
        // From here a durable record holds the exclusive slot. Every failure before dispatch
        // gives it back (nothing ran), retrying until that lands, so no new work is refused
        // because an update failed.
        let workspace = HostAuthorizedWorkspace(executionRoot: resource, conflictRoot: resource)
        let record: PhysicalWorkOwnership.Record
        do {
            guard let found = try await storage.snapshot().first(where: { $0.operationID == operationID }) else { throw Failure.foreignAdmission }
            record = found
        } catch {
            await giveBack(lease, evidence: "host: exclusive reservation could not be read back; nothing was dispatched")
            throw error
        }
        let admission = HostExecutionAdmission(operationID: operationID, workspace: workspace, lease: lease, coordinator: self, record: record)
        admitted[operationID] = admission
        guard mayOperate(), !Task.isCancelled else {
            admission.fence(); admission.localJoinComplete = true
            await giveBack(admission, evidence: "host: exclusive admission withdrawn before begin; nothing ran")
            throw CancellationError()
        }
        do { try await storage.begin(lease) }
        catch {
            // begin may have committed before reporting failure; either way nothing ran.
            admission.fence(); admission.localJoinComplete = true
            await giveBack(admission, evidence: "host: exclusive begin could not be confirmed; dispatch fenced, nothing ran")
            throw error
        }
        guard mayOperate(), !Task.isCancelled else {
            admission.fence()
            await giveBack(admission, evidence: "host: exclusive begin committed, dispatch fenced; nothing ran")
            throw CancellationError()
        }
        return admission
    }
    /// Gives back an undispatched slot now if the registry lets it, else keeps trying in the
    /// background for as long as this process lives. The install journal also lets any other
    /// Silkwire process release it after this one exits (`StagingInstallLane.recoverInterrupted`).
    private func giveBack(_ lease: PhysicalWorkOwnership.Lease, evidence: String) async {
        let storage = storage
        let attempt: @MainActor () async -> Bool = { (try? await storage.giveBackUndispatched(lease, evidence: evidence)) != nil }
        if await Self.persistently(patience: .seconds(HostOwnershipStorage.lockPatience), { await attempt() }) { return }
        keepTrying(lease.operationID, attempt)
    }
    private func giveBack(_ admission: HostExecutionAdmission, evidence: String) async {
        let storage = storage
        let attempt: @MainActor () async -> Bool = { [weak self, weak admission] in
            guard let admission else { return true }
            guard (try? await storage.giveBackUndispatched(admission.lease, evidence: evidence)) != nil else { return false }
            self?.retire(admission, exit: .verified(evidence: evidence))
            return true
        }
        if await Self.persistently(patience: .seconds(HostOwnershipStorage.lockPatience), { await attempt() }) { return }
        keepTrying(admission.operationID, attempt)
    }
    /// Releases (and queue withdrawals) this process could not save yet, by operation, for every
    /// coordinator in it. Each is retried in the background, and at once whenever any
    /// coordinator here has new work refused, which may be because of what it holds.
    private static var pendingReleases: [UUID: @MainActor () async -> Bool] = [:]
    private func keepTrying(_ id: UUID, _ attempt: @escaping @MainActor () async -> Bool) {
        Self.pendingReleases[id] = attempt
        Task { @MainActor in
            let clock = ContinuousClock(), stop = clock.now.advanced(by: Self.backgroundPatience)
            var pause = Duration.milliseconds(100)
            while clock.now < stop {
                guard Self.pendingReleases[id] != nil else { return }
                if await Self.retryPending(id) { return }
                try? await Task.sleep(for: pause); pause = min(pause * 2, .seconds(2))
            }
            Self.pendingReleases.removeValue(forKey: id)
        }
    }
    /// One attempt at a pending release, outside any update's lock deadline (a lock held for
    /// more than a second waits for the next attempt). True once done.
    private static func retryPending(_ id: UUID) async -> Bool {
        guard let attempt = pendingReleases[id] else { return true }
        let done = await HostRegistryLock.$deadline.withValue(RegistryLockDeadline(patience: .seconds(1))) { await attempt() }
        if done { pendingReleases.removeValue(forKey: id) }
        return done
    }
    /// Whether this process still owes the registry a release it couldn't save yet.
    var pendingReleaseIDs: Set<UUID> { Set(Self.pendingReleases.keys) }
    /// How long this process keeps retrying a release in the background.
    static let backgroundPatience: Duration = .seconds(1800)
    /// Repeats `attempt` (outside any update's lock deadline) until it reports success or
    /// `patience` passes. True on success.
    private static func persistently(patience: Duration, _ attempt: @escaping @MainActor () async -> Bool) async -> Bool {
        let budget = RegistryLockDeadline(patience: patience)
        return await HostRegistryLock.$deadline.withValue(budget) {
            let clock = ContinuousClock()
            var pause = Duration.milliseconds(50)
            while true {
                if await attempt() { return true }
                guard clock.now < budget.instant else { return false }
                try? await Task.sleep(for: pause); pause = min(pause * 2, .seconds(1))
            }
        }
    }
    /// Current registry state, for refusal messages.
    func admissionState() async throws -> PhysicalWorkOwnership.AdmissionState { try await storage.admissionState() }
    static let unverifiedPrivateOwner = "No workspace was created. Owner unverified. The host lane stays blocked. Retry after Silkwire verifies that the operation has ended and releases the lane."

    /// Reports the exclusive operation only when its journal matches the registry's exact owner.
    func privateAdmissionRefusal(_ state: PhysicalWorkOwnership.AdmissionState) -> String? {
        if let held = state.exclusiveHeld {
            guard let journal = installOwner(held.operationID, pid: held.ownerPID, unique: held.ownerUnique) else {
                return Self.unverifiedPrivateOwner
            }
            let name = journal.action.laneName
            switch StagingInstallLane.liveness(journal.host) {
            case .unknown:
                return Self.unverifiedPrivateOwner
            case .alive:
                guard Self.isLiveOwner(journal) else { return Self.unverifiedPrivateOwner }
                if held.phase != .uncertain && journal.verifiedExit == nil && journal.lineage?.returnedWatermark == nil {
                    return "No workspace was created. \(name) is still running. Retry after it finishes and Silkwire releases the lane."
                }
            case .gone: break
            }
            return "No workspace was created. \(name) needs recovery. Retry when Silkwire confirms its processes have exited and releases the lane."
        }
        if let waiter = state.exclusiveWaiters.first {
            guard let journal = installOwner(waiter.operationID, pid: waiter.ownerPID, unique: waiter.ownerUnique),
                  Self.isLiveOwner(journal) else { return Self.unverifiedPrivateOwner }
            return "No workspace was created. \(journal.action.laneName) is waiting for current work to end. Retry after it runs and Silkwire releases the lane."
        }
        let held = state.held
        guard held.count >= state.capacity else { return nil }
        if let stuck = held.first(where: { $0.phase == .uncertain }) {
            return "No workspace was created: all \(state.capacity) work places are in use, and at least one is held by earlier work whose processes aren't proved to have exited. Saved record, not a live check: " + (stuck.evidence ?? "Independent exit verification is required.") + " If its job card shows Release, try that. Ordinary work is freed when Silkwire opens after a Mac restart, and records from older builds can need a second restart. Interrupted installs recover separately."
        }
        return "No workspace was created: all \(state.capacity) work places are in use. Begin again when one finishes. Places held by work from before a Mac restart free themselves when Silkwire opens after that restart."
    }
    private func installOwner(_ id: UUID, pid: Int32?, unique: UInt64?) -> StagingInstallLane.Journal? {
        guard let pid, let unique else { return nil }
        return StagingInstallLane.journals(in: storage.directory).first {
            $0.operationID == id && $0.matchesOwner(pid: pid, unique: unique)
        }
    }
    private static func isLiveOwner(_ journal: StagingInstallLane.Journal) -> Bool {
        guard case .live(let identity)? = try? StagingInstallWorkload.identity(journal.host.pid) else { return false }
        return identity.unique == journal.lineage?.hostUnique && UInt32(bitPattern: identity.version) == journal.host.words[7]
    }
    /// Privileged recovery seam. Exact durable evidence reconciliation also retires
    /// retained security-scope owners; it never resumes a logical job.
    func reconcileAfterPhysicalExit(_ record: PhysicalWorkOwnership.Record, evidence: String) async throws {
        try await storage.reconcile(record, evidence: evidence)
        if let owner = uncertain.removeValue(forKey: record.operationID) ?? admitted.removeValue(forKey: record.operationID) {
            owner.fence(); owner.retired = true; owner.releaseSecurityScopes()
        }
    }
    /// Names admitted work for people (update window, waiting text). Best effort.
    func label(_ operationID: UUID, who: String, what: String) async { await storage.label(operationID, who: who, what: what) }
    enum StopOutcome: Equatable, Sendable {
        /// The durable record shows the work finished with exit evidence (or never ran).
        case exited(String)
        /// Stopped, but its exit was not proved: its hold stays and the update must not go on.
        case unconfirmed(String)
        /// Not this process's work, or no longer known here.
        case notOurs
        case timedOut
    }
    /// "Stop it and continue": asks the owning subsystem to stop this work, then waits for
    /// the CONFIRMED exit in the durable registry, never just a successful stop request.
    func stopAndConfirm(_ operationID: UUID, patience: Duration = .seconds(120)) async -> StopOutcome {
        guard let admission = admitted[operationID], !admission.retired else {
            if let record = try? await storage.snapshot().first(where: { $0.operationID == operationID }), !record.holdsResources {
                return record.phase == .finished || record.phase == .abandoned ? .exited(record.evidence ?? "It had already ended.") : .notOurs
            }
            return uncertain[operationID] != nil ? .unconfirmed("It already ended without proof that its worker processes exited.") : .notOurs
        }
        if let stop = admission.onStop { stop() }
        requestStop(admission)
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: patience)
        while clock.now < deadline {
            if let record = try? await storage.snapshot().first(where: { $0.operationID == operationID }) {
                switch record.phase {
                case .finished, .abandoned: return .exited(record.evidence ?? "It ended.")
                case .uncertain: return .unconfirmed(record.evidence ?? "It stopped, but its worker processes were not proved to have exited.")
                case .reserved, .executing: break
                }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return .timedOut
    }
    /// Fences synchronously. Await stop() to observe the durability outcome.
    func requestStop(_ admission: HostExecutionAdmission) {
        guard admission.coordinator === self, !admission.retired else { return }
        admission.fence()
        guard !admission.finishing else { return } // Whole-executor join already returned; no new Stop I/O may race release.
        if admission.stopTask == nil {
            admission.stopTask = Task { [storage] in try await storage.stop(admission.lease) }
        }
    }
    func stop(_ admission: HostExecutionAdmission) async throws {
        requestStop(admission); try await admission.stopTask?.value
    }
    /// `finish`, repeated while the registry can't be written (lock contention, I/O), for up to
    /// `patience`. A record some other Silkwire process already released counts as done. An
    /// unconfirmed exit that was saved still throws `physicalExitUnconfirmed`, as `finish` does.
    func finishPersistently(_ admission: HostExecutionAdmission, exit: HostPhysicalExit, patience: Duration) async throws {
        // Its own deadline, never the update attempt's: every registry wait inside ends with it.
        let budget = RegistryLockDeadline(patience: patience)
        try await HostRegistryLock.$deadline.withValue(budget) {
            let clock = ContinuousClock()
            var pause = Duration.milliseconds(50)
            while true {
                do { try await finish(admission, exit: exit); return }
                catch Failure.physicalExitUnconfirmed { throw Failure.physicalExitUnconfirmed }
                catch Failure.foreignAdmission where admission.retired { return }
                catch {
                    // Another Silkwire process may have saved this release from the journal.
                    if !Self.isLockTimeout(error), (try? await storage.released(admission.operationID)) == true { retire(admission, exit: exit); return }
                    guard clock.now < budget.instant else { throw error }
                    try? await Task.sleep(for: pause); pause = min(pause * 2, .seconds(1))
                }
            }
        }
    }
    /// The same in the background, for as long as this process lives (bounded), and at once
    /// whenever new work is refused because of this hold. `then` runs once it is saved.
    func keepFinishing(_ admission: HostExecutionAdmission, exit: HostPhysicalExit, then: @escaping @MainActor () -> Void = {}) {
        keepTrying(admission.operationID) { [weak self, weak admission] in
            guard let self, let admission else { return true }
            do { try await self.finishPersistently(admission, exit: exit, patience: .seconds(1)) }
            catch Failure.physicalExitUnconfirmed {}
            catch { return false }
            then(); return true
        }
    }
    private func retire(_ admission: HostExecutionAdmission, exit: HostPhysicalExit) {
        if exit.permitsRelease { admission.releaseSecurityScopes() }
        admission.retired = true
        if admitted[admission.operationID] === admission { admitted.removeValue(forKey: admission.operationID) }
    }
    /// The caller has awaited ALL work and Stop tasks, then supplies independent host evidence.
    func finish(_ admission: HostExecutionAdmission, exit: HostPhysicalExit) async throws {
        guard admission.coordinator === self, admitted[admission.operationID] === admission, !admission.retired else { throw Failure.foreignAdmission }
        admission.fence(); admission.finishing = true
        do { try await admission.stopTask?.value }
        catch { admission.localJoinComplete = true; throw error }
        admission.localJoinComplete = true
        let finalExit: HostPhysicalExit = admission.childExitUnconfirmed || admission.sequentialChild ? .unconfirmed(reason: admission.unresolvedChildReason) : exit
        try await storage.finish(admission.lease, exit: finalExit)
        if finalExit.permitsRelease { admission.releaseSecurityScopes() }
        admission.retired = true
        admitted.removeValue(forKey: admission.operationID)
        if case .unconfirmed = finalExit { uncertain[admission.operationID] = admission }
        if case .unconfirmed = finalExit { throw Failure.physicalExitUnconfirmed }
    }
}
