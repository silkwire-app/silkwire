import Foundation

// Follow-ups are owned by the room that requested them. Whatever a background job means for its
// teammate (wait, take the result, or hold) is one decision, BackgroundJobRule, made from the saved
// card: results go first, and a task continues only where that rule is clear. Conversation turns use
// the current message's own invitation queue and wait for its first dispatch to settle.

/// Silkwire's own rounds, written as Silkwire's input with the store's existing details,
/// so `ConversationStore.isPassContinuation` recognizes every one of them.
enum RoomAutomatic: String, Equatable {
    case pass, chimeIn, task, job
    @MainActor var detail: String {
        switch self {
        case .pass: return "Pass continuation"
        case .chimeIn: return ConversationStore.chimeInDetail
        case .task: return ConversationStore.taskContinuation
        case .job: return BackgroundJobText.followUpDetail
        }
    }
}

/// The durable tasks Silkwire continues. `ComputerControlCenter` already answers both.
@MainActor protocol RoomTaskSource: AnyObject {
    func continuableTasks(_ conversationID: String) -> [AgentTask]
    func noteContinuation(_ id: String) -> Bool
}

/// The next automatic step, always naming the room it was sent to.
enum RoomFollowUp: Equatable {
    case job(room: UUID, request: String, agents: [String])
    case tasks(room: UUID, request: String, agents: [String], resuming: Bool)
    case chimeIn(room: UUID, request: String, agents: [String])
    case pass(room: UUID, request: String, agents: [String])
    case passEnded(room: UUID, note: String)
    var room: UUID {
        switch self {
        case .job(let room, _, _), .tasks(let room, _, _, _), .chimeIn(let room, _, _), .pass(let room, _, _), .passEnded(let room, _): return room
        }
    }
    /// The message the caller saves and then dispatches with `dispatchSaved(room:request:)`.
    var request: String? {
        switch self {
        case .job(_, let request, _), .tasks(_, let request, _, _), .chimeIn(_, let request, _), .pass(_, let request, _): return request
        case .passEnded: return nil
        }
    }
}

/// A finished turn's signal: unread on its own room, and a chime that names that room.
struct RoomFinishSignal: Equatable {
    let room: UUID
    let title: String
    let unread: Bool
    let chime: Bool
}

@MainActor final class RoomFollowUps {
    let router: RoomWriteRouter
    private weak var access: RoomConversationAccess?
    private weak var tasks: RoomTaskSource?
    /// The room's Project participants (the store's `participants` for that room's Project).
    var participants: (Conversation) -> [String] = { _ in [] }
    /// The store's `storageError != nil`: nothing automatic starts while saving is paused.
    var storagePaused = false
    /// Why a job's teammate may not be given its result (it left, or its access was removed).
    var jobTurnProblem: (BackgroundJobCard, UUID) -> String? = { _, _ in nil }
    var didUpdateJobs: () -> Void = {}
    private var passDispatched: [UUID: Bool] = [:]
    /// A settled turn whose Pass or handoff couldn't start because its room wasn't the
    /// live one (or saving was paused, or it was reconnecting). Kept per room with its
    /// own request, and resumed once when Jason returns (`roomShown`).
    private struct DeferredTurn {
        let request: String
        let completed: Bool
        /// The room's owner when the turn settled. A room closed and reopened since then
        /// has a new owner, and the old follow-up is dropped.
        weak var owner: RoomOwner?
    }
    private var deferredTurns: [UUID: DeferredTurn] = [:]

    init(router: RoomWriteRouter, access: RoomConversationAccess, tasks: RoomTaskSource?) {
        self.router = router; self.access = access; self.tasks = tasks
    }

    // MARK: Finished turns

