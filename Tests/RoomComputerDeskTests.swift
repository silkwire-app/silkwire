import Foundation

// Stage 3: Computer state keyed by agent and room. Claude works in room A and room B.
// Synthetic rooms, tasks and approvals only; nothing drives the real screen.

@MainActor final class DeskLibrary: RoomConversationAccess {
    var rooms: [UUID: Conversation] = [:]
    func savedConversation(_ id: UUID) -> Conversation? { rooms[id] }
    @discardableResult func updateConversation(_ id: UUID, _ change: (inout Conversation) -> Void) -> Bool {
        guard var room = rooms[id] else { return false }
        change(&room); rooms[id] = room; return true
    }
}

@main struct RoomComputerDeskTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let a = UUID(), b = UUID()
        var now = Date(timeIntervalSince1970: 1_000_000)
        func desk() -> RoomComputerDesk {
            let made = RoomComputerDesk(runs: RoomRunLedger(), idleSeconds: 20, lastHumanInput: now.addingTimeInterval(-60), clock: { now })
            made.roomTitle = { [a: "Synthetic A", b: "Synthetic B"][$0] }
            return made
        }
        let claudeA = RoomRunKey(room: a, agent: "claude", request: "a-1")
        let claudeB = RoomRunKey(room: b, agent: "claude", request: "b-1")
        let codexA = RoomRunKey(room: a, agent: "codex", request: "a-1")

        // The wheel is held per room: Claude in B queues behind Claude in A.
        do {
            let desk = desk()
            desk.runs.begin(claudeA); desk.runs.begin(claudeB)
            check(desk.requestWheel(claudeA), "Claude in A takes the wheel")
            check(!desk.requestWheel(claudeB), "Claude in B does not share A's wheel; it queues")
            check(desk.holder == RoomDriver(room: a, agent: "claude") && desk.line == [RoomDriver(room: b, agent: "claude")], "holder is Claude@A, Claude@B waits in line")
            check(desk.mayAct(claudeA) && !desk.mayAct(claudeB), "only A's Claude may act")
            check(desk.wheel == .driving(RoomDriver(room: a, agent: "claude")), "the banner says Claude drives for A")
            check(!desk.requestWheel(RoomRunKey(room: a, agent: "claude", request: "never-began")), "a run that never began can't ask for the wheel")

            // Claude's reply in B ends: A keeps the wheel, its mark and its question.
            check(desk.beginAction(claudeA, summary: "Clicking Save in A"), "A's mid-action mark is set")
            check(desk.beginAction(claudeB, summary: "Reading B"), "B's mid-action mark is set")
            var answerA: Bool?, answerB: Bool?
            check(desk.ask(RoomApproval(id: "ask-a", run: claudeA, summary: "Run a shell command for A"), decided: { answerA = $0 }), "A asks Jason")
            check(desk.ask(RoomApproval(id: "ask-b", run: claudeB, summary: "Write a file for B"), decided: { answerB = $0 }), "B asks Jason")
            let endB = desk.runEnded(claudeB)
            check(endB.denied == ["ask-b"] && answerB == false, "only B's question is denied")
            check(answerA == nil && desk.runs.pending.map(\.id) == ["ask-a"], "A's question is still waiting")
            check(desk.runs.current[claudeA] == "Clicking Save in A", "A stays mid-action")
            check(desk.runs.current[claudeB] == "Reading B" && endB.releaseDrivers.isEmpty, "B's in-flight action keeps its mark, so Claude@B keeps its place")
            check(!desk.mayAct(claudeB), "B's ended run can't act")
            let physicalB = desk.finishAction(claudeB)
            check(physicalB.releaseDrivers == [RoomDriver(room: b, agent: "claude")], "B's action finishing gives up only Claude@B's wheel")
            check(desk.holder == RoomDriver(room: a, agent: "claude") && desk.line.isEmpty, "Claude still drives for A; B left the line")
            check(desk.mayAct(claudeA), "A's Claude can keep acting")
            check(desk.resolve("ask-a", allow: true) == .allowed && answerA == true, "Jason can still allow A's question")
        }

        // One room's runs are counted on their own: Claude@A keeps the wheel while it has a run in A.
        do {
            let desk = desk()
            let claudeA2 = RoomRunKey(room: a, agent: "claude", request: "a-2")
            desk.runs.begin(claudeA); desk.runs.begin(claudeA2); desk.runs.begin(claudeB)
            desk.requestWheel(claudeA)
            let first = desk.runEnded(claudeA)
            check(first.releaseDrivers.isEmpty && desk.holder == RoomDriver(room: a, agent: "claude"), "A's other run keeps Claude@A on the wheel")
            desk.requestWheel(claudeB)
            let second = desk.runEnded(claudeA2)
            check(second.releaseDrivers == [RoomDriver(room: a, agent: "claude")], "A's last run releases Claude@A")
            check(desk.holder == RoomDriver(room: b, agent: "claude"), "the wheel passes to Claude@B, which was waiting")
            check(!desk.mayAct(claudeA2) && desk.runs.hasEnded(claudeA2), "A's ended run can't act again")
        }

        // The idle-holder yield looks only at the holder's own room.
        do {
            let desk = desk()
            desk.runs.begin(claudeA); desk.runs.begin(claudeB); desk.runs.begin(codexA)
            desk.requestWheel(claudeA); desk.requestWheel(codexA)
            desk.beginAction(claudeB, summary: "busy in B")
            now = now.addingTimeInterval(200)
            check(desk.tick() == RoomDriver(room: a, agent: "claude"), "Claude@A is idle in A, so it yields even though Claude is busy in B")
            check(desk.holder == RoomDriver(room: a, agent: "codex"), "Codex in A takes over")
            desk.requestWheel(claudeA)
            desk.beginAction(codexA, summary: "typing in A")
            now = now.addingTimeInterval(200)
            check(desk.tick() == nil && desk.holder == RoomDriver(room: a, agent: "codex"), "a holder mid-action in its own room keeps the wheel")
            desk.finishAction(codexA)
            var asked: Bool?
            desk.ask(RoomApproval(id: "wait", run: codexA, summary: "Open a URL"), decided: { asked = $0 })
            now = now.addingTimeInterval(200)
            check(desk.tick() == nil && desk.holder == RoomDriver(room: a, agent: "codex"), "a holder waiting on Jason's answer in its room keeps the wheel")
            desk.resolve("wait", allow: false)
            check(asked == false, "the denied question is answered once")
            now = now.addingTimeInterval(200)
            check(desk.tick() == RoomDriver(room: a, agent: "codex") && desk.holder == RoomDriver(room: a, agent: "claude"), "with nothing pending in A, the idle holder yields")
        }

        // Codex's review: Stop revokes approvals now, but the desktop stays owned until the
        // action in flight reports it finished, for a room's Stop and for the banner's.
        do {
            let library = DeskLibrary()
            var roomA = Conversation(); roomA.id = a; roomA.recipient = "claude"
            library.rooms = [a: roomA]
            let ledger = RoomRunLedger()
            let router = RoomWriteRouter(owners: RoomOwners(), runs: ledger, access: library)
            let desk = RoomComputerDesk(runs: ledger, clock: { now })
            router.runsEnded = { desk.apply($0) }
            router.owners.show(a)
            router.owners.owner(a)?.seats["claude"]?.state = "connected"
            func turn() -> (String, RoomRunKey) {
                let request = router.beginMessage(room: a, text: "work", fromDraft: false, participants: ["claude"])!
                router.dispatchSaved(room: a, request: request, stored: true)
                router.receive(["type": "started", "agent": "claude", "requestId": request], room: a, generation: router.owners.owner(a)!.generation)
                return (request, RoomRunKey(room: a, agent: "claude", request: request))
            }
            let (request, run) = turn()
            ledger.begin(claudeB); desk.requestWheel(run); desk.requestWheel(claudeB)
            check(desk.beginAction(run, summary: "dragging in A"), "A's action is in flight")
            var answer: Bool?
            desk.ask(RoomApproval(id: "in-flight", run: run, summary: "next step"), decided: { answer = $0 })
            check(router.stop(room: a), "A's Stop is accepted")
            check(answer == false, "Stop denies the waiting approval at once")
            check(!desk.mayAct(run) && !desk.requestWheel(run), "the stopped run can't act or ask for the wheel again")
            check(desk.holder == RoomDriver(room: a, agent: "claude") && desk.runs.hasAction(RoomDriver(run)), "Claude@A keeps the desktop while its action is in flight")
            let gen = router.owners.owner(a)!.generation
            router.receive(["type": "finished", "agent": "claude", "requestId": request, "status": "cancelled"], room: a, generation: gen)
            router.receive(["type": "settled", "requestId": request], room: a, generation: gen)
            check(desk.holder == RoomDriver(room: a, agent: "claude"), "the transport's end alone doesn't release it")
            now = now.addingTimeInterval(500)
            check(desk.tick() == nil && desk.holder == RoomDriver(room: a, agent: "claude"), "the idle-holder yield doesn't take it either")
            check(desk.finishAction(run).releaseDrivers == [RoomDriver(room: a, agent: "claude")], "the action's own finish releases Claude@A")
            check(desk.holder == RoomDriver(room: b, agent: "claude"), "only then does the next in line take the wheel")

            // The banner's Stop: same rule.
            desk.runEnded(claudeB)
            check(desk.holder == nil, "Claude@B's run ends with no action in flight, so the wheel is free")
            let (_, run2) = turn()
            desk.requestWheel(run2)
            let codexA = RoomRunKey(room: a, agent: "codex", request: "other")
            ledger.begin(codexA); desk.requestWheel(codexA)
            desk.beginAction(run2, summary: "typing in A")
            desk.bannerStop(router: router, tasks: [], stopTask: { _ in })
            check(desk.holder == RoomDriver(room: a, agent: "claude") && desk.line.isEmpty, "banner Stop clears the line but the mid-action holder keeps the desktop")
            check(!desk.mayAct(run2), "and it can't act again")
            desk.finishAction(run2)
            check(desk.holder == nil, "its action finishing leaves nobody on the wheel")
        }

        // Every approval row names its room. A gone room can only be denied.
        do {
            let desk = desk()
            let gone = UUID()
            let claudeGone = RoomRunKey(room: gone, agent: "claude", request: "g-1")
            for run in [claudeA, claudeB, claudeGone] { desk.runs.begin(run) }
            var gotGone: Bool?
            desk.ask(RoomApproval(id: "row-a", run: claudeA, summary: "Click Delete", ruleTitle: "Destructive click"), decided: { _ in })
            desk.ask(RoomApproval(id: "row-b", run: claudeB, summary: "Send keys"), decided: { _ in })
            desk.ask(RoomApproval(id: "row-gone", run: claudeGone, summary: "Shell"), decided: { gotGone = $0 })
            let rows = desk.approvalRows(onScreen: a)
            check(rows.map(\.roomTitle) == ["Synthetic A", "Synthetic B", nil], "each row carries its own room's title")
            check(rows[0].label == "Claude · “Synthetic A” · this conversation", "the on-screen room's row says so")
            check(rows[1].label == "Claude · “Synthetic B” · another conversation", "another room's row names that room")
            check(rows[2].label.hasSuffix("no longer open · Deny only") && !rows[2].canAllow && rows[0].canAllow, "a gone room's row offers Deny only")
            check(rows[0].ruleTitle == "Destructive click", "the rule title travels with the row")
            check(desk.approvalRows(onScreen: b).map(\.onScreen) == [false, true, false], "on screen follows the viewed room")
            check(desk.resolve("row-gone", allow: true) == .denied && gotGone == false, "Allow for a gone room counts as Deny")
            check(desk.runs.pending.map(\.id) == ["row-a", "row-b"], "the other rooms' rows stay")

            // Wiring that forgets the title lookup fails closed.
            let bare = RoomComputerDesk(runs: RoomRunLedger(), clock: { now })
            bare.runs.begin(claudeA)
            var bareAnswer: Bool?
            bare.ask(RoomApproval(id: "bare", run: claudeA, summary: "x"), decided: { bareAnswer = $0 })
            check(bare.resolve("bare", allow: true) == .denied && bareAnswer == false, "with no title lookup, nothing can be allowed")
        }

        // The banner's Stop reaches every room's reply, approval, wheel and task.
        do {
            let library = DeskLibrary()
            var roomA = Conversation(); roomA.id = a; roomA.title = "Synthetic A"; roomA.recipient = "team"
            var roomB = Conversation(); roomB.id = b; roomB.title = "Synthetic B"
            library.rooms = [a: roomA, b: roomB]
            let ledger = RoomRunLedger()
            let router = RoomWriteRouter(owners: RoomOwners(), runs: ledger, access: library)
            let desk = RoomComputerDesk(runs: ledger, clock: { now })
            desk.roomTitle = { library.rooms[$0]?.title }
            router.runsEnded = { desk.apply($0) }
            var commands: [(UUID, [String: Any])] = []
            router.command = { commands.append(($0, $1)) }
            router.owners.show(b); router.owners.show(a)
            for id in [a, b] { for agent in ["claude", "codex"] { router.owners.owner(id)?.seats[agent]?.state = "connected" } }
            let request = router.beginMessage(room: a, text: "work", fromDraft: false, participants: ["claude", "codex"])!
            router.dispatchSaved(room: a, request: request, stored: true)
            let generation = router.owners.owner(a)!.generation
            router.receive(["type": "started", "agent": "claude", "requestId": request], room: a, generation: generation)
            router.receive(["type": "delta", "agent": "claude", "requestId": request, "text": "half done"], room: a, generation: generation)
            // B's run stands in for a room that keeps working once stage 4 allows it.
            let runA = RoomRunKey(room: a, agent: "claude", request: request)
            ledger.begin(claudeB)
            desk.requestWheel(runA); desk.requestWheel(claudeB)
            var aAnswer: Bool?, bAnswer: Bool?
            desk.ask(RoomApproval(id: "stop-a", run: runA, summary: "Click"), decided: { aAnswer = $0 })
            desk.ask(RoomApproval(id: "stop-b", run: claudeB, summary: "Type"), decided: { bAnswer = $0 })
            func task(_ id: String, _ room: UUID, _ agent: String, _ state: String) -> AgentTask {
                AgentTask(id: id, conversationID: room.uuidString.lowercased(), agent: agent, title: id, state: state, startedAt: now, updatedAt: now)
            }
            let tasks = [task("task-a", a, "claude", "running"), task("task-b", b, "claude", "blocked"), task("task-done", b, "codex", "done")]
            var stoppedTasks: [String] = []
            let result = desk.bannerStop(router: router, tasks: tasks, stopTask: { stoppedTasks.append($0) })
            check(result.stoppedRooms == [a] && commands.last.map { $0.0 == a && $0.1["action"] as? String == "stop" } == true, "A's live reply gets its own Stop, sent to A's transport")
            check(Set(result.denied) == ["stop-a", "stop-b"] && aAnswer == false && bAnswer == false, "every room's question is denied")
            check(desk.runs.runs.isEmpty && desk.runs.pending.isEmpty, "no run is left in any room")
            check(desk.wheel == .none && desk.line.isEmpty, "nobody holds or waits for the wheel")
            check(result.stoppedTasks == ["task-a", "task-b"] && stoppedTasks == ["task-a", "task-b"], "active tasks in every room end, not just the on-screen one's")
            let claudeReply = library.rooms[a]?.messages.first { $0.author == "Claude" }
            check(claudeReply?.state == "interrupted" && claudeReply?.text == "half done", "A's reply is final and keeps the text it had")
            check(library.rooms[b]?.messages.isEmpty == true, "nothing was written into B")
        }

        // A task's own Stop reaches its teammate in the task's room, not the on-screen one.
        do {
            let library = DeskLibrary()
            var roomA = Conversation(); roomA.id = a; roomA.recipient = "team"
            var roomB = Conversation(); roomB.id = b
            library.rooms = [a: roomA, b: roomB]
            let ledger = RoomRunLedger()
            let router = RoomWriteRouter(owners: RoomOwners(), runs: ledger, access: library)
            let desk = RoomComputerDesk(runs: ledger, clock: { now })
            router.runsEnded = { desk.apply($0) }
            var commands: [(UUID, [String: Any])] = []
            router.command = { commands.append(($0, $1)) }
            router.owners.show(b); router.owners.show(a)
            for id in [a, b] { for agent in ["claude", "codex"] { router.owners.owner(id)?.seats[agent]?.state = "connected" } }
            let request = router.beginMessage(room: a, text: "work", fromDraft: false, participants: ["claude", "codex"])!
            router.dispatchSaved(room: a, request: request, stored: true)
            let runA = RoomRunKey(room: a, agent: "claude", request: request)
            desk.requestWheel(runA)
            // Claude also has a task in B, which is parked and idle; Claude may hold B's line too.
            let taskB = AgentTask(id: "t-b", conversationID: b.uuidString.lowercased(), agent: "claude", title: "B task", state: "running", startedAt: now, updatedAt: now)
            check(!desk.stopTaskRun(taskB, router: router), "B's task Stop finds no reply in B to stop")
            check(ledger.isActive(runA) && desk.holder == RoomDriver(room: a, agent: "claude"), "Claude's reply and wheel in A are untouched by B's task Stop")
            check(commands.allSatisfy { $0.1["action"] as? String != "stop" }, "no Stop went to A")
            let taskA = AgentTask(id: "t-a", conversationID: a.uuidString.lowercased(), agent: "claude", title: "A task", state: "running", startedAt: now, updatedAt: now)
            check(desk.stopTaskRun(taskA, router: router), "A's task Stop stops Claude in A")
            check(commands.last.map { $0.0 == a && $0.1["agent"] as? String == "claude" } == true, "the Stop names Claude and goes to A")
            check(!ledger.isActive(runA) && ledger.isActive(RoomRunKey(room: a, agent: "codex", request: request)), "Codex keeps going in A")
            check(desk.holder == nil, "Claude@A gave up the wheel")
        }

        print("RoomComputerDeskTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
