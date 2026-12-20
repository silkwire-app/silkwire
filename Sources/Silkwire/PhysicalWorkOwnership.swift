import Foundation
import Darwin

/// Cooperative, host-owned admission for physical work. No implicit storage path,
/// provider, timer, PID-based recovery, or deinit release. Call from a disk executor.
/// Every participant MUST use the same durable registry directory and capacity.
///
/// Two kinds of admitted work (see docs/safe-parallel-ownership.md):
/// - Private workspace work (`foregroundBuild`, `backgroundJob`) runs side by side up to
///   `capacity`, never two on the same or overlapping workspace (`workspaceBusy`).
/// - Exclusive work (`exclusiveOperation`) touches shared, machine-wide resources. It is
///   admitted only when nothing else holds resources, and while it is held or queued no
///   new private work is admitted (`exclusiveHeld` / `exclusivePending`). Its queue entry
///   (`ExclusiveWaiter`) never holds physical work, so it only orders admission: safety
///   always comes from the held records.
struct PhysicalWorkOwnership: Sendable {
    enum Failure: Error, Equatable, LocalizedError {
        case invalidInput, unsafeRegistry, unavailable, registryBusy
        case configurationMismatch, workspaceBusy, limitReached, operationAlreadyKnown, invalidLease
        case invalidTransition
        /// Private work refused while an exclusive operation holds the registry.
        case exclusiveHeld
        /// Private work refused while an exclusive operation is queued (it waits for the
        /// running work and is not starved by new arrivals).
        case exclusivePending
        case io(Int32)
        /// Plain words for people. An internal code is never the only explanation.
        var errorDescription: String? {
            switch self {
            case .invalidInput: return "Silkwire's work registry refused a request it could not understand. Nothing was changed."
            case .unsafeRegistry: return "Silkwire's work registry folder or one of its files has unexpected owner or permissions, so Silkwire will not trust it. Nothing was changed."
            case .unavailable: return "Silkwire's work registry could not be read or saved just now. Nothing was changed."
            case .registryBusy: return "Another Silkwire process was using the work registry at that moment and did not let go in time. Nothing was changed; try again."
            case .configurationMismatch: return "Silkwire's work registry was set up by a different build in a way this build cannot safely read. Nothing was changed."
            case .workspaceBusy: return "That workspace is still held by earlier work on it."
            case .limitReached: return "Every work place is in use."
            case .operationAlreadyKnown: return "This piece of work was already recorded once, so it cannot be started again."
            case .invalidLease: return "Only the Silkwire process that started this work can change it."
            case .invalidTransition: return "The work registry changed while this step was running, so it was not applied."
            case .exclusiveHeld: return "A \(AppEdition.stagingWord)install or other exclusive operation is running, so nothing else may start until it ends."
            case .exclusivePending: return "A \(AppEdition.stagingWord)install is waiting for running work to end, so new work waits until it has run."
            case .io(let code): return "Silkwire's work registry could not be saved (\(String(cString: strerror(code))))."
            }
        }
    }
    enum Kind: String, Codable, Sendable {
        case foregroundBuild, backgroundJob
        /// Shared, machine-wide resources: waits for, and blocks, all other work.
        case exclusiveOperation
        var isExclusive: Bool { self == .exclusiveOperation }
    }
    enum Phase: String, Codable, Sendable { case reserved, executing, uncertain, finished, abandoned }
    struct Owner: Codable, Equatable, Sendable {
        let conversationID: UUID
        let kind: Kind
    }
    struct Workspace: Codable, Equatable, Sendable {
        let path: String
        let device: UInt64
        let inode: UInt64