    /// A message settled in `room`. Unread lands on that room, the chime names it, and the
    /// next automatic step is decided from that room alone.
    func turnSettled(room id: UUID, request: String, completed: Bool, appActive: Bool) -> (signal: RoomFinishSignal?, next: RoomFollowUp?) {
        guard let owner = router.owners.owner(id), let room = access?.savedConversation(id) else { return (nil, nil) }
        var signal: RoomFinishSignal?
        if completed && !owner.busy {
            // Unread when Jason isn't looking at this room: the app is in the background,
            // or another room is on screen.
            let unread = !appActive || router.owners.onScreen != id
            if unread { access?.updateConversation(id) { $0.unread = true } }
            let tasksContinue = !tasksToContinue(room: id).isEmpty
            let chime = !owner.relayActive && !owner.builderChimed && !tasksContinue
            signal = RoomFinishSignal(room: id, title: room.title, unread: unread, chime: chime)
        }
        return (signal, afterTurn(room: id, request: request, completed: completed))
    }
    /// Builder chimed for this room's turn, so that turn's own chime stays quiet.
    func builderChimed(room id: UUID) { router.owners.owner(id)?.builderChimed = true }

    /// Once the room is quiet: job results, running tasks, handoffs, then an active Pass.
    /// The same order as the store's `afterTurn`, for this room only.
    func afterTurn(room id: UUID, request: String, completed: Bool) -> RoomFollowUp? {
        guard let owner = router.owners.owner(id), !owner.busy else { return nil }
        // This settled turn is the room's latest, so it replaces any older one that waited.
        deferredTurns[id] = nil
        let next = followUp(after: request, in: id, owner: owner, completed: completed)
        // Nothing could start because the room can't take a turn right now. Its chat
        // follow-up waits for this room; anything already finished stays saved there.
        if next == nil, storagePaused || owner.connecting || !router.owners.mayStartWork(in: id) {
            deferredTurns[id] = DeferredTurn(request: request, completed: completed, owner: owner)
        }
        return next
    }
    private func followUp(after request: String, in id: UUID, owner: RoomOwner, completed: Bool) -> RoomFollowUp? {
        guard !storagePaused, !owner.connecting else { return nil }
        if let next = giveResult(room: id) { return next }
        if completed, let next = continueTasks(room: id) { return next }
        if !owner.relayActive, let next = conversationRound(room: id) { return next }
        guard owner.relayActive else { return nil }
        guard completed else { return endPass(room: id, "Pass stopped: a reply didn't finish. Nothing was resent.") }
        guard let room = access?.savedConversation(id) else { return nil }
        let replies = room.messages.filter { $0.requestId == request && names.values.contains($0.author) }
        let next = replies.filter { !ConversationStore.isPass($0.text) }.compactMap { Self.agent(named: $0.author) }
        if owner.relayCounted.insert(request).inserted { owner.relayUsed += next.count }
        guard !next.isEmpty else { return endPass(room: id, "Everyone passed, so the team is done until you send something.") }
        guard owner.relayUsed < ConversationStore.relayLimit else { return endPass(room: id, nil) }
        return continuePass(room: id, with: next)
    }

    /// Jason returned to a room. Anything that waited for it is delivered there now:
    /// job results first, then running tasks, resumed with a fresh look, then the
    /// Pass round or handoff its last settled turn couldn't start.
    func roomShown(_ id: UUID) -> RoomFollowUp? {
        guard router.owners.onScreen == id else { return nil }
        if let next = giveResult(room: id) ?? continueTasks(room: id, resuming: true) ?? resumeDeferredTurn(id) { return next }
        guard access?.savedConversation(id)?.rounds?.hasOwedFirstTurns == true else { return nil }
        return conversationRound(room: id)
    }
    /// Whether a settled turn's follow-up is waiting for this room.
    func hasDeferredTurn(_ id: UUID) -> Bool { deferredTurns[id] != nil }

