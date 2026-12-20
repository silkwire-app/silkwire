import Foundation

// Stage 1: each room owns its own live state, and the one-live-room lock still holds.
// Synthetic rooms only.

@main struct RoomOwnerTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let a = UUID(), b = UUID()

        // Per-room state.
        let owners = RoomOwners()
        let roomA = owners.open(a), roomB = owners.open(b)
        check(owners.open(a) === roomA, "opening a room twice returns its one owner")
        check(roomA.generation != roomB.generation, "each room has its own generation")
        roomA.seats["claude"]?.state = "connected"
        check(roomB.seats["claude"]?.state == "disconnected", "the same agent has a separate seat in each room")
        check(roomA.addOutgoing("r1", RoomOutgoing(targets: ["claude"])), "a room takes a new request")
        check(!roomA.addOutgoing("r1", RoomOutgoing(targets: ["claude"])), "a live request can't be added twice")
        check(roomA.busy && !roomB.busy, "busy belongs to the room that is working")
        roomA.queueDelta(request: "r1", agent: "claude", text: "hel")
        roomA.queueDelta(request: "r1", agent: "claude", text: "lo")
        check(roomB.pendingDeltas.isEmpty, "buffered text belongs to its own room")
        let chunks = roomA.takeDeltas()
        check(chunks.count == 1 && chunks.first?.text == "hello" && roomA.pendingDeltas.isEmpty, "deltas collect per request and agent, then drain")
        roomA.relayActive = true
        roomA.beginStopping()
        check(roomA.stopping && !roomA.relayActive && !roomB.stopping, "Stop state and Pass rounds are per room")
        roomA.removeOutgoing("r1")
        check(!roomA.busy && !roomA.stopping, "the room is idle once its last request leaves")
        check(roomA.isRetired("r1") && !roomB.isRetired("r1"), "a finished request is retired in its own room only")
        check(!roomA.addOutgoing("r1", RoomOutgoing(targets: ["claude"])), "a retired request can never come back")
        check(roomB.addOutgoing("r1", RoomOutgoing(targets: ["claude"])), "another room's request IDs are its own")
        roomB.clearOutgoing()
        check(roomB.isRetired("r1") && !roomB.busy, "clearing a room retires everything it held")
        let before = roomA.generation
        roomA.queueDelta(request: "r2", agent: "claude", text: "stale")
        check(roomA.renew() != before && roomA.pendingDeltas.isEmpty, "a new session drops the old session's buffered text")

        // Retired memory is bounded.
        let bounded = RoomOwner(conversationID: UUID())
        for index in 0..<(RoomOwner.retiredLimit + 10) { bounded.addOutgoing("q\(index)", RoomOutgoing()); bounded.removeOutgoing("q\(index)") }
        check(!bounded.isRetired("q0") && bounded.isRetired("q\(RoomOwner.retiredLimit + 9)"), "retired requests are remembered up to a limit")

        // Stopping teammates stay stopping until the room confirms their reply ended.
        let stopRoom = RoomOwner(conversationID: UUID())
        stopRoom.addOutgoing("s1", RoomOutgoing(targets: ["claude", "codex"]))
        stopRoom.beginStopping("claude")
        stopRoom.editOutgoing("s1") { $0.stoppedAgents.insert("claude") }
        stopRoom.refreshStoppingAgents()
        check(stopRoom.stoppingAgents == ["claude"] && !stopRoom.isWorking("claude") && stopRoom.isWorking("codex"), "a stopped teammate stops working but stays stopping")
        stopRoom.editOutgoing("s1") { $0.finishedAgents.insert("claude") }
        stopRoom.refreshStoppingAgents()
        check(stopRoom.stoppingAgents.isEmpty, "the confirmed end frees the teammate")

        // The one-live-room lock.
        let lock = RoomOwners()
        check(lock.show(a), "the first room goes on screen")
        check(lock.mayStartWork(in: a) && !lock.mayStartWork(in: b), "work starts only in the on-screen room")
        lock.owner(a)?.addOutgoing("live", RoomOutgoing(targets: ["claude"]))
        check(!lock.canChangeRoom && !lock.show(b) && lock.onScreen == a, "a working room can't be left")
        check(!lock.close(a) && lock.owner(a) != nil, "a working room can't be closed")
        check(lock.show(a), "staying in the working room is allowed")
        lock.owner(a)?.removeOutgoing("live")
        lock.owner(a)?.connecting = true
        check(!lock.show(b), "a connecting room can't be left either")
        lock.owner(a)?.connecting = false
        check(lock.show(b) && lock.onScreen == b, "an idle room can be left")
        check(!lock.mayStartWork(in: a), "the parked room can't start work")
        lock.owner(a)?.connecting = true // e.g. a parked room's reconnect
        check(!lock.mayStartWork(in: b), "while any other room works, the on-screen room can't start a second")
        lock.owner(a)?.connecting = false
        check(lock.workingRooms.isEmpty && lock.mayStartWork(in: b), "with nobody working, the on-screen room may start")
        check(lock.close(a) && lock.owner(a) == nil, "an idle parked room closes")

        // Recipients come from the room's own conversation.
        let roster = ["eve", "claude", "codex"]
        var seats = Dictionary(uniqueKeysWithValues: roster.map { ($0, Seat()) })
        for agent in roster { seats[agent]?.state = "connected" }
        var team = Conversation(); team.recipient = "team"
        var pair = Conversation(); pair.recipient = "codex,claude"
        var focused = Conversation(); focused.focusedAgent = "eve"; focused.recipient = "claude"
        check(RoomRecipients.targets(team, participants: roster, seats: seats) == roster, "team means everyone in that room")
        check(RoomRecipients.targets(pair, participants: roster, seats: seats) == ["claude", "codex"], "a pair keeps roster order")
        check(RoomRecipients.targets(focused, participants: roster, seats: seats) == ["eve"], "a focused room only reaches its teammate")
        check(RoomRecipients.targets(pair, participants: ["eve"], seats: seats).isEmpty, "recipients outside the room's roster send nothing")
        check(RoomRecipients.toggle("claude", in: &pair, participants: roster, seats: seats) && pair.recipient == "codex", "toggling changes this room's recipients")
        check(team.recipient == "team", "toggling one room leaves another alone")
        check(!RoomRecipients.toggle("claude", in: &focused, participants: roster, seats: seats) && focused.recipient == "claude", "a focused room's recipients don't toggle")
        check(!RoomRecipients.toggle("stranger", in: &team, participants: roster, seats: seats), "an agent outside the roster can't be toggled in")

        print("RoomOwnerTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
