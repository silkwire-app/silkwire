import Foundation

// Codex's point on stage 3: questions, memory, Builder results and workspace receipts
// keep the room they started in, even when a different room is on screen.
// Room A belongs to Project P1, room B to Project P2. Synthetic text only.

@MainActor final class CaptureLibrary: RoomConversationAccess, RoomProjectAccess {
    var rooms: [UUID: Conversation] = [:]
    var projects: [UUID: Project] = [:]
    var refuseProjectWrites = false
    func savedConversation(_ id: UUID) -> Conversation? { rooms[id] }
    @discardableResult func updateConversation(_ id: UUID, _ change: (inout Conversation) -> Void) -> Bool {
        guard var room = rooms[id] else { return false }
        change(&room); rooms[id] = room; return true
    }
    func savedProject(_ id: UUID) -> Project? { projects[id] }
    @discardableResult func updateProject(_ id: UUID, _ change: (inout Project) -> Void) -> Bool {
        guard !refuseProjectWrites, var project = projects[id] else { return false }
        change(&project); projects[id] = project; return true
    }
}

@main struct RoomCapturesTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        func setUp() -> (CaptureLibrary, RoomOwners, UUID, UUID, UUID, UUID) {
            let library = CaptureLibrary()
            var p1 = Project(); p1.name = "Synthetic P1"; p1.participants = ["claude", "codex"]
            var p2 = Project(); p2.name = "Synthetic P2"; p2.participants = ["claude", "codex"]
            library.projects = [p1.id: p1, p2.id: p2]
            var roomA = Conversation(); roomA.title = "Synthetic A"; roomA.projectID = p1.id
            var roomB = Conversation(); roomB.title = "Synthetic B"; roomB.projectID = p2.id
            library.rooms = [roomA.id: roomA, roomB.id: roomB]
            let owners = RoomOwners()
            owners.show(roomA.id)
            return (library, owners, roomA.id, roomB.id, p1.id, p2.id)
        }
        let ask = "Which one?\n<<ASK_JASON {\"question\":\"Ship A or B?\",\"choices\":[\"A\",\"B\"]}>>"
        let remember = "Done.\n<<REMEMBER {\"kind\":\"decision\",\"text\":\"Synthetic rooms keep their own notes.\"}>>"

        // A question in room A's reply is captured in A while B is on screen.
        do {
            let (library, owners, a, b, _, _) = setUp()
            library.rooms[a]?.messages = [Message(author: "Claude", text: ask, state: "completed", requestId: "r1")]
            library.rooms[b]?.messages = [Message(author: "Claude", text: ask, state: "completed", requestId: "r1")]
            check(owners.show(b) && owners.onScreen == b, "B is on screen")
            let captures = RoomCaptures(rooms: library, projects: library)
            captures.replyFinished(.finished(request: "r1", agent: "claude", status: "completed"), room: a)
            let inA = library.rooms[a]?.messages.first, inB = library.rooms[b]?.messages.first
            check(inA?.ask?.question == "Ship A or B?" && inA?.ask?.choices == ["A", "B"], "the question becomes A's stripe")
            check(inA?.text.contains("ASK_JASON") == false && inA?.text.hasPrefix("Which one?") == true, "the marker leaves A's reply")
            check(inB?.ask == nil && inB?.text == ask, "B's message with the same request ID is untouched")
            check(!captures.captureAsk(room: a, request: "r1", agent: "claude"), "capturing again changes nothing")
            library.rooms[a]?.messages.append(Message(author: "Codex", text: ask, state: "failed", requestId: "r2"))
            captures.replyFinished(.finished(request: "r2", agent: "codex", status: "failed"), room: a)
            check(library.rooms[a]?.messages.last?.ask == nil, "a failed reply is not captured")
            library.rooms[a]?.messages.append(Message(author: "Remote", text: ask, state: "completed", requestId: "r3"))
            check(!captures.captureAsk(room: a, request: "r3", agent: "remote-synthetic"), "a remote teammate's question isn't captured")
        }

        // REMEMBER notes go to the Project of the reply's own room.
        do {
            let (library, owners, a, b, p1, p2) = setUp()
            library.rooms[a]?.messages = [Message(author: "Claude", text: remember, state: "completed", requestId: "r1")]
            owners.show(b)
            let captures = RoomCaptures(rooms: library, projects: library)
            let capture = captures.replyFinished(.finished(request: "r1", agent: "claude", status: "completed"), room: a)
            check(capture?.room == a && capture?.project == p1 && capture?.request == "r1", "the capture names room A and Project P1")
            check(library.projects[p1]?.memory?.map(\.text) == ["Synthetic rooms keep their own notes."], "P1 gets the note")
            check(library.projects[p2]?.memory?.isEmpty ?? true, "P2, the on-screen room's Project, gets nothing")
            check(library.rooms[a]?.messages.first?.text == "Done." && library.rooms[a]?.messages.first?.detail?.isEmpty == false, "A's reply loses the marker and shows the notice")
            check(library.rooms[b]?.messages.isEmpty == true, "nothing is written into B")
            library.rooms[a]?.messages.append(Message(author: "Codex", text: remember, state: "completed", requestId: "r2"))
            let again = captures.captureMemory(room: a, request: "r2", agent: "codex")
            check(again?.notes.isEmpty == true && library.projects[p1]?.memory?.count == 1, "an already-saved note isn't saved twice")
            check(library.rooms[a]?.messages.last?.detail?.hasPrefix("Team notes already saved") == true, "the reply says the note was already saved")

            // A room with no Project saves nothing, and a refused Project write keeps the marker.
            library.rooms[b]?.projectID = nil
            library.rooms[b]?.messages = [Message(author: "Claude", text: remember, state: "completed", requestId: "rb")]
            check(captures.captureMemory(room: b, request: "rb", agent: "claude") == nil && library.rooms[b]?.messages.first?.text == remember, "no Project, no capture, reply unchanged")
            library.refuseProjectWrites = true
            library.rooms[a]?.messages.append(Message(author: "Claude", text: "x\n<<REMEMBER {\"kind\":\"build\",\"text\":\"Synthetic build note.\"}>>", state: "completed", requestId: "r4"))
            check(captures.captureMemory(room: a, request: "r4", agent: "claude") == nil && library.rooms[a]?.messages.last?.text.contains("REMEMBER") == true, "if P1 can't be written, the marker stays visible")
        }

        // Builder records its room and every update lands there.
        do {
            let (library, owners, a, b, _, _) = setUp()
            let builder = RoomBuilderDesk(owners: owners, access: library)
            check(builder.start(room: b, task: "build") == nil, "Builder can't start in a room that isn't on screen (the lock)")
            let token = UUID()
            let run = builder.start(room: a, task: "Synthetic build", token: token, request: "build-1")
            check(run?.room == a && library.rooms[a]?.messages.last?.author == "Builder", "Builder starts in A and its message is in A")
            check(owners.owner(a)?.builderRunning == true && !owners.canChangeRoom && !owners.show(b), "a running Builder holds the one-live-room lock")
            check(builder.start(room: a, task: "second") == nil, "only one Builder at a time")
            check(builder.receive(["receipt": ["status": "running", "message": "step 1"]], token: UUID()) == .dropped, "a stale token is dropped")
            check(builder.receive(["receipt": ["status": "running", "message": "step 1"]], token: token) == .progress(room: a), "progress goes to A")
            check(library.rooms[a]?.messages.last?.text.contains("step 1") == true, "A's Builder message shows the progress")

            // Test-only: open the lock to put B on screen while Builder finishes, as stage 6 will allow.
            owners.owner(a)?.builderRunning = false; owners.show(b); owners.owner(a)?.builderRunning = true
            library.rooms[b]?.messages = [Message(author: "Builder", text: "B's own", state: "streaming", requestId: "build-1")]
            let final = builder.receive(["receipt": ["status": "review", "message": "done", "finishedAt": "2026-11-08T00:00:00Z"]], token: token)
            check(final == .finished(room: a, request: "build-1", state: "review"), "the final receipt is reported for A")
            let inA = library.rooms[a]?.messages.last
            check(inA?.state == "completed" && inA?.text.contains("done") == true, "A's Builder message gets the final receipt")
            check(library.rooms[b]?.messages.first?.text == "B's own" && library.rooms[b]?.messages.first?.state == "streaming", "B's message is untouched")
            check(owners.owner(a)?.builderRunning == false && !builder.running, "A's Builder hold ends")
            check(builder.ended(token: token) == .dropped && library.rooms[a]?.messages.last?.state == "completed", "a late end changes nothing")
        }

        // Builder closing without a final receipt, a rejection, and Stop placement.
        do {
            let (library, owners, a, b, _, _) = setUp()
            let builder = RoomBuilderDesk(owners: owners, access: library)
            let token = UUID()
            builder.start(room: a, task: "Synthetic build", token: token, request: "build-2")
            builder.receive(["receipt": ["status": "running", "message": "half"]], token: token)
            let message = library.rooms[a]!.messages.last!
            check(builder.canStop(message, in: a) && !builder.canStop(message, in: b), "Stop is offered on Builder's message in A only")
            var copy = message; copy.requestId = "build-other"
            check(!builder.canStop(copy, in: a), "Stop isn't offered on another Builder message")
            check(builder.ended(token: token) == .unconfirmed(room: a), "a close without a final receipt is reported for A")
            check(library.rooms[a]?.messages.last?.state == "unconfirmed" && library.rooms[a]?.messages.last?.text.contains("half") == true, "A's message is unconfirmed and keeps the last output")
            check(owners.canChangeRoom, "the lock opens once Builder ends")

            let token2 = UUID()
            builder.start(room: a, task: "again", token: token2, request: "build-3")
            check(builder.receive(["type": "builderRejected", "message": "no"], token: token2) == .rejected(room: a), "a rejection is reported for A")
            check(library.rooms[a]?.messages.last?.state == "failed" && library.rooms[b]?.messages.isEmpty == true, "A's message fails; B is untouched")
        }

        // Workspace receipts go to the room whose session reported them.
        do {
            let (library, owners, a, b, _, _) = setUp()
            let builder = RoomBuilderDesk(owners: owners, access: library)
            owners.open(b)
            let running: [String: Any] = ["id": "rcpt-1", "status": "running"]
            check(builder.workspaceReceipt(["receipt": running, "text": "working"], room: a, request: "r") == .progress(room: a, id: "rcpt-1"), "a running receipt lands in A")
            check(library.rooms[a]?.messages.last?.requestId == "rcpt-1" && library.rooms[b]?.messages.isEmpty == true, "the entry is A's alone")
            check(owners.owner(a)?.trustedReceipts["rcpt-1"] != nil && owners.owner(b)?.trustedReceipts.isEmpty == true, "A's owner keeps the trusted receipt")
            let finished: [String: Any] = ["id": "rcpt-1", "status": "review", "finishedAt": "2026-11-08T00:00:00Z"]
            check(builder.workspaceReceipt(["receipt": finished, "text": "final"], room: a, request: "r") == .final(room: a, id: "rcpt-1", previouslyRunning: false), "the final receipt is reported for A (A wasn't mid-reply)")
            check(library.rooms[a]?.messages.filter { $0.requestId == "rcpt-1" }.count == 1 && library.rooms[a]?.messages.last?.state == "completed", "A's one entry is final, not duplicated")

            // A retired session's final receipt: B is on screen, A's session is gone.
            owners.show(b)
            library.rooms[a]?.messages.append(Message(author: "Builder", text: "old", state: "streaming", requestId: "rcpt-2"))
            library.rooms[b]?.messages = [Message(author: "Builder", text: "B's own", state: "streaming", requestId: "rcpt-2")]
            let retired: [String: Any] = ["id": "rcpt-2", "status": "stopped", "finishedAt": "2026-11-08T00:00:00Z"]
            check(builder.retiredReceipt(["receipt": retired, "text": "stopped final"], room: a) == .settled(room: a, id: "rcpt-2"), "the retired receipt settles A's entry")
            check(library.rooms[a]?.messages.last?.state == "interrupted" && library.rooms[a]?.messages.last?.text == "stopped final", "A's entry is final")
            check(library.rooms[b]?.messages.first?.text == "B's own", "B's entry is untouched")
            check(builder.retiredReceipt(["receipt": ["id": "rcpt-9", "status": "review", "finishedAt": "x"]], room: a) == .ignored, "no entry, nothing appended")
            check(builder.retiredReceipt(["receipt": ["id": "rcpt-2", "status": "running"]], room: a) == .ignored, "an unfinished retired receipt changes nothing")
            check(library.rooms[a]?.messages.filter { $0.author == "Builder" }.count == 2, "A still has exactly its two Builder entries")
        }

        print("RoomCapturesTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
