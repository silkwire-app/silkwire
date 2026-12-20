import Foundation

// Stage 2 of docs/one-live-room-map.md: every write a room's events cause is
// addressed to that room by ID, through `updateConversation`, never through the
// on-screen `conversation`. That covers reply text, the provider session ID, the
// unsent draft, recipients, Stop, and transport failure.
//
// Fences, in order, for every event:
//   1. The room must have an owner, and the event must carry that room's own
//      generation. A stale event is dropped for that room only.
//   2. Reply content (delta, replace, started, activity, waiting) must name a request
//      this room still has, for a teammate it was sent to, whose run is still live.
//      A stopped, finished, settled or failed request never writes again, so late
//      output from an old reply can't land on a newer one.
//
// Not wired into ConversationStore yet; the store keeps the one-live-room lock and
// its own handlers. `ConversationStore` already has `savedConversation` and
// `updateConversation` with these exact signatures.

@MainActor protocol RoomConversationAccess: AnyObject {
    func savedConversation(_ id: UUID) -> Conversation?
    @discardableResult func updateConversation(_ id: UUID, _ change: (inout Conversation) -> Void) -> Bool
}

enum RoomDrop: String, Equatable {
    case unknownRoom, staleGeneration, malformed, unknownAgent, unknownRequest
    /// The request is over in this room (settled, rejected, failed or reset).
    case retired
    /// Jason stopped this reply. It is already final.
    case stopped
    /// This teammate's reply to the request already finished.
    case runEnded
}

enum RoomRouting: Equatable {
    case applied
    case dropped(RoomDrop)
    /// A reply ended normally; the caller may capture its question and memory.
    case finished(request: String, agent: String, status: String)
    /// A message is done with the team; the caller decides follow-ups for this room.
    case settled(request: String, completed: Bool)
    /// This room's transport failed. Only this room was marked.
    case failed(String)
    /// Fenced to this room, but the caller still owns this event type.
    case unhandled(String)
}

@MainActor final class RoomWriteRouter {
    let owners: RoomOwners
    let runs: RoomRunLedger
    private weak var access: RoomConversationAccess?
    /// Sends a command to one room's own transport.
    var command: (UUID, [String: Any]) -> Void = { _, _ in }
    /// Runs ended. The wheel is released only for agents with no run left anywhere.
    var runsEnded: (RoomRunEnd) -> Void = { _ in }

    init(owners: RoomOwners, runs: RoomRunLedger, access: RoomConversationAccess) {
        self.owners = owners; self.runs = runs; self.access = access
    }
    func run(_ room: UUID, _ agent: String, _ request: String) -> RoomRunKey { RoomRunKey(room: room, agent: agent, request: request) }

    // MARK: Send

