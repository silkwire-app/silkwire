import Foundation
import Darwin

/// Staging install and rollback are machine-wide work: they run only in the exclusive
/// lane of `HostExecutionCoordinator` (docs/staging-install-exclusive.md).
///
/// - Admission waits for every held private workspace job, background job and preview
///   (including uncertain ones), and refuses when the caller gives up. It never stops,
///   kills or orphans running work. From the moment it queues, new private work waits.
/// - The installer runs on a host-joined task that is always awaited, even after
///   cancellation; the lane is finished only after it returns, success or failure.
/// - The lane is released only with evidence that the install's ENTIRE workload has
///   ended (`StagingInstallWorkload`): no live descendant of the installer, no orphan that
///   may be one, and no process carrying the install's tag. The installer launches no
///   child process by design (`StagingInstallScope`); the kernel scan is what proves it,
///   including after a crash. Single-purpose hosts (the helper, Try This Build) also
///   watch their own process for forks and name any fork in the evidence.
/// - A durable journal names the exact installer process (audit token) and its kernel
///   lineage BEFORE admission. If that process dies mid-install, `recoverInterrupted`
///   releases the lane only after the kernel shows that exact process gone AND the
///   lineage scan finds nothing left of its workload. A journal without lineage (lost,
///   unreadable, or from an older build) keeps the lane held, with the reason.
@MainActor final class StagingInstallLane {
    enum Action: String, Codable, Sendable {
        case install, rollback, reopen
        var laneName: String {
            switch self {
            case .install: return AppEdition.isBeta ? "Silkwire update" : "Staging install"
            case .rollback: return AppEdition.isBeta ? "Silkwire rollback" : "Staging rollback"
            case .reopen: return AppEdition.isBeta ? "Silkwire reopen" : "Staging reopen"
            }
        }
    }
    enum Failure: Error, LocalizedError {
        case refused(String)
        var errorDescription: String? { if case .refused(let text) = self { return text }; return nil }
    }
    /// The exact hold a background check was started for: one install journal, named by its
    /// operation, its installer process and when it was written. A newer hold, even one with a
    /// journal in the same registry, is never it. Built only from journals read from disk.
    struct HoldIdentity: Equatable, Sendable {
        let operationID: UUID
        let host: HostProcessToken
        let createdAt: Date
        init(_ journal: Journal) { operationID = journal.operationID; host = journal.host; createdAt = journal.createdAt }
        func matches(_ journal: Journal) -> Bool { journal.operationID == operationID && journal.host == host && journal.createdAt == createdAt }
    }
    struct Journal: Codable, Equatable, Sendable {
        /// 3: lineage carries the responsible process's kernel unique ID. Version 2 (never
        /// installed) recorded it as a PID, which can be reused, so it proves nothing.
        var version = 3
        let operationID: UUID
        let action: Action
        let host: HostProcessToken
        let createdAt: Date
        /// Latest reason the lane stayed held when the installer returned. Informational:
        /// recovery re-checks the workload and releases once it is proved ended.
        var unconfirmed: String?
        /// Kernel lineage recorded before any installer code ran (version 2). Without it
        /// the workload can never be proved ended, so recovery keeps the lane held.
        var lineage: StagingInstallWorkload.Lineage?
        /// The boot the installer ran in. Its process identities mean nothing in any other
        /// boot, so recovery never inspects them there. Nil in journals from older builds.
        var bootSession: String? = PhysicalWorkOwnership.currentBoot?.session
        /// Exit evidence proved BEFORE the lane's release was saved: the installer returned and
        /// its whole workload was proved ended, or the installer never ran. If saving the release
        /// fails (the registry stayed locked, or the helper quit first), any Silkwire process in
        /// this boot finishes the release from this evidence (`recoverInterrupted`).
        var verifiedExit: String?
        /// What `verifiedExit` is about: this exact operation, the boot it was made in and the
        /// installer process that made it. Recovery uses the proof only when all three match
        /// the journal, its held record and this boot, and a live kernel scan agrees; an
        /// empty, copied or bootless proof proves nothing. Nil in journals from older builds.
        var verifiedExitFor: ExitProofBinding?
        struct ExitProofBinding: Codable, Equatable, Sendable {
            let operationID: UUID
            let bootSession: String
            let hostUnique: UInt64
        }
        /// Records `text` as this job's exit proof, bound to it. False, recording nothing, when
        /// this boot or the installer's kernel identity is unknown: then only this process can
        /// finish the release.
        mutating func prove(_ text: String) -> Bool {
            guard let boot = bootSession, boot == PhysicalWorkOwnership.currentBoot?.session,
                  let host = lineage?.hostUnique, !text.isEmpty else { return false }
            verifiedExit = text
            verifiedExitFor = .init(operationID: operationID, bootSession: boot, hostUnique: host)
            return true
        }
        /// Binds a journal to the registry's exact owner in this boot.
        func matchesOwner(pid: Int32, unique: UInt64) -> Bool {
            guard version >= 3, let boot = PhysicalWorkOwnership.currentBoot, bootSession == boot.session,
                  host.words.count == 8, pid > 0, host.pid == pid, unique > 0, let lineage else { return false }
            return lineage.hostUnique == unique && UInt32(bitPattern: lineage.hostVersion) == host.words[7]
        }
        /// The exact start every proof text has, naming this operation.
        var proofPrefix: String { "\(AppEdition.stagingWord)\(action.rawValue) \(operationID): " }
    }
    enum Recovery: Equatable, Sendable {
        case released(UUID, evidence: String)
        case retained(UUID, reason: String)
    }

    let coordinator: HostExecutionCoordinator
    let observeSelfForks: Bool
    /// The kernel scan; tests inject failures through `StagingInstallWorkload.inspect`.
    var workload: StagingInstallWorkload
    /// Why each install lane recovery could not release is still held, for the UI.
    private(set) var heldReasons: [UUID: String] = [:]
    /// What kind of answer kept each of those held (round 5): couldn't verify, still running,
    /// may still be running, or evidence no check can change.
    private(set) var holdKinds: [UUID: StagingInstallWorkload.HoldKind] = [:]
    /// What people see for a held update: its kind, in plain words, then the reason.
    /// The newest answer wins: the background re-check's, or any other caller's, for this registry.
    func holdText(_ id: UUID) -> String? {
        StrandedUpdateRecovery.hold(id, in: directory)?.text ?? heldReasons[id].map { Self.holdText(holdKinds[id] ?? .unresolved, $0) }
    }
    nonisolated static func holdText(_ kind: StagingInstallWorkload.HoldKind, _ reason: String) -> String {
        switch kind {
        case .unverified: return "Waiting to confirm the last update finished: " + reason + " Silkwire keeps checking in the background and frees its place on its own once it can confirm that."
        case .running: return "The last update is still running: " + reason + " Its place is freed on its own once that has exited."
        case .mayBeRunning: return "The last update may still be running: " + reason + " Its place stays held, and is freed on its own once that has exited."
        case .unresolved: return "An earlier update still holds its place: " + reason
        }
    }
    /// Operations a lane in THIS process is running (from its journal to its last cleanup),
    /// across every lane instance: recovery here never touches them or their journals.
    private static var running: Set<UUID> = []
    private var recovering: (only: HoldIdentity?, token: UUID, task: Task<[Recovery], Never>)?
    private var watching: Task<Void, Never>?
    /// Set when the last recovery pass could not read the registry (no verdict at all).
    private(set) var lastRecoveryFailure: String?
    /// Holds the last recovery pass kept only because of a transient scan verdict
    /// (`StagingInstallWorkload.isTransient`): running the same check again may free them.
    private(set) var transientHolds: Set<UUID> = []
    init(coordinator: HostExecutionCoordinator, observeSelfForks: Bool = false, workload: StagingInstallWorkload = .init()) {
        self.coordinator = coordinator; self.observeSelfForks = observeSelfForks; self.workload = workload
    }

