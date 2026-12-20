import Foundation

// Codex's point on stage 3: completion follow-ups keep the room they started in.
// Job explanations, task continuations, chime-in, Pass rounds, unread and the chime
// are decided from their own room and sent there only, never to the on-screen room.
// The one-live-room lock stays: an off-screen room's follow-up waits for Jason to return.

@MainActor final class FollowLibrary: RoomConversationAccess {
    var rooms: [UUID: Conversation] = [:]
    func savedConversation(_ id: UUID) -> Conversation? { rooms[id] }
    @discardableResult func updateConversation(_ id: UUID, _ change: (inout Conversation) -> Void) -> Bool {
        guard var room = rooms[id] else { return false }
        change(&room); rooms[id] = room; return true
    }
}

@MainActor final class FakeTasks: RoomTaskSource {
    var tasks: [AgentTask] = []
    var continued: [String] = []
    func continuableTasks(_ conversationID: String) -> [AgentTask] { tasks.filter { $0.conversationID == conversationID && $0.state == "running" } }
    func noteContinuation(_ id: String) -> Bool { continued.append(id); return true }
}

@main struct RoomFollowUpsTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        /// A step the rest of a scenario depends on: stop the suite at once, never pass quietly.
        func fail(_ label: String) -> Never { print("FAIL: " + label); exit(1) }
        let team = ["claude", "codex"]
        var setRoundsForFixture: (ConversationRounds) -> Void = { _ in }
        func setUp() -> (FollowLibrary, FakeTasks, RoomFollowUps, UUID, UUID) {
            let library = FollowLibrary(), tasks = FakeTasks()
            var roomA = Conversation(); roomA.title = "Synthetic A"; roomA.recipient = "team"
            var roomB = Conversation(); roomB.title = "Synthetic B"; roomB.recipient = "team"
            library.rooms = [roomA.id: roomA, roomB.id: roomB]
            let router = RoomWriteRouter(owners: RoomOwners(), runs: RoomRunLedger(), access: library)
            router.owners.show(roomA.id); router.owners.show(roomB.id)
            for id in [roomA.id, roomB.id] { for agent in team { router.owners.owner(id)?.seats[agent]?.state = "connected" } }
            let followUps = RoomFollowUps(router: router, access: library, tasks: tasks)
            followUps.participants = { _ in team }; setRoundsForFixture = { [weak library] rounds in library?.rooms[rounds.roomID]?.rounds = rounds }
            return (library, tasks, followUps, roomA.id, roomB.id)
        }
        /// Runs one message to the end in its room: accepted, each reply completed with its text, settled.
        func finish(_ f: RoomFollowUps, _ room: UUID, _ request: String, _ replies: [String: String], handoffs: [String: [String]] = [:]) -> RoomRouting {
            let router = f.router
            router.dispatchSaved(room: room, request: request, stored: true)
            let gen = router.owners.owner(room)!.generation
            router.receive(["type": "accepted", "requestId": request], room: room, generation: gen)
            for (agent, text) in replies.sorted(by: { $0.key < $1.key }) {
                router.receive(["type": "started", "agent": agent, "requestId": request], room: room, generation: gen)
                router.receive(["type": "replace", "agent": agent, "requestId": request, "text": text], room: room, generation: gen)
                router.receive(["type": "finished", "agent": agent, "requestId": request, "status": "completed"], room: room, generation: gen)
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
            return router.receive(["type": "settled", "requestId": request], room: room, generation: gen)
        }
        func card(_ agent: String) -> BackgroundJobCard {
            BackgroundJobCard(id: UUID(), agent: agent, title: "Synthetic job", originRequestID: "origin", work: "{}", workspaceID: UUID())
        }
        /// A job whose one line is already saved in its room: its teammate is owed one turn.
        func report(_ card: BackgroundJobCard, _ f: RoomFollowUps, _ library: FollowLibrary, _ room: UUID) -> RoomFollowUp? {
            var saved = card; saved.phase = .completed; saved.reported = true; saved.turn = .owed; saved.endedAt = Date()
            let others = (library.rooms[room]?.backgroundJobs ?? []).filter { $0.id != card.id }
            library.rooms[room]?.backgroundJobs = others + [saved]
            return f.jobReported(room: room)
        }
        func owed(_ library: FollowLibrary, _ room: UUID) -> [UUID] { library.rooms[room].map { BackgroundJobRule.owedTurns(in: $0).map(\.id) } ?? [] }
        func task(_ id: String, _ room: UUID, _ agent: String) -> AgentTask {
            AgentTask(id: id, conversationID: room.uuidString.lowercased(), agent: agent, title: id, state: "running", startedAt: Date(), updatedAt: Date())
        }

        // A job finishing for A while B is on screen waits for A; it never goes to B.
        do {
            let (library, _, f, a, b) = setUp()
            check(f.router.owners.onScreen == b, "B is on screen")
            let job = card("codex")
            check(report(job, f, library, a) == nil, "A isn't the live room, so nothing is sent")
            check(owed(library, a) == [job.id] && owed(library, b).isEmpty, "the turn is owed in A, on the saved card")
            check(library.rooms[b]?.messages.isEmpty == true && f.router.owners.owner(b)?.busy == false, "nothing was sent to B")
            check(f.jobReported(room: a) == nil && owed(library, a).count == 1, "a repeated report owes nothing more")
            check(f.roomShown(a) == nil, "A isn't on screen yet, so nothing is delivered")
            check(f.router.owners.show(a), "Jason returns to A")
            let delivered = f.roomShown(a)
            guard case .job(let room, let request, let agents)? = delivered else { fail("the job follow-up is delivered in A") }
            check(room == a && agents == ["codex"], "the job follow-up is delivered in A, to its owner")
            let input = library.rooms[a]?.messages.first { $0.requestId == request }
            check(input?.author == "Silkwire" && input?.detail == BackgroundJobText.followUpDetail && ConversationStore.isPassContinuation(input!), "it is Silkwire's job follow-up, not Jason's message")
            check(owed(library, a).isEmpty && library.rooms[a]?.backgroundJobs?.first?.turn == .given && library.rooms[b]?.messages.isEmpty == true, "A owes nothing more; B still has nothing")
        }

        // Task continuations: only the finishing room's tasks continue; another room's wait.
        do {
            let (library, tasks, f, a, b) = setUp()
            tasks.tasks = [task("task-a", a, "claude"), task("task-b", b, "codex")]
            // While its job runs, or right after that job timed out, a teammate's task isn't continued.
            f.router.owners.show(b)
            for phase in [BackgroundJobCard.Phase.queued, .running, .stopping] {
                var waiting = card("codex"); waiting.phase = phase; library.rooms[b]?.backgroundJobs = [waiting]
                check(f.tasksToContinue(room: b).isEmpty && f.roomShown(b) == nil, "a teammate whose job is \(phase.rawValue) gets no automatic note")
            }
            var late = card("codex"); late.phase = .needsReview; late.note = BackgroundJobText.timedOutLead + "15 minutes"; late.reported = true; late.turn = .given; late.endedAt = Date()
            library.rooms[b]?.backgroundJobs = [late]
            check(f.roomShown(b) == nil && tasks.continued.isEmpty, "after a timeout nothing continues by itself")
            library.rooms[b]?.backgroundJobs = nil
            let request = f.router.beginMessage(room: b, text: "hi", fromDraft: false, participants: team, only: ["codex"])!
            guard case .settled(_, let completed) = finish(f, b, request, ["codex": "ok"]) else { fail("B's turn settles") }
            let (signal, next) = f.turnSettled(room: b, request: request, completed: completed, appActive: true)
            guard case .tasks(let room, let sent, let agents, let resuming)? = next else { fail("B's task continues") }
            check(room == b && agents == ["codex"] && !resuming, "only B's task continues, in B")
            check(tasks.continued == ["task-b"], "A's task wasn't counted as continued")
            check(library.rooms[b]?.messages.first { $0.requestId == sent }?.detail == ConversationStore.taskContinuation, "the continuation is Silkwire's, in B")
            check(signal?.room == b && signal?.chime == false, "B's chime waits: its task is continuing")
            check(library.rooms[a]?.messages.isEmpty == true, "nothing was sent to A")

            // A's task waits until Jason returns to A, then resumes there with a fresh look.
            check(!f.router.owners.show(a), "B is working, so A can't be shown (the lock)")
            let gen = f.router.owners.owner(b)!.generation
            f.router.receive(["type": "finished", "agent": "codex", "requestId": sent, "status": "completed"], room: b, generation: gen)
            f.router.receive(["type": "settled", "requestId": sent], room: b, generation: gen)
            tasks.tasks = [task("task-a", a, "claude")]
            check(f.router.owners.show(a), "B is idle, so Jason can go to A")
            guard case .tasks(let roomA, _, let agentsA, let resumingA)? = f.roomShown(a) else { fail("A's task resumes on return") }
            check(roomA == a && agentsA == ["claude"] && resumingA, "A's task resumes in A, asking for a fresh look")
            check(tasks.continued == ["task-b", "task-a"], "A's task is counted only now")
        }

        // An off-screen room's follow-up is never counted or sent while another room is live.
        do {
            let (library, tasks, f, a, _) = setUp()
            tasks.tasks = [task("task-a", a, "claude")]
            check(f.afterTurn(room: a, request: "old", completed: true) == nil, "A isn't the live room: no follow-up")
            check(tasks.continued.isEmpty && library.rooms[a]?.messages.isEmpty == true, "nothing counted, nothing sent")
            f.storagePaused = true
            f.router.owners.show(a)
            check(f.roomShown(a) == nil && tasks.continued.isEmpty, "nothing automatic while saving is paused")
        }

        // Chime-in reads the finishing room's own replies.
        do {
            let (library, _, f, a, b) = setUp()
            let request = f.router.beginMessage(room: b, text: "thoughts?", fromDraft: false, participants: team)!
            // A holds different replies under the same request ID; they must not count.
            library.rooms[a]?.messages = [Message(author: "Jason", text: "x", state: "sent", requestId: request), Message(author: "Claude", text: "PASS", state: "completed", requestId: request)]
            guard case .settled(_, let completed) = finish(f, b, request, ["claude": "Idea one", "codex": "Idea two"], handoffs: ["claude": ["codex"]]) else { fail("B settles") }
            let (signal, next) = f.turnSettled(room: b, request: request, completed: completed, appActive: true)
            guard case .chimeIn(let room, let sent, let agents)? = next else { fail("chime-in starts in B") }
            check(room == b && agents == ["codex"], "the named handoff goes only to Codex in B")
            check(library.rooms[b]?.messages.first { $0.requestId == sent }?.detail == ConversationStore.chimeInDetail, "the chime-in is Silkwire's, in B")
            check(library.rooms[a]?.messages.count == 2, "A is untouched")
            check(signal == RoomFinishSignal(room: b, title: "Synthetic B", unread: false, chime: true), "B's chime names B; B is on screen and the app is active, so not unread")
        }

        // The finish signal follows its room: unread and the title are the finished room's.
        do {
            let (library, _, f, a, b) = setUp()
            let request = f.router.beginMessage(room: b, text: "go", fromDraft: false, participants: team, only: ["claude"])!
            _ = finish(f, b, request, ["claude": "done"])
            let (signal, _) = f.turnSettled(room: b, request: request, completed: true, appActive: false)
            check(signal?.room == b && signal?.title == "Synthetic B" && signal?.unread == true, "in the background, B is marked unread and named")
            check(library.rooms[b]?.unread == true && library.rooms[a]?.unread == false, "only B is unread")
            // Builder's chime silences only its own room's turn.
            // A's Builder chimes while B's turn is under way (after B's turn start reset B's flag).
            let request2 = f.router.beginMessage(room: b, text: "again", fromDraft: false, participants: team, only: ["claude"])!
            f.builderChimed(room: a)
            check(f.router.owners.owner(b)?.builderChimed == false, "A's Builder chime is recorded for A only")
            _ = finish(f, b, request2, ["claude": "done"])
            check(f.turnSettled(room: b, request: request2, completed: true, appActive: true).signal?.chime == true, "A's Builder chime doesn't silence B")
            f.builderChimed(room: b)
            let request3 = f.router.beginMessage(room: b, text: "third", fromDraft: false, participants: team, only: ["claude"])!
            check(f.router.owners.owner(b)?.builderChimed == false, "a new turn in B clears B's Builder chime")
            f.builderChimed(room: b)
            _ = finish(f, b, request3, ["claude": "done"])
            check(f.turnSettled(room: b, request: request3, completed: true, appActive: true).signal?.chime == false, "B's own Builder chime keeps B's turn quiet")
            check(f.turnSettled(room: b, request: "unknown", completed: false, appActive: true).signal == nil, "an incomplete turn has no finish signal")
        }

        // Pass rounds run in their own room.
        do {
            let (library, _, f, a, b) = setUp()
            guard case .pass(let room, let first, let agents)? = f.startPass(room: b) else { fail("Pass starts in B") }
            check(room == b && agents == team, "Pass goes to B's recipients")
            check(library.rooms[b]?.messages.first { $0.requestId == first }?.author == "Jason", "the first Pass is Jason's own click")
            check(f.router.owners.owner(a)?.relayActive == false, "A's Pass state is untouched")
            guard case .settled(_, let completed) = finish(f, b, first, ["claude": "more", "codex": "PASS"]) else { fail("the Pass round settles") }
            guard case .pass(let room2, let second, let agents2)? = f.turnSettled(room: b, request: first, completed: completed, appActive: true).next else { fail("the Pass continues in B") }
            check(room2 == b && agents2 == ["claude"], "only the teammate with something to add continues, in B")
            check(library.rooms[b]?.messages.first { $0.requestId == second }?.detail == "Pass continuation", "the continuation is Silkwire's")
            _ = finish(f, b, second, ["claude": "PASS"])
            guard case .passEnded(let room3, let note)? = f.turnSettled(room: b, request: second, completed: true, appActive: true).next else { fail("the Pass ends in B") }
            check(room3 == b && note.hasPrefix("Everyone passed") && f.router.owners.owner(b)?.relayActive == false, "everyone passed: B's Pass ends")
            check(library.rooms[a]?.messages.isEmpty == true, "nothing was sent to A")
        }

        // Codex's stage 3 re-review, finding 1: only the room's current roster is addressed.
        do {
            let (library, _, f, a, b) = setUp()
            f.router.owners.show(a)
            f.participants = { _ in ["claude"] }
            let before = library.rooms[a]!.messages.count
            check(f.router.beginMessage(room: a, text: "x", fromDraft: false, participants: ["claude"], only: ["claude", "codex"]) == nil, "explicit targets outside the roster are refused")
            check(library.rooms[a]!.messages.count == before && f.router.owners.owner(a)?.busy == false, "a refused send writes nothing and reserves nothing")
            library.rooms[a]?.focusedAgent = "claude"
            check(f.router.beginMessage(room: a, text: "x", fromDraft: false, participants: team, only: ["codex"]) == nil, "a focused room refuses explicit targets other than its one teammate")
            library.rooms[a]?.focusedAgent = nil
            // A Pass round drops a teammate who left the room since the round was sent.
            f.participants = { _ in team }
            guard case .pass(_, let first, _)? = f.startPass(room: a) else { fail("Pass starts in A") }
            guard case .settled = finish(f, a, first, ["claude": "more", "codex": "more"]) else { fail("A's Pass round settles") }
            f.participants = { _ in ["claude"] }
            guard case .pass(let room, _, let agents)? = f.afterTurn(room: a, request: first, completed: true) else { fail("the Pass continues in A") }
            check(room == a && agents == ["claude"], "the Pass continuation goes only to the remaining teammate")
            check(library.rooms[b]?.messages.isEmpty == true, "B is untouched")
        }

        // Finding 2: a job card's explanation is reserved once per room, whatever happened next.
        do {
            let (library, _, f, a, _) = setUp()
            f.router.owners.show(a)
            let job = card("claude")
            guard let first = report(job, f, library, a)?.request else { fail("A's job explanation is reserved") }
            check(f.jobReported(room: a) == nil, "a duplicate while the explanation is saving starts nothing")
            check(f.router.dispatchSaved(room: a, request: first, stored: false) == false, "the explanation's save fails")
            let before = library.rooms[a]!.messages.map { "\($0.author)|\($0.state)|\($0.requestId ?? "")|\($0.text)" }
            check(f.jobReported(room: a) == nil, "a duplicate after a failed save starts nothing (nothing uncertain is resent)")
            check(library.rooms[a]!.messages.map { "\($0.author)|\($0.state)|\($0.requestId ?? "")|\($0.text)" } == before, "no new input or reply was appended")
            check(library.rooms[a]!.messages.first { $0.requestId == first }?.state == "failed", "the failed explanation stays visible as failed")
            let other = card("claude")
            check(report(other, f, library, a) != nil, "a different job card still gets its explanation")
        }

        // Parallel jobs from one user request spend one budget, even across seats.
        do {
            let (library, _, f, a, b) = setUp()
            f.router.owners.show(a)
            let jobs = [card("codex"), card("claude"), card("codex"), card("claude"), card("codex")]
            library.rooms[a]?.backgroundJobs = jobs
            for job in jobs.prefix(3) {
                guard let request = report(job, f, library, a)?.request else { fail("reserve a shared automatic turn") }
                _ = finish(f, a, request, [job.agent: "answered"])
            }
            f.router.owners.show(b)
            for job in jobs.suffix(2) { check(report(job, f, library, a) == nil, "a sibling completion cannot use a fourth automatic turn") }
            check(library.rooms[a]?.pausedBackgroundJobs.first?.chain.automaticJobs.count == 3 &&
                  library.rooms[a]?.messages.filter { $0.detail == BackgroundJobText.limitDetail }.count == 1 &&
                  owed(library, a).isEmpty && library.rooms[b]?.messages.isEmpty == true,
                  "the two seats share the cap and one pause notice in the originating room")
        }

        // Finding 3: a settled turn's Pass or chime-in waits for its room and is resumed once.
        // Eve's rule: the finished turn is saved in its own room at once; only the chat waits.
        do {
            let (library, _, f, a, b) = setUp()
            f.router.owners.show(a)
            let request = f.router.beginMessage(room: a, text: "Two opinions?", fromDraft: false, participants: team)!
            guard case .settled = finish(f, a, request, ["claude": "One", "codex": "Two"], handoffs: ["claude": ["codex"]]) else { fail("A settles") }
            check(f.router.owners.show(b), "Jason moves to B while A is idle")
            let saved = library.rooms[a]!.messages
            let (signal, next) = f.turnSettled(room: a, request: request, completed: true, appActive: true)
            check(next == nil && f.hasDeferredTurn(a), "A's chime-in waits for A")
            check(signal?.room == a && library.rooms[a]?.unread == true && library.rooms[a]!.messages.count == saved.count, "A's finished turn is saved in A (unread) while Jason is in B; only the follow-up waits")
            check(library.rooms[b]?.messages.isEmpty == true && f.roomShown(b) == nil, "B gets nothing, and showing B doesn't deliver A's follow-up")
            check(f.hasDeferredTurn(a), "A's follow-up is still waiting")
            // Jason returns, but a teammate left A's roster meanwhile: re-checked, nothing starts.
            f.participants = { _ in ["claude"] }
            check(f.router.owners.show(a), "Jason returns to A")
            check(f.roomShown(a) == nil && library.rooms[a]!.messages.count == saved.count, "with one teammate left, no chime-in starts on return")
            check(!f.hasDeferredTurn(a), "the waiting follow-up was taken once")
        }
        do {
            // A newer message in the room supersedes the waiting follow-up.
            let (library, _, f, a, b) = setUp()
            f.router.owners.show(a)
            let request = f.router.beginMessage(room: a, text: "Two opinions?", fromDraft: false, participants: team)!
            guard case .settled = finish(f, a, request, ["claude": "One", "codex": "Two"], handoffs: ["claude": ["codex"]]) else { fail("A settles") }
            f.router.owners.show(b)
            check(f.afterTurn(room: a, request: request, completed: true) == nil && f.hasDeferredTurn(a), "A's chime-in waits")
            f.router.owners.show(a)
            let newer = f.router.beginMessage(room: a, text: "Actually, just Claude", fromDraft: false, participants: team, only: ["claude"])!
            guard case .settled = finish(f, a, newer, ["claude": "Sure"]) else { fail("the newer message settles") }
            let count = library.rooms[a]!.messages.count
            check(f.roomShown(a) == nil && library.rooms[a]!.messages.count == count, "a newer message in A supersedes the old chime-in")
        }
        do {
            // A room closed and reopened has a new owner; the old chime-in is dropped.
            let (library, _, f, a, b) = setUp()
            let request = f.router.beginMessage(room: b, text: "Two opinions?", fromDraft: false, participants: team)!
            guard case .settled = finish(f, b, request, ["claude": "One", "codex": "Two"], handoffs: ["claude": ["codex"]]) else { fail("B settles") }
            f.router.owners.show(a)
            check(f.afterTurn(room: b, request: request, completed: true) == nil && f.hasDeferredTurn(b), "B's chime-in waits")
            check(f.router.owners.close(b), "B is closed while idle")
            f.router.owners.show(b)
            for agent in team { f.router.owners.owner(b)?.seats[agent]?.state = "connected" }
            let count = library.rooms[b]!.messages.count
            check(f.roomShown(b) == nil && library.rooms[b]!.messages.count == count, "a reopened room doesn't resume the closed owner's chime-in")
        }
        do {
            // Three speakers, one removed from the roster: chime-in goes to the two who remain.
            let (library, _, f, a, b) = setUp()
            let three = ["claude", "codex", "eve"]
            f.participants = { _ in three }
            f.router.owners.show(a)
            f.router.owners.owner(a)?.seats["eve"]?.state = "connected"
            let request = f.router.beginMessage(room: a, text: "Three opinions?", fromDraft: false, participants: three)!
            guard case .settled = finish(f, a, request, ["claude": "One", "codex": "Two", "eve": "Three"], handoffs: ["claude": ["codex", "eve"]]) else { fail("A settles with three speakers") }
            f.participants = { _ in ["claude", "eve"] }
            guard case .chimeIn(let room, _, let agents)? = f.afterTurn(room: a, request: request, completed: true) else { fail("chime-in goes to the two remaining speakers") }
            check(room == a && agents == ["eve"], "the removed target is skipped and the next valid handoff stays in A")
            check(library.rooms[b]?.messages.isEmpty == true, "B is untouched")
        }
        do {
            // Off screen, then saving paused on return: the Pass keeps waiting, resumes once
            // saving is back, and its budget is counted once across every retry.
            let (library, _, f, a, b) = setUp()
            let first = f.startPass(room: b)!.request!
            guard case .settled = finish(f, b, first, ["claude": "more", "codex": "PASS"]) else { fail("B's Pass round settles") }
            f.router.owners.show(a)
            check(f.afterTurn(room: b, request: first, completed: true) == nil && f.hasDeferredTurn(b), "B isn't live: the round waits")
            check(f.router.owners.owner(b)?.relayActive == true && f.router.owners.owner(b)?.relayUsed == 1, "the round's reply is counted once")
            f.storagePaused = true
            f.router.owners.show(b)
            check(f.roomShown(b) == nil && f.hasDeferredTurn(b), "saving is paused on return: it keeps waiting")
            f.storagePaused = false
            guard case .pass(let room, _, let agents)? = f.roomShown(b) else { fail("the Pass resumes once saving is back") }
            check(room == b && agents == ["claude"], "the Pass resumes in B with its own speaker")
            check(f.router.owners.owner(b)?.relayUsed == 1, "the retry didn't count the budget twice")
            check(!f.hasDeferredTurn(b) && f.roomShown(b) == nil, "resumed once only")
            check(library.rooms[a]?.messages.isEmpty == true, "A is untouched")
        }

        print("RoomFollowUpsTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