    /// Reserves a message in its own room. Recipients, draft and attachments are read
    /// from that room. Refused unless the one-live-room lock lets this room work.
    /// `automatic` marks Silkwire's own rounds (Pass, chime-in, task continuation,
    /// job follow-up), which are written as Silkwire's input, not Jason's.
    @discardableResult func beginMessage(room id: UUID, request: String = UUID().uuidString.lowercased(), text: String, attachments: [Attachment] = [], fromDraft: Bool, participants: [String], only: [String]? = nil, askID: UUID? = nil, automatic: RoomAutomatic? = nil) -> String? {
        guard owners.mayStartWork(in: id), let owner = owners.owner(id), !owner.stopping, !owner.connecting,
              let access, let room = access.savedConversation(id), !room.archived else { return nil }
        let targets = only ?? RoomRecipients.targets(room, participants: participants, seats: owner.seats)
        // Explicit targets are checked against the room's current roster too (including a
        // focused room's one teammate). A past speaker or a cached connected seat isn't
        // membership, so `only:` can never reach someone who left the room.
        let inRoom = RoomRecipients.roomParticipants(room, participants: participants)
        guard !targets.isEmpty, targets.allSatisfy(inRoom.contains), targets.allSatisfy({ !owner.stoppingAgents.contains($0) && owner.seats[$0]?.state == "connected" }) else { return nil }
        var value = RoomOutgoing(askID: askID, draft: fromDraft ? room.draft : nil, attachments: fromDraft ? room.draftAttachments : [], targets: targets)
        value.generation = owner.generation
        // A new turn in an idle room: Builder's chime from the last turn no longer counts.
        let starting = !owner.busy
        guard owner.addOutgoing(request, value) else { return nil }
        if starting { owner.builderChimed = false }
        access.updateConversation(id) { room in
            room.updatedAt = Date()
            var input = Message(author: automatic == nil ? ReplyScroll.userAuthor : "Silkwire", text: text, state: "sending", requestId: request, attachments: attachments)
            input.detail = automatic?.detail
            room.messages.append(input)
            for agent in targets {
                var reply = Message(author: names[agent] ?? agent, text: "", state: "queued", requestId: request)
                reply.unread = true
                room.messages.append(reply)
            }
            if fromDraft { room.draft = ""; room.draftAttachments = [] }
        }
        if fromDraft { owner.draftAskID = nil }
        for agent in targets { runs.begin(run(id, agent, request)) }
        return request
    }
    /// The send's save landed (or failed). Dispatches only to this room's own transport,
    /// only from the session it was reserved in, and never after a Stop.
    @discardableResult func dispatchSaved(room id: UUID, request: String, stored: Bool, supersededRound: Bool = false, payload: [String: Any] = [:]) -> Bool {
        // One-shot: only the first save completion acts. A repeated success, or a failure
        // reported after a success, finds the message no longer saving and does nothing.
        guard let owner = owners.owner(id), let value = owner.outgoing[request], value.saving else { return false }
        owner.editOutgoing(request) { $0.saving = false }
        // Only a saved, unaccepted automatic invitation replaced by a newer message is
        // a quiet skip. Storage/session/Stop failures keep the alert path below.
        if supersededRound, stored, value.generation == owner.generation, !owner.stopping,
           !value.accepted, !value.stopped, value.stoppedAgents.isEmpty, value.askID == nil,
           let room = access?.savedConversation(id),
           room.messages.contains(where: { $0.requestId == request && $0.author == "Silkwire" && $0.detail == ConversationStore.chimeInDetail }) {
            access?.updateConversation(id) { room in
                for index in room.messages.indices where room.messages[index].requestId == request {
                    room.messages[index].state = "skipped"
                    room.messages[index].detail = "Skipped – you sent a new message"
                }
            }
            runsEnded(runs.requestEnded(room: id, request: request))
            owner.removeOutgoing(request)
            return false
        }
        let remaining = value.targets.filter { !value.isStopped(for: $0) }
        guard stored, value.generation == owner.generation, !owner.stopping, !remaining.isEmpty else {
            let detail = stored ? "Not sent · stopped before dispatch." : "Not sent · this message could not be saved. Your draft is kept."
            access?.updateConversation(id) { room in
                for index in room.messages.indices where room.messages[index].requestId == request {
                    let input = Self.isDispatchInput(room.messages[index])
                    guard input || ["queued", "streaming"].contains(room.messages[index].state) else { continue }
                    room.messages[index].state = input ? "failed" : "cancelled"
                    room.messages[index].detail = detail
                }
            }
            restoreUnsentDraft(room: id, request: request)
            runsEnded(runs.requestEnded(room: id, request: request))
            owner.removeOutgoing(request)
            owner.status = stored ? "Stopped before sending. Your draft is kept." : "Could not save this message. Your draft is kept."
            return false
        }
        var send = payload
        send["action"] = "send"; send["requestId"] = request; send["targets"] = remaining
        command(id, send)
        return true
    }

    // MARK: Events

