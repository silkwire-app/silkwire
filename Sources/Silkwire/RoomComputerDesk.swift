import Foundation

// Stage 3 of docs/one-live-room-map.md: Computer state keyed by agent AND room.
//
// Today ComputerControlCenter keys the wheel, the "mid-action" mark and the pending
// denial by agent alone, so Claude finishing a reply in room B can release the wheel
// Claude holds for room A, clear A's mid-action mark, and deny A's question. The
// banner's Stop denies every approval but stops tasks only in the on-screen room, and
// an approval row doesn't say which room asks.
//
// This desk is the keyed replacement:
//   - The wheel is held by a teammate *in one room* (`RoomDriver`). Claude in room B
//     queues behind Claude in room A instead of acting as if it held A's wheel.
//   - A run's end releases only the wheel its own room holds, and only once that
//     teammate has no run left in that room and no desktop action still in flight.
//   - The idle-holder yield checks the holder's own room for a mid-action mark or an
//     open question, never another room's.
//   - Every approval row names its room. A row whose room is gone can only be denied.
//   - The banner's Stop reaches every room: each room with a live reply gets its own
//     Stop, every approval is denied, and every active task ends, in every room.
//   - A task's own Stop stops that teammate in the task's room, not the on-screen one.
//
// Wired in (room-owner wiring, piece 3): ComputerControlCenter keeps its wheel, marks
// and approvals here, and NativeRoom passes each reply's request ID. The one-live-room
// lock stays.

enum RoomWheel: Equatable {
    case none
    case waiting(RoomDriver, remaining: Int)
    case driving(RoomDriver)
    case paused(RoomDriver, remaining: Int)
    var driver: RoomDriver? {
        switch self {
        case .none: return nil
        case .waiting(let driver, _), .driving(let driver), .paused(let driver, _): return driver
        }
    }
}

/// One approval as the banner shows it: always with the room that asks.
struct RoomApprovalRow: Equatable, Identifiable {
    let id: String
    let run: RoomRunKey
    let summary: String
    let ruleTitle: String
    /// The asking room's title, or nil when that room is no longer in the library.
    let roomTitle: String?
    let onScreen: Bool
    /// Allow is offered only for a room that still exists. Deny is always offered.
    var canAllow: Bool { roomTitle != nil }
    /// "Claude · “Taxes 2026” · another conversation"
    var label: String {
        let who = names[run.agent] ?? run.agent
        guard let roomTitle else { return who + " · a conversation that's no longer open · Deny only" }
        return who + " · “" + roomTitle + "” · " + (onScreen ? "this conversation" : "another conversation")
    }
}

/// What the banner's Stop did, room by room.
struct RoomBannerStop: Equatable {
    /// Approvals that were waiting, in any room, now denied.
    var denied: [String] = []
    /// Rooms whose live reply got its own Stop.
    var stoppedRooms: [UUID] = []
    /// Active tasks ended, in every room.
    var stoppedTasks: [String] = []
}

@MainActor final class RoomComputerDesk {
    let runs: RoomRunLedger
    private(set) var arbiter: DriveArbiter
    var clock: () -> Date
    /// The library's title for a room, or nil when the room is gone. Unset, every room
    /// reads as gone, so nothing can be allowed: wiring that forgets it fails closed.
    var roomTitle: (UUID) -> String? = { _ in nil }

    init(runs: RoomRunLedger, idleSeconds: Double = 20, lastHumanInput: Date = Date(), clock: @escaping () -> Date = Date.init) {
        self.runs = runs; self.clock = clock
        arbiter = DriveArbiter(idleSeconds: idleSeconds, lastHumanInput: lastHumanInput)
    }

    // MARK: The wheel, held per room

    var holder: RoomDriver? { arbiter.driver.flatMap { RoomDriver(key: $0) } }
    var line: [RoomDriver] { arbiter.queue.compactMap { RoomDriver(key: $0) } }

    /// Joins the line for this run's teammate in this run's room. A run that isn't live
    /// can't ask for the wheel. True when it holds the wheel (it may still have to wait).
    @discardableResult func requestWheel(_ run: RoomRunKey) -> Bool {
        guard runs.isActive(run) else { return false }
        return arbiter.request(RoomDriver(run).key, at: clock())
    }
    /// Only the holder's own room may act, and only for a live run there.
    func mayAct(_ run: RoomRunKey) -> Bool {
        runs.isActive(run) && arbiter.mayAct(RoomDriver(run).key, at: clock())
    }
    func noteStep(_ run: RoomRunKey) { arbiter.noteAction(RoomDriver(run).key, at: clock()) }
    @discardableResult func humanInput(pointerDelta: Double? = nil) -> Bool { arbiter.humanInput(at: clock(), pointerDelta: pointerDelta) }
    func letThemDrive() { arbiter.letThemDrive(at: clock()) }
    /// Allow once: a go-ahead for this teammate in this room only (DriveArbiter.allow).
    func allow(_ driver: RoomDriver) { arbiter.allow(driver.key, at: clock()) }
    func withdraw(_ driver: RoomDriver) { arbiter.withdraw(driver.key) }
    /// Jason's idle setting (Settings → Computer).
    var idleSeconds: Double {
        get { arbiter.idleSeconds }
        set { arbiter.idleSeconds = newValue }
    }
    /// The OS's own idle count catches input the monitors miss. True when it took the wheel.
    @discardableResult func observeSystemIdle(_ seconds: Double) -> Bool { arbiter.observeSystemIdle(seconds, at: clock()) }