    /// Taken once. Everything is checked again now: the room's owner is the same one, the
    /// turn is still the room's latest (nothing newer was sent), and `afterTurn` re-reads
    /// the current roster, connected seats, storage, the lock and whether Pass is still on.
    /// Pass budget isn't counted twice: `relayCounted` already holds this request.
    private func resumeDeferredTurn(_ id: UUID) -> RoomFollowUp? {
        guard let waiting = deferredTurns.removeValue(forKey: id) else { return nil }
        guard let owner = router.owners.owner(id), owner === waiting.owner,
              let room = access?.savedConversation(id),
              room.messages.last(where: RoomWriteRouter.isDispatchInput)?.requestId == waiting.request else { return nil }
        return afterTurn(room: id, request: waiting.request, completed: waiting.completed)
    }

    // MARK: Background jobs

    /// A job's line is in the room. Give its teammate the turn now if the room is quiet; if not, the
    /// saved card still owes it, and the room's next quiet moment (or the next launch) gives it.
    @discardableResult func jobReported(room id: UUID) -> RoomFollowUp? {
        settleOwedTurns(room: id)
        return giveResult(room: id)
    }
    /// Owed turns that will never be given: the teammate or its access is gone, the task was already
    /// continued, or its automatic turns are used up. Each says why on its own card, never in a
    /// second room line; only the limit posts its Continue question.
    private func settleOwedTurns(room id: UUID) {
        guard let access, let current = access.savedConversation(id) else { return }
        for card in BackgroundJobRule.owedTurns(in: current) {
            guard let room = access.savedConversation(id) else { return }
            let link = room.backgroundLink(for: card)
            var chain = room.backgroundChain(for: link)
            if let problem = jobTurnProblem(card, id) { settle(card, in: id, .none, problem) }
            else if chain.segment != link.segment { settle(card, in: id, .none, "The user already continued this task.") }
            else if chain.pause != nil { settle(card, in: id, .held, "This background task is paused until the user continues it.") }
            else if chain.atLimit {
                chain.pause = .init(job: card.id, receipt: resultLine(card, in: room))
                access.updateConversation(id) { room in
                    room.saveBackgroundChain(chain, root: link.root)
                    var notice = Message(author: "Silkwire", text: BackgroundJobText.pauseLine(card.title), state: "completed",
                                         requestId: "paused-" + Self.key(card.id), detail: BackgroundJobText.limitDetail)
                    notice.unread = true
                    room.messages.append(notice)
                }
                settle(card, in: id, .held, nil)
            }
        }
    }
    /// The card and the reason are saved together.
    func settle(_ card: BackgroundJobCard, in id: UUID, _ turn: BackgroundJobCard.ResultTurn, _ note: String?) {
        access?.updateConversation(id) { room in
            guard let index = room.backgroundJobs?.firstIndex(where: { $0.id == card.id }) else { return }
            room.backgroundJobs![index].turn = turn; room.backgroundJobs![index].turnNote = note
        }
        didUpdateJobs()
    }
    private func resultLine(_ card: BackgroundJobCard, in room: Conversation) -> String {
        let keys = [card.resultID.map(Self.key), "ended-" + Self.key(card.id)].compactMap { $0 }
        return room.messages.last { $0.author == BackgroundJobText.resultAuthor && $0.requestId.map(keys.contains) == true }?.text ?? BackgroundJobText.ended(card)
    }
    /// The one turn for the oldest result still owed. The job ID is the turn's request ID, and the
    /// card says "given" in the same save, so nothing can give it twice.
    private func giveResult(room id: UUID) -> RoomFollowUp? {
        guard let (owner, _) = quiet(id), !owner.stopping, let access else { return nil }
        settleOwedTurns(room: id)
        guard let room = access.savedConversation(id) else { return nil }
        // A teammate who is disconnected or being stopped right now keeps its turn for later.
        guard let card = BackgroundJobRule.owedTurns(in: room).first(where: { owner.seats[$0.agent]?.state == "connected" && !owner.stoppingAgents.contains($0.agent) }) else { return nil }
        let link = room.backgroundLink(for: card)
        var chain = room.backgroundChain(for: link)
        guard let request = router.beginMessage(room: id, request: Self.key(card.id),
                text: BackgroundJobText.followUp(receipt: resultLine(card, in: room), request: chain.original, outcome: card.outcome ?? .unknown),
                fromDraft: false, participants: participants(room), only: [card.agent], automatic: .job) else { return nil }
        // The reservation and its count are saved together before dispatch.
        chain.automaticJobs.append(card.id)
        access.updateConversation(id) { $0.saveBackgroundChain(chain, root: link.root) }
        settle(card, in: id, .given, nil)
        owner.status = "Returning the background result to \(names[card.agent] ?? card.agent)…"
        return .job(room: id, request: request, agents: [card.agent])
    }

