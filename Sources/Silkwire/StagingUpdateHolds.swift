import Foundation
import Darwin

/// One piece of saved work that would hold up a Staging update, in plain words.
/// Decided only from saved evidence (`PhysicalWorkOwnership.HoldEvidence`) and, for work
/// recorded in THIS boot, the owner process's exact kernel identity. Nothing here ever
/// signals, stops or waits on a process; a process ID alone is never evidence.
struct UpdateBlocker: Equatable, Sendable {
    enum State: Equatable, Sendable {
        /// Real Silkwire work: its Silkwire process is running now, in this boot.
        case running
        /// Proved stopped. Clearing its hold touches no process.
        case provenStopped(String)
        /// The evidence is missing or ambiguous. Never cleared from the update window.
        case needsRecovery(String)
    }
    enum Action: String, Sendable, CaseIterable {
        case clearAndContinue = "Clear and continue"
        case wait = "Wait"
        case stopAndContinue = "Stop it and continue"
        /// For an interrupted Staging install only: runs the install's own evidence-based
        /// recovery again. It frees nothing it can't prove, so it is not a Clear button.
        case checkAgain = "Check again"
    }
    let operationID: UUID
    /// Whose it is ("Claude") and what it was ("Grok diagnostic").
    let who: String
    let what: String
    let kind: PhysicalWorkOwnership.Kind
    let state: State
    /// The exact record this verdict was made from. Clearing refuses a record that changed.
    let record: PhysicalWorkOwnership.Record
    /// An interrupted Staging install from this boot whose journal survives: the install's own
    /// recovery can free it, from evidence, and its file repair then runs first.
    var installRecoverable = false
    /// For such an install, what its own check found last, when Silkwire's background re-check
    /// can still free it on its own (round 5): couldn't verify, still running, may be running.
    var recheck: StagingInstallWorkload.HoldKind? = nil
    var freesItself: Bool { installRecoverable && recheck?.rechecks == true }
    var title: String { "\(who) · \(what)" }
    var status: String {
        switch state {
        case .running: return "Still running"
        case .provenStopped: return "Stopped"
        case .needsRecovery:
            guard freesItself, let recheck else { return "Needs recovery" }
            switch recheck {
            case .unverified: return "Waiting to confirm"
            case .running: return "Still running"
            case .mayBeRunning: return "May still be running"
            case .unresolved: return "Needs recovery"
            }
        }
    }
    var reason: String {
        switch state {
        case .running: return kind == .exclusiveOperation ? "Another \(AppEdition.stagingWord)install or rollback is running now." : "It is running now in Silkwire."
        case .provenStopped(let why), .needsRecovery(let why): return why
        }
    }
    /// Whether one more Mac restart is enough to clear it.
    var restartClears: Bool {
        guard case .needsRecovery(let why) = state else { return false }
        return why.range(of: "restart the Mac", options: .caseInsensitive) != nil && !why.contains("Restarting won't clear it")
    }
    /// One line for the window and for Terminal.
    var line: String { "\(title) — \(status). \(reason)" }
}

