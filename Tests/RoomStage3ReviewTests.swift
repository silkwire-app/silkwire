import Foundation

// Independent review of 0727b82. Real, unconnected room components with a synthetic
// in-memory library; no providers, desktop actions, live library or app integration.
@MainActor final class Stage3ReviewLibrary: RoomConversationAccess {
    var rooms: [UUID: Conversation] = [:]
    func savedConversation(_ id: UUID) -> Conversation? { rooms[id] }
    @discardableResult func updateConversation(_ id: UUID, _ change: (inout Conversation) -> Void) -> Bool {
        guard var room = rooms[id] else { return false }
        change(&room); rooms[id] = room; return true
    }
}

@main struct RoomStage3ReviewTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS: " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        func require<T>(_ value: T?, _ label: String) -> T {
            guard let value else { print("FIXTURE FAILURE: " + label); exit(2) }
            return value
        }
        let team = ["claude", "codex"]
        var setRoundsForFixture: (ConversationRounds) -> Void = { _ in }
        func setup() -> (Stage3ReviewLibrary, RoomFollowUps, UUID, UUID) {
            let library = Stage3ReviewLibrary()
            var a = Conversation(); a.title = "Synthetic A"; a.recipient = "team"
            var b = Conversation(); b.title = "Synthetic B"; b.recipient = "team"
            library.rooms = [a.id: a, b.id: b]
            let owners = RoomOwners(agents: team)
            owners.show(b.id); owners.show(a.id)
            for id in [a.id, b.id] {
                for agent in team { owners.owner(id)?.seats[agent]?.state = "connected" }
            }
            let router = RoomWriteRouter(owners: owners, runs: RoomRunLedger(), access: library)
            let follow = RoomFollowUps(router: router, access: library, tasks: nil)
            follow.participants = { _ in team }; setRoundsForFixture = { [weak library] rounds in library?.rooms[rounds.roomID]?.rounds = rounds }
            return (library, follow, a.id, b.id)
        }
        func finish(_ f: RoomFollowUps, room: UUID, request: String, replies: [String: String], handoffs: [String: [String]] = [:]) -> Bool {
            let router = f.router
            guard router.dispatchSaved(room: room, request: request, stored: true),
                  let generation = router.owners.owner(room)?.generation else { return false }
            _ = router.receive(["type": "accepted", "requestId": request], room: room, generation: generation)
            for (agent, text) in replies.sorted(by: { $0.key < $1.key }) {
                _ = router.receive(["type": "started", "agent": agent, "requestId": request], room: room, generation: generation)
                _ = router.receive(["type": "replace", "agent": agent, "requestId": request, "text": text], room: room, generation: generation)
                _ = router.receive(["type": "finished", "agent": agent, "requestId": request, "status": "completed"], room: room, generation: generation)
            }
            if !handoffs.isEmpty {
                var rounds = ConversationRounds(roomID: room, messageID: request, seats: replies.keys.sorted(), rounds: 2)
                rounds.beginFirstRound(request)
                for agent in replies.keys.sorted() {
                    rounds.finish(request, agent: agent, status: "completed", pass: false, content: true, ask: nil, handoffs: handoffs[agent] ?? [])
                }
                rounds.settleFirstRound(request)
                setRoundsForFixture(rounds)
            }
            guard case .settled(_, let completed) = router.receive(["type": "settled", "requestId": request], room: room, generation: generation) else { return false }
            return completed
        }

        // Membership can change between settlement and automatic follow-up. A stale
        // connected seat and historical reply must not authorize a removed participant.
        do {
            let (library, f, a, b) = setup()
            let request = require(f.router.beginMessage(room: a, text: "Thoughts?", fromDraft: false, participants: team), "reserve membership turn")
            check(finish(f, room: a, request: request, replies: ["claude": "Idea one", "codex": "Idea two"]), "membership fixture settles normally")
            f.participants = { _ in ["claude"] }
            let before = library.rooms[a]!.messages.count
            let next = f.afterTurn(room: a, request: request, completed: true)
            if case .chimeIn(_, _, let targets)? = next {
                print("OBSERVED membership follow-up targets: \(targets)")
                check(!targets.contains("codex"), "membership: automatic chime-in excludes a removed participant")
            } else {
                check(true, "membership: automatic chime-in excludes a removed participant")
            }
            check(library.rooms[a]!.messages.count == before, "membership: one remaining participant does not create a two-speaker chime-in")
            check(library.rooms[b]?.messages.isEmpty == true, "membership: the other room stays untouched")
        }

        // Pending-queue deduplication is not sufficient once a job's explanation was
        // delivered and settled: a repeated final notification must not start it again.
        do {
            let (library, f, a, b) = setup()
            let job = BackgroundJobCard(id: UUID(), agent: "claude", title: "Synthetic job", originRequestID: "origin", work: "{}", workspaceID: UUID())
            var ended = job; ended.phase = .completed; ended.reported = true; ended.turn = .owed
            library.rooms[a]?.backgroundJobs = [ended]
            let first = require(f.jobReported(room: a), "first job follow-up")
            let request = require(first.request, "first job request")
            check(finish(f, room: a, request: request, replies: ["claude": "Explained once"]), "job fixture's first explanation finishes")
            let before = library.rooms[a]!.messages.count
            let repeated = f.jobReported(room: a)
            check(repeated == nil, "job: a repeated delivered completion does not reserve another explanation")
            check(library.rooms[a]!.messages.count == before, "job: repeated completion appends no automatic input or reply")
            check(library.rooms[b]?.messages.isEmpty == true, "job: the other room stays untouched")
        }

        // All lock operations are real: settle A, move to B while A is idle, then
        // process A's follow-up. Returning to A should deliver the deferred Pass once.
        do {
            let (library, f, a, b) = setup()
            let first = require(f.startPass(room: a), "first Pass")
            let request = require(first.request, "Pass request")
            check(finish(f, room: a, request: request, replies: ["claude": "Still more to do", "codex": "PASS"]), "Pass fixture settles before the room switch")
            check(f.router.owners.show(b), "Pass fixture moves to B without bypassing the one-live-room lock")
            let next = f.turnSettled(room: a, request: request, completed: true, appActive: true).next
            check(next == nil && f.router.owners.owner(a)?.relayActive == true, "Pass: off-screen continuation remains pending and sends nothing")
            check(f.router.owners.show(a), "Pass fixture returns to A through the lock")
            let resumed = f.roomShown(a)
            if case .pass(let room, _, let targets)? = resumed {
                check(room == a && targets == ["claude"], "Pass: returning to A resumes the pending continuation with its own speakers")
            } else {
                check(false, "Pass: returning to A resumes the pending continuation with its own speakers")
            }
            check(library.rooms[b]?.messages.isEmpty == true, "Pass: no continuation leaks into B")
        }

        // Same settle/switch timing for chime-in: failing the room lock must not burn
        // the once-only marker before a follow-up is actually reserved.
        do {
            let (library, f, a, b) = setup()
            let request = require(f.router.beginMessage(room: a, text: "Two opinions?", fromDraft: false, participants: team), "reserve deferred chime turn")
            check(finish(f, room: a, request: request, replies: ["claude": "One idea", "codex": "Another idea"], handoffs: ["claude": ["codex"]]), "chime fixture settles before switching")
            check(f.router.owners.show(b), "chime fixture moves to B through the lock")
            check(f.afterTurn(room: a, request: request, completed: true) == nil, "chime: off-screen room sends nothing")
            check(f.router.owners.show(a), "chime fixture returns to A through the lock")
            let resumed = f.roomShown(a) ?? f.afterTurn(room: a, request: request, completed: true)
            if case .chimeIn(let room, _, let targets)? = resumed {
                check(room == a && targets == ["codex"], "handoff: deferred continuation is not consumed before reservation")
            } else {
                check(false, "chime: deferred continuation is not consumed before reservation")
            }
            check(library.rooms[b]?.messages.isEmpty == true, "chime: no continuation leaks into B")
        }

        print("RoomStage3ReviewTests: \(checks) checks, \(failures) failures; requested invariants, production components unchanged")
        if failures > 0 { exit(1) }
    }
}