    /// Runs `body` (the installer call) as one exclusive operation. `mayOperate` is
    /// polled while waiting; returning false (or cancelling) withdraws the request.
    /// Once admitted, `body` always runs to completion and is always joined.
    /// How long the lane keeps trying to save its own release before handing that to the
    /// background (and, through the journal, to any other Silkwire process).
    static let releasePatience: Duration = .seconds(12)
    /// The longest an install, rollback or reopen waits for running Silkwire work before it stops
    /// and says what it was waiting for (beta job 1, test 10f: a rehearsal helper once retried for
    /// 17 hours). Nothing is changed when it stops; the person can try again.
    nonisolated(unsafe) static var waitLimit: TimeInterval = {
        #if SILKWIRE_UPDATER_TEST
        return 30
        #else
        return 300
        #endif
    }()
    @MainActor private final class WaitNote { var text = ""; var timedOut = false }

    /// Runs `body` (the installer call) as one exclusive operation. `mayOperate` is
    /// polled while waiting; returning false (or cancelling) withdraws the request.
    /// Once admitted, `body` always runs to completion and is always joined.
    /// Every registry call up to the installer shares one lock deadline (the caller's, if it
    /// set one with `HostRegistryLock.deadline`), so lock contention ends the attempt with its
    /// plain reason before anything is installed.
    func run<T: Sendable>(_ action: Action, operationID: UUID = UUID(), requester: UUID, resource: URL? = nil,
                          mayOperate: @escaping @MainActor () -> Bool = { true },
                          status: @escaping @MainActor (String) -> Void = { _ in },
                          body: @escaping @Sendable () throws -> T) async throws -> T {
        guard !Self.running.contains(operationID) else { throw Failure.refused("This install is already running.") }
        Self.running.insert(operationID); defer { Self.running.remove(operationID) }
        let deadline = HostRegistryLock.deadline ?? RegistryLockDeadline()
        let admitted = try await HostRegistryLock.$deadline.withValue(deadline) {
            try await admit(action, operationID: operationID, requester: requester, resource: resource, mayOperate: mayOperate, status: status)
        }
        return try await HostRegistryLock.$deadline.withValue(nil) {
            try await runAdmitted(action, operationID: operationID, admitted: admitted, status: status, body: body)
        }
    }
    private struct Admitted {
        let admission: HostExecutionAdmission
        var journal: Journal
        let lineage: StagingInstallWorkload.Lineage
        var watch: SelfForkWatch?
    }
    /// Everything before the installer: journal, admission and the final recheck. Throws
    /// with nothing installed; any slot it reserved is given back.
    private func admit(_ action: Action, operationID: UUID, requester: UUID, resource: URL?,
                       mayOperate: @escaping @MainActor () -> Bool, status: @escaping @MainActor (String) -> Void) async throws -> Admitted {
        // Provision the registry, then release any lane a crashed installer left behind.
        _ = try await coordinator.admissionState()
        for case .retained(let id, _) in await recoverInterrupted() { if let text = holdText(id) { status(text) } }
        let lineage: StagingInstallWorkload.Lineage
        do { lineage = try StagingInstallWorkload.lineage() }
        catch { throw Failure.refused("Cannot record the installer's process lineage, so its exit could never be proved. Nothing was installed. " + Self.describe(error)) }
        var journal = Journal(operationID: operationID, action: action, host: try HostProcessToken.read(getpid()), createdAt: Date(), lineage: lineage)
        try Self.save(journal, in: directory)
        var watch: SelfForkWatch?
        if observeSelfForks {
            do { watch = try SelfForkWatch() }
            catch { Self.remove(operationID, in: directory); throw error }
        }
        let resource = resource.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } ?? directory
        let note = WaitNote(), waitStarted = Date(), limit = Self.waitLimit
        let bounded: @MainActor () -> Bool = {
            guard mayOperate() else { return false }
            if Date().timeIntervalSince(waitStarted) >= limit { note.timedOut = true; return false }
            return true
        }
        let status: @MainActor (String) -> Void = { text in note.text = text; status(text) }
        let reporter = Task { @MainActor [coordinator, weak self] in
            var last = "", polls = 0, named: [UpdateBlocker] = []
            while !Task.isCancelled {
                if let state = try? await coordinator.admissionState() {
                    // A dead installer's lane is re-checked while we wait, so it frees itself
                    // as soon as its workload is proved ended.
                    var reason: String?
                    if let held = state.exclusiveHeld, held.operationID != operationID {
                        if polls % 8 == 0 { _ = await self?.recoverInterrupted() }
                        reason = self?.holdText(held.operationID)
                    }
                    // Name each blocker by owner and task (refreshed every 2 s).
                    if polls % 8 == 0 { named = (try? await coordinator.storage.holdEvidence()).map { UpdateBlockerCheck.classify($0, excluding: operationID, boot: PhysicalWorkOwnership.currentBoot) } ?? named }
                    let base = Self.waitingText(state, for: operationID, action: action.rawValue, heldReason: reason) ?? ""
                    let names = base.isEmpty ? nil : UpdateBlockerCheck.waitingText(named.filter { blocker in state.held.contains { $0.operationID == blocker.operationID } })
                    let text = base + (names.map { " " + $0 } ?? "")
                    if !text.isEmpty, text != last { status(text) }
                    last = text
                }
                polls += 1
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        let admission: HostExecutionAdmission
        do {
            admission = try await coordinator.admitExclusive(operationID: operationID, requester: requester, resource: resource, mayOperate: bounded)
            reporter.cancel()
        } catch {
            reporter.cancel()
            // The installer was never called. The coordinator gives back any slot it reserved;
            // the journal goes only once a readable registry shows nothing held for it, and
            // until then says that nothing ran, so any Silkwire process can finish the release.
            // After a lock timeout the lock is still held: a brief look only, so the attempt
            // ends on time. Unknown keeps the journal (saying nothing ran) until recovery drops it.
            let look = HostExecutionCoordinator.isLockTimeout(error) ? RegistryLockDeadline(patience: HostExecutionCoordinator.briefLockTry) : nil
            let gone = await HostRegistryLock.$deadline.withValue(look) { (try? await coordinator.storage.released(operationID)) == true }
            if gone { Self.remove(operationID, in: directory) }
            else {
                Self.proveNothingRan(&journal, journal.proofPrefix + "its admission failed before the installer was called, so nothing ran in the exclusive lane.")
                try? Self.save(journal, in: directory, replacing: true)
                Self.dropWhenReleased(operationID, storage: coordinator.storage)
            }
            if note.timedOut {
                let minutes = Int((limit / 60).rounded(.up))
                let waiting = note.text.isEmpty ? "other Silkwire work to finish" : note.text
                throw Failure.refused("The \(action.rawValue) stopped after waiting \(limit >= 60 ? "\(minutes) minute\(minutes == 1 ? "" : "s")" : "\(Int(limit)) seconds") and did not try again. It was waiting for: \(waiting) Nothing was changed. Try again once that has finished.")
            }
            if error is CancellationError { throw Failure.refused("The \(action.rawValue) was cancelled while running work finished. Nothing was changed.") }
            throw error
        }
        await coordinator.label(operationID, who: "\(AppEdition.displayName)", what: action == .install ? "Update" : action == .rollback ? "Rollback" : "Reopen")
        // Final recheck, inside the lane: from here to the end of the install nothing else can
        // be admitted (this exclusive record holds the registry), so what this sees is what the
        // install runs beside. Anything still held refuses the install with its name, and so
        // does a check that couldn't read the registry: only a successful read lets it go on.
        if action != .reopen {
            let remaining: [UpdateBlocker]
            do { remaining = try await UpdateBlockerCheck.inspect(coordinator.storage, excluding: operationID) }
            catch {
                let note = await giveBackUnrun(admission, journal: &journal, why: "the final recheck couldn't read the work registry")
                throw Failure.refused("Nothing was installed: Silkwire couldn't read its work registry for the last check before installing, so it did not go ahead. " + Self.describe(error) + note)
            }
            guard remaining.isEmpty else {
                let note = await giveBackUnrun(admission, journal: &journal, why: "the final recheck found other held work")
                throw Failure.refused("Nothing was installed: the last check before installing found work still held. " + remaining.map(\.line).joined(separator: " ") + note)
            }
            status("Rechecked just before the \(action == .install ? "update" : action.rawValue): no other Silkwire work is held, and none can start until it ends.")
        }
        return Admitted(admission: admission, journal: journal, lineage: lineage, watch: watch)
    }
    /// Releases an admitted lane whose installer never ran, keeping the journal (which says
    /// so) until that release is saved. Returns a sentence to add when it isn't saved yet.
    private func giveBackUnrun(_ admission: HostExecutionAdmission, journal: inout Journal, why: String) async -> String {
        let evidence = "host: \(why); the installer was never called, so nothing ran in the exclusive lane."
        Self.proveNothingRan(&journal, journal.proofPrefix + evidence)
        try? Self.save(journal, in: directory, replacing: true)
        let id = journal.operationID, directory = directory
        do {
            try await coordinator.finishPersistently(admission, exit: .verified(evidence: evidence), patience: Self.releasePatience)
            Self.remove(id, in: directory)
            return ""
        } catch {
            coordinator.keepFinishing(admission, exit: .verified(evidence: evidence)) { Self.remove(id, in: directory) }
            return " Silkwire couldn't save that the update's place is free yet (" + Self.describe(error) + "); it keeps trying and frees it on its own."
        }
    }
    /// Removes an unrun operation's journal once a readable registry shows nothing held for it
    /// (its queue entry or reserved slot is being given back in the background).
    private static func dropWhenReleased(_ id: UUID, storage: HostOwnershipStorage) {
        Task { @MainActor in
            let clock = ContinuousClock(), stop = clock.now.advanced(by: HostExecutionCoordinator.backgroundPatience)
            var pause = Duration.milliseconds(100)
            while clock.now < stop {
                let gone = await HostRegistryLock.$deadline.withValue(RegistryLockDeadline(patience: .seconds(1))) { (try? await storage.released(id)) == true }
                if gone { remove(id, in: storage.directory); return }
                try? await Task.sleep(for: pause); pause = min(pause * 2, .seconds(2))
            }
        }
    }
    /// Proof that the installer was never called. The host lives on, so its children from
    /// here on are not install work: the watermark lets a recovery scan tell them apart.
    private static func proveNothingRan(_ journal: inout Journal, _ text: String) {
        if journal.lineage != nil, journal.lineage?.returnedWatermark == nil, let now = try? StagingInstallWorkload.watermark() {
            journal.lineage?.returnedWatermark = now.unique
        }
        _ = journal.prove(text)
    }
    private func runAdmitted<T: Sendable>(_ action: Action, operationID: UUID, admitted: Admitted,
                                          status: @escaping @MainActor (String) -> Void,
                                          body: @escaping @Sendable () throws -> T) async throws -> T {
        let admission = admitted.admission, lineage = admitted.lineage
        var journal = admitted.journal, watch = admitted.watch
        // Narrow the window to the lane itself (still before any installer code). If this
        // cannot be saved, the earlier, wider watermark stays in force: also sound.
        if let admitted = try? StagingInstallWorkload.watermark() {
            var refined = journal
            refined.lineage?.startWatermark = max(lineage.startWatermark, admitted.unique)
            refined.lineage?.startVersion = max(lineage.startVersion, admitted.version)
            if refined != journal, (try? Self.save(refined, in: directory, replacing: true)) != nil { journal = refined }
        }
        // That refinement forked a counter probe (killed and reaped already): drop its
        // fork event, so the watch reports only forks made from here on.
        let drainFailure = watch?.forkObserved().flatMap { $0.contains("failed") ? $0 : nil }
        status("Running the \(AppEdition.stagingWord)\(action.rawValue) exclusively; new Silkwire work waits until it finishes.")
        // Anything started inside the lane inherits the tag (setenv/getenv share libc's environ lock).
        // A reopen starts the app on purpose, and that app outlives the lane: tagging it would
        // count it as unfinished install work and hold the lane for as long as it runs. Forks of
        // this process and orphans are still caught by the lineage proof below.
        let tagged = action != .reopen
        if tagged { setenv(StagingInstallWorkload.tagKey, operationID.uuidString, 1) }
        // Joined unconditionally: cancelling the caller never abandons a running installer.
        let outcome = await Task.detached(priority: .userInitiated) {
            StagingInstallScope.$exclusiveOperation.withValue(operationID) { Result { try body() } }
        }.value
        if tagged { unsetenv(StagingInstallWorkload.tagKey) }
        let result = (try? outcome.get()) == nil ? "failed" : "succeeded"
        // Read the fork watch before the counter probe below, which is itself a fork.
        let forkNote = drainFailure ?? watch.map { $0.forkObserved() ?? "Kernel observed no fork of the installer process." }
        watch = nil
        // This host lives on after the call: its later children are not install work.
        if let returned = try? StagingInstallWorkload.watermark(), journal.lineage != nil {
            var marked = journal; marked.lineage?.returnedWatermark = returned.unique
            if (try? Self.save(marked, in: directory, replacing: true)) != nil { journal = marked }
        }
        let verdict = await settle(journal, hostAlive: true)
        let exit: HostPhysicalExit
        switch verdict {
        case .ended(let evidence):
            let proved = "\(AppEdition.stagingWord)\(action.rawValue) \(operationID): the installer ran in-process on a host-joined task and returned (\(result)); it launches no child process inside the exclusive lane by design. " + (forkNote.map { $0 + " " } ?? "") + evidence
            exit = .verified(evidence: proved)
            // Keep the positive evidence before trying to save the release, so a release that
            // can't be saved now is finished later, by this process or any other.
            var kept = journal
            if kept.prove(proved), (try? Self.save(kept, in: directory, replacing: true)) != nil { journal = kept }
        case .survivors, .unprovable:
            let reason = (forkNote.map { $0 + " " } ?? "") + Self.heldText(verdict)
            var held = journal; held.unconfirmed = reason
            try? Self.save(held, in: directory, replacing: true)
            heldReasons[operationID] = reason; holdKinds[operationID] = StagingInstallWorkload.holdKind(verdict)
            exit = .unconfirmed(reason: reason)
        }
        do { try await coordinator.finishPersistently(admission, exit: exit, patience: Self.releasePatience) }
        catch {
            let detail = result == "failed" ? " The \(action.rawValue) itself failed: " + Self.describe(outcome) : " The \(action.rawValue) itself \(result)."
            if case HostExecutionCoordinator.Failure.physicalExitUnconfirmed = error, case .unconfirmed(let reason) = exit {
                keepRecovering()
                throw Failure.refused("The \(AppEdition.stagingWord)\(action.rawValue) ended, but its exclusive lane is still held: \(reason) It is released automatically once that is proved.\(detail)")
            }
            // The release couldn't be saved yet. Keep trying here; the journal lets any other
            // Silkwire process finish it if this one quits first.
            let directory = directory
            coordinator.keepFinishing(admission, exit: exit) { [weak self] in
                if exit.permitsRelease { Self.remove(operationID, in: directory) } else { self?.keepRecovering() }
            }
            if !exit.permitsRelease { keepRecovering() }
            let saved = exit.permitsRelease ? "Every process it started has exited, but Silkwire couldn't save that yet" : "Silkwire couldn't save its state yet"
            throw Failure.refused("The \(AppEdition.stagingWord)\(action.rawValue) ended. \(saved): \(Self.describe(error)) Silkwire keeps trying and frees the update's place on its own once the registry is free.\(detail)")
        }
        Self.remove(operationID, in: directory)
        return try outcome.get()
    }

    /// Reopens Staging from inside the lane, so an install can't begin between the last
    /// check and the launch. If the lane can't be had in time, nothing opens: only the lane
    /// keeps an install out through the launch, and a look at who holds what can't. Staging
    /// then stays closed and the person reopens it, which the failure message tells them.
    func reopenExclusively(resource: URL, patience: Duration = .seconds(15), shouldOpen: @escaping @Sendable () -> Bool, open: @escaping @Sendable () -> Void) async -> Bool {
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: patience)
        let admitted = try? await run(.reopen, requester: UUID(), resource: resource, mayOperate: { clock.now < deadline }) { () -> Bool in
            guard shouldOpen() else { return false }
            open(); return true
        }
        return admitted ?? false
    }
    /// Short-lived strays get a moment to exit before the lane is left held.
    private func settle(_ journal: Journal, hostAlive: Bool) async -> StagingInstallWorkload.Verdict {
        guard let lineage = journal.lineage else { return .unprovable("The install journal has no process lineage.") }
        let scope = StagingInstallWorkload.Scope(host: journal.host, lineage: lineage, tag: journal.operationID.uuidString, hostAlive: hostAlive)
        let workload = workload, clock = ContinuousClock(), grace = clock.now.advanced(by: .seconds(3))
        while true {
            let verdict = await Task.detached(priority: .userInitiated) { await workload.verify(scope) }.value
            guard case .survivors = verdict, clock.now < grace else { return verdict }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
    nonisolated static func heldText(_ verdict: StagingInstallWorkload.Verdict) -> String {
        switch verdict {
        case .ended: return ""
        case .survivors(let list):
            let named = list.prefix(4).map(\.text).joined(separator: "; ") + (list.count > 4 ? "; and \(list.count - 4) more" : "")
            return "\(list.count) process\(list.count == 1 ? "" : "es") from the install may still be running: \(named). The lane stays held until \(list.count == 1 ? "it exits" : "they exit")."
        case .unprovable(let why): return "Its processes cannot be proved to have exited: \(why) The lane stays held."
        }
    }

    /// Re-runs recovery every 2 s while an install lane is still held, so the lane frees
    /// itself once its workload is proved ended (bounded to 30 minutes per start). A pass
    /// that can't read the registry is retried, never taken to mean nothing is held.
    func keepRecovering() {
        guard watching == nil else { return }
        watching = Task { @MainActor [weak self] in
            let clock = ContinuousClock(), stop = clock.now.advanced(by: .seconds(1800))
            while clock.now < stop, !Task.isCancelled, let lane = self {
                let results = await lane.recoverInterrupted()
                let held = results.contains(where: { if case .retained = $0 { return true }; return false })
                guard held || lane.lastRecoveryFailure != nil else { break }
                try? await Task.sleep(for: .seconds(2))
            }
            if !Task.isCancelled { self?.watching = nil }
        }
    }
    func stopRecovering() { watching?.cancel(); watching = nil }

    /// Only a background job has a card with Release; an in-turn workspace has none, so
    /// its wait must not send anyone looking for a button that isn't there.
    nonisolated static func unprovedParts(jobs unproved: Int, workspaces: Int) -> [String] {
        var parts: [String] = []
        if unproved > 0 { parts.append("\(unproved) finished job\(unproved == 1 ? "" : "s") whose processes aren't proved to have exited (use Release on \(unproved == 1 ? "its" : "their") job card\(unproved == 1 ? "" : "s"), or restart the Mac and reopen Silkwire)") }
        if workspaces > 0 { parts.append("\(workspaces) finished workspace\(workspaces == 1 ? "" : "s") whose processes aren't proved to have exited (restart the Mac and reopen Silkwire to clear \(workspaces == 1 ? "it" : "them"))") }
        return parts
    }
    /// Plain words for what an install (operation `id`) is still waiting for, or nil.
    /// Running jobs and finished-but-unproved ones are named separately: only Release
    /// on a job card frees the latter. Running work is never stopped for an install.
    /// `heldReason` is what recovery found about an earlier install that still holds the lane, if
    /// known (`holdText`: "Waiting to confirm the last update finished: …"), and is said as it is.
    nonisolated static func waitingText(_ state: PhysicalWorkOwnership.AdmissionState, for id: UUID, action: String, heldReason: String? = nil) -> String? {
        let others = state.held.filter { $0.operationID != id }
        let ahead = state.exclusiveWaiters.prefix { $0.operationID != id }.count
        if let heldReason, others.contains(where: \.exclusive) { return heldReason }
        if others.contains(where: \.exclusive) || ahead > 0 { return "Waiting for another \(AppEdition.stagingWord)install or exclusive host operation to finish…" }
        guard !others.isEmpty else { return nil }
        let uncertain = others.filter { $0.phase == .uncertain }, running = others.count - uncertain.count
        // Only background jobs have a card with Release. In-turn workspaces have none.
        let unproved = uncertain.filter { $0.owner.kind == .backgroundJob }.count, workspaces = uncertain.count - unproved
        var parts: [String] = []
        if running > 0 { parts.append("\(running) running Silkwire job\(running == 1 ? "" : "s") to finish") }
        parts += unprovedParts(jobs: unproved, workspaces: workspaces)
        return "Waiting for " + parts.joined(separator: " and ") + " before the \(action) starts. Running work is never stopped for an install."
    }

    /// Releases exclusive install lanes whose whole workload is proved ended: the exact
    /// installer process is gone (or returned, for a host that lives on), and the kernel
    /// lineage scan finds no descendant, possible orphan or tagged process. A live
    /// installer, an uninspectable process, a mismatched or missing journal, a journal
    /// without lineage, or any survivor keeps the lane held, with the reason. Never
    /// touches non-install records.
    ///
    /// Every caller in this process (workspace admission, the update window, launch, the
    /// terminal installer) shares one bounded series per registry (`StrandedUpdateRecovery`):
    /// a pass that keeps a hold only because of a transient scan verdict is run again after a
    /// pause. This lane's reasons and registry-read failure reflect that series' answer.
    @discardableResult func recoverInterrupted() async -> [Recovery] {
        let outcome = await StrandedUpdateRecovery.recover(self)
        lastRecoveryFailure = outcome.failure
        for result in outcome.results {
            switch result {
            case .retained(let id, let reason): heldReasons[id] = reason; holdKinds[id] = outcome.kinds[id] ?? .unresolved
            case .released(let id, _): heldReasons[id] = nil; holdKinds[id] = nil
            }
        }
        return outcome.results
    }
    /// One recovery pass, never retried; concurrent calls on this lane share it. With `only`,
    /// the pass looks at that one hold and nothing else in the registry (a background check's
    /// pass). A pass over every hold answers for that one too; a pass for another hold doesn't,
    /// so it is waited for and then this one runs.
    func recoverPass(only: HoldIdentity? = nil) async -> [Recovery] {
        while let current = recovering {
            let results = await current.task.value
            if current.only == nil || current.only == only { return results }
        }
        let token = UUID()
        let task = Task { @MainActor in
            let results = await self.recoverOnce(only: only)
            if self.recovering?.token == token { self.recovering = nil }
            return results
        }
        recovering = (only, token, task)
        return await task.value
    }
    private func recoverOnce(only: HoldIdentity? = nil) async -> [Recovery] {
        var results: [Recovery] = []
        let snapshot: [PhysicalWorkOwnership.Record]
        do { snapshot = try await coordinator.storage.snapshot(); lastRecoveryFailure = nil }
        catch { lastRecoveryFailure = Self.describe(error); Self.log("recovery could not read the work registry: \(Self.describe(error))"); return results }
        transientHolds = []
        let journals = Self.journals(in: directory)
        // Why a saved exit proof was set aside for the journal being checked: said first in any reason it stays held.
        var unusedProof = ""
        func retain(_ id: UUID, _ reason: String, _ kind: StagingInstallWorkload.HoldKind = .unresolved) {
            let reason = unusedProof + reason
            results.append(.retained(id, reason: reason)); heldReasons[id] = reason; holdKinds[id] = kind
            Self.log("recovery kept install \(id) held (\(kind.rawValue)): \(reason)")
        }
        // A held exclusive record with no readable journal: its evidence was lost.
        for record in snapshot where only == nil && record.holdsResources && record.owner.kind.isExclusive && !journals.contains(where: { $0.operationID == record.operationID }) {
            let id = record.operationID
            guard !Self.running.contains(id), !coordinator.activeOperationIDs.contains(id) else { continue }
            retain(id, "No readable install journal survives for this exclusive operation (\(Self.ownerText(record))), so nothing proves that its installer and every process it started have exited. The lane stays held.")
        }
        for journal in journals where only?.matches(journal) ?? true {
            unusedProof = ""
            let id = journal.operationID
            guard !Self.running.contains(id), !coordinator.activeOperationIDs.contains(id) else { continue }
            guard let record = snapshot.first(where: { $0.operationID == id }), record.holdsResources else {
                // With no hold, a journal from an earlier boot is obsolete. Only look up
                // saved process identities when its journal establishes they belong to this boot.
                if let saved = journal.bootSession, let boot = PhysicalWorkOwnership.currentBoot {
                    if saved != boot.session || Self.liveness(journal.host) == .gone || Self.isThisProcess(journal.host) {
                        Self.remove(id, in: directory)
                    }
                }
                heldReasons[id] = nil; holdKinds[id] = nil
                continue
            }
            guard record.owner.kind.isExclusive else { retain(id, "The install journal does not match the held exclusive record. The lane stays held."); continue }
            // Process identities from another boot may now name unrelated apps: never look them up.
            guard let saved = journal.bootSession, let boot = PhysicalWorkOwnership.currentBoot else {
                retain(id, "Owner unverified. The installer journal cannot be bound to this Mac’s current boot. The lane stays held.")
                continue
            }
            if saved != boot.session {
                retain(id, "This install ran before this Mac last restarted (boot \(saved)), so none of its processes can still be running. Silkwire's restart check frees its lane; its process identities are never looked up.")
                continue
            }
            guard journal.version >= 3, let lineage = journal.lineage, lineage.hostResponsibleUnique != nil else {
                retain(id, "Its install journal has no usable record of the installer's process lineage (it was written by an older build, or that evidence was lost), so processes it may have started cannot be ruled out. The lane stays held.")
                continue
            }
            // Journal and record must name the same installer process by kernel unique ID
            // (the PIDs must agree too, but never decide alone).
            guard let ownerUnique = record.ownerUnique else {
                retain(id, "The held exclusive record has no kernel identity for its owner (it was written by an older build), so it can't be matched to its install journal. The lane stays held.")
                continue
            }
            guard journal.matchesOwner(pid: record.ownerPID, unique: ownerUnique) else {
                retain(id, "The install journal does not match the held exclusive record (\(Self.ownerText(record))). The lane stays held.")
                continue
            }
            let liveness = Self.liveness(journal.host)
            // The release was proved but never saved (the registry stayed locked, or the helper
            // quit first): finish it from that evidence. This process's own admissions are
            // skipped above; they retry their own release.
            // A proof that isn't bound to exactly this job, boot and installer proves nothing: it is
            // set aside, and the lane is released only as if no proof had been saved.
            if let proved = journal.verifiedExit, let problem = Self.proofProblem(journal, proved: proved, lineage: lineage) {
                unusedProof = problem + " "
            } else if let proved = journal.verifiedExit {
                // The proof is bound to this job, boot and installer. Before releasing, the kernel
                // must still show every process the install started gone, checked now.
                let hostAlive: Bool
                switch Self.liveness(journal.host) {
                case .unknown: retain(id, "Its installer process (\(Self.installerText(journal))) cannot be inspected, so its saved exit proof can't be checked against what is running now. The lane stays held.", .unverified); continue
                case .alive:
                    guard lineage.returnedWatermark != nil else { retain(id, "Its installer process (\(Self.installerText(journal))) is still running, and its journal doesn't mark when its installer call returned, so its saved exit proof can't be checked against what is running now. The lane stays held.", .running); continue }
                    hostAlive = true
                case .gone: hostAlive = false
                }
                let scope = StagingInstallWorkload.Scope(host: journal.host, lineage: lineage, tag: id.uuidString, hostAlive: hostAlive)
                let workload = workload
                let verdict = await Task.detached(priority: .userInitiated) { await workload.verify(scope) }.value
                guard case .ended(let scan) = verdict else {
                    if StagingInstallWorkload.isTransient(verdict) { transientHolds.insert(id) }
                    retain(id, "Its saved exit proof isn't enough on its own: " + Self.heldText(verdict), StagingInstallWorkload.holdKind(verdict)); continue
                }
                let evidence = proved + " Checked again before release: " + scan + " Its release wasn't saved when it ended, so Silkwire saved it later from that evidence."
                do {
                    try await coordinator.reconcileAfterPhysicalExit(record, evidence: evidence)
                    Self.remove(id, in: directory)
                    heldReasons[id] = nil; holdKinds[id] = nil
                    results.append(.released(id, evidence: evidence)); Self.log("recovery released install \(id): \(evidence)")
                } catch { retain(id, "Release failed: " + Self.describe(error), .unverified) }
                continue
            }
            let hostAlive: Bool
            switch liveness {
            case .unknown: retain(id, "Its installer process (\(Self.installerText(journal))) cannot be inspected.", .unverified); continue
            case .alive:
                // Only once that host has itself finished the lane as unproved, never mid-finish.
                guard lineage.returnedWatermark != nil, record.phase == .uncertain else { retain(id, "Its installer process (\(Self.installerText(journal))) is still running.", .running); continue }
                hostAlive = true
            case .gone: hostAlive = false
            }
            let scope = StagingInstallWorkload.Scope(host: journal.host, lineage: lineage, tag: id.uuidString, hostAlive: hostAlive)
            let workload = workload
            let verdict = await Task.detached(priority: .userInitiated) { await workload.verify(scope) }.value
            guard case .ended(let scan) = verdict else {
                if StagingInstallWorkload.isTransient(verdict) { transientHolds.insert(id) }
                retain(id, Self.heldText(verdict), StagingInstallWorkload.holdKind(verdict)); continue
            }
            let evidence = hostAlive
                ? "\(AppEdition.stagingWord)\(journal.action.rawValue) \(id): its installer call had returned; every process that kept the lane held has exited. " + scan
                : "\(AppEdition.stagingWord)\(journal.action.rawValue) \(id) was interrupted: kernel shows its exact installer process (\(Self.installerText(journal))) has exited. " + scan + " The next install or rollback repairs its files first."
            do {
                // Exact-snapshot reconcile: refused if the record changed since it was inspected.
                try await coordinator.reconcileAfterPhysicalExit(record, evidence: evidence)
                Self.remove(id, in: directory)
                heldReasons[id] = nil; holdKinds[id] = nil
                results.append(.released(id, evidence: evidence)); Self.log("recovery released install \(id): \(evidence)")
            } catch { retain(id, "Release failed: " + Self.describe(error), .unverified) }
        }
        return results
    }

    /// Why a saved exit proof can't be used for this journal's held record, or nil if it is
    /// bound to exactly this job, this boot and this installer process.
    nonisolated static func proofProblem(_ journal: Journal, proved: String, lineage: StagingInstallWorkload.Lineage) -> String? {
        let id = journal.operationID
        guard !proved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "Its install journal holds an empty exit proof, so it proves nothing."
        }
        let notThisBoot = "Its saved exit proof has no record of being made in this boot of the Mac, so it can't be trusted about processes running now."
        guard let boot = journal.bootSession else { return notThisBoot }
        guard let bound = journal.verifiedExitFor, bound.operationID == id, bound.hostUnique == lineage.hostUnique, proved.hasPrefix(journal.proofPrefix) else {
            return "Its saved exit proof doesn't name this install (\(id)) and its installer process, so it proves nothing about them."
        }
        guard let current = PhysicalWorkOwnership.currentBoot?.session, boot == current, bound.bootSession == boot else { return notThisBoot }
        return nil
    }

    /// One line in the system log (and, outside the app, standard error) for each recovery
    /// verdict, so why a slot was kept is on record even when no one is looking.
    nonisolated static func log(_ line: String) { NSLog("Silkwire update holds: %@", line) }

    /// How the installer process is named to people: by its stable kernel identity.
    nonisolated static func installerText(_ journal: Journal) -> String {
        let unique = journal.lineage.map { "kernel unique ID \($0.hostUnique), " } ?? ""
        return "\(unique)PID \(journal.host.pid) at audit generation \(journal.host.words[7])"
    }
    nonisolated static func ownerText(_ record: PhysicalWorkOwnership.Record) -> String {
        record.ownerUnique.map { "its owner was kernel unique ID \($0), PID \(record.ownerPID)" } ?? "its owner's kernel identity was not recorded; PID \(record.ownerPID) at the time"
    }

    // MARK: Durable journal (0600 files in the 0700 registry directory)

    private var directory: URL { coordinator.storage.directory }
    nonisolated private static let prefix = "staging-install-"
    nonisolated private static func name(_ id: UUID) -> String { prefix + id.uuidString + ".json" }
    nonisolated static func save(_ journal: Journal, in directory: URL, replacing: Bool = false) throws {
        let data = try JSONEncoder().encode(journal)
        let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw Failure.refused("The ownership registry is unavailable. Nothing was installed.") }
        defer { close(dir) }
        let temporary = "." + prefix + UUID().uuidString
        let fd = openat(dir, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.refused("Cannot record the install journal. Nothing was installed.") }
        defer { close(fd); unlinkat(dir, temporary, 0) }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard written == data.count, fsync(fd) == 0 else { throw Failure.refused("Cannot record the install journal. Nothing was installed.") }
        if !replacing {
            var existing = stat()
            guard fstatat(dir, name(journal.operationID), &existing, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
                throw Failure.refused("An install journal for this operation already exists. Nothing was installed.")
            }
        }
        guard renameat(dir, temporary, dir, name(journal.operationID)) == 0, fsync(dir) == 0 else {
            throw Failure.refused("Cannot commit the install journal. Nothing was installed.")
        }
    }
    nonisolated static func remove(_ id: UUID, in directory: URL) {
        let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { return }
        unlinkat(dir, name(id), 0); fsync(dir); close(dir)
    }
    /// Which install journals exist and which version of each (a save replaces the file, so a
    /// changed journal has a new inode). Cheap: names and metadata only, nothing is read.
    struct JournalStamp: Equatable, Sendable { let name: String; let inode: UInt64; let size: Int64; let modified: Int }
    nonisolated static func journalStamps(in directory: URL) -> [JournalStamp] {
        let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { return [] }
        defer { close(dir) }
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter { $0.hasPrefix(prefix) && $0.hasSuffix(".json") }.sorted()
        return names.compactMap { file in
            var info = stat()
            guard fstatat(dir, file, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
            return JournalStamp(name: file, inode: UInt64(info.st_ino), size: Int64(info.st_size),
                                modified: info.st_mtimespec.tv_sec * 1_000_000_000 + info.st_mtimespec.tv_nsec)
        }
    }
    nonisolated static func journals(in directory: URL) -> [Journal] {
        let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { return [] }
        defer { close(dir) }
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter { $0.hasPrefix(prefix) && $0.hasSuffix(".json") }.sorted()
        return names.compactMap { file in
            let fd = openat(dir, file, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_mode & 0o777 == 0o600,
                  info.st_nlink == 1, (1...65536).contains(info.st_size) else { return nil }
            var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
            guard read(fd, &bytes, bytes.count) == bytes.count, let journal = try? JSONDecoder().decode(Journal.self, from: Data(bytes)),
                  [1, 2, 3].contains(journal.version), file == name(journal.operationID), journal.host.words.count == 8 else { return nil }
            return journal
        }
    }

    // MARK: Exact-process liveness (audit token PID + generation, never a bare PID)

    enum Liveness: Equatable { case alive, gone, unknown }
    nonisolated static func liveness(_ token: HostProcessToken) -> Liveness {
        guard token.words.count == 8, token.pid > 0 else { return .unknown }
        if kill(token.pid, 0) != 0, errno == ESRCH { return .gone }
        guard let now = try? HostProcessToken.read(token.pid) else {
            return kill(token.pid, 0) != 0 && errno == ESRCH ? .gone : .unknown
        }
        // Same PID with a different generation is a different, later process.
        return now.words[5] == token.words[5] && now.words[7] == token.words[7] ? .alive : .gone
    }
    nonisolated static func isThisProcess(_ token: HostProcessToken) -> Bool {
        guard token.pid == getpid(), let me = try? HostProcessToken.read(getpid()) else { return false }
        return me.words == token.words
    }
    nonisolated static func describe(_ error: Error) -> String { (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
    nonisolated static func describe<T>(_ outcome: Result<T, Error>) -> String {
        if case .failure(let error) = outcome { return describe(error) }; return "succeeded"
    }
}

/// Kernel NOTE_FORK watch on this process, for hosts whose only work is the install.
final class SelfForkWatch: @unchecked Sendable {
    private let queue: Int32
    init() throws {
        queue = kqueue()
        guard queue >= 0 else { throw StagingInstallLane.Failure.refused("Cannot watch the installer process for forks. Nothing was installed.") }
        var change = kevent64_s()
        change.ident = UInt64(getpid()); change.filter = Int16(EVFILT_PROC)
        change.flags = UInt16(EV_ADD | EV_ENABLE | EV_CLEAR); change.fflags = UInt32(NOTE_FORK)
        guard kevent64(queue, &change, 1, nil, 0, 0, nil) == 0 else {
            close(queue); throw StagingInstallLane.Failure.refused("The kernel refused to watch the installer process for forks. Nothing was installed.")
        }
    }
    /// A note if a fork (or a failed observation) happened since init; nil otherwise. The
    /// lineage scan, not this watch, decides whether the lane may be released.
    func forkObserved() -> String? {
        while true {
            var event = kevent64_s(), timeout = timespec(tv_sec: 0, tv_nsec: 0)
            let count = kevent64(queue, nil, 0, &event, 1, 0, &timeout)
            if count < 0 && errno == EINTR { continue }
            if count < 0 || (count > 0 && event.flags & UInt16(EV_ERROR) != 0) { return "The installer's kernel fork watch failed." }
            if count == 0 { return nil }
            if event.fflags & UInt32(NOTE_FORK) != 0 { return "Kernel observed the installer process fork during the exclusive lane." }
        }
    }
    deinit { close(queue) }
}

/// Recovery of updates whose helper ended without saving its release, as private admissions run
/// it when an update's hold refuses them. One series per registry at a time, shared by every
/// caller in this process: teammates opening workspaces at once wait on the same check, never
/// one process scan each. A pass that keeps a hold only because the scan couldn't verify the
/// exit (it ran out of time on a busy Mac) is run again after a pause, a bounded number of times.
/// A scan that finds a process, even one that only may be the installer's, ends the series at
/// once, held. Nothing is ever released except by the lane's own proof.
///
/// Round 5: while a held update could still free itself (couldn't verify, still running, may
/// still be running), ONE background re-check per held update keeps checking, with backoff, and
/// frees the slot on its own once a scan proves the exit. No click and no new admission needed.
///
/// Round 6: each re-check is bound to the exact hold it was started for (its journal) and looks
/// at nothing else; it stops once that hold is gone, so it never takes over a newer one. A
/// series that couldn't read the registry starts one for each install journal on disk, so a
/// lock that outlasts a relaunch's first check doesn't leave recovery stopped.
@MainActor enum StrandedUpdateRecovery {
    struct Outcome: Sendable {
        /// This caller's report. A caller that joined a series someone else started reports no
        /// release (the starter does, exactly once), as if it had run just afterwards.
        let results: [StagingInstallLane.Recovery]
        /// What kind of answer kept each hold in `results`.
        let kinds: [UUID: StagingInstallWorkload.HoldKind]
        /// Recovery passes the series ran.
        let attempts: Int
        /// The series released a hold (whoever started it): the slot may now be free.
        let released: Bool
        /// Why the last pass couldn't read the work registry, if it couldn't (the series stops).
        let failure: String?
    }
    /// The latest answer for one held update, for the words people see.
    struct Hold: Equatable, Sendable {
        let kind: StagingInstallWorkload.HoldKind
        let reason: String
        var text: String { StagingInstallLane.holdText(kind, reason) }
    }
    static let maximumAttempts = 8
    /// Wall-clock bound for one series (each pass also has its own 5 s lock deadline).
    static let budget: Duration = .seconds(20)
    static let pauses: [Duration] = [.milliseconds(250), .milliseconds(500), .seconds(1), .seconds(2)]
    /// The background re-check's pauses between passes: then every 15 s while it stays held.
    static let recheckPauses: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15)]
    /// Failure-test injection only; production always runs the kernel scan.
    static var workload = StagingInstallWorkload()
    /// Series started in this process, for tests and the log.
    private(set) static var seriesStarted = 0
    /// Background re-checks started, and passes they ran, in this process (tests and the log).
    private(set) static var rechecksStarted = 0
    private(set) static var recheckPasses = 0
    /// The series in flight for each registry, and the one hold it is limited to, if any.
    private static var inFlight: [String: (only: StagingInstallLane.HoldIdentity?, task: Task<Outcome, Never>)] = [:]
    /// Background re-checks per registry, one per held update, each bound to its exact hold.
    private static var rechecks: [String: [UUID: (identity: StagingInstallLane.HoldIdentity, task: Task<Void, Never>)]] = [:]
    private static var latest: [String: [UUID: Hold]] = [:]
    private static func key(_ directory: URL) -> String { directory.standardizedFileURL.path }
    /// Whether a series is running for this registry (a caller then joins it).
    static func isRunning(for directory: URL) -> Bool { inFlight[key(directory)] != nil }
    /// Whether any background re-check is running for this registry.
    static func isRechecking(for directory: URL) -> Bool { !(rechecks[key(directory)]?.isEmpty ?? true) }
    /// Whether the background re-check for this exact update is running.
    static func isRechecking(_ id: UUID, in directory: URL) -> Bool { rechecks[key(directory)]?[id] != nil }
    /// The latest check's answer for a held update in this registry, from any caller or the
    /// background re-check.
    static func hold(_ id: UUID, in directory: URL) -> Hold? { latest[key(directory)]?[id] }

    /// Joins the series in flight for this registry, or starts one with `lane`.
    ///
    /// Lock allowance: a caller that has one (`HostRegistryLock.deadline`, for example an
    /// update attempt's 5 s) spends it on the series' first pass, as before. Pausing between
    /// passes, and waiting on a series another caller started, is not lock contention, so each
    /// later pass and the caller afterwards get a fresh 5 s (`rearm`). A series that stopped
    /// because the registry stayed locked rearms nothing: that caller's allowance is spent.
    /// A caller with no allowance gets a fresh 5 s for each pass.
    static func recover(_ lane: StagingInstallLane) async -> Outcome {
        await shared(lane, attempts: maximumAttempts)
    }
    /// The coordinator's entry: a fresh lane over its registry (the scan is a test hook).
    static func recover(_ coordinator: HostExecutionCoordinator) async -> Outcome {
        await recover(StagingInstallLane(coordinator: coordinator, workload: workload))
    }
    /// `only`: a background check's pass, limited to the one hold it was started for. It joins a
    /// series over every hold (that answers for its hold too), never one limited to another hold:
    /// that one is waited for, and then this pass runs on its own.
    private static func shared(_ lane: StagingInstallLane, attempts: Int, only: StagingInstallLane.HoldIdentity? = nil) async -> Outcome {
        let key = key(lane.coordinator.storage.directory)
        var outcome: Outcome
        while true {
            if let running = inFlight[key] {
                guard running.only == nil || running.only == only else { _ = await running.task.value; continue }
                outcome = await running.task.value
                let own = outcome.results.filter { if case .released = $0 { return false }; return true }
                outcome = Outcome(results: own, kinds: outcome.kinds, attempts: outcome.attempts, released: outcome.released, failure: outcome.failure)
            } else {
                seriesStarted += 1
                let task = Task { @MainActor () -> Outcome in
                    let outcome = await series(lane, attempts: attempts, only: only)
                    inFlight[key] = nil
                    note(outcome, key: key, only: only)
                    // Something that can still free itself keeps being checked, in the background,
                    // each hold by its own check. A background check's own pass starts none.
                    if only == nil { startRechecks(lane, key: key, after: outcome) }
                    return outcome
                }
                inFlight[key] = (only, task)
                outcome = await task.value
            }
            break
        }
        if outcome.failure == nil { HostRegistryLock.deadline?.rearm() }
        return outcome
    }
    private static func note(_ outcome: Outcome, key: String, only: StagingInstallLane.HoldIdentity?) {
        guard outcome.failure == nil else { return }
        var holds: [UUID: Hold] = only == nil ? [:] : latest[key] ?? [:]
        if let only { holds[only.operationID] = nil }
        for case .retained(let id, let reason) in outcome.results where only.map({ $0.operationID == id }) ?? true {
            holds[id] = Hold(kind: outcome.kinds[id] ?? .unresolved, reason: reason)
        }
        latest[key] = holds
    }
    /// After a series over every hold: each hold it kept that could still free itself gets its
    /// own background check, bound to its journal. If the series couldn't read the registry at
    /// all (it stayed locked), nothing names the holds, so every install journal on disk gets
    /// one: recovery resumes on its own once the lock clears.
    private static func startRechecks(_ lane: StagingInstallLane, key: String, after outcome: Outcome) {
        let journals = StagingInstallLane.journals(in: lane.coordinator.storage.directory)
        if let failure = outcome.failure {
            guard !journals.isEmpty else { return }
            StagingInstallLane.log("stranded-update recovery couldn't read the work registry (\(failure)); it checks each interrupted install again in the background.")
            for journal in journals { recheck(lane, key: key, identity: .init(journal)) }
            return
        }
        for (id, kind) in outcome.kinds.sorted(by: { $0.key.uuidString < $1.key.uuidString }) where kind.rechecks {
            if let journal = journals.first(where: { $0.operationID == id }) { recheck(lane, key: key, identity: .init(journal)) }
        }
    }
    /// The one background re-check for this held update: single passes over that hold only,
    /// shared like any other (a caller arriving meanwhile joins the pass in flight), each with
    /// its own 5 s lock deadline, never the caller's. It ends once its hold can't free itself
    /// any more (the slot was freed, the record went, or only evidence no check can change is
    /// left) or its own journal is gone. A newer hold is never its business. A pass that can't
    /// read the registry is tried again.
    private static func recheck(_ lane: StagingInstallLane, key: String, identity: StagingInstallLane.HoldIdentity) {
        let id = identity.operationID
        guard rechecks[key]?[id] == nil else { return }
        rechecksStarted += 1
        let directory = lane.coordinator.storage.directory
        StagingInstallLane.log("stranded-update recovery keeps checking install \(id) in the background.")
        let task = Task { @MainActor in
            await HostRegistryLock.$deadline.withValue(nil) {
                var step = 0
                while !Task.isCancelled {
                    let pause = recheckPauses[min(step, recheckPauses.count - 1)]
                    step += 1
                    try? await Task.sleep(for: pause)
                    guard StagingInstallLane.journals(in: directory).contains(where: identity.matches) else {
                        StagingInstallLane.log("stranded-update background check \(step): install \(id) no longer has the hold it was started for; it stops.")
                        break
                    }
                    let outcome = await shared(lane, attempts: 1, only: identity)
                    recheckPasses += 1
                    if let failure = outcome.failure {
                        StagingInstallLane.log("stranded-update background check \(step) couldn't read the work registry (\(failure)); checking again.")
                        continue
                    }
                    guard let kind = outcome.kinds[id], kind.rechecks else {
                        StagingInstallLane.log("stranded-update background check \(step): " + (outcome.kinds[id] != nil ? "nothing left it could free; it stops." : outcome.released ? "released; it stops." : "its hold is gone; it stops."))
                        break
                    }
                    StagingInstallLane.log("stranded-update background check \(step): still held (\(kind.rawValue)); checking again in \(recheckPauses[min(step, recheckPauses.count - 1)]).")
                }
            }
            rechecks[key]?[id] = nil
            if rechecks[key]?.isEmpty == true { rechecks[key] = nil }
        }
        rechecks[key, default: [:]][id] = (identity, task)
    }
    private static func series(_ lane: StagingInstallLane, attempts: Int, only: StagingInstallLane.HoldIdentity? = nil) async -> Outcome {
        let clock = ContinuousClock(), started = clock.now, stop = started.advanced(by: budget)
        let inherited = HostRegistryLock.deadline
        var attempt = 0
        while true {
            attempt += 1
            if attempt > 1 { inherited?.rearm() }
            // Each pass waits on the registry lock for at most the usual 5 s.
            var results = await HostRegistryLock.$deadline.withValue(inherited ?? RegistryLockDeadline()) { await lane.recoverPass(only: only) }
            var kinds: [UUID: StagingInstallWorkload.HoldKind] = [:]
            for case .retained(let id, _) in results { kinds[id] = lane.holdKinds[id] ?? .unresolved }
            let released = results.contains { if case .released = $0 { return true }; return false }
            if let failure = lane.lastRecoveryFailure {
                StagingInstallLane.log("stranded-update recovery stopped after \(attempt) pass\(attempt == 1 ? "" : "es"): it couldn't read the work registry (\(failure)).")
                return Outcome(results: results, kinds: kinds, attempts: attempt, released: released, failure: failure)
            }
            let transient = lane.transientHolds
            if transient.isEmpty || released || attempts == 1 { return Outcome(results: results, kinds: kinds, attempts: attempt, released: released, failure: nil) }
            let pause = pauses[min(attempt - 1, pauses.count - 1)]
            guard attempt < attempts, clock.now.advanced(by: pause) < stop else {
                let took = clock.now - started
                let seconds = String(format: "%.1f", Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18)
                results = results.map { result in
                    guard case .retained(let id, let reason) = result, transient.contains(id) else { return result }
                    return .retained(id, reason: "Silkwire checked \(attempt) times over \(seconds) s and still couldn't prove that this update's processes have exited. Last check: " + reason)
                }
                StagingInstallLane.log("stranded-update recovery gave up after \(attempt) passes over \(seconds) s; the hold stays, and is checked again in the background.")
                return Outcome(results: results, kinds: kinds, attempts: attempt, released: false, failure: nil)
            }
            StagingInstallLane.log("stranded-update recovery pass \(attempt) couldn't verify the exit; checking again in \(pause).")
            try? await Task.sleep(for: pause)
        }
    }
}