/// What the update window shows before any progress step, and which buttons it offers.
/// Proved-stopped work gets one button. Running work gets Wait, or Stop where this process
/// can really stop it. Anything that needs recovery gets no Clear button at all.
struct UpdateBlockerPanel: Equatable, Sendable {
    let blockers: [UpdateBlocker]
    /// Whether "Stop it and continue" can be honoured here: only the Silkwire process that
    /// owns running work can stop it and see its confirmed exit.
    let canStop: Bool
    var needsRecovery: [UpdateBlocker] { blockers.filter { if case .needsRecovery = $0.state { return true }; return false } }
    var running: [UpdateBlocker] { blockers.filter { $0.state == .running } }
    var provenStopped: [UpdateBlocker] { blockers.filter { if case .provenStopped = $0.state { return true }; return false } }
    var actions: [UpdateBlocker.Action] {
        if !needsRecovery.isEmpty, needsRecovery.allSatisfy(\.installRecoverable) { return [.checkAgain] }
        guard needsRecovery.isEmpty, !blockers.isEmpty else { return [] }
        if !running.isEmpty { return canStop ? [.wait, .stopAndContinue] : [.wait] }
        return [.clearAndContinue]
    }
    /// Every hold that needs recovery is an interrupted install that frees itself once its
    /// own check can prove it ended: the update then goes on by itself.
    var waitsOnItsOwn: Bool { !needsRecovery.isEmpty && needsRecovery.allSatisfy(\.freesItself) }
    var heading: String {
        if blockers.isEmpty { return "Nothing is holding up the update." }
        if waitsOnItsOwn {
            if needsRecovery.contains(where: { $0.recheck == .running }) { return "The last update is still running." }
            if needsRecovery.contains(where: { $0.recheck == .mayBeRunning }) { return "The last update may still be running." }
            return "Waiting to confirm the last update finished."
        }
        if !needsRecovery.isEmpty { return "The update can't start: Silkwire can't prove that \(needsRecovery.count == 1 ? "this work has" : "all of this work has") stopped." }
        if !running.isEmpty { return "Silkwire work is still running. The update waits for it, or you can stop it first." }
        return "Earlier work is proved to have stopped. Clearing its saved hold lets the update start."
    }
    /// A plain note under the buttons when one of them is missing.
    var footnote: String? {
        if waitsOnItsOwn {
            return "Silkwire never clears a hold it can't prove is finished. It keeps checking on its own, and the update goes on by itself once every process that install started is proved to have exited (it repairs the app's files first). Check again checks right now."
        }
        if !needsRecovery.isEmpty, needsRecovery.allSatisfy(\.installRecoverable) {
            return "Silkwire never clears a hold it can't prove is finished. Check again runs the interrupted install's own check: it frees the update only once every process that install started is proved to have exited, and the update then repairs the app's files first."
        }
        if !needsRecovery.isEmpty { return "Silkwire never clears a hold it can't prove is finished. " + (needsRecovery.allSatisfy(\.restartClears) ? "Restart the Mac, open \(AppEdition.displayName), then try Update again." : "Cancel the update, and send this text to whoever is helping you.") }
        if !running.isEmpty && !canStop { return "To stop it first, cancel the update and stop it in \(AppEdition.displayName)." }
        return nil
    }
    var lines: [String] { blockers.map(\.line) }
}

enum UpdateBlockerCheck {
    /// A seat's display name by seat ID, for holds older builds saved without a name. The app
    /// points this at each seat's own name (first-day tidy); the standalone installer helper,
    /// which compiles this file without the library, falls back to the providers' names.
    static var seatName: (String) -> String? = { ["claude": "Claude", "codex": "Codex", "grok": "Grok"][$0] }
    /// Classifies every held record except `excluding` (the update's own lane).
    /// `ownerRunning` is asked only about work recorded in the current boot.
    /// `installJournals` names exclusive holds whose install journal from this boot survives.
    static func classify(_ evidence: PhysicalWorkOwnership.HoldEvidence, excluding: UUID? = nil,
                         boot: PhysicalWorkOwnership.BootIdentity?, installJournals: Set<UUID> = [],
                         ownerRunning: (PhysicalWorkOwnership.Record) -> Bool = ownerProcessRunning) -> [UpdateBlocker] {
        evidence.held.filter { $0.operationID != excluding }.map { record in
            var verdict = classifyOne(record, evidence, boot: boot, ownerRunning: ownerRunning)
            if record.owner.kind.isExclusive, installJournals.contains(record.operationID), case .needsRecovery = verdict.state { verdict.installRecoverable = true }
            return verdict
        }
    }
    private static func classifyOne(_ record: PhysicalWorkOwnership.Record, _ evidence: PhysicalWorkOwnership.HoldEvidence,
                                    boot: PhysicalWorkOwnership.BootIdentity?,
                                    ownerRunning: (PhysicalWorkOwnership.Record) -> Bool) -> UpdateBlocker {
        let note = evidence.notes[record.operationID], legacy = evidence.legacyBoots[record.operationID]
        let (who, what) = names(record, note: note)
        func blocker(_ state: UpdateBlocker.State) -> UpdateBlocker {
            UpdateBlocker(operationID: record.operationID, who: who, what: what, kind: record.owner.kind, state: state, record: record)
        }
        guard let boot else {
            return blocker(.needsRecovery("This Mac didn't say which boot it is in, so Silkwire can't tell whether this work is from before the last restart. Restarting won't clear it."))
        }
        if let proof = PhysicalWorkOwnership.earlierBootProof(note: note, legacy: legacy, current: boot) {
            return blocker(.provenStopped("It ran before this Mac last restarted, and no process outlives a restart. " + proof))
        }
        let unfinished = record.phase == .uncertain
            ? "It finished, but Silkwire has no proof that its worker processes exited."
            : "Its worker processes were never proved to have exited."
        if note?.ownerBoot != nil {
            // Recorded by its owner in THIS boot, so its owner's kernel identity is meaningful.
            if ownerRunning(record) {
                if record.phase == .uncertain {
                    return blocker(.needsRecovery(unfinished + " The Silkwire process that ran it is still open. Use Release on its job card if it has one, or restart the Mac: Silkwire clears it on the next start."))
                }
                return blocker(.running)
            }
            if record.phase == .reserved {
                return blocker(.provenStopped("It never started: Silkwire saved its place, but the Silkwire process that saved it has quit without starting any worker, and only that process could have started one."))
            }
            // A teammate's own workspace can be checked from its room (NativeTrustedWorkspaces.closeRecovery).
            let restart = "estart the Mac: Silkwire clears it on the next start, since no process outlives a restart."
            return blocker(.needsRecovery(unfinished + " The Silkwire process that ran it has quit, and its workers could have outlived it. "
                + (record.owner.kind == .foregroundBuild ? "Ask \(who == "A teammate" ? "its teammate" : who) to release this task in the room it came from: Silkwire checks those processes and clears it if they have all ended. Or r" : "R") + restart))
        }
        // Older builds: no owner-recorded boot.
        if record.phase != .uncertain, record.ownerUnique != nil, ownerRunning(record) {
            return blocker(.running)
        }
        let problems = [evidence.notesProblem, evidence.legacyProblem].compactMap { $0 }
        if note?.seenBoot == nil, legacy == nil {
            if !problems.isEmpty {
                return blocker(.needsRecovery(unfinished + " Silkwire's restart record can't be read (\(problems.joined(separator: "; "))), so it can't tell when this work ran. Restarting won't clear it."))
            }
            return blocker(.needsRecovery(unfinished + " An older Silkwire build saved this hold without recording which boot its worker ran in, so nothing proves the worker stopped. Silkwire notes it the next time it opens; after the Mac restarts once more, it clears on the next start."))
        }
        return blocker(.needsRecovery(unfinished + " An older Silkwire build recorded this hold during the current boot without saying whether its worker started before or after the last restart, so nothing proves the worker stopped. Restart the Mac: Silkwire clears it on the next start."))
    }