    // MARK: Durable tasks

    /// The running tasks here that may continue on their own: never one whose teammate is waiting
    /// for a job, has a result to read first, or was left to the user (BackgroundJobRule).
    func tasksToContinue(room id: UUID) -> [AgentTask] {
        guard let tasks, let room = access?.savedConversation(id) else { return [] }
        return tasks.continuableTasks(Self.key(id)).filter { BackgroundJobRule.step(for: $0.agent, in: room) == .clear }
    }
    /// Keeps each teammate with a running task *in this room* going.
    private func continueTasks(room id: UUID, resuming: Bool = false) -> RoomFollowUp? {
        guard let tasks, let (owner, room) = quiet(id) else { return nil }
        let inRoom = RoomRecipients.roomParticipants(room, participants: participants(room))
        let running = tasksToContinue(room: id).filter { inRoom.contains($0.agent) && owner.seats[$0.agent]?.state == "connected" }
        guard !running.isEmpty else { return nil }
        // Counted only once the room may take the turn (`quiet` checked the lock).
        let ready = running.filter { tasks.noteContinuation($0.id) }
        guard !ready.isEmpty else { return nil }
        let lines = ready.map { "- \(names[$0.agent] ?? $0.agent): “\($0.title)” · \($0.steps) steps so far · last: \($0.progress)" }
        let resumed = resuming || ready.contains(where: \.resumeAfterRestart)
        let opening = resumed
            ? "Silkwire restarted or reconnected while this task was running. Resume where it stopped; check the current state (for example a fresh screenshot) before acting."
            : "Automatic task continuation from Silkwire (not a new message from \(UserIdentity.prompt)). Keep working on your active task."
        let text = opening + "\n" + lines.joined(separator: "\n") + "\nWhen it is finished, send <<COMPUTER {\"action\":\"task\",\"state\":\"done\",\"note\":\"summary\"}>>. If you need \(UserIdentity.prompt), use state blocked with your one specific \"question\". A short plain-English progress note is fine; Silkwire continues you afterwards."
        let agents = ready.map(\.agent)
        guard let request = router.beginMessage(room: id, text: text, fromDraft: false, participants: participants(room), only: agents, automatic: .task) else { return nil }
        owner.status = resumed ? "Resuming running agent tasks…" : "Continuing running agent tasks…"
        return .tasks(room: id, request: request, agents: agents, resuming: resumed)
    }

    // MARK: Teammate handoffs