    @discardableResult func receive(_ e: [String: Any], room id: UUID, generation token: UUID) -> RoomRouting {
        guard let owner = owners.owner(id) else { return .dropped(.unknownRoom) }
        guard owner.generation == token else { return .dropped(.staleGeneration) }
        guard let type = e["type"] as? String else { return .dropped(.malformed) }
        let agent = e["agent"] as? String ?? "", request = e["requestId"] as? String ?? ""
        if type == "delta" {
            guard agents.contains(agent) else { return .dropped(.unknownAgent) }
            if let drop = liveDrop(owner, request: request, agent: agent) { return .dropped(drop) }
            let text = e["text"] as? String ?? ""
            if !text.isEmpty, owner.outgoing[request]?.firstTextMarked == false {
                owner.editOutgoing(request) { $0.firstTextMarked = true }
            }
            owner.queueDelta(request: request, agent: agent, text: text)
            return .applied
        }
        // Drain partial text before anything else; never lose the tail.
        flushDeltas(room: id)
        switch type {
        case "identity":
            guard agents.contains(agent) else { return .dropped(.unknownAgent) }
            guard let identity = Self.identity(e["identity"]) else { return .dropped(.malformed) }
            writeIdentity(identity, agent: agent, room: id)
            return .applied
        case "connection":
            guard agents.contains(agent) else { return .dropped(.unknownAgent) }
            let state = e["state"] as? String ?? "disconnected"
            owner.seats[agent, default: Seat()].state = state
            owner.seats[agent]?.active = false
            owner.seats[agent]?.message = e["message"] as? String ?? (state == "connected" ? "Connected" : "Connecting…")
            if let identity = Self.identity(e["identity"]) { writeIdentity(identity, agent: agent, room: id) }
            return .applied
        case "recovery":
            guard agents.contains(agent) else { return .dropped(.unknownAgent) }
            // Recovery settles an outcome that was never confirmed. It never reopens a
            // reply Jason stopped, and never touches one that is still streaming live.
            if owner.outgoing[request] != nil { return .dropped(liveDrop(owner, request: request, agent: agent) ?? .unknownRequest) }
            var changed = false
            updateReply(room: id, request: request, agent: agent) { message in
                guard message.state == "unconfirmed" else { return }
                message.recover(e)
                changed = true
            }
            if changed { access?.updateConversation(id) { $0.unread = ReadMarks.unreadCount($0.messages) > 0 } }
            return changed ? .applied : .dropped(.unknownRequest)
        case "started":
            if let drop = liveDrop(owner, request: request, agent: agent) { return .dropped(drop) }
            owner.status = "\(names[agent] ?? agent) is starting…"
            owner.seats[agent]?.active = true; owner.seats[agent]?.activity = "Starting reply"
            owner.seats[agent]?.startedAt = Date(); owner.seats[agent]?.lastEventAt = Date()
            updateReply(room: id, request: request, agent: agent) { message in
                guard ["queued", "streaming"].contains(message.state) else { return }
                message.state = "streaming"; message.detail = nil
            }
            return .applied
        case "activity":
            if let drop = liveDrop(owner, request: request, agent: agent) { return .dropped(drop) }
            owner.status = e["message"] as? String ?? "Reply in progress…"
            owner.seats[agent]?.activity = owner.status; owner.seats[agent]?.lastEventAt = Date()
            return .applied
        case "waiting":
            if let drop = liveDrop(owner, request: request, agent: agent) { return .dropped(drop) }
            let name = names[agent] ?? agent
            updateReply(room: id, request: request, agent: agent) { if $0.state == "queued" { $0.detail = "Waiting · \(name) gets this as soon as the current reply ends." } }
            return .applied
        case "replace":
            if let drop = liveDrop(owner, request: request, agent: agent) { return .dropped(drop) }
            owner.seats[agent]?.activity = "Replying"; owner.seats[agent]?.lastEventAt = Date()
            let text = e["text"] as? String ?? ""
            updateReply(room: id, request: request, agent: agent, resumed: e["resumed"] as? Bool == true) { message in
                guard message.state == "streaming" else { return }
                ReadMarks.textChanged(&message, newText: text); message.text = text
            }
            return .applied
        case "accepted":
            guard let pending = owner.outgoing[request] else { return .dropped(owner.isRetired(request) ? .retired : .unknownRequest) }
            // Acceptance is a fact about delivery, true even for a message stopped since.
            // Send already took the submitted draft out of the composer. Whatever is in the
            // composer now is a newer revision, even if it is identical, so it is left alone.
            owner.editOutgoing(request) { $0.accepted = true; $0.draft = nil; $0.attachments = [] }
            access?.updateConversation(id) { room in
                guard let i = room.messages.firstIndex(where: { $0.requestId == request && Self.isDispatchInput($0) }) else { return }
                room.messages[i].state = "sent"
                if room.messages[i].author == ReplyScroll.userAuthor {
                    let reached = Set(pending.targets.filter { !pending.excluded.contains($0) }.compactMap { names[$0] })
                    JasonAsks.settle(&room.messages, withSent: room.messages[i].text, target: pending.askID, recipients: reached)
                }
            }
            return .applied
        case "finished":
            guard agents.contains(agent) else { return .dropped(.unknownAgent) }
            guard let pending = owner.outgoing[request] else { return .dropped(owner.isRetired(request) ? .retired : .unknownRequest) }
            guard pending.targets.contains(agent), !pending.finishedAgents.contains(agent) else { return .dropped(.runEnded) }
            owner.editOutgoing(request) { $0.finishedAgents.insert(agent) }
            runsEnded(runs.runEnded(run(id, agent, request)))
            owner.seats[agent]?.active = false
            defer { owner.refreshStoppingAgents() }
            // A stopped reply was made final at Stop. The room's own end changes nothing.
            if pending.isStopped(for: agent) { return .dropped(.stopped) }
            let status = e["status"] as? String ?? "failed"
            owner.seats[agent]?.activity = status == "completed" ? "Reply complete" : "Reply ended"
            if e["silent"] as? Bool == true, status == "completed" {
                access?.updateConversation(id) { room in
                    guard let i = room.messages.lastIndex(where: { $0.requestId == request && $0.author == names[agent] }) else { return }
                    room.messages[i].text = ConversationStore.passedText; room.messages[i].detail = "Passed"; room.messages[i].state = "completed"; room.messages[i].unread = nil
                    room.messages[i].finishedAt = Date()
                }
                owner.silentRequests.insert(request)
                if let store = access as? ConversationStore {
                    store.noteLastReplyModel(agent, model: ConversationStore.resolvedReplyModel(agent: agent, event: e, details: store.connectionDetails))
                }
                return .finished(request: request, agent: agent, status: status)
            }
            let replyModel = (access as? ConversationStore).map {
                ConversationStore.resolvedReplyModel(agent: agent, event: e, details: $0.connectionDetails)
            } ?? ((e["replyModel"] as? String).flatMap { TeammateRunReport.replyModel($0) }
                ?? TeammateRunReport.replyModel(fromDetail: e["message"] as? String))
            let problem = e["sendProblem"] == nil ? nil : TeammateSendProblem.fromEvent(e, input: access?.savedConversation(id)?.messages.first { $0.requestId == request && Self.isDispatchInput($0) })
            updateReply(room: id, request: request, agent: agent) { message in
                guard ["queued", "streaming"].contains(message.state) else { return }
                message.state = status; message.detail = e["message"] as? String
                message.providerFailure = ProviderTurnFailure.fromEvent(e)
                message.sendProblem = problem
                message.finishDetails(e)
                if message.providerFailure?.removePartial == true { message.text = ""; message.replyDetails = ReplyDetails() }
                if let replyModel { message.replyModel = replyModel }
                if status == "completed", ConversationStore.isPass(message.text) {
                    message.text = ConversationStore.passedText; message.detail = "Passed"; message.unread = nil; message.finishedAt = Date()
                }
            }
            if status == "completed", let store = access as? ConversationStore {
                store.noteLastReplyModel(agent, model: replyModel)
            }
            access?.updateConversation(id) { $0.unread = ReadMarks.unreadCount($0.messages) > 0 }
            return .finished(request: request, agent: agent, status: status)
        case "settled":
            guard let pending = owner.outgoing[request] else { return .dropped(owner.isRetired(request) ? .retired : .unknownRequest) }
            let replyNames = Set(names.values)
            var completed = false
            access?.updateConversation(id) { room in
                if let i = room.messages.firstIndex(where: { $0.requestId == request && Self.isDispatchInput($0) }) { room.messages[i].state = pending.accepted ? "sent" : "unconfirmed" }
                let replies = room.messages.filter { $0.requestId == request && replyNames.contains($0.author) }
                let silent = owner.silentRequests.contains(request)
                completed = !pending.stopped && pending.stoppedAgents.isEmpty && (!replies.isEmpty || silent) && replies.allSatisfy { $0.state == "completed" }
            }
            owner.silentRequests.remove(request)
            runsEnded(runs.requestEnded(room: id, request: request))
            owner.removeOutgoing(request)
            owner.refreshStoppingAgents()
            owner.status = completed ? "All replies received." : "Turn ended. Stopped, failed and unconfirmed replies are labelled below."
            return .settled(request: request, completed: completed)
        case "rejected":
            guard let pending = owner.outgoing[request] else { return .dropped(owner.isRetired(request) ? .retired : .unknownRequest) }
            guard !pending.accepted else {
                let message = "The accepted message has an uncertain outcome. Nothing was resent."
                transportFailed(room: id, message: message); return .failed(message)
            }
            let detail = "Not sent · " + (e["message"] as? String ?? "Message was not dispatched.")
            access?.updateConversation(id) { room in
                for index in room.messages.indices where room.messages[index].requestId == request {
                    room.messages[index].state = Self.isDispatchInput(room.messages[index]) ? "failed" : "cancelled"
                    room.messages[index].detail = detail
                }
            }
            // A confirmed pre-dispatch rejection is not a broken connection.
            restoreUnsentDraft(room: id, request: request)
            runsEnded(runs.requestEnded(room: id, request: request))
            owner.removeOutgoing(request)
            owner.status = detail
            return .applied
        case "connectFailed":
            let message = e["message"] as? String ?? "Could not connect this Project."
            transportFailed(room: id, message: message); return .failed(message)
        case "disconnected":
            let message = "Disconnected. Nothing was resent."
            transportFailed(room: id, message: message); return .failed(message)
        default:
            return .unhandled(type)
        }
    }