    /// Who and what, from the saved note; for holds saved by older builds, from the parts of
    /// the record that say it (a private workspace lives at .../<teammate>/<run>).
    static func names(_ record: PhysicalWorkOwnership.Record, note: PhysicalWorkOwnership.WorkNote?) -> (String, String) {
        if let who = note?.who, !who.isEmpty, let what = note?.what, !what.isEmpty { return (who, what) }
        if record.owner.kind == .exclusiveOperation { return ("\(AppEdition.displayName)", "Install or rollback") }
        let parts = record.workspace.path.split(separator: "/").map(String.init)
        // The seat folder names its seat ID; show that seat's own name (first-day tidy).
        let who = note?.who ?? (parts.count >= 2 && UUID(uuidString: parts[parts.count - 1]) != nil ? seatName(parts[parts.count - 2].lowercased()) : nil) ?? "A teammate"
        let what = note?.what ?? (record.owner.kind == .backgroundJob ? "Background job" : "Private workspace") + (note?.ownerBoot == nil ? " (its name wasn't saved by the older build)" : "")
        return (who, what)
    }

    /// True only if the exact Silkwire process that owns this record is running now: same PID
    /// AND same kernel unique ID AND a Silkwire executable. Call only for current-boot work:
    /// unique IDs restart at every boot. It reads; it never signals or waits.
    static func ownerProcessRunning(_ record: PhysicalWorkOwnership.Record) -> Bool {
        guard let unique = record.ownerUnique, record.ownerPID > 1 else { return false }
        if record.ownerPID == getpid() { return unique == PhysicalWorkOwnership.ownUnique }
        guard case .live(let id)? = try? StagingInstallWorkload.identity(record.ownerPID), id.unique == unique else { return false }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(record.ownerPID, &buffer, UInt32(buffer.count)) > 0 else { return false }
        let path = String(cString: buffer)
        guard case .live(let again)? = try? StagingInstallWorkload.identity(record.ownerPID), again == id else { return false }
        return path.range(of: "silkwire", options: .caseInsensitive) != nil
    }