    /// The durable policy is copied, evaluated and saved only in its own room.
    /// Jobs and tasks reach this only after the existing priority lanes are quiet.
    private func conversationRound(room id: UUID) -> RoomFollowUp? {
        guard let (owner, room) = quiet(id), var rounds = room.rounds, rounds.talking || rounds.hasOwedFirstTurns else { return nil }
        let roster = RoomRecipients.roomParticipants(room, participants: participants(room))
        let connected = roster.filter { owner.seats[$0]?.state == "connected" && !owner.stoppingAgents.contains($0) }
        guard let agent = rounds.candidate(roster: roster, connected: connected) else {
            // focused-update-1: invitations that will now never be served are shown on the
            // reply that made them, with the reason, so no @ fails without a word.
            let limit = rounds.rest == .limit
            let undelivered = rounds.takeUndelivered()
            access?.updateConversation(id) { $0.rounds = rounds }
            markUndelivered(undelivered, in: id) { invitation in
                limit ? "turn limit reached" : !connected.contains(invitation.to) ? (roster.contains(invitation.to) ? "disconnected in this room" : "isn't in this room") : "an earlier reply didn't finish"
            }
            owner.status = rounds.rest == .quiet ? "" : (rounds.restText ?? "")
            return nil
        }
        guard let original = room.messages.first(where: { $0.author == ReplyScroll.userAuthor && $0.requestId == rounds.messageID }) else { return nil }
        let text: String
        if rounds.owesFirstTurn(to: agent) {
            text = original.text
        } else {
            guard let invitation = rounds.nextInvitation(to: agent) else { return nil }
            let from = names[invitation.from] ?? invitation.from
            let prompt = "\(from) handed you the floor. Read the latest discussion and respond to the point or question. If you have nothing useful to add, reply exactly PASS."
            text = invitation.question.map { prompt + "\n" + from + " asked you: " + $0 } ?? prompt
        }
        let request = UUID().uuidString.lowercased()
        guard rounds.reserve(agent, request: request),
              router.beginMessage(room: id, request: request, text: text, attachments: original.attachments ?? [],
                                  fromDraft: false, participants: participants(room), only: [agent], automatic: .chimeIn) != nil else { return nil }
        access?.updateConversation(id) { $0.rounds = rounds }
        owner.status = "The team is discussing…"
        return .chimeIn(room: id, request: request, agents: [agent])
    }

    func endRounds(room id: UUID) {
        deferredTurns[id] = nil
        let pending = access?.savedConversation(id)?.rounds?.talking == true ? (access?.savedConversation(id)?.rounds?.invitations ?? []) : []
        access?.updateConversation(id) { $0.rounds?.end() }
        markUndelivered(pending, in: id) { _ in "a newer message came first" }
    }
    /// Notes each invitation that won't be delivered on the reply whose @ made it.
    private func markUndelivered(_ invitations: [ConversationRounds.Invitation], in id: UUID, reason: (ConversationRounds.Invitation) -> String) {
        let marks = invitations.compactMap { invitation -> (UUID, MissedHandoff)? in
            guard let source = invitation.source else { return nil }
            return (source, MissedHandoff(seat: invitation.to, name: names[invitation.to] ?? invitation.to, reason: reason(invitation), sendable: true))
        }
        guard !marks.isEmpty else { return }
        access?.updateConversation(id) { room in
            for (source, mark) in marks {
                guard let i = room.messages.firstIndex(where: { $0.id == source }) else { continue }
                room.messages[i].missedHandoffs = ConversationStore.merged(room.messages[i].missedHandoffs, [mark])
            }
        }
    }
    /// Jason's one-click send to a member an @ didn't reach: the same handoff prompt as an
    /// automatic one, to that member only, in this room only. Its reply's own @s are followed.
    func sendMissedHandoff(room id: UUID, message: UUID, seat agent: String) -> RoomFollowUp? {
        guard let (owner, room) = quiet(id), let source = room.messages.first(where: { $0.id == message }),
              let index = source.missedHandoffs?.firstIndex(where: { $0.seat == agent && $0.sendable && $0.sent != true }) else { return nil }
        let roster = RoomRecipients.roomParticipants(room, participants: participants(room))
        guard roster.contains(agent), owner.seats[agent]?.state == "connected", !owner.stoppingAgents.contains(agent) else { return nil }
        let from = source.author
        let text = "\(from) handed you the floor (\(UserIdentity.prompt) sent it on, since it didn't reach you earlier). Read the latest discussion and respond to the point or question. If you have nothing useful to add, reply exactly PASS."
        let request = UUID().uuidString.lowercased()
        guard router.beginMessage(room: id, request: request, text: text, attachments: [], fromDraft: false,
                                  participants: participants(room), only: [agent], automatic: .chimeIn) != nil else { return nil }
        access?.updateConversation(id) { room in
            room.rounds?.reserveManual(agent, request: request)
            if let m = room.messages.firstIndex(where: { $0.id == message }) { room.messages[m].missedHandoffs?[index].sent = true }
        }
        owner.status = "Sending to \(names[agent] ?? agent)…"
        return .chimeIn(room: id, request: request, agents: [agent])
    }
    // MARK: Pass

