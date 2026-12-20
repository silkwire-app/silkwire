import Foundation

// Runs and approval prompts keyed by room, agent and request, not by agent alone
// (docs/one-live-room-map.md, "Permission prompts" and "Computer Control").
//
// Today `ComputerControlCenter.runEnded(agent:)` denies that agent's approvals in
// every room and clears its one `current[agent]` mark. This ledger is the keyed
// replacement: ending a run ends only that run, and an approval that has expired
// can never be answered Allow or asked again. ComputerControlCenter keeps its runs here.
//
// Logical end and physical end are separate (Codex's review of 286529e). Ending a run
// (Stop, finish, failure, close or the banner) denies its approvals at once and fences
// it: it can't ask, act or begin again. But an action already in flight on the desktop
// keeps its mark until that action itself reports it finished (`finishAction`), and
// the wheel is given up only when the teammate has no live run and no action in flight.

/// One teammate's reply to one message in one room.
struct RoomRunKey: Hashable, CustomStringConvertible {
    let room: UUID
    let agent: String
    let request: String
    var description: String { "\(room.uuidString.prefix(8))/\(agent)/\(request.prefix(8))" }
}

/// A teammate driving for one room. The wheel is held per room, never per agent, so
/// Claude finishing in room B can't release the wheel Claude holds for room A.
struct RoomDriver: Hashable, CustomStringConvertible {
    let room: UUID
    let agent: String
    init(room: UUID, agent: String) { self.room = room; self.agent = agent }
    init(_ run: RoomRunKey) { self.init(room: run.room, agent: run.agent) }
    /// DriveArbiter keys its holder and line by one string.
    var key: String { agent + "\u{1}" + room.uuidString }
    init?(key: String) {
        let parts = key.components(separatedBy: "\u{1}")
        guard parts.count == 2, let room = UUID(uuidString: parts[1]) else { return nil }
        self.init(room: room, agent: parts[0])
    }
    func owns(_ run: RoomRunKey) -> Bool { run.room == room && run.agent == agent }
    var description: String { "\(agent)@\(room.uuidString.prefix(8))" }
}

struct RoomApproval: Equatable, Identifiable {
    let id: String
    let run: RoomRunKey
    var summary: String
    var requestedAt = Date()
    var ruleTitle = ""
    var reason = ""
    var detail = ""
    /// The question in one plain sentence (AskSentence), whether the detail is a shell command, and
    /// what Always Allow would save. Nil: only Deny and Allow Once.
    var question = ""
    var isCommand = false
    var always: AlwaysAllowOffer? = nil
}

enum RoomApprovalDecision: Equatable {
    case allowed, denied
    /// Its run ended (Stop, finish, failure or close) before Jason answered.
    case expired
    case unknown
}

/// What ending runs means for the rest of the app.
struct RoomRunEnd: Equatable {
    /// Approvals that were still waiting and are now denied.
    var denied: [String] = []
    /// Agents with no live run and no action in flight in any room, so the wheel may be given up for them.
    var releaseWheel: Set<String> = []
    /// Teammates with no live run and no action in flight in that room: each gives up the wheel it holds there.
    var releaseDrivers: Set<RoomDriver> = []
}

@MainActor final class RoomRunLedger {
    private(set) var runs: Set<RoomRunKey> = []
    private(set) var pending: [RoomApproval] = []
    private var waiters: [String: (Bool) -> Void] = [:]
    /// What a run is doing on the desktop right now (the "mid-action" mark), per run.
    /// It outlives its run's end and clears only when the action reports it finished.
    private(set) var current: [RoomRunKey: String] = [:]
    private var endedRuns: Set<RoomRunKey> = [], endedOrder: [RoomRunKey] = []
    private var expiredApprovals: Set<String> = [], expiredOrder: [String] = []
    static let memoryLimit = 1024

    /// A run starts once. An ended run never starts again, so a late event can't revive it.
    @discardableResult func begin(_ run: RoomRunKey) -> Bool {
        guard !endedRuns.contains(run) else { return false }
        return runs.insert(run).inserted
    }
    func isActive(_ run: RoomRunKey) -> Bool { runs.contains(run) }
    func hasEnded(_ run: RoomRunKey) -> Bool { endedRuns.contains(run) }

