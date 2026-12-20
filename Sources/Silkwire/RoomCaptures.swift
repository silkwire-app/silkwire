import Foundation

// Codex's point on stage 3: what a finished reply leaves behind belongs to the room it
// started in, even if a different room is on screen when it lands.
//
// Today `captureAsk` and `captureMemory` read the on-screen `conversation`, and memory
// goes to the on-screen room's Project. Routed wrongly, a question would be lost (or
// lifted out of the wrong reply) and REMEMBER notes would be saved into another Project.
// Here both captures are addressed by room ID through `updateConversation`, and memory
// goes to the Project of the room that holds the reply.
//
// Not wired in. `ConversationStore` needs `savedProject` / `updateProject` to conform to
// `RoomProjectAccess`; the SQLite lane owns that file.

@MainActor protocol RoomProjectAccess: AnyObject {
    func savedProject(_ id: UUID) -> Project?
    @discardableResult func updateProject(_ id: UUID, _ change: (inout Project) -> Void) -> Bool
}

/// REMEMBER notes saved from one reply, with the room and Project they came from.
/// The store's Alexandria briefing refresh takes its room and Project from here,
/// never from the on-screen room (`refreshProjectMemory` uses `conversation` today).
struct RoomMemoryCapture: Equatable {
    let room: UUID
    let project: UUID
    let request: String
    let agent: String
    let messageID: UUID
    /// Notes that were new to the Project. Already-saved ones are not repeated.
    let notes: [MemoryNote]
}

@MainActor final class RoomCaptures {
    private weak var rooms: RoomConversationAccess?
    private weak var projects: RoomProjectAccess?

    init(rooms: RoomConversationAccess, projects: RoomProjectAccess) {
        self.rooms = rooms; self.projects = projects
    }

    /// Both captures for a reply the router reported as finished. Only a completed reply
    /// is captured, the same rule as the store's `case "finished"`.
    @discardableResult func replyFinished(_ routing: RoomRouting, room: UUID) -> RoomMemoryCapture? {
        guard case .finished(let request, let agent, let status) = routing, status == "completed" else { return nil }
        captureAsk(room: room, request: request, agent: agent)
        return captureMemory(room: room, request: request, agent: agent)
    }

    /// Moves a teammate's question out of their reply and into the stripe under it,
    /// in the room the reply belongs to.
    @discardableResult func captureAsk(room id: UUID, request: String, agent: String) -> Bool {
        guard !RemoteTeammatePolicy.isRemote(agent), let name = names[agent] else { return false }
        var changed = false
        rooms?.updateConversation(id) { room in
            guard let m = room.messages.lastIndex(where: { $0.requestId == request && $0.author == name }) else { return }
            let extracted = JasonAsks.extract(from: room.messages[m].text)
            guard extracted.text != room.messages[m].text || extracted.ask != nil else { return }
            room.messages[m].text = extracted.text
            if var ask = extracted.ask {
                // The asker's permanent ID, so Jason's answer reaches them whatever the names later
                // (teammate-names-1, round 3). Only when the name is theirs alone: with two
                // teammates sharing it, Silkwire can't be sure whose reply this text is.
                if AskAskers.candidates(name) == [agent] { ask.askerID = agent }
                room.messages[m].ask = ask
                if room.rounds != nil { room.rounds?.hold(room.messages[m].id) }
            }
            changed = true
        }
        return changed
    }

    /// Saves REMEMBER notes from a finished reply into the Project of the room that holds
    /// it, and shows the notice on that reply. A room with no Project saves nothing and
    /// leaves the reply as it is.
    @discardableResult func captureMemory(room id: UUID, request: String, agent: String) -> RoomMemoryCapture? {
        guard !RemoteTeammatePolicy.isRemote(agent), let name = names[agent], let rooms, let projects,
              let room = rooms.savedConversation(id), let projectID = room.projectID,
              let project = projects.savedProject(projectID),
              let m = room.messages.lastIndex(where: { $0.requestId == request && $0.author == name }) else { return nil }
        let message = room.messages[m]
        let extracted = TeamMemory.extract(from: message.text)
        guard !extracted.notes.isEmpty else { return nil }
        let existing = project.memory ?? []
        // A one-on-one keeps its notes to itself: they travel only with this conversation's requests.
        let scope: UUID? = room.focusedAgent == nil ? nil : id
        // After a Forget, a reply written with context from before it may be bringing the
        // forgotten note back. Its notes are held on the reply for the user, not saved (MemoryProvenance).
        if MemoryProvenance.heldBy(room, forgets: project.memoryForgets) != nil {
            let held = extracted.notes.map { HeldMemoryWrite(kind: .note, noteKind: $0.kind, text: $0.text) }
            rooms.updateConversation(id) { room in
                guard let i = room.messages.firstIndex(where: { $0.id == message.id }) else { return }
                room.messages[i].text = extracted.text
                room.messages[i].heldMemory = (room.messages[i].heldMemory ?? []) + held
                let notice = MemoryProvenance.heldNotice(notes: held.count, lines: 0)
                room.messages[i].detail = room.messages[i].detail.map { $0.isEmpty ? notice : $0 + " · " + notice } ?? notice
            }
            return RoomMemoryCapture(room: id, project: projectID, request: request, agent: agent, messageID: message.id, notes: [])
        }
        // Corrections win: the words Jason corrected are not saved again as a current note.
        let corrected = extracted.notes.filter { SharedMemoryCorrection.isCorrectedText($0.text, scope: scope, in: existing) }
        let fresh = extracted.notes.filter { note in
            !SharedMemoryCorrection.isCorrectedText(note.text, scope: scope, in: existing)
                && !existing.contains { !$0.isOutdated && $0.visible(in: id) && $0.kind == note.kind && $0.text.caseInsensitiveCompare(note.text) == .orderedSame }
        }
        let notes = fresh.map { item in
            var note = MemoryNote(kind: item.kind, text: item.text, author: name, privateRoom: scope)
            // memory-part2: the earlier note its saver says it replaces; only the user's yes retires it.
            note.replacesNamed = extracted.named[item.text]
            return note
        }
        // The Project first: if it can't be written, the reply keeps its markers visible.
        guard projects.updateProject(projectID, { $0.memory = TeamMemory.merge($0.memory ?? [], adding: notes) }) else { return nil }
        var notice = fresh.isEmpty ? (corrected.isEmpty ? "Team notes already saved · see Settings › Memory" : "")
            : TeamMemory.notice(fresh) + (scope == nil ? "" : " · private to this one-on-one")
        if !corrected.isEmpty {
            notice += (notice.isEmpty ? "" : " · ") + "\(corrected.count) note\(corrected.count == 1 ? "" : "s") not saved: you corrected \(corrected.count == 1 ? "it" : "them") earlier · see Settings › Memory"
        }
        notice += extracted.omittedNotes > 0 ? " · \(extracted.omittedNotes) extra notes omitted (limit \(TeamMemory.perReplyLimit) per reply)" : ""
        rooms.updateConversation(id) { room in
            guard let i = room.messages.firstIndex(where: { $0.id == message.id }) else { return }
            room.messages[i].text = extracted.text
            if let earlier = room.messages[i].detail, !earlier.isEmpty, earlier.contains("Alexandria") || earlier.hasPrefix("Future") {
                room.messages[i].detail = earlier + " · " + notice
            } else {
                room.messages[i].detail = notice
            }
        }
        return RoomMemoryCapture(room: id, project: projectID, request: request, agent: agent, messageID: message.id, notes: notes)
    }
}