    /// Jason pressed Pass in this room. While the room is busy it is only noted.
    @discardableResult func startPass(room id: UUID) -> RoomFollowUp? {
        guard let owner = router.owners.owner(id), let room = access?.savedConversation(id) else { return nil }
        owner.relayActive = true; owner.relayUsed = 0; owner.relayCounted = []; passDispatched[id] = false
        if owner.busy { owner.status = "Pass noted. The team keeps going after this round, up to \(ConversationStore.relayLimit) replies."; return nil }
        return continuePass(room: id, with: RoomRecipients.targets(room, participants: participants(room), seats: owner.seats))
    }
    private func continuePass(room id: UUID, with candidates: [String]) -> RoomFollowUp? {
        guard let owner = router.owners.owner(id), let room = access?.savedConversation(id) else { return nil }
        let remaining = ConversationStore.relayLimit - owner.relayUsed
        let inRoom = RoomRecipients.roomParticipants(room, participants: participants(room))
        let automatic = passDispatched[id] ?? false
        // Silkwire's own rounds leave a teammate alone while its job runs; the user's Pass reaches everyone.
        func waits(_ agent: String) -> Bool { if automatic, case .waiting = BackgroundJobRule.step(for: agent, in: room) { return true }; return false }
        let next = Array(candidates.filter { inRoom.contains($0) && owner.seats[$0]?.state == "connected" && !waits($0) }.prefix(max(0, remaining)))
        guard remaining > 0, !next.isEmpty else { return endPass(room: id, nil) }
        let introduction = automatic
            ? "Automatic continuation of \(UserIdentity.possessive()) existing Pass (not a new click). Keep going on the current work without waiting for a reply."
            : "Pass. \(UserIdentity.promptCapitalized) is passing: keep going on the current work without waiting for a reply."
        let text = introduction + " Up to \(remaining) more teammate repl\(remaining == 1 ? "y remains" : "ies remain") in this pass. If you have nothing new to add, reply with exactly PASS. Stay within the current task; stop and ask \(UserIdentity.prompt) only for a real decision or blocker."
        guard let request = router.beginMessage(room: id, text: text, fromDraft: false, participants: participants(room), only: next, automatic: automatic ? .pass : nil) else { return nil }
        // Jason's own Pass click is dispatched like his message, which starts conversation
        // rounds; the Pass relay owns this exchange instead.
        if !automatic { access?.updateConversation(id) { $0.rounds?.yieldToPass() } }
        passDispatched[id] = true
        return .pass(room: id, request: request, agents: next)
    }
    private func endPass(room id: UUID, _ note: String?) -> RoomFollowUp? {
        guard let owner = router.owners.owner(id), owner.relayActive else { return nil }
        owner.relayActive = false
        let text = note ?? "Pass finished: \(owner.relayUsed) repl\(owner.relayUsed == 1 ? "y" : "ies") from the team."
        owner.status = text
        return .passEnded(room: id, note: text)
    }

    // MARK: Helpers

    /// The room may take an automatic turn now: saving works, the room exists and isn't
    /// archived, it is idle and connected, and the lock lets it start work.
    private func quiet(_ id: UUID) -> (RoomOwner, Conversation)? {
        guard !storagePaused, let owner = router.owners.owner(id), !owner.busy, !owner.connecting,
              router.owners.mayStartWork(in: id), let room = access?.savedConversation(id), !room.archived else { return nil }
        return (owner, room)
    }
    static func key(_ id: UUID) -> String { id.uuidString.lowercased() }
    static func agent(named author: String) -> String? { TeammateAuthors.agent(for: author) }
}