    /// Puts a question to Jason for a live run. `decided` is called exactly once.
    /// A run that is not live, or an approval ID that already expired, is denied at once.
    @discardableResult func ask(_ approval: RoomApproval, decided: @escaping (Bool) -> Void) -> Bool {
        guard runs.contains(approval.run), !expiredApprovals.contains(approval.id),
              waiters[approval.id] == nil, !pending.contains(where: { $0.id == approval.id }) else {
            decided(false); return false
        }
        pending.append(approval); waiters[approval.id] = decided
        return true
    }
    /// Jason's answer. Allow counts only while the approval is still waiting for its live run.
    @discardableResult func resolve(_ id: String, allow: Bool) -> RoomApprovalDecision {
        if expiredApprovals.contains(id) { return .expired }
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return .unknown }
        let approval = pending.remove(at: index)
        let live = runs.contains(approval.run)
        let decision: RoomApprovalDecision = !live ? .expired : allow ? .allowed : .denied
        expire(id)
        waiters.removeValue(forKey: id)?(decision == .allowed)
        return decision
    }
    func pending(in room: UUID) -> [RoomApproval] { pending.filter { $0.run.room == room } }

    func noteAction(_ run: RoomRunKey, summary: String) -> Bool {
        guard runs.contains(run) else { return false }
        current[run] = summary; return true
    }
    /// The action physically finished (or was confirmed abandoned). If its run is over
    /// and nothing else holds the teammate, the wheel may now be given up.
    @discardableResult func finishAction(_ run: RoomRunKey) -> RoomRunEnd {
        guard current.removeValue(forKey: run) != nil else { return RoomRunEnd() }
        var result = RoomRunEnd()
        if !holds(run.agent) { result.releaseWheel.insert(run.agent) }
        let driver = RoomDriver(run)
        if !holds(driver) { result.releaseDrivers.insert(driver) }
        return result
    }
    /// An action is in flight for this teammate in this room (its run may already be over).
    func hasAction(_ driver: RoomDriver) -> Bool { current.keys.contains(where: driver.owns) }
    /// Whether this agent is mid-action in any room (the idle-holder check).
    func isMidAction(_ agent: String) -> Bool { current.keys.contains { $0.agent == agent } }
    /// Whether this teammate is mid-action, or waiting on Jason's answer, for this room.
    func isMidAction(_ driver: RoomDriver) -> Bool {
        current.keys.contains(where: driver.owns) || pending.contains { driver.owns($0.run) }
    }
    func hasRun(_ driver: RoomDriver) -> Bool { runs.contains(where: driver.owns) }
    func hasRun(_ agent: String) -> Bool { runs.contains { $0.agent == agent } }

    /// One run ended. Only its own approvals are denied; an in-flight action keeps its mark.
    @discardableResult func runEnded(_ run: RoomRunKey) -> RoomRunEnd {
        // NativeRoom ends replies that never performed an action too. Remember the
        // exact key even then, so its late first action cannot begin a new live run.
        rememberEnded(run)
        return end { $0 == run }
    }
    /// Every run of one message in one room (Stop, settle or rejection).
    @discardableResult func requestEnded(room: UUID, request: String, agent: String? = nil) -> RoomRunEnd {
        end { $0.room == room && $0.request == request && (agent == nil || $0.agent == agent) }
    }
    /// Every run in one room (its transport failed or it closed). Other rooms are untouched.
    @discardableResult func roomEnded(_ room: UUID, agent: String? = nil) -> RoomRunEnd {
        end { $0.room == room && (agent == nil || $0.agent == agent) }
    }
    /// The banner's Stop: every run everywhere.
    @discardableResult func stopAll() -> RoomRunEnd { end { _ in true } }

    private func end(_ matches: (RoomRunKey) -> Bool) -> RoomRunEnd {
        var result = RoomRunEnd()
        // Approvals waiting on a matching run, including one whose run never began here.
        for approval in pending where matches(approval.run) {
            pending.removeAll { $0.id == approval.id }
            expire(approval.id)
            result.denied.append(approval.id)
            waiters.removeValue(forKey: approval.id)?(false)
        }
        let ending = runs.filter(matches)
        for run in ending {
            // The mark stays: the desktop action it names may still be running.
            runs.remove(run)
            rememberEnded(run)
        }
        for agent in Set(ending.map(\.agent)) where !holds(agent) { result.releaseWheel.insert(agent) }
        for driver in Set(ending.map { RoomDriver($0) }) where !holds(driver) { result.releaseDrivers.insert(driver) }
        return result
    }
    private func rememberEnded(_ run: RoomRunKey) {
        if endedRuns.insert(run).inserted { endedOrder.append(run) }
        while endedOrder.count > Self.memoryLimit { endedRuns.remove(endedOrder.removeFirst()) }
    }
    /// A live run or an action still in flight keeps the teammate on the wheel.
    private func holds(_ agent: String) -> Bool { hasRun(agent) || current.keys.contains { $0.agent == agent } }
    private func holds(_ driver: RoomDriver) -> Bool { hasRun(driver) || hasAction(driver) }
    private func expire(_ id: String) {
        guard expiredApprovals.insert(id).inserted else { return }
        expiredOrder.append(id)
        while expiredOrder.count > Self.memoryLimit { expiredApprovals.remove(expiredOrder.removeFirst()) }
    }
}