    /// Writes buffered reply text into its own room, for requests that are still live.
    func flushDeltas(room id: UUID) {
        guard let owner = owners.owner(id) else { return }
        for chunk in owner.takeDeltas() where liveDrop(owner, request: chunk.request, agent: chunk.agent) == nil {
            updateReply(room: id, request: chunk.request, agent: chunk.agent) { if $0.state == "streaming" { $0.text += chunk.text } }
            owner.seats[chunk.agent]?.activity = "Replying"; owner.seats[chunk.agent]?.lastEventAt = Date()
        }
    }
    func flushAll() { for id in owners.owners.keys { flushDeltas(room: id) } }

    // MARK: Stop

    /// Stop for one room: every reply there ends now, its approvals expire, and Stop goes
    /// to that room's transport only. Text that arrived before Stop is kept. A desktop
    /// action already in flight keeps its mark and the wheel until it reports finished.
    @discardableResult func stop(room id: UUID) -> Bool {
        guard let owner = owners.owner(id), owner.busy, !owner.stopping else { return false }
        flushDeltas(room: id)
        owner.beginStopping(); owner.status = "Stopping the current reply and remaining queue…"
        var ended = RoomRunEnd()
        for request in owner.outgoingOrder {
            guard let value = owner.outgoing[request] else { continue }
            let agentsToStop = value.targets.filter { !value.isStopped(for: $0) && !value.finishedAgents.contains($0) }
            owner.editOutgoing(request) { $0.stopped = true }
            owner.dropDeltas(request)
            for agent in agentsToStop { finalizeStopped(room: id, request: request, agent: agent, saving: value.saving) }
            Self.merge(&ended, runs.requestEnded(room: id, request: request))
        }
        runsEnded(ended)
        command(id, ["action": "stop"])
        return true
    }
    /// One teammate's Stop in one room. Everyone else there keeps going.
    @discardableResult func stopTeammate(room id: UUID, agent: String) -> Bool {
        guard let owner = owners.owner(id), owner.busy, !owner.stopping, !owner.stoppingAgents.contains(agent), owner.isWorking(agent) else { return false }
        flushDeltas(room: id)
        owner.beginStopping(agent); owner.status = "Stopping \(names[agent] ?? agent). The rest of the team keeps going."
        var ended = RoomRunEnd()
        for request in owner.outgoingOrder {
            guard let value = owner.outgoing[request], value.targets.contains(agent), value.isLive(for: agent), !value.finishedAgents.contains(agent) else { continue }
            owner.editOutgoing(request) { $0.stoppedAgents.insert(agent); if $0.saving { $0.excluded.insert(agent) } }
            owner.dropDeltas(request, agent: agent)
            finalizeStopped(room: id, request: request, agent: agent, saving: value.saving)
            Self.merge(&ended, runs.requestEnded(room: id, request: request, agent: agent))
        }
        runsEnded(ended)
        owner.refreshStoppingAgents()
        command(id, ["action": "stop", "agent": agent])
        return true
    }
    private func finalizeStopped(room id: UUID, request: String, agent: String, saving: Bool) {
        let name = names[agent] ?? agent
        updateReply(room: id, request: request, agent: agent) { reply in
            switch reply.state {
            case "queued": reply.state = "cancelled"; reply.detail = saving ? "Not sent to \(name) · stopped before dispatch." : "Stopped before \(name) started."
            case "streaming": reply.state = "interrupted"; reply.detail = "Stopped. Nothing was resent."
            default: break
            }
        }
    }

