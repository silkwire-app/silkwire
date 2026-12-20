import Foundation

// Codex's test for the room write router: stop a reply, start another in the same
// room, then deliver late output from the old one. It must never overwrite the new
// reply or revive an expired approval. Synthetic rooms and text only.

@MainActor final class LateOutputLibrary: RoomConversationAccess {
    var rooms: [UUID: Conversation] = [:]
    func savedConversation(_ id: UUID) -> Conversation? { rooms[id] }
    @discardableResult func updateConversation(_ id: UUID, _ change: (inout Conversation) -> Void) -> Bool {
        guard var room = rooms[id] else { return false }
        change(&room); rooms[id] = room; return true
    }
}

@main struct RoomLateOutputTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        func event(_ type: String, _ agent: String, _ request: String, _ extra: [String: Any] = [:]) -> [String: Any] {
            extra.merging(["type": type, "agent": agent, "requestId": request]) { _, new in new }
        }
        let participants = ["claude", "codex"]
        func setUp() -> (LateOutputLibrary, RoomWriteRouter, UUID, [UUID: [[String: Any]]]) {
            let library = LateOutputLibrary()
            var room = Conversation(); room.title = "Synthetic late-output room"; room.recipient = "claude"
            library.rooms[room.id] = room
            let owners = RoomOwners(), router = RoomWriteRouter(owners: owners, runs: RoomRunLedger(), access: library)
            owners.show(room.id)
            for agent in participants { owners.owner(room.id)?.seats[agent]?.state = "connected" }
            return (library, router, room.id, [:])
        }
        func reply(_ library: LateOutputLibrary, _ room: UUID, _ request: String, _ author: String) -> [Message] {
            library.rooms[room]?.messages.filter { $0.requestId == request && $0.author == author } ?? []
        }

        // 1. Whole-room Stop, the old message settles, a new one starts, then the old run talks again.
        do {
            let (library, router, room, _) = setUp()
            var commands: [[String: Any]] = []
            router.command = { id, value in if id == room { commands.append(value) } }
            let gen = router.owners.owner(room)!.generation
            let old = router.beginMessage(room: room, text: "first synthetic question", fromDraft: false, participants: participants)!
            check(router.dispatchSaved(room: room, request: old, stored: true), "the first message dispatches to its own room")
            router.receive(event("accepted", "", old), room: room, generation: gen)
            router.receive(event("started", "claude", old), room: room, generation: gen)
            router.receive(event("delta", "claude", old, ["text": "old partial"]), room: room, generation: gen)
            var oldDecision: [Bool] = []
            let oldRun = router.run(room, "claude", old)
            check(router.runs.ask(RoomApproval(id: "approval-old", run: oldRun, summary: "synthetic old action")) { oldDecision.append($0) }, "the old reply asks an approval while live")

            check(router.stop(room: room), "Stop reaches the working room")
            check(commands.last?["action"] as? String == "stop" && commands.last?["agent"] == nil, "Stop goes to that room's own transport")
            check(reply(library, room, old, "Claude").first?.text == "old partial", "text that arrived before Stop is kept")
            check(reply(library, room, old, "Claude").first?.state == "interrupted", "the stopped reply is final at once")
            check(oldDecision == [false], "Stop denies the old reply's approval once")
            check(router.runs.pending.isEmpty, "no approval stays pending after Stop")
            check(router.beginMessage(room: room, text: "too early", fromDraft: false, participants: participants) == nil, "nothing new starts while Stop is in progress")

            // Between Stop and settle the old run still talks: refused.
            check(router.receive(event("delta", "claude", old, ["text": " LATE"]), room: room, generation: gen) == .dropped(.stopped), "a delta after Stop is refused")
            check(router.receive(event("replace", "claude", old, ["text": "old LATE full"]), room: room, generation: gen) == .dropped(.stopped), "a replace after Stop is refused")
            check(router.receive(event("finished", "claude", old, ["status": "completed"]), room: room, generation: gen) == .dropped(.stopped), "the room's own finish can't turn a stopped reply complete")
            check(reply(library, room, old, "Claude").first?.state == "interrupted", "the stopped reply stays interrupted")
            check(router.receive(event("settled", "", old), room: room, generation: gen) == .settled(request: old, completed: false), "a stopped message settles as not completed")

            let new = router.beginMessage(room: room, text: "second synthetic question", fromDraft: false, participants: participants)!
            check(new != old, "a new message gets its own request")
            check(router.dispatchSaved(room: room, request: new, stored: true), "the new message dispatches")
            router.receive(event("accepted", "", new), room: room, generation: gen)
            router.receive(event("started", "claude", new), room: room, generation: gen)
            router.receive(event("delta", "claude", new, ["text": "new words"]), room: room, generation: gen)
            var newDecision: [Bool] = []
            let newRun = router.run(room, "claude", new)
            check(router.runs.ask(RoomApproval(id: "approval-new", run: newRun, summary: "synthetic new action")) { newDecision.append($0) }, "the new reply asks its own approval")

            // Late output from the old run after it settled.
            for (type, extra) in [("delta", ["text": "LATE"]), ("replace", ["text": "LATE OVERWRITE"]), ("started", [:]), ("activity", ["message": "late"]), ("waiting", [:]), ("finished", ["status": "completed"]), ("settled", [:]), ("accepted", [:]), ("rejected", ["message": "late"])] as [(String, [String: Any])] {
                check(router.receive(event(type, type == "settled" || type == "accepted" || type == "rejected" ? "" : "claude", old, extra), room: room, generation: gen) == .dropped(.retired), "late old \(type) is refused as retired")
            }
            router.flushDeltas(room: room)
            let newReply = reply(library, room, new, "Claude")
            check(newReply.count == 1 && newReply.first?.text == "new words", "the new reply's text is untouched by old output")
            check(newReply.first?.state == "streaming", "the new reply is still streaming")
            check(reply(library, room, old, "Claude").first?.text == "old partial", "the old reply is not rewritten either")
            check(library.rooms[room]?.messages.first { $0.requestId == new && $0.author == "Jason" }?.state == "sent", "the new message stays sent")

            // The expired approval can't be revived.
            check(router.runs.resolve("approval-old", allow: true) == .expired, "Allow on the expired approval answers expired")
            check(oldDecision == [false], "the old waiter is never told Allow")
            var revived: [Bool] = []
            check(!router.runs.ask(RoomApproval(id: "approval-old", run: oldRun, summary: "again")) { revived.append($0) }, "the old run can't ask the same approval again")
            check(!router.runs.ask(RoomApproval(id: "approval-old-2", run: oldRun, summary: "fresh id")) { revived.append($0) }, "the old run can't ask any new approval")
            check(!router.runs.ask(RoomApproval(id: "approval-old", run: newRun, summary: "borrowed")) { revived.append($0) }, "the expired ID can't be reused under the new run")
            check(revived == [false, false, false], "each refused ask is denied at once")
            check(!router.runs.begin(oldRun), "the old run can't be started again")
            check(router.runs.pending.map(\.id) == ["approval-new"], "only the new approval is pending")
            check(router.runs.resolve("approval-new", allow: true) == .allowed && newDecision == [true], "the new approval can still be allowed")

            router.receive(event("finished", "claude", new, ["status": "completed"]), room: room, generation: gen)
            check(router.receive(event("settled", "", new), room: room, generation: gen) == .settled(request: new, completed: true), "the new message completes normally")
            check(reply(library, room, new, "Claude").first?.state == "completed" && reply(library, room, new, "Claude").first?.text == "new words", "the new reply finishes with its own text")
            _ = library; _ = router
        }

        // 2. One teammate's Stop: the old message is still open when the new one starts.
        do {
            let (library, router, room, _) = setUp()
            library.rooms[room]?.recipient = "claude,codex"
            let gen = router.owners.owner(room)!.generation
            let old = router.beginMessage(room: room, text: "team question", fromDraft: false, participants: participants)!
            router.dispatchSaved(room: room, request: old, stored: true)
            router.receive(event("accepted", "", old), room: room, generation: gen)
            for agent in participants { router.receive(event("started", agent, old), room: room, generation: gen) }
            router.receive(event("delta", "claude", old, ["text": "claude old"]), room: room, generation: gen)
            router.receive(event("delta", "codex", old, ["text": "codex old"]), room: room, generation: gen)
            var oldDecision: [Bool] = []
            router.runs.ask(RoomApproval(id: "claude-old", run: router.run(room, "claude", old), summary: "s")) { oldDecision.append($0) }
            var codexDecision: [Bool] = []
            router.runs.ask(RoomApproval(id: "codex-old", run: router.run(room, "codex", old), summary: "s")) { codexDecision.append($0) }

            check(router.stopTeammate(room: room, agent: "claude"), "Claude alone is stopped")
            check(oldDecision == [false] && codexDecision.isEmpty, "only Claude's approval is denied")
            check(router.owners.owner(room)?.stoppingAgents == ["claude"], "Claude stays stopping until its reply ends")
            check(router.beginMessage(room: room, text: "too early", fromDraft: false, participants: participants, only: ["claude"]) == nil, "nothing new goes to Claude while it is stopping")
            check(router.receive(event("finished", "claude", old, ["status": "interrupted"]), room: room, generation: gen) == .dropped(.stopped), "Claude's own end is bookkeeping only")
            check(router.owners.owner(room)?.stoppingAgents.isEmpty == true, "Claude is free once its reply ended")

            let new = router.beginMessage(room: room, text: "Claude only", fromDraft: false, participants: participants, only: ["claude"])!
            router.dispatchSaved(room: room, request: new, stored: true)
            router.receive(event("started", "claude", new), room: room, generation: gen)
            router.receive(event("replace", "claude", new, ["text": "claude new"]), room: room, generation: gen)
            var newDecision: [Bool] = []
            router.runs.ask(RoomApproval(id: "claude-new", run: router.run(room, "claude", new), summary: "s")) { newDecision.append($0) }

            check(router.receive(event("delta", "claude", old, ["text": " LATE"]), room: room, generation: gen) == .dropped(.stopped), "late Claude delta for the open old message is refused")
            check(router.receive(event("replace", "claude", old, ["text": "LATE"]), room: room, generation: gen) == .dropped(.stopped), "late Claude replace for the open old message is refused")
            check(router.receive(event("delta", "codex", old, ["text": " more"]), room: room, generation: gen) == .applied, "Codex keeps replying to the old message")
            router.flushDeltas(room: room)
            check(reply(library, room, new, "Claude").first?.text == "claude new", "Claude's new reply is untouched")
            check(reply(library, room, old, "Claude").first?.text == "claude old" && reply(library, room, old, "Claude").first?.state == "interrupted", "Claude's old reply is unchanged")
            check(reply(library, room, old, "Codex").first?.text == "codex old more", "Codex's old reply grows normally")
            check(router.runs.resolve("claude-old", allow: true) == .expired && oldDecision == [false], "Claude's old approval stays expired")
            check(router.runs.pending.map(\.id).sorted() == ["claude-new", "codex-old"], "the live approvals are untouched")
            router.receive(event("finished", "codex", old, ["status": "completed"]), room: room, generation: gen)
            check(router.receive(event("settled", "", old), room: room, generation: gen) == .settled(request: old, completed: false), "the old message settles as not completed")
            check(codexDecision == [false], "Codex's old approval ends with its own run")
            check(router.runs.resolve("claude-new", allow: true) == .allowed && newDecision == [true], "Claude's new approval is still answerable")
        }

        // 3. A reconnect between the replies: everything from the old session is stale.
        do {
            let (library, router, room, _) = setUp()
            let owner = router.owners.owner(room)!
            let oldGen = owner.generation
            let old = router.beginMessage(room: room, text: "q1", fromDraft: false, participants: participants)!
            router.dispatchSaved(room: room, request: old, stored: true)
            router.receive(event("started", "claude", old), room: room, generation: oldGen)
            router.stop(room: room)
            router.transportFailed(room: room, message: "Disconnected. Nothing was resent.")
            let newGen = owner.renew()
            for agent in participants { owner.seats[agent]?.state = "connected" }
            let new = router.beginMessage(room: room, text: "q2", fromDraft: false, participants: participants)!
            router.dispatchSaved(room: room, request: new, stored: true)
            router.receive(event("started", "claude", new), room: room, generation: newGen)
            router.receive(event("replace", "claude", new, ["text": "fresh"]), room: room, generation: newGen)
            check(router.receive(event("replace", "claude", new, ["text": "OLD SESSION"]), room: room, generation: oldGen) == .dropped(.staleGeneration), "an old session's event naming the new request is stale")
            check(router.receive(event("delta", "claude", old, ["text": "x"]), room: room, generation: newGen) == .dropped(.retired), "the old request is retired after the failure")
            check(reply(library, room, new, "Claude").first?.text == "fresh", "the new reply is untouched")
        }

        print("RoomLateOutputTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