    /// The check, run against the live registry (which first frees holds proved to be from an
    /// earlier boot, and logs them).
    /// A lock that outlasts the patience window ends the check with its plain reason; it is
    /// never taken to mean the sweep found nothing (and never earns a second window).
    static func inspect(_ storage: HostOwnershipStorage, excluding: UUID? = nil,
                        boot: PhysicalWorkOwnership.BootIdentity? = PhysicalWorkOwnership.currentBoot,
                        ownerRunning: @escaping @Sendable (PhysicalWorkOwnership.Record) -> Bool = ownerProcessRunning) async throws -> [UpdateBlocker] {
        if let boot {
            do { _ = try await storage.releaseEarlierBootHolds(boot) }
            catch PhysicalWorkOwnership.Failure.registryBusy { throw PhysicalWorkOwnership.Failure.registryBusy }
            catch {} // A damaged restart record: the evidence below reports it per hold.
        }
        let evidence = try await storage.holdEvidence()
        let journals = Set(StagingInstallLane.journals(in: storage.directory).filter { boot != nil && $0.bootSession == boot?.session }.map(\.operationID))
        return classify(evidence, excluding: excluding, boot: boot, installJournals: journals, ownerRunning: ownerRunning)
    }

    /// "Clear and continue": frees only holds that are proved stopped, re-proving each one
    /// against the registry as it is now. Anything else is left exactly as it is. Returns the
    /// blockers that remain.
    static func clearProvenStopped(_ storage: HostOwnershipStorage, excluding: UUID? = nil,
                                   boot: PhysicalWorkOwnership.BootIdentity? = PhysicalWorkOwnership.currentBoot,
                                   ownerRunning: @escaping @Sendable (PhysicalWorkOwnership.Record) -> Bool = ownerProcessRunning) async throws -> [UpdateBlocker] {
        guard let boot else { return try await inspect(storage, excluding: excluding, boot: nil, ownerRunning: ownerRunning) }
        _ = try await storage.releaseEarlierBootHolds(boot)
        for blocker in try await inspect(storage, excluding: excluding, boot: boot, ownerRunning: ownerRunning) {
            guard case .provenStopped(let why) = blocker.state, blocker.record.phase == .reserved else { continue }
            // Re-proved here, then committed only if the record is exactly as inspected.
            guard !ownerRunning(blocker.record) else { continue }
            try? await storage.releaseUnstarted(blocker.record, boot: boot, evidence: "Cleared before a \(AppEdition.stagingWord)update: " + why + " Nothing was rerun.")
        }
        return try await inspect(storage, excluding: excluding, boot: boot, ownerRunning: ownerRunning)
    }

    /// A read-only report for a registry Silkwire may be using now (`silkwire-staging-installer
    /// holds`). It takes a shared lock and changes nothing: no sweep, no notes, no clearing.
    static func readOnlyReport(directory: URL, boot: PhysicalWorkOwnership.BootIdentity? = PhysicalWorkOwnership.currentBoot) -> String {
        do {
            let evidence = try PhysicalWorkOwnership.readOnlyHoldEvidence(directory: directory)
            let blockers = classify(evidence, boot: boot)
            guard !blockers.isEmpty else { return "No saved work holds the update lane. Nothing was changed." }
            let panel = UpdateBlockerPanel(blockers: blockers, canStop: false)
            return ([panel.heading] + blockers.map { "• " + $0.line + " [operation \($0.operationID.uuidString), saved state \($0.record.phase.rawValue)]" }
                + [panel.footnote].compactMap { $0 } + ["Read-only check: nothing was changed."]).joined(separator: "\n")
        } catch {
            return "Silkwire couldn't read its work registry: " + ((error as? LocalizedError)?.errorDescription ?? String(describing: error)) + " Nothing was changed."
        }
    }

    /// Names each blocker by owner and task, for the waiting line, or nil when nothing blocks.
    static func waitingText(_ blockers: [UpdateBlocker]) -> String? {
        guard !blockers.isEmpty else { return nil }
        return "Holding it up: " + blockers.map { "\($0.title) (\($0.status.lowercased()))" }.joined(separator: "; ") + "."
    }
}

