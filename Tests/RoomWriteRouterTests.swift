import Foundation

// Stage 2: every write an event causes lands in the room whose session sent it.
// Room A is on screen and working; room B is parked with live seats, as idle silos
// are today. Synthetic rooms, drafts and provider IDs only.

@MainActor final class RouterLibrary: RoomConversationAccess {
    var rooms: [UUID: Conversation] = [:]
    var writes: [UUID] = []
    func savedConversation(_ id: UUID) -> Conversation? { rooms[id] }
    @discardableResult func updateConversation(_ id: UUID, _ change: (inout Conversation) -> Void) -> Bool {
        guard var room = rooms[id] else { return false }
        change(&room); rooms[id] = room; writes.append(id); return true
    }
}

@main struct RoomWriteRouterTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        func event(_ type: String, _ agent: String = "", _ request: String = "", _ extra: [String: Any] = [:]) -> [String: Any] {
            extra.merging(["type": type, "agent": agent, "requestId": request]) { _, new in new }
        }
        let participants = ["claude", "codex"]
        let note = Attachment(name: "synthetic-note.txt", mimeType: "text/plain", data: Data("synthetic".utf8))
        func setUp() -> (RouterLibrary, RoomWriteRouter, UUID, UUID, [(UUID, [String: Any])]) {
            let library = RouterLibrary()
            var roomA = Conversation(); roomA.title = "Synthetic A"; roomA.recipient = "claude"; roomA.draft = "A draft"; roomA.draftAttachments = [note]
            var roomB = Conversation(); roomB.title = "Synthetic B"; roomB.recipient = "codex"; roomB.draft = "B draft"
            roomB.identities["claude"] = ProviderIdentity(id: "synthetic-session-B", started: true)
            roomA.identities["claude"] = ProviderIdentity(id: "synthetic-session-A", started: true)
            library.rooms[roomA.id] = roomA; library.rooms[roomB.id] = roomB
            let router = RoomWriteRouter(owners: RoomOwners(), runs: RoomRunLedger(), access: library)
            router.owners.show(roomB.id); router.owners.show(roomA.id)
            for id in [roomA.id, roomB.id] { for agent in participants { router.owners.owner(id)?.seats[agent]?.state = "connected" } }
            return (library, router, roomA.id, roomB.id, [])
        }
        func generation(_ router: RoomWriteRouter, _ id: UUID) -> UUID { router.owners.owner(id)!.generation }

        // Send: the lock, recipients and the draft all come from the sending room.
        do {
            let (library, router, a, b, _) = setUp()
            var sent: [(UUID, [String: Any])] = []
            router.command = { sent.append(($0, $1)) }
            check(router.beginMessage(room: b, text: "parked", fromDraft: true, participants: participants) == nil, "a parked room can't start work (the lock)")
            check(library.rooms[b]?.draft == "B draft", "the refused send leaves B's draft alone")
            let request = router.beginMessage(room: a, text: "A draft", fromDraft: true, participants: participants)!
            check(router.owners.owner(a)?.outgoing[request]?.targets == ["claude"], "recipients are A's own")
            check(library.rooms[a]?.draft == "" && library.rooms[a]?.draftAttachments.isEmpty == true, "Send empties A's composer")
            check(library.rooms[b]?.draft == "B draft", "B's composer is untouched")
            check(library.rooms[a]?.messages.map(\.author) == ["Jason", "Claude"] && library.rooms[b]?.messages.isEmpty == true, "the message and its reply card land in A")
            check(router.dispatchSaved(room: a, request: request, stored: true, payload: ["text": "A draft"]), "the saved message dispatches")
            check(sent.count == 1 && sent[0].0 == a && sent[0].1["targets"] as? [String] == ["claude"], "dispatch goes to A's transport with A's recipients")
            check(!router.owners.show(b), "A is working, so B can't be shown")

            // Accepted clears only A's matching draft.
            library.rooms[b]?.draft = "A draft"
            router.receive(event("accepted", "", request), room: a, generation: generation(router, a))
            check(library.rooms[b]?.draft == "A draft", "acceptance in A never clears B's composer")
            check(library.rooms[a]?.messages.first?.state == "sent", "A's message is marked sent")

            // Reply text is buffered per room and flushed only into A.
            let gen = generation(router, a)
            router.receive(event("started", "claude", request), room: a, generation: gen)
            router.receive(event("delta", "claude", request, ["text": "hello "]), room: a, generation: gen)
            router.receive(event("delta", "claude", request, ["text": "there"]), room: a, generation: gen)
            library.writes = []
            router.flushDeltas(room: a)
            check(library.rooms[a]?.messages.last?.text == "hello there" && Set(library.writes) == [a], "deltas flush into A only")
            check(router.receive(event("delta", "claude", request, ["text": "x"]), room: b, generation: generation(router, b)) == .dropped(.unknownRequest), "A's request means nothing in B")
            check(router.receive(event("delta", "claude", request, ["text": "x"]), room: a, generation: generation(router, b)) == .dropped(.staleGeneration), "B's generation is stale for A")
            check(router.owners.owner(b) != nil, "a stale event never discards another room")
            check(router.receive(event("delta", "claude", request, ["text": "x"]), room: UUID(), generation: gen) == .dropped(.unknownRoom), "an unknown room is dropped")
            check(router.receive(event("delta", "stranger", request, ["text": "x"]), room: a, generation: gen) == .dropped(.unknownAgent), "an unknown agent is dropped")
            check(router.receive(event("delta", "codex", request, ["text": "x"]), room: a, generation: gen) == .dropped(.unknownRequest), "a teammate the message wasn't sent to can't write to it")
            check(router.receive(event("notice", "", "", ["message": "m"]), room: a, generation: gen) == .unhandled("notice"), "other event types are fenced, then handed back")

            // Provider session IDs land in the room whose session reported them.
            let identityB: [String: Any] = ["id": "synthetic-session-B2", "started": true, "model": "synthetic-model"]
            check(router.receive(event("identity", "claude", "", ["identity": identityB]), room: b, generation: generation(router, b)) == .applied, "B's identity event applies")
            check(library.rooms[b]?.identities["claude"]?.id == "synthetic-session-B2", "B's provider session ID is updated")
            check(library.rooms[a]?.identities["claude"]?.id == "synthetic-session-A", "A's provider session ID is untouched")
            check(router.owners.owner(b)?.seats["claude"]?.model == "synthetic-model" && router.owners.owner(a)?.seats["claude"]?.model == "", "the model shows on B's seat only")
            check(router.receive(event("identity", "claude", "", ["identity": ["id": "synthetic-wrong"]]), room: b, generation: gen) == .dropped(.staleGeneration), "A's session can't write B's identity")
            check(library.rooms[b]?.identities["claude"]?.id == "synthetic-session-B2", "the stale identity changed nothing")
            check(router.receive(event("connection", "codex", "", ["state": "connected", "identity": ["id": "synthetic-codex-B"]]), room: b, generation: generation(router, b)) == .applied && library.rooms[b]?.identities["codex"]?.id == "synthetic-codex-B" && library.rooms[a]?.identities["codex"] == nil, "a connection's identity lands in its own room")
            check(router.receive(event("identity", "claude", "", ["identity": "not an identity"]), room: b, generation: generation(router, b)) == .dropped(.malformed), "a malformed identity is refused")

            // Approvals and transport failure: B's failure stays in B.
            var decided: [Bool] = []
            router.runs.ask(RoomApproval(id: "A-approval", run: router.run(a, "claude", request), summary: "s")) { decided.append($0) }
            library.writes = []
            check(router.receive(event("disconnected"), room: b, generation: generation(router, b)) == .failed("Disconnected. Nothing was resent."), "B's disconnect is reported as B's failure")
            check(router.owners.owner(b)?.seats["claude"]?.state == "disconnected" && router.owners.owner(a)?.seats["claude"]?.state == "connected", "only B's seats disconnect")
            check(library.rooms[a]?.messages.last?.state == "streaming", "A's healthy reply is not marked unconfirmed")
            check(router.owners.owner(a)?.busy == true && decided.isEmpty && router.runs.pending.count == 1, "A keeps its request and its approval")
            check(!library.writes.contains(a), "B's failure wrote nothing to A")

            // Stop reaches only its own room.
            sent = []
            check(!router.stop(room: b), "Stop on an idle room does nothing")
            check(router.stop(room: a) && sent.count == 1 && sent[0].0 == a, "Stop goes to A's transport only")
            check(decided == [false], "A's Stop denies A's approval")
        }

        // A rejected message goes back to its own composer, in front of new typing.
        do {
            let (library, router, a, b, _) = setUp()
            let ask = UUID()
            let request = router.beginMessage(room: a, text: "A draft", fromDraft: true, participants: participants, askID: ask)!
            router.dispatchSaved(room: a, request: request, stored: true)
            library.rooms[a]?.draft = "typed since"
            check(router.receive(event("rejected", "", request, ["message": "synthetic refusal"]), room: a, generation: generation(router, a)) == .applied, "a pre-dispatch rejection applies")
            check(library.rooms[a]?.draft == "A draft\n\ntyped since", "the unsent text goes in front of A's new typing")
            check(library.rooms[a]?.draftAttachments.map(\.id) == [note.id], "A's attachment comes back to A")
            check(library.rooms[b]?.draft == "B draft" && library.rooms[b]?.draftAttachments.isEmpty == true, "B's composer is untouched")
            check(router.owners.owner(a)?.draftAskID == ask && router.owners.owner(b)?.draftAskID == nil, "the question it answered returns with A's draft")
            check(library.rooms[a]?.messages.first?.state == "failed" && library.rooms[a]?.messages.last?.state == "cancelled", "the message and its reply are labelled")
            check(router.owners.owner(a)?.busy == false && router.runs.runs.isEmpty, "A is idle and its runs ended")
        }

        // A reconnect while the message was saving: it never dispatches late.
        do {
            let (library, router, a, _, _) = setUp()
            var sent = 0
            router.command = { _, _ in sent += 1 }
            let request = router.beginMessage(room: a, text: "A draft", fromDraft: true, participants: participants)!
            router.owners.owner(a)?.renew()
            check(!router.dispatchSaved(room: a, request: request, stored: true) && sent == 0, "a save landing after a reconnect does not dispatch")
            check(library.rooms[a]?.draft == "A draft", "its draft goes back to A")
            check(library.rooms[a]?.messages.first?.detail == "Not sent · stopped before dispatch.", "it says it was not sent")
        }
        do {
            let (library, router, a, _, _) = setUp()
            var payloads: [[String: Any]] = []
            router.command = { _, value in payloads.append(value) }
            library.rooms[a]?.recipient = "claude,codex"
            let request = router.beginMessage(room: a, text: "team", fromDraft: false, participants: participants)!
            check(router.stopTeammate(room: a, agent: "codex"), "Codex can be stopped while the message saves")
            check(router.owners.owner(a)?.outgoing[request]?.excluded == ["codex"], "Codex is excluded before dispatch")
            check(router.owners.owner(a)?.stoppingAgents.isEmpty == true, "an excluded teammate is not left stopping")
            check(router.dispatchSaved(room: a, request: request, stored: true) && payloads.last?["targets"] as? [String] == ["claude"], "the message goes to Claude only")
            check(library.rooms[a]?.messages.first { $0.author == "Codex" }?.state == "cancelled", "Codex's card says it was not sent")
            check(!router.dispatchSaved(room: a, request: request, stored: false) && payloads.filter { $0["action"] as? String == "send" }.count == 1, "a failure reported after the dispatch sends nothing")
            check(library.rooms[a]?.messages.first { $0.author == "Jason" && $0.requestId == request }?.state != "failed" && router.owners.owner(a)?.outgoing[request] != nil, "and doesn't mark the dispatched message failed")
            let failed = router.beginMessage(room: a, text: "x", fromDraft: false, participants: participants)
            check(failed != nil, "another message can start meanwhile")
            check(!router.dispatchSaved(room: a, request: failed!, stored: false), "a failed save never dispatches")
            check(!router.dispatchSaved(room: a, request: failed!, stored: true), "a late success after the failure does nothing")
            check(library.rooms[a]?.messages.first { $0.requestId == failed && $0.author == "Jason" }?.detail == "Not sent · this message could not be saved. Your draft is kept.", "a failed save says so")
        }

        // Transport failure in the working room: its own drafts and runs only.
        do {
            let (library, router, a, b, _) = setUp()
            let request = router.beginMessage(room: a, text: "A draft", fromDraft: true, participants: participants)!
            var ended: [RoomRunEnd] = []
            router.runsEnded = { ended.append($0) }
            library.rooms[b]?.messages = [Message(author: "Codex", text: "parked", state: "streaming", requestId: "b-old")]
            router.transportFailed(room: a, message: "Disconnected. Nothing was resent.")
            check(library.rooms[a]?.draft == "A draft", "A's unsent draft comes back to A")
            check(library.rooms[b]?.draft == "B draft" && library.rooms[b]?.messages.first?.state == "streaming", "B's draft and replies are untouched")
            check(library.rooms[a]?.messages.first?.state == "unconfirmed" && library.rooms[a]?.messages.last?.state == "cancelled", "A's message is unconfirmed and its queued reply cancelled")
            check(ended.last?.releaseWheel == ["claude"], "Claude's wheel is released: no run is left anywhere")
            check(router.owners.owner(a)?.isRetired(request) == true && router.owners.canChangeRoom, "A is idle again, so the lock opens")
        }

        // Recovery settles only an unconfirmed reply, in its own room.
        do {
            let (library, router, a, b, _) = setUp()
            library.rooms[b]?.messages = [Message(author: "Claude", text: "", state: "unconfirmed", requestId: "b-old"), Message(author: "Claude", text: "kept", state: "interrupted", requestId: "b-stopped")]
            library.rooms[a]?.messages = [Message(author: "Claude", text: "", state: "unconfirmed", requestId: "b-old")]
            let genB = generation(router, b)
            check(router.receive(event("recovery", "claude", "b-old", ["status": "completed", "text": "recovered"]), room: b, generation: genB) == .applied, "recovery applies in B")
            func find(_ id: UUID, _ request: String) -> Message? { library.rooms[id]?.messages.first { $0.requestId == request } }
            check(find(b, "b-old")?.text == "recovered" && find(b, "b-old")?.state == "completed" && find(a, "b-old")?.state == "unconfirmed", "the recovered text lands in B only")
            check(router.receive(event("recovery", "claude", "b-stopped", ["status": "completed", "text": "REVIVED"]), room: b, generation: genB) == .dropped(.unknownRequest), "recovery never reopens a stopped reply")
            check(find(b, "b-stopped")?.text == "kept" && find(b, "b-stopped")?.state == "interrupted", "the stopped reply is unchanged")
        }

        // A recovered PASS is the quiet receipt; anything else she wrote still shows.
        do {
            let (library, router, _, b, _) = setUp(), genB = generation(router, b)
            let real = "Pass the salt, and write PASS on the box."
            library.rooms[b]?.messages = ["p1", "p2", "real"].map { var m = Message(author: "Claude", text: "", state: "unconfirmed", requestId: $0); m.unread = true; return m }
            for (request, text) in [("p1", "PASS"), ("p2", " pass. "), ("real", real)] { router.receive(event("recovery", "claude", request, ["status": "completed", "text": text]), room: b, generation: genB) }
            let all = library.rooms[b]!.messages
            check(all[0...1].allSatisfy { $0.state == "completed" && $0.text == ConversationStore.passedText && $0.detail == "Passed" && $0.unread == nil }, "a recovered PASS becomes the Passed receipt")
            check(all[2].text == real && all[2].state == "completed" && all[2].detail == "Recovered the original reply." && all[2].unread == true, "a recovered reply that only mentions PASS still shows")
        }

        // A working room can't be closed; closing an idle one ends only its runs.
        do {
            let (library, router, a, b, _) = setUp() // the router holds the library weakly
            let request = router.beginMessage(room: a, text: "x", fromDraft: false, participants: participants)!
            check(!router.closeRoom(a) && router.runs.isActive(router.run(a, "claude", request)), "the working room can't be closed")
            check(router.closeRoom(b) && router.runs.isActive(router.run(a, "claude", request)), "closing B leaves A's run alone")
            withExtendedLifetime(library) {}
        }

        print("RoomWriteRouterTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
