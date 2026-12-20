import Foundation

/// "New session in this room" (Workbench card F000001, first half): one teammate starts a fresh
/// provider session in one room. The room's history and saved notes still come with every
/// message; other rooms and other teammates keep their sessions. Nothing is sent.
extension ConversationStore {
    static func newSessionNotice(_ name: String) -> String {
        "\(name) started a new session in this room. Room history and saved notes still come with each message."
    }

    /// Whether the button can act now: the room is open (or beside it), idle for this teammate,
    /// and the teammate is in it.
    func canStartNewSession(_ agent: String, in id: UUID) -> Bool {
        guard id == conversation.id || paneRooms.contains(id), let room = savedConversation(id), !room.archived, storageError == nil else { return false }
        let roster = RoomRecipients.roomParticipants(room, participants: participants(in: room, project: room.projectID.flatMap(savedProject)))
        guard roster.contains(agent), let seat = roomSeat(agent, in: id) else { return false }
        return !seat.active && seat.state != "connecting" && seat.state != "needsStop"
    }

    static func newSessionFailed(_ name: String) -> String { "Couldn't restart \(name) in this room — try again." }

    /// Disconnects the teammate in this room if needed, sets its saved session aside, notes it
    /// in the room, and reconnects with a fresh session. `done` gets nil on success, or the words
    /// to show when nothing was changed. If the old session doesn't confirm it stopped within
    /// `waitSteps` × 100 ms, the saved session is kept and no note is posted (Codex review).
    func startNewSession(_ agent: String, in id: UUID, waitSteps: Int = 50, done: @escaping @MainActor (String?) -> Void = { _ in }) {
        let name = names[agent] ?? agent
        guard canStartNewSession(agent, in: id) else { done(Self.newSessionFailed(name)); return }
        let wasConnected = roomSeat(agent, in: id)?.state == "connected"
        if wasConnected { inRoom(id) { disconnectAgent(agent) } }
        Task { @MainActor [weak self] in
            // The room confirms the disconnect (and writes back the old identity) first.
            var stopped = !wasConnected
            for _ in 0..<max(1, waitSteps) where !stopped {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self else { return }
                stopped = self.roomSeat(agent, in: id)?.state == "disconnected"
            }
            guard let self else { return }
            // Only a confirmed stop (or a teammate that was already disconnected) goes on.
            guard stopped, self.roomSeat(agent, in: id)?.state != "connected" else { done(Self.newSessionFailed(name)); return }
            self.updateConversation(id) { room in
                SessionNarrowing.resetOne(&room, agent: agent)
                room.messages.append(Message(author: "Silkwire", text: Self.newSessionNotice(names[agent] ?? agent), state: "completed"))
            }
            self.scheduleSave()
            // With a live seat this reconnects only this teammate; without one the room connects
            // from its saved identities, which no longer hold the old session.
            self.inRoom(id) { self.recoverAgent(agent, fresh: true) }
            done(nil)
        }
    }
}