/// The update helper's whole path from "Update" to the installer, shared by the graphical
/// helper and its tests: interrupted-install recovery, the blocker window, then the exclusive
/// lane, all under ONE registry-lock deadline. Lock contention that outlasts it ends the
/// attempt with the plain timeout, before the installer runs. Time spent waiting for real
/// work, or for the person to choose, never counts against it.
@MainActor enum StagingUpdateGate {
    /// What holds the update up, after the evidence-based install recovery has run, so an
    /// interrupted install that its journal can prove finished never blocks (its files are
    /// then repaired first, by the installer's own progress marker).
    static func blockers(_ lane: StagingInstallLane, excluding: UUID? = nil) async throws -> [UpdateBlocker] {
        let recovery = await lane.recoverInterrupted()
        // An interrupted install that is still held says what its own check found, plainly:
        // "Waiting to confirm the last update finished: …", or that it is still running.
        var held: Set<UUID> = []
        for case .retained(let id, _) in recovery { held.insert(id) }
        return try await UpdateBlockerCheck.inspect(lane.coordinator.storage, excluding: excluding).map { blocker in
            guard blocker.installRecoverable, held.contains(blocker.operationID), let text = lane.holdText(blocker.operationID) else { return blocker }
            var named = UpdateBlocker(operationID: blocker.operationID, who: blocker.who, what: blocker.what, kind: blocker.kind,
                                      state: .needsRecovery("An interrupted \(AppEdition.stagingWord)install. " + text), record: blocker.record)
            named.installRecoverable = true
            named.recheck = StrandedUpdateRecovery.hold(blocker.operationID, in: lane.coordinator.storage.directory)?.kind ?? lane.holdKinds[blocker.operationID]
            return named
        }
    }
    /// For a panel that waits on its own: true once a watched install no longer holds its place
    /// (the background re-check freed it) or what its check found has changed. Reads only.
    static func lookAgain(_ panel: UpdateBlockerPanel, _ storage: HostOwnershipStorage) -> (@MainActor () async -> Bool)? {
        guard panel.waitsOnItsOwn else { return nil }
        let watched: [(UUID, StagingInstallWorkload.HoldKind?)] = panel.needsRecovery.map { ($0.operationID, $0.recheck) }
        return {
            guard let state = try? await storage.admissionState() else { return false }
            for (id, kind) in watched {
                if !state.held.contains(where: { $0.operationID == id }) { return true }
                if StrandedUpdateRecovery.hold(id, in: storage.directory)?.kind != kind { return true }
            }
            return false
        }
    }
    /// `checked`: the Staging app already showed what was running, so running work alone is
    /// not asked about again. `cancelled` is the error thrown when the person cancels.
    static func run<T: Sendable>(_ lane: StagingInstallLane, action: StagingInstallLane.Action, operationID: UUID,
                                 excluding: UUID?, checked: Bool, window: StagingUpdateWindow?,
                                 resource: URL?, mayOperate: @escaping @MainActor () -> Bool,
                                 status: @escaping @MainActor (String) -> Void,
                                 log: @escaping @MainActor (String) -> Void = { _ in },
                                 cancelled: @escaping @MainActor () -> Error,
                                 deadline: RegistryLockDeadline = RegistryLockDeadline(),
                                 body: @escaping @Sendable () throws -> T) async throws -> T {
        try await HostRegistryLock.$deadline.withValue(deadline) {
            if let window {
                var found = try await blockers(lane, excluding: excluding)
                found.map(\.line).forEach(log)
                if checked, found.allSatisfy({ $0.state == .running }) { found = [] }
                while !found.isEmpty {
                    let panel = UpdateBlockerPanel(blockers: found, canStop: false)
                    window.showBlockers(panel)
                    // An interrupted install that frees itself needs no click: once the background
                    // re-check has freed it (or what it found changed), look again on our own.
                    let decision = await window.blockerDecision(lookAgainWhen: lookAgain(panel, lane.coordinator.storage))
                    deadline.rearm() // The person's time to choose is not lock contention.
                    switch decision {
                    case .cancel: throw cancelled()
                    case .wait, .stopAndContinue: found = []
                    case .clearAndContinue: found = try await UpdateBlockerCheck.clearProvenStopped(lane.coordinator.storage, excluding: excluding)
                    case .checkAgain: found = try await blockers(lane, excluding: excluding)
                    }
                    // A Cancel pressed while that check was still reading the registry stands.
                    if window.cancelRequested { throw cancelled() }
                }
                // Last look before admission: once Cancel was chosen, the update never starts.
                if window.cancelRequested { throw cancelled() }
                window.start()
            }
            return try await lane.run(action, operationID: operationID, requester: UUID(), resource: resource,
                                      mayOperate: mayOperate, status: status, body: body)
        }
    }
}
