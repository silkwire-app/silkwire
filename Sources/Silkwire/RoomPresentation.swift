import Foundation

/// The v5 storage format requires an active record before the first real room.
/// That bootstrap anchor is not a user-facing room: it has no column, composer,
/// recipient warning or deck entry. Existing rooms and their contents are kept.
@MainActor extension ConversationStore {
    func isBootstrapRoom(_ room: Conversation) -> Bool {
        guard let project = projects.first(where: { $0.id == room.projectID }),
              Self.isUnusedPlaceholder(project, rooms: conversations),
              room.title == "Get started" || room.title.isEmpty,
              conversations.filter({ $0.projectID == project.id }).allSatisfy(BootstrapRoom.isUntouched) else { return false }
        return BootstrapRoom.isUntouched(room)
    }
}

enum BootstrapRoom {
    /// Any evidence of use keeps the room accessible. A title alone is never
    /// sufficient: the enclosing Project must carry its automatic-origin mark.
    static func isUntouched(_ room: Conversation) -> Bool {
        room.messages.isEmpty && room.draft.isEmpty && room.draftAttachments.isEmpty
            && room.identities.isEmpty && (room.historyContext ?? [:]).isEmpty
            && (room.memoryDeliveries ?? []).isEmpty && (room.queuedText ?? "").isEmpty
            && (room.queuedAttachments ?? []).isEmpty && room.draftAskID == nil
            && room.focusedAgent == nil && room.roomMembers == nil
            && (room.openRouterMembers ?? []).isEmpty && (room.removedRoomMembers ?? []).isEmpty
            && (room.backgroundJobChains ?? [:]).isEmpty
            && (room.remoteParticipants ?? []).isEmpty && (room.backgroundJobs ?? []).isEmpty
            && (room.teamSettings ?? [:]).isEmpty && (room.teamOverrides ?? [:]).isEmpty && room.rounds == nil
            && room.conversationRounds == nil && room.archiveRoomID == nil
            && !room.archived && !room.unread && room.recipient == "team"
    }
}