    // MARK: Failure, drafts, identity

    /// This room's transport failed. Only this room's seats, replies, drafts and runs change.
    func transportFailed(room id: UUID, message: String) {
        guard let owner = owners.owner(id) else { return }
        flushDeltas(room: id)
        owner.connecting = false; owner.status = message
        for agent in Array(owner.seats.keys) {
            owner.seats[agent]?.state = "disconnected"; owner.seats[agent]?.message = "Connect to check"; owner.seats[agent]?.active = false
        }
        access?.updateConversation(id) { room in
            for i in room.messages.indices where ["queued", "sending", "streaming"].contains(room.messages[i].state) {
                let queued = room.messages[i].state == "queued"
                room.messages[i].state = queued ? "cancelled" : "unconfirmed"
                room.messages[i].detail = queued ? "Not dispatched." : "Outcome unconfirmed — nothing resent."
            }
        }
        for request in owner.outgoingOrder { restoreUnsentDraft(room: id, request: request) }
        runsEnded(runs.roomEnded(id))
        owner.clearOutgoing()
    }
    /// A message that never reached the team goes back to its own room's composer,
    /// in front of whatever is typed there now, attachments included.
    func restoreUnsentDraft(room id: UUID, request: String) {
        guard let owner = owners.owner(id), let pending = owner.outgoing[request], !pending.accepted, let kept = pending.draft else { return }
        if let ask = pending.askID { owner.draftAskID = ask }
        access?.updateConversation(id) { room in
            if room.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { room.draft = kept }
            else if !room.draft.contains(kept) { room.draft = kept + "\n\n" + room.draft }
            let present = Set(room.draftAttachments.map(\.id))
            room.draftAttachments = pending.attachments.filter { !present.contains($0.id) } + room.draftAttachments
        }
        owner.editOutgoing(request) { $0.draft = nil; $0.attachments = [] }
    }
    /// The provider session ID belongs to the room whose session reported it.
    private func writeIdentity(_ identity: ProviderIdentity, agent: String, room id: UUID) {
        access?.updateConversation(id) { $0.identities[agent] = identity }
        if let model = identity.model { owners.owner(id)?.seats[agent]?.model = model }
    }
    /// A working room can't be closed (the lock); closing an idle one ends its runs there only.
    @discardableResult func closeRoom(_ id: UUID) -> Bool {
        guard owners.close(id) else { return false }
        runsEnded(runs.roomEnded(id))
        return true
    }

