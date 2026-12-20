import Foundation

// Runs, approvals and the wheel keyed by room, agent and request, not by agent.
// Today runEnded(agent:) denies that agent's approvals in every room. Synthetic only.

@main struct RoomRunLedgerTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let a = UUID(), b = UUID()
        let claudeA = RoomRunKey(room: a, agent: "claude", request: "ra"), claudeB = RoomRunKey(room: b, agent: "claude", request: "rb")
        let codexA = RoomRunKey(room: a, agent: "codex", request: "ra")

        let ledger = RoomRunLedger()
        check(ledger.begin(claudeA) && ledger.begin(claudeB) && ledger.begin(codexA), "the same agent can have a run in two rooms")
        check(!ledger.begin(claudeA), "a live run can't begin twice")
        var decisions: [String: [Bool]] = [:]
        func ask(_ id: String, _ run: RoomRunKey) -> Bool { ledger.ask(RoomApproval(id: id, run: run, summary: "synthetic")) { decisions[id, default: []].append($0) } }
        check(ask("A1", claudeA) && ask("B1", claudeB) && ask("A2", codexA), "each live run can ask")
        check(ledger.pending(in: a).map(\.id) == ["A1", "A2"] && ledger.pending(in: b).map(\.id) == ["B1"], "approvals are listed by room")
        check(!ask("A1", claudeA) && decisions["A1"] == [false], "a duplicate approval ID is denied at once, the first stays")
        decisions["A1"] = nil

        // Claude finishing in room B must not deny Claude's question in room A.
        check(ledger.noteAction(claudeA, summary: "click") && ledger.noteAction(claudeB, summary: "type"), "each run marks its own action")
        let endB = ledger.runEnded(claudeB)
        check(endB.denied == ["B1"] && decisions["B1"] == [false], "ending Claude's run in B denies only B's approval")
        check(decisions["A1"] == nil && ledger.pending.map(\.id).contains("A1"), "Claude's approval in A is still waiting")
        check(endB.releaseWheel.isEmpty, "Claude still runs in A, so the wheel is not released")
        check(ledger.isMidAction("claude") && ledger.current[claudeA] == "click", "B's end doesn't clear A's mid-action mark")
        check(ledger.resolve("B1", allow: true) == .expired, "B's ended approval can't be allowed afterwards")

        check(ledger.resolve("A1", allow: true) == .allowed && decisions["A1"] == [true], "A's approval is answered normally")
        check(ledger.resolve("A1", allow: true) == .expired, "an answered approval can't be answered again")
        // Codex's review: a run's end never clears a desktop action still in flight.
        check(ledger.current[claudeB] == "type", "B's in-flight action keeps its mark after B's run ended")
        check(!ledger.noteAction(claudeB, summary: "again"), "B's ended run can't start another action")
        let physicalA = ledger.finishAction(claudeA)
        check(physicalA.releaseWheel.isEmpty && physicalA.releaseDrivers.isEmpty && ledger.current[claudeB] == "type", "finishing A's action clears only A's mark; A's run is still live")
        let physicalB = ledger.finishAction(claudeB)
        check(physicalB.releaseDrivers == [RoomDriver(room: b, agent: "claude")] && physicalB.releaseWheel.isEmpty, "B's action finishing releases Claude@B only; Claude still runs in A")
        check(!ledger.isMidAction("claude"), "finishing the action clears only that run's mark")
        check(ledger.finishAction(claudeB) == RoomRunEnd(), "finishing it twice does nothing")

        // Room-wide end (transport failure or close) stays in its room.
        ledger.begin(claudeB.with(request: "rb2"))
        check(ask("B2", claudeB.with(request: "rb2")), "a new run in B asks")
        let endA = ledger.roomEnded(a)
        check(endA.denied == ["A2"] && decisions["A2"] == [false], "room A's end denies only A's approvals")
        check(endA.releaseWheel == ["codex"], "Codex has nothing left, so its wheel is released; Claude still runs in B")
        check(ledger.pending.map(\.id) == ["B2"] && decisions["B2"] == nil, "room B's approval is untouched")
        check(!ledger.begin(claudeA) && ledger.hasEnded(claudeA), "an ended run can't be revived")
        check(!ask("A3", claudeA) && decisions["A3"] == [false], "an ended run's new question is denied at once")

        // Ending one message or one teammate in one room.
        let r = RoomRunLedger()
        let one = RoomRunKey(room: a, agent: "claude", request: "m1"), two = RoomRunKey(room: a, agent: "codex", request: "m1"), other = RoomRunKey(room: a, agent: "claude", request: "m2")
        [one, two, other].forEach { r.begin($0) }
        var said: [String: Bool] = [:]
        r.ask(RoomApproval(id: "x1", run: one, summary: "s")) { said["x1"] = $0 }
        r.ask(RoomApproval(id: "x2", run: two, summary: "s")) { said["x2"] = $0 }
        r.ask(RoomApproval(id: "x3", run: other, summary: "s")) { said["x3"] = $0 }
        let teammate = r.requestEnded(room: a, request: "m1", agent: "claude")
        check(teammate.denied == ["x1"] && said["x2"] == nil && said["x3"] == nil, "a teammate Stop on one message ends only that run")
        check(r.requestEnded(room: a, request: "m1").denied == ["x2"], "ending the message ends the rest of it")
        check(r.isActive(other) && said["x3"] == nil, "Claude's run on another message keeps going")

        // An approval whose run ended without the ledger seeing an answer.
        let s = RoomRunLedger()
        let run = RoomRunKey(room: b, agent: "eve", request: "e1")
        s.begin(run)
        var eve: [Bool] = []
        s.ask(RoomApproval(id: "e", run: run, summary: "s")) { eve.append($0) }
        s.stopAll()
        check(eve == [false] && s.pending.isEmpty && s.runs.isEmpty, "the banner's Stop ends every run and question")
        check(s.resolve("e", allow: true) == .expired && eve == [false], "Allow after the banner's Stop is refused")
        check(s.resolve("never-asked", allow: true) == .unknown, "an unknown approval is unknown, not allowed")

        // Expired memory is bounded but does not forget recent ones.
        let big = RoomRunLedger()
        for index in 0..<(RoomRunLedger.memoryLimit + 5) {
            let key = RoomRunKey(room: a, agent: "claude", request: "b\(index)")
            big.begin(key); big.ask(RoomApproval(id: "id\(index)", run: key, summary: "s")) { _ in }; big.runEnded(key)
        }
        check(big.resolve("id\(RoomRunLedger.memoryLimit + 4)", allow: true) == .expired, "recently expired approvals stay expired")
        check(big.resolve("id0", allow: true) == .unknown, "the oldest expired ID is forgotten, and still not allowed")

        print("RoomRunLedgerTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}

extension RoomRunKey {
    func with(request: String) -> RoomRunKey { RoomRunKey(room: room, agent: agent, request: request) }
}