        /// Existing directories only. Symlinks, dot components and case aliases
        /// converge by physical directory identity; lexical path also stays fenced.
        static func canonical(_ url: URL) throws -> Workspace {
            guard url.isFileURL, let resolved = realpath(url.path, nil) else { throw Failure.invalidInput }
            defer { free(resolved) }
            let path = String(cString: resolved)
            let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw Failure.invalidInput }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw Failure.io(errno) }
            return Workspace(path: path, device: UInt64(UInt32(bitPattern: info.st_dev)), inode: UInt64(info.st_ino))
        }
        fileprivate func conflicts(_ other: Workspace) -> Bool {
            path == other.path || (device == other.device && inode == other.inode)
        }
    }
    struct Record: Codable, Equatable, Sendable {
        let operationID: UUID
        let owner: Owner
        let ownerPID: Int32 // Diagnostic only: never used to reclaim ownership.
        /// The owning process's kernel unique ID (never reused, unlike a PID). Nil in
        /// records written by older builds.
        var ownerUnique: UInt64? = nil
        let workspace: Workspace
        let createdAt: Date
        fileprivate let secret: UUID
        var phase: Phase
        var stopRequested: Bool
        var evidence: String?
        var executionAttemptID: UUID { secret }
        var holdsResources: Bool { phase != .finished && phase != .abandoned }
        var exclusive: Bool { owner.kind.isExclusive }
    }
    /// A queued exclusive request. Holds no physical work: it only fences NEW private
    /// admissions so the exclusive operation is not starved. The waiter refreshes it on
    /// every attempt; an entry not refreshed within `waiterLifetime` (its process died or
    /// gave up) is pruned. Pruning can only change ordering, never exclusion.
    struct ExclusiveWaiter: Codable, Equatable, Sendable {
        let operationID: UUID
        let owner: Owner
        let queuedAt: Date
        var refreshedAt: Date
        var ownerPID: Int32? = nil
        var ownerUnique: UInt64? = nil
    }
    enum ExclusiveReservation: Sendable {
        case admitted(Lease)
        /// Still queued: `holders` records hold resources, `ahead` exclusive requests are earlier.
        case waiting(holders: Int, ahead: Int)
    }
    struct AdmissionState: Sendable {
        let capacity: Int
        let records: [Record]
        let exclusiveWaiters: [ExclusiveWaiter]
        var held: [Record] { records.filter(\.holdsResources) }
        var exclusiveHeld: Record? { held.first(where: \.exclusive) }
    }
    /// Opaque authority for the admitting process, deliberately not Codable.
    struct Lease: Sendable {
        let operationID: UUID
        fileprivate let secret: UUID
    }
    private struct Alias: Codable { let workspace: Workspace; let conflictRoot: Workspace }
    private struct Ledger: Codable {
        var version: Int
        var capacity: Int
        var records: [Record]
        var hostAliases: [Alias]? = nil
        var hostJobIdentities: [String: String]? = nil
        /// Version 3 only. FIFO: only the first live waiter may be admitted.
        var exclusiveWaiters: [ExclusiveWaiter]? = nil
    }
    /// Boot stamps live beside the ledger, not in it: older builds rewrite the ledger and
    /// drop fields they don't know, but they never touch this file. A stamp only says the
    /// work existed in that boot, so losing one costs a restart, never safety. Dates never
    /// stand in for it: unstamped work is stamped now and waits for a later restart.
    private struct BootStamps: Codable { var sessions: [String: String] = [:] }
    private static let stampsFile = "boot-stamps.json"
    /// What Silkwire knows about one hold, kept beside the ledger in `work-notes.json`.
    /// Older builds never read or write this file, so nothing in it is lost when they
    /// rewrite the ledger or `boot-stamps.json`.
    struct WorkNote: Codable, Equatable, Sendable {
        /// The boot the OWNER process ran in, saved by that process when it reserved the work.
        /// Every worker it started ran in that boot too, and no process outlives its boot.
        var ownerBoot: String?
        /// The boot in which a sweep first found this hold with no boot record at all. It only
        /// proves the work already existed then; it says nothing about when it started.
        var seenBoot: String?
        /// Whose work it is and what it was, for people ("Claude", "Grok diagnostic").
        var who: String?
        var what: String?
    }
    private struct WorkNotes: Codable { var version = 1; var notes: [String: WorkNote] = [:] }
    private static let notesFile = "work-notes.json"
    static let clearedLogFile = "cleared-holds.log"
    /// Everything a blocker check needs, read in one locked transaction.
    struct HoldEvidence: Sendable {
        let records: [Record]
        let notes: [UUID: WorkNote]
        /// Entries in `boot-stamps.json`. Older builds wrote these both when work started and
        /// when a sweep first saw it, so an entry alone never says which.
        let legacyBoots: [UUID: String]
        let notesProblem: String?
        let legacyProblem: String?
        var held: [Record] { records.filter(\.holdsResources) }
    }
    private let root: Workspace
    let capacity: Int
    private static let byteLimit = 4 * 1024 * 1024
    private static let recordLimit = 10_000
    private static let waiterLimit = 64
    static let waiterLifetime: TimeInterval = 15
    /// Version 3 adds exclusive operations and capacity migration. Every older binary
    /// accepts only versions 1 and 2, so it refuses a v3 ledger instead of reading an
    /// exclusive record as ordinary workspace work.
    private static let currentVersion = 3

    /// Caller provisions a stable, private, mode-0700 directory on a local disk.
    /// Missing state behind an existing lock fails closed (including interrupted
    /// bootstrap). Never delete, rotate or replace either file while in service.
    init(directory: URL, capacity: Int) throws {
        guard (1...256).contains(capacity) else { throw Failure.invalidInput }
        root = try Workspace.canonical(directory); self.capacity = capacity
        try transaction(bootstrap: true) { _ in }
    }

    /// Reserves workspace AND one global worker slot in one durable transaction.
    /// An operation UUID is an idempotency fence, including after completion.
    /// No cancellation check after commit: a committed lease must reach its caller.
    /// Private workspace work only; exclusive work uses `reserveExclusive`.
    func reserve(workspace: URL, owner: Owner, operationID: UUID) throws -> Lease {
        try Task.checkCancellation()
        guard !owner.kind.isExclusive else { throw Failure.invalidInput }
        let requested = try Workspace.canonical(workspace)
        return try lockedTransaction { ledger, directory in
            let canonical = Self.conflictRoot(requested, in: ledger)
            try Task.checkCancellation()
            guard !ledger.records.contains(where: { $0.operationID == operationID }) else { throw Failure.operationAlreadyKnown }
            guard !ledger.records.contains(where: { $0.holdsResources && $0.exclusive }) else { throw Failure.exclusiveHeld }
            guard (ledger.exclusiveWaiters ?? []).isEmpty else { throw Failure.exclusivePending }
            guard !ledger.records.contains(where: { $0.holdsResources && $0.workspace.conflicts(canonical) }) else { throw Failure.workspaceBusy }
            guard ledger.records.filter(\.holdsResources).count < capacity else { throw Failure.limitReached }
            guard ledger.records.count < Self.recordLimit else { throw Failure.unavailable }
            stampNewWork(operationID, ledger: ledger, directory: directory)
            noteOwnerBoot(operationID, ledger: ledger, directory: directory)
            let secret = UUID()
            ledger.records.append(Record(operationID: operationID, owner: owner, ownerPID: getpid(), ownerUnique: Self.ownUnique, workspace: canonical,
                createdAt: Date(), secret: secret, phase: .reserved, stopRequested: false))
            return Lease(operationID: operationID, secret: secret)
        }
    }

    /// Queues (or refreshes) an exclusive request and admits it once NOTHING else holds
    /// resources and no earlier exclusive request is queued. `resource` names what it
    /// touches (diagnostic; any existing directory). Call again until `.admitted`, or
    /// `withdrawExclusive` when giving up. The queue entry is committed even while
    /// waiting, so new private work is refused from the first call.
    func reserveExclusive(resource: URL, owner: Owner, operationID: UUID) throws -> ExclusiveReservation {
        try Task.checkCancellation()
        guard owner.kind.isExclusive else { throw Failure.invalidInput }
        let workspace = try Workspace.canonical(resource)
        return try lockedTransaction { ledger, directory in
            try Task.checkCancellation()
            guard !ledger.records.contains(where: { $0.operationID == operationID }) else { throw Failure.operationAlreadyKnown }
            let now = Date()
            var waiters = ledger.exclusiveWaiters ?? []
            if let index = waiters.firstIndex(where: { $0.operationID == operationID }) {
                guard waiters[index].owner == owner else { throw Failure.operationAlreadyKnown }
                waiters[index].refreshedAt = now
            } else {
                guard waiters.count < Self.waiterLimit else { throw Failure.limitReached }
                waiters.append(ExclusiveWaiter(operationID: operationID, owner: owner, queuedAt: now, refreshedAt: now,
                    ownerPID: getpid(), ownerUnique: Self.ownUnique))
            }
            ledger.version = Self.currentVersion
            let holders = ledger.records.filter(\.holdsResources).count
            let ahead = waiters.prefix(while: { $0.operationID != operationID }).count
            guard holders == 0, ahead == 0, ledger.records.count < Self.recordLimit else {
                ledger.exclusiveWaiters = waiters
                return .waiting(holders: holders, ahead: ahead)
            }
            waiters.removeFirst()
            ledger.exclusiveWaiters = waiters.isEmpty ? nil : waiters
            noteOwnerBoot(operationID, ledger: ledger, directory: directory)
            let secret = UUID()
            ledger.records.append(Record(operationID: operationID, owner: owner, ownerPID: getpid(), ownerUnique: Self.ownUnique, workspace: workspace,
                createdAt: now, secret: secret, phase: .reserved, stopRequested: false))
            return .admitted(Lease(operationID: operationID, secret: secret))
        }
    }
    /// Removes a queued exclusive request (no-op once admitted or unknown).
    func withdrawExclusive(operationID: UUID) throws {
        try transaction { ledger in
            guard let waiters = ledger.exclusiveWaiters else { return }
            let remaining = waiters.filter { $0.operationID != operationID }
            ledger.exclusiveWaiters = remaining.isEmpty ? nil : remaining
        }
    }
    func admissionState() throws -> AdmissionState {
        try transaction { AdmissionState(capacity: capacity, records: $0.records, exclusiveWaiters: $0.exclusiveWaiters ?? []) }
    }

    /// Durable submit identity tombstones, independent of bounded result archives.
    /// A crash between this claim and the runner enqueue requires review, never replay.
    func claimHostJob(operationID: UUID, fingerprint: String) throws -> Bool {
        guard fingerprint.count == 64, fingerprint.allSatisfy({ $0.isHexDigit }) else { throw Failure.invalidInput }
        return try transaction { ledger in
            let key = operationID.uuidString
            if let existing = ledger.hostJobIdentities?[key] {
                guard existing == fingerprint else { throw Failure.operationAlreadyKnown }
                return false
            }
            guard (ledger.hostJobIdentities?.count ?? 0) < Self.recordLimit else { throw Failure.unavailable }
            ledger.version = max(ledger.version, 2) // Older D2 binaries must refuse, never erase host metadata.
            var identities = ledger.hostJobIdentities ?? [:]; identities[key] = fingerprint; ledger.hostJobIdentities = identities
            return true
        }
    }
    /// Trusted host mapping, persisted in the SAME locked ledger for helpers/reopens.
    /// Agent paths/receipt fields cannot call this API. Mappings cannot be retargeted.
    func registerHostAlias(_ alias: URL, conflictRoot: URL) throws {
        let workspace = try Workspace.canonical(alias), source = try Workspace.canonical(conflictRoot)
        try transaction { ledger in
            let root = Self.conflictRoot(source, in: ledger)
            let existing = Self.conflictRoot(workspace, in: ledger)
            if (ledger.hostAliases ?? []).contains(where: { $0.workspace.conflicts(workspace) }) || !existing.conflicts(workspace) {
                guard existing.conflicts(root) else { throw Failure.configurationMismatch }
                return
            }
            // Do not rewrite the conflict key of already-admitted physical work.
            guard !ledger.records.contains(where: { $0.holdsResources && $0.workspace.conflicts(workspace) }) else { throw Failure.workspaceBusy }
            guard (ledger.hostAliases?.count ?? 0) < Self.recordLimit else { throw Failure.unavailable }
            ledger.version = max(ledger.version, 2)
            ledger.hostAliases = (ledger.hostAliases ?? []) + [Alias(workspace: workspace, conflictRoot: root)]
        }
    }
    func hostConflictRoot(_ url: URL) throws -> Workspace {
        let workspace = try Workspace.canonical(url)
        return try transaction { Self.conflictRoot(workspace, in: $0) }
    }
    private static func conflictRoot(_ workspace: Workspace, in ledger: Ledger) -> Workspace {
        // Hosts register exact execution roots; unknown descendants are conservatively
        // mapped when they lie beneath a registered private root.
        let match = (ledger.hostAliases ?? []).filter {
            $0.workspace.conflicts(workspace) || workspace.path.hasPrefix($0.workspace.path + "/")
        }.max { $0.workspace.path.count < $1.workspace.path.count }
        return match?.conflictRoot ?? workspace
    }

    /// Must commit BEFORE dispatch. After this succeeds, any error is potentially
    /// physical execution and cannot use abandonBeforeExecution.
    func beginExecution(_ lease: Lease) throws {
        try Task.checkCancellation()
        try update(lease) { record in
            try Task.checkCancellation()
            guard record.phase == .reserved, !record.stopRequested else { throw Failure.invalidTransition }
            record.phase = .executing
        }
    }
    /// Stop is a durable intent, never physical completion or resource release.
    /// The caller must also fence new operations and cancel its physical executor.
    func requestStop(_ lease: Lease) throws {
        try update(lease) { record in
            guard record.holdsResources else { throw Failure.invalidTransition }
            record.stopRequested = true
        }
    }
    func abandonBeforeExecution(_ lease: Lease) throws {
        try update(lease) { record in
            guard record.phase == .reserved else { throw Failure.invalidTransition }
            record.phase = .abandoned
        }
    }
    /// Trusted executor attestation: the entire physical operation, including
    /// descendants, broker callbacks and remote requests, has ended. A Stop ACK,
    /// logical Task completion, timeout or thrown cancellation is NOT evidence.
    /// Preserve a separate pending-step/outcome reconciliation fence if needed.
    func finishAfterPhysicalExit(_ lease: Lease, evidence: String) throws {
        try Self.validateEvidence(evidence)
        try update(lease) { record in
            guard record.phase == .executing else { throw Failure.invalidTransition }
            record.phase = .finished; record.evidence = evidence
        }
    }
    /// A failed/unknown physical join remains counted and workspace-exclusive.
    func markUncertain(_ lease: Lease, evidence: String) throws {
        try Self.validateEvidence(evidence)
        try update(lease) { record in
            guard record.holdsResources else { throw Failure.invalidTransition }
            record.phase = .uncertain; record.evidence = evidence
        }
    }
    /// Explicit HOST recovery only, after independent physical-exit verification.
    /// Exact snapshot comparison fences concurrent Stop/phase changes. This does
    /// not authorize replay; the operation UUID tombstone is retained forever.
    func reconcileAfterPhysicalExit(_ expected: Record, evidence: String) throws {
        try Self.validateEvidence(evidence)
        try transaction { ledger in
            guard let index = ledger.records.firstIndex(where: { $0.operationID == expected.operationID }),
                  ledger.records[index] == expected, expected.holdsResources else { throw Failure.invalidTransition }
            ledger.records[index].phase = .finished
            ledger.records[index].evidence = evidence
        }
    }
    func snapshot() throws -> [Record] { try transaction { $0.records } }

    /// Identity of the current macOS boot. No process outlives the boot it started in.
    struct BootIdentity: Equatable, Sendable { let session: String }
    static let currentBoot: BootIdentity? = {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 else { return nil }
        let session = String(cString: bytes)
        return session.isEmpty ? nil : BootIdentity(session: session)
    }()
    /// The boot this work was stamped with in `boot-stamps.json`, if any.
    func bootStamp(_ operationID: UUID) throws -> String? {
        try lockedTransaction { _, directory in try readStamps(directory).sessions[operationID.uuidString] }
    }
    /// Silkwire's note on this work (`work-notes.json`), if any.
    func workNote(_ operationID: UUID) throws -> WorkNote? {
        try lockedTransaction { _, directory in try readNotes(directory).notes[operationID.uuidString] }
    }

    /// Why a hold may be freed after a restart, or nil. Decided only by the boot its OWNER
    /// recorded when it reserved the work, never by when any file was written: a sweep, an
    /// older build or a status change can rewrite a hold long after a restart, about work
    /// from before it. Without an owner-recorded boot (older builds), a boot in which the hold
    /// was already SEEN also proves the work began no later than that boot. Nothing else
    /// counts: no date, no process ID, no process lookup.
    static func earlierBootProof(note: WorkNote?, legacy: String?, current: BootIdentity) -> String? {
        if let owner = note?.ownerBoot {
            return owner == current.session ? nil : "Silkwire recorded, when this work started, that it ran in boot \(owner). This Mac has restarted since (now boot \(current.session)), and no process outlives a restart."
        }
        if let seen = [note?.seenBoot, legacy].compactMap({ $0 }).first(where: { $0 != current.session }) {
            return "This hold was already saved during boot \(seen), so its work started then or earlier. This Mac has restarted since (now boot \(current.session)), and no process outlives a restart."
        }
        return nil
    }

    /// Frees holds whose work is proved to be from an earlier boot (`earlierBootProof`),
    /// because none of their processes can still exist. Nothing is signalled, no process is
    /// looked up and no PID is consulted. A hold with no boot record at all is noted as seen in
    /// this boot instead, and is freed after a later restart. The record ends `abandoned`, never
    /// `finished`: its outcome stays unknown, it is not rerun, and its operation UUID stays a
    /// tombstone. This includes an interrupted install's exclusive hold: its file repair is
    /// driven by the installer's own progress marker, which this never touches. Every hold freed
    /// here is written to `cleared-holds.log` with the reason.
    @discardableResult func releaseHoldsFromEarlierBoots(_ boot: BootIdentity) throws -> [Record] {
        let released: [Record] = try lockedTransaction { ledger, directory in
            // A damaged legacy file still stops the sweep (older builds' evidence must not be
            // guessed at), but it no longer hides newer evidence from the blocker check.
            let saved = try readStamps(directory)
            var stamps = saved
            // An unreadable notes file is left exactly as it is (never overwritten) and its
            // holds are decided by the legacy stamps alone.
            let loadedNotes = try? readNotes(directory)
            let savedNotes = loadedNotes ?? WorkNotes()
            var notes = savedNotes
            // Taken before anything is released: stamps are saved first, so a hold freed here
            // keeps its stamp until a later sweep, in case this ledger save never lands.
            let held = Set(ledger.records.filter(\.holdsResources).map(\.operationID.uuidString))
            var released: [Record] = []
            for index in ledger.records.indices where ledger.records[index].holdsResources {
                let earlier = ledger.records[index], key = earlier.operationID.uuidString
                let note = notes.notes[key], legacy = stamps.sessions[key]
                guard let proof = Self.earlierBootProof(note: note, legacy: legacy, current: boot) else {
                    if note?.ownerBoot == nil, note?.seenBoot == nil, legacy == nil {
                        notes.notes[key, default: WorkNote()].seenBoot = boot.session
                        // Older builds read only this file; it frees the hold for them too.
                        if !earlier.exclusive { stamps.sessions[key] = boot.session }
                    }
                    continue
                }
                let note2 = "Released after a restart: \(proof) Its outcome was not changed and nothing was rerun. Earlier state: \(earlier.phase.rawValue)."
                ledger.records[index].phase = .abandoned
                ledger.records[index].evidence = earlier.evidence.map { note2 + " " + String(decoding: Data($0.utf8.prefix(2500)), as: UTF8.self) } ?? note2
                released.append(ledger.records[index])
            }
            stamps.sessions = stamps.sessions.filter { held.contains($0.key) }
            notes.notes = notes.notes.filter { held.contains($0.key) }
            if loadedNotes != nil, notes.notes != savedNotes.notes { try writeNotes(notes, directory: directory) }
            if stamps.sessions != saved.sessions { try writeStamps(stamps, directory: directory) }
            return released
        }
        logCleared(released, why: "restart")
        return released
    }

    /// Frees a hold whose reservation never began executing, once the Silkwire process that
    /// made it is proved gone in THIS boot (the caller checks that by kernel unique ID).
    /// No worker can exist: dispatch happens only after `beginExecution` commits, and only the
    /// owning process can begin. The exact-snapshot comparison refuses a record that changed.
    func releaseUnstartedReservation(_ expected: Record, boot: BootIdentity, evidence: String) throws {
        try Self.validateEvidence(evidence)
        let released: Record = try lockedTransaction { ledger, directory in
            guard let index = ledger.records.firstIndex(where: { $0.operationID == expected.operationID }),
                  ledger.records[index] == expected, expected.phase == .reserved,
                  try readNotes(directory).notes[expected.operationID.uuidString]?.ownerBoot == boot.session else { throw Failure.invalidTransition }
            ledger.records[index].phase = .abandoned
            ledger.records[index].evidence = evidence
            return ledger.records[index]
        }
        logCleared([released], why: "never started")
    }

    /// Ledger, notes and legacy stamps, read in one transaction for a blocker check. A damaged
    /// side file is reported, never fatal: the check then shows the hold as needing recovery.
    func holdEvidence() throws -> HoldEvidence {
        try lockedTransaction { ledger, directory in Self.evidence(ledger, directory: directory, read: { try readStamps($0) }, notes: { try readNotes($0) }) }
    }
    /// The same, for a read-only check of a registry Silkwire may be using right now: it takes
    /// a shared lock and never creates, repairs, prunes or writes anything.
    static func readOnlyHoldEvidence(directory url: URL) throws -> HoldEvidence {
        let directory = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw Failure.unavailable }
        defer { close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else { throw Failure.unsafeRegistry }
        let lock = openat(directory, "ownership.lock", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard lock >= 0 else { throw Failure.unavailable }
        defer { close(lock) }
        var attempts = 0
        while flock(lock, LOCK_SH | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, attempts < 400 else { throw Failure.registryBusy }
            attempts += 1; usleep(5000)
        }
        defer { flock(lock, LOCK_UN) }
        let fd = openat(directory, "ownership.json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { close(fd) }
        let ledger: Ledger
        do { ledger = try JSONDecoder().decode(Ledger.self, from: try readOnlyContents(fd)) } catch { throw Failure.unavailable }
        return evidence(ledger, directory: directory, read: { dir in
            let fd = openat(dir, stampsFile, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            if fd < 0 { if errno == ENOENT { return BootStamps() }; throw Failure.unavailable }
            defer { close(fd) }
            return try JSONDecoder().decode(BootStamps.self, from: try readOnlyContents(fd))
        }, notes: { dir in
            let fd = openat(dir, notesFile, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            if fd < 0 { if errno == ENOENT { return WorkNotes() }; throw Failure.unavailable }
            defer { close(fd) }
            return try JSONDecoder().decode(WorkNotes.self, from: try readOnlyContents(fd))
        })
    }
    private static func readOnlyContents(_ fd: Int32) throws -> Data {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_size <= byteLimit else { throw Failure.unsafeRegistry }
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 { if errno == EINTR { continue }; throw Failure.io(errno) }
            if count == 0 { return bytes }
            bytes.append(contentsOf: buffer.prefix(count))
            guard bytes.count <= byteLimit else { throw Failure.unavailable }
        }
    }
    private static func evidence(_ ledger: Ledger, directory: Int32, read: (Int32) throws -> BootStamps, notes readNotes: (Int32) throws -> WorkNotes) -> HoldEvidence {
        func problem(_ file: String, _ error: Error) -> String {
            error as? Failure == .unsafeRegistry ? "\(file) has unexpected owner or permissions" : "\(file) is damaged or unreadable"
        }
        var legacyProblem: String?, notesProblem: String?
        let stamps: BootStamps, notes: WorkNotes
        do { stamps = try read(directory) } catch { stamps = BootStamps(); legacyProblem = problem(stampsFile, error) }
        do { notes = try readNotes(directory) } catch { notes = WorkNotes(); notesProblem = problem(notesFile, error) }
        func keyed<T>(_ map: [String: T]) -> [UUID: T] {
            Dictionary(map.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } }, uniquingKeysWith: { first, _ in first })
        }
        return HoldEvidence(records: ledger.records, notes: keyed(notes.notes), legacyBoots: keyed(stamps.sessions), notesProblem: notesProblem, legacyProblem: legacyProblem)
    }

    /// Names held work for people. Best effort: a missing name never refuses or frees work.
    func label(_ operationID: UUID, who: String, what: String) {
        func bounded(_ text: String) -> String {
            let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.count > 80 ? String(trimmed.prefix(79)) + "…" : trimmed
        }
        _ = try? lockedTransaction { ledger, directory in
            guard ledger.records.contains(where: { $0.operationID == operationID && $0.holdsResources }) else { return }
            var notes = try readNotes(directory)
            var note = notes.notes[operationID.uuidString] ?? WorkNote()
            note.who = bounded(who); note.what = bounded(what)
            guard notes.notes[operationID.uuidString] != note else { return }
            notes.notes[operationID.uuidString] = note
            try writeNotes(notes, directory: directory)
        }
    }

    /// Appends one line per freed hold to `cleared-holds.log` beside the ledger (best effort,
    /// bounded: past 256 KB the older half is dropped).
    private func logCleared(_ records: [Record], why: String) {
        guard !records.isEmpty else { return }
        let stamp = ISO8601DateFormatter().string(from: Date())
        var text = ""
        for record in records {
            let entry: [String: String] = ["at": stamp, "operation": record.operationID.uuidString, "kind": record.owner.kind.rawValue,
                                           "conversation": record.owner.conversationID.uuidString, "cleared": why, "evidence": record.evidence ?? ""]
            if let data = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]) { text += String(decoding: data, as: UTF8.self) + "\n" }
        }
        let path = root.path + "/" + Self.clearedLogFile
        let plural = records.count == 1 ? "" : "s"
        if let problem = appendClearedLog(Data(text.utf8)) {
            fputs("[Silkwire] Cleared \(records.count) stale work hold\(plural) (\(why)); the details were not logged: \(problem)\n", stderr)
        } else {
            fputs("[Silkwire] Cleared \(records.count) stale work hold\(plural) (\(why)); details in \(path)\n", stderr)
        }
    }
    static let clearedLogLimit = 256 * 1024
    /// Writes to the log only through descriptors checked first: the registry folder is the
    /// exact one this ledger was opened on, and the log is a private regular file this user
    /// owns with exactly one link, checked on the open descriptor before any byte is read or
    /// written. Nothing here truncates in place: a rotation writes a new file in the same
    /// checked folder and renames it over the log, so a file that shares the log's inode
    /// elsewhere is never changed. Writers take the log's own lock, one at a time. Returns why
    /// nothing was written, or nil.
    private func appendClearedLog(_ entry: Data) -> String? {
        let directory = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return "the registry folder can't be opened" }
        defer { close(directory) }
        var folder = stat()
        guard (try? checkedFile(directory, directory: true)) != nil, fstat(directory, &folder) == 0,
              UInt64(UInt32(bitPattern: folder.st_dev)) == root.device, UInt64(folder.st_ino) == root.inode else { return "the registry folder is not the one Silkwire opened" }
        let lock = openat(directory, Self.clearedLogFile + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { return "its lock can't be opened" }
        defer { close(lock) }
        guard (try? checkedFile(lock)) != nil else { return "its lock file is not a private file" }
        var tries = 0
        while flock(lock, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, tries < 400 else { return "another writer held it too long" }
            tries += 1; usleep(5_000)
        }
        defer { flock(lock, LOCK_UN) }
        // O_NONBLOCK: a FIFO planted at the path must not hang this open; it fails the check below.
        let fd = openat(directory, Self.clearedLogFile, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return "it can't be opened" }
        defer { close(fd) }
        guard (try? checkedFile(fd)) != nil else { return "\(Self.clearedLogFile) is not a private file with a single link, so Silkwire left it alone" }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return "it can't be inspected" }
        func writeAll(_ target: Int32, _ data: Data) -> Bool {
            data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let n = write(target, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { return false }
                    offset += n
                }
                return true
            }
        }
        guard Int(info.st_size) + entry.count > Self.clearedLogLimit else {
            guard lseek(fd, 0, SEEK_END) >= 0, writeAll(fd, entry) else { return "writing it failed" }
            return nil
        }
        // Rotate: keep the newer half (from a line start), then the new entry.
        let size = Int(min(info.st_size, off_t(Self.clearedLogLimit * 2)))
        var old = [UInt8](repeating: 0, count: size)
        let from = off_t(info.st_size) - off_t(size)
        guard pread(fd, &old, size, from) == size else { return "reading it for rotation failed" }
        let tail = old.suffix(from: old.count / 2)
        let kept = Data(tail.drop { $0 != 0x0A }.dropFirst())
        let temporary = "." + Self.clearedLogFile + "-" + UUID().uuidString
        let next = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard next >= 0 else { return "its rotation file can't be created" }
        var renamed = false
        defer { close(next); if !renamed { unlinkat(directory, temporary, 0) } }
        guard writeAll(next, kept + entry), fsync(next) == 0 else { return "writing its rotation file failed" }
        guard renameat(directory, temporary, directory, Self.clearedLogFile) == 0 else { return "replacing it failed" }
        renamed = true
        return nil
    }

    /// This process's kernel unique ID (PROC_PIDUNIQIDENTIFIERINFO), or nil if unreadable.
    static let ownUnique: UInt64? = {
        var info = (UInt64(0), UInt64(0), UInt64(0), UInt64(0), Int32(0), Int32(0), UInt64(0), UInt64(0))
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard size == 56, proc_pidinfo(getpid(), 17, 0, &info, size) == size, info.2 > 0 else { return nil }
        return info.2
    }()

    private static func validateEvidence(_ value: String) throws {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, value.utf8.count <= 4096 else { throw Failure.invalidInput }
    }
    private func update(_ lease: Lease, _ change: (inout Record) throws -> Void) throws {
        try transaction { ledger in
            guard let index = ledger.records.firstIndex(where: { $0.operationID == lease.operationID }),
                  ledger.records[index].secret == lease.secret,
                  ledger.records[index].ownerPID == getpid(),
                  ledger.records[index].ownerUnique.map({ $0 == Self.ownUnique }) ?? true else { throw Failure.invalidLease }
            try change(&ledger.records[index])
        }
    }
    private func checkedFile(_ fd: Int32, directory: Bool = false) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Failure.io(errno) }
        guard info.st_uid == geteuid(), info.st_mode & 0o777 == (directory ? 0o700 : 0o600),
              info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
              directory || info.st_nlink == 1 else { throw Failure.unsafeRegistry }
    }
    /// Best effort: a failed stamp is retried by the next launch's sweep and must never refuse work.
    private func stampNewWork(_ operationID: UUID, ledger: Ledger, directory: Int32) {
        guard let boot = Self.currentBoot, var stamps = try? readStamps(directory) else { return }
        let held = Set(ledger.records.filter(\.holdsResources).map(\.operationID.uuidString))
        stamps.sessions = stamps.sessions.filter { held.contains($0.key) }
        stamps.sessions[operationID.uuidString] = boot.session
        try? writeStamps(stamps, directory: directory)
    }
    /// Best effort, like the legacy stamp: a failed note costs a restart, never safety.
    private func noteOwnerBoot(_ operationID: UUID, ledger: Ledger, directory: Int32) {
        guard let boot = Self.currentBoot, var notes = try? readNotes(directory) else { return }
        let held = Set(ledger.records.filter(\.holdsResources).map(\.operationID.uuidString))
        notes.notes = notes.notes.filter { held.contains($0.key) }
        notes.notes[operationID.uuidString] = WorkNote(ownerBoot: boot.session)
        try? writeNotes(notes, directory: directory)
    }
    private func readNotes(_ directory: Int32) throws -> WorkNotes {
        let fd = openat(directory, Self.notesFile, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 { if errno == ENOENT { return WorkNotes() }; throw Failure.unavailable }
        defer { close(fd) }
        try checkedFile(fd)
        do { return try JSONDecoder().decode(WorkNotes.self, from: try boundedContents(fd)) }
        catch let failure as Failure { throw failure }
        catch { throw Failure.unavailable }
    }
    private func writeNotes(_ notes: WorkNotes, directory: Int32) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try persist(try encoder.encode(notes), directory: directory, as: Self.notesFile)
    }
    private func readStamps(_ directory: Int32) throws -> BootStamps {
        let fd = openat(directory, Self.stampsFile, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 { if errno == ENOENT { return BootStamps() }; throw Failure.unavailable }
        defer { close(fd) }
        try checkedFile(fd)
        do { return try JSONDecoder().decode(BootStamps.self, from: try boundedContents(fd)) }
        catch let failure as Failure { throw failure }
        catch { throw Failure.unavailable }
    }
    private func writeStamps(_ stamps: BootStamps, directory: Int32) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try persist(try encoder.encode(stamps), directory: directory, as: Self.stampsFile)
    }
    private func boundedContents(_ fd: Int32) throws -> Data {
        var fileInfo = stat()
        guard fstat(fd, &fileInfo) == 0, fileInfo.st_size <= Self.byteLimit else { throw Failure.unavailable }
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 { if errno == EINTR { continue }; throw Failure.io(errno) }
            if count == 0 { return bytes }
            bytes.append(contentsOf: buffer.prefix(count))
            guard bytes.count <= Self.byteLimit else { throw Failure.unavailable }
        }
    }
    private func transaction<T>(bootstrap: Bool = false, _ body: (inout Ledger) throws -> T) throws -> T {
        try lockedTransaction(bootstrap: bootstrap) { ledger, _ in try body(&ledger) }
    }
    /// The body also receives the locked directory, for files that change under the same lock.
    private func lockedTransaction<T>(bootstrap: Bool = false, _ body: (inout Ledger, Int32) throws -> T) throws -> T {
        let directory = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw Failure.unavailable }
        defer { close(directory) }
        try checkedFile(directory, directory: true)
        var info = stat()
        guard fstat(directory, &info) == 0,
              UInt64(UInt32(bitPattern: info.st_dev)) == root.device, UInt64(info.st_ino) == root.inode else { throw Failure.unsafeRegistry }
        var created = false
        var lock = openat(directory, "ownership.lock", O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if lock >= 0 { created = true }
        else if errno == EEXIST { lock = openat(directory, "ownership.lock", O_RDWR | O_NOFOLLOW | O_CLOEXEC) }
        guard lock >= 0 else { throw Failure.unavailable }
        defer { close(lock) }
        try checkedFile(lock)
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { throw Failure.registryBusy }; throw Failure.io(errno)
        }
        defer { flock(lock, LOCK_UN) }
        let fd = openat(directory, "ownership.json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        var ledger: Ledger
        let original: Data?
        if fd < 0 {
            guard errno == ENOENT, created, bootstrap else { throw Failure.unavailable }
            original = nil; ledger = Ledger(version: 1, capacity: capacity, records: [])
        } else {
            defer { close(fd) }
            try checkedFile(fd)
            let bytes = try boundedContents(fd)
            original = bytes
            do { ledger = try JSONDecoder().decode(Ledger.self, from: bytes) }
            catch { throw Failure.unavailable }
        }
        guard (1...Self.currentVersion).contains(ledger.version) else { throw Failure.configurationMismatch }
        if ledger.capacity != capacity {
            // A capacity change (e.g. an old single-slot registry) is adopted only while
            // nothing holds resources, so no held slot is ever reinterpreted; a busy
            // registry is refused as before. The ledger becomes v3 so the older binary
            // that wrote it refuses it rather than misreading the new limit.
            guard (1...256).contains(ledger.capacity), !ledger.records.contains(where: \.holdsResources),
                  (ledger.exclusiveWaiters ?? []).isEmpty else { throw Failure.configurationMismatch }
            ledger.capacity = capacity; ledger.version = Self.currentVersion
        }
        guard ledger.version >= 2 || (ledger.hostAliases == nil && ledger.hostJobIdentities == nil) else { throw Failure.unavailable }
        let held = ledger.records.filter(\.holdsResources)
        guard ledger.version == Self.currentVersion || (ledger.exclusiveWaiters == nil && !ledger.records.contains(where: \.exclusive)) else { throw Failure.unavailable }
        // An exclusive record never coexists with other held work.
        guard !held.contains(where: \.exclusive) || held.count == 1 else { throw Failure.unavailable }
        if let waiters = ledger.exclusiveWaiters {
            guard waiters.count <= Self.waiterLimit, Set(waiters.map(\.operationID)).count == waiters.count,
                  waiters.allSatisfy({ $0.owner.kind.isExclusive }) else { throw Failure.unavailable }
            // Prune queue entries whose waiter stopped refreshing (or whose clock is
            // implausible). They never held physical work.
            let now = Date()
            let live = waiters.filter { abs(now.timeIntervalSince($0.refreshedAt)) <= Self.waiterLifetime }
            ledger.exclusiveWaiters = live.isEmpty ? nil : live
        }
        guard ledger.records.count <= Self.recordLimit,
              Set(ledger.records.map(\.operationID)).count == ledger.records.count,
              ledger.records.filter(\.holdsResources).count <= capacity,
              (ledger.hostAliases?.count ?? 0) <= Self.recordLimit,
              (ledger.hostJobIdentities?.count ?? 0) <= Self.recordLimit,
              (ledger.hostAliases ?? []).allSatisfy({ $0.workspace.path.hasPrefix("/") && $0.conflictRoot.path.hasPrefix("/") && !$0.workspace.path.contains("\0") && !$0.conflictRoot.path.contains("\0") }),
              (ledger.hostJobIdentities ?? [:]).allSatisfy({ UUID(uuidString: $0.key) != nil && $0.value.count == 64 && $0.value.allSatisfy({ $0.isHexDigit }) }) else { throw Failure.unavailable }
        let result = try body(&ledger, directory)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(ledger)
        guard bytes.count <= Self.byteLimit else { throw Failure.unavailable }
        if original != bytes { try persist(bytes, directory: directory) }
        return result
    }
    private func persist(_ bytes: Data, directory: Int32, as target: String = "ownership.json") throws {
        let name = ".ownership-" + UUID().uuidString
        let fd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.io(errno) }
        defer { close(fd); unlinkat(directory, name, 0) }
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if count < 0 { if errno == EINTR { continue }; throw Failure.io(errno) }
                guard count > 0 else { throw Failure.unavailable }
                offset += count
            }
        }
        guard fsync(fd) == 0, fcntl(fd, F_FULLFSYNC) == 0 else { throw Failure.io(errno) }
        guard renameat(directory, name, directory, target) == 0 else { throw Failure.io(errno) }
        guard fsync(directory) == 0 else { throw Failure.io(errno) }
    }
}