    // MARK: Helpers

    private func liveDrop(_ owner: RoomOwner, request: String, agent: String) -> RoomDrop? {
        guard agents.contains(agent) else { return .unknownAgent }
        if owner.isRetired(request) { return .retired }
        guard let value = owner.outgoing[request], value.targets.contains(agent) else { return .unknownRequest }
        if value.isStopped(for: agent) { return .stopped }
        if value.finishedAgents.contains(agent) || !runs.isActive(run(owner.conversationID, agent, request)) { return .runEnded }
        return nil
    }
    /// `resumed`: this edit brings a reply's first new words after a tool (RoomReply.resumed).
    private func updateReply(room id: UUID, request: String, agent: String, resumed: Bool = false, _ edit: (inout Message) -> Void) {
        guard let name = names[agent] else { return }
        let agentNames = Set(names.values)
        access?.updateConversation(id) { room in
            guard let i = room.messages.firstIndex(where: { $0.requestId == request && $0.author == name }) else { return }
            let wasBlank = room.messages[i].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            edit(&room.messages[i])
            if wasBlank { TranscriptFlow.placeFirstWords(&room.messages, at: i, agentNames: agentNames) }
            else if resumed, room.messages[i].state == "streaming" { TranscriptFlow.placeFirstWords(&room.messages, at: i, agentNames: agentNames, resumed: true) }
        }
    }
    static func isDispatchInput(_ message: Message) -> Bool { message.author == ReplyScroll.userAuthor || ConversationStore.isPassContinuation(message) }
    static func identity(_ value: Any?) -> ProviderIdentity? {
        guard let value, JSONSerialization.isValidJSONObject(value), let raw = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return try? JSONDecoder().decode(ProviderIdentity.self, from: raw)
    }
    static func merge(_ total: inout RoomRunEnd, _ part: RoomRunEnd) {
        total.denied += part.denied; total.releaseWheel.formUnion(part.releaseWheel); total.releaseDrivers.formUnion(part.releaseDrivers)
    }
}