    var wheel: RoomWheel {
        switch arbiter.status(at: clock()) {
        case .none: return .none
        case .waiting(let key, let remaining): return RoomDriver(key: key).map { .waiting($0, remaining: remaining) } ?? .none
        case .driving(let key): return RoomDriver(key: key).map { .driving($0) } ?? .none
        case .paused(let key, let remaining): return RoomDriver(key: key).map { .paused($0, remaining: remaining) } ?? .none
        }
    }

    /// The timer's idle-holder check. A holder that is mid-action, or waiting on Jason's
    /// answer, *in its own room* keeps the wheel. Another room's marks don't count.
    @discardableResult func tick(yieldAfter seconds: TimeInterval = 120) -> RoomDriver? {
        guard let holder, !runs.isMidAction(holder) else { return nil }
        return arbiter.expireIdleHolder(at: clock(), after: seconds).flatMap { RoomDriver(key: $0) }
    }

    // MARK: Mid-action marks, per run

    @discardableResult func beginAction(_ run: RoomRunKey, summary: String) -> Bool { runs.noteAction(run, summary: summary) }
    /// The desktop action physically finished. This is what lets a stopped teammate's
    /// wheel go: its run's end alone never does while an action is in flight.
    @discardableResult func finishAction(_ run: RoomRunKey) -> RoomRunEnd {
        let end = runs.finishAction(run)
        apply(end)
        return end
    }

    // MARK: Runs ending

    /// One run ended (its reply finished, failed or was stopped). Only its own approvals
    /// are denied, and only its own room's wheel is released, once no action is in flight.
    @discardableResult func runEnded(_ run: RoomRunKey) -> RoomRunEnd {
        let end = runs.runEnded(run)
        apply(end)
        return end
    }
    /// Gives up the wheel for each teammate with nothing left in that room. The router's
    /// `runsEnded` hook should call this for every end it reports.
    func apply(_ end: RoomRunEnd) {
        for driver in end.releaseDrivers where !holds(driver) { arbiter.release(driver.key, at: clock()) }
    }

    // MARK: Asking Jason first

    /// A question for a live run. `decided` is called exactly once.
    @discardableResult func ask(_ approval: RoomApproval, decided: @escaping (Bool) -> Void) -> Bool {
        runs.ask(approval, decided: decided)
    }
    /// Jason's answer. Allow for a room that is no longer in the library counts as Deny.
    @discardableResult func resolve(_ id: String, allow: Bool) -> RoomApprovalDecision {
        let room = runs.pending.first { $0.id == id }?.run.room
        let mayAllow = allow && room.flatMap(roomTitle) != nil
        return runs.resolve(id, allow: mayAllow)
    }
    /// Every waiting approval, each labelled with the room that asks.
    func approvalRows(onScreen: UUID?) -> [RoomApprovalRow] {
        runs.pending.map { approval in
            RoomApprovalRow(id: approval.id, run: approval.run, summary: approval.summary, ruleTitle: approval.ruleTitle,
                            roomTitle: roomTitle(approval.run.room), onScreen: approval.run.room == onScreen)
        }
    }

    // MARK: Stop

    /// The banner's Stop. Every room with a live reply gets its own Stop through the
    /// router (so each room's replies are finalized in that room), any run the router
    /// doesn't own ends too, every approval is denied, the line is cleared, and every
    /// active task in every room ends. A holder whose desktop action is still in flight
    /// keeps the wheel (it can't act again: its run is over) until that action finishes.
    @discardableResult func bannerStop(router: RoomWriteRouter?, tasks: [AgentTask], stopTask: (String) -> Void) -> RoomBannerStop {
        var result = RoomBannerStop()
        let waiting = runs.pending.map(\.id)
        if let router {
            for id in router.owners.owners.keys.sorted(by: { $0.uuidString < $1.uuidString }) where router.stop(room: id) {
                result.stoppedRooms.append(id)
            }
        }
        // Runs the router doesn't own (or no router at all) end here.
        runs.stopAll()
        let inFlight = holder.flatMap { runs.hasAction($0) ? $0 : nil }
        arbiter.stopAll()
        if let inFlight { arbiter.request(inFlight.key, at: clock()) }
        result.denied = waiting
        for task in tasks where task.active {
            stopTask(task.id); result.stoppedTasks.append(task.id)
        }
        return result
    }
    /// A task's own Stop: its teammate stops in the task's room, never the on-screen one,
    /// and the wheel that teammate holds there is given up once no action is in flight.
    /// Other rooms are untouched.
    @discardableResult func stopTaskRun(_ task: AgentTask, router: RoomWriteRouter?) -> Bool {
        guard let room = UUID(uuidString: task.conversationID) else { return false }
        let driver = RoomDriver(room: room, agent: task.agent)
        let stopped = router?.stopTeammate(room: room, agent: task.agent) ?? false
        if !holds(driver) { arbiter.release(driver.key, at: clock()) }
        return stopped
    }
    private func holds(_ driver: RoomDriver) -> Bool { runs.hasRun(driver) || runs.hasAction(driver) }
}
