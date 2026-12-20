import Foundation

/// Adding or removing a built-in teammate (Grok, Eve, Claude, Codex) in an existing
/// team room. Room membership used to be fixed at creation, so a teammate added to
/// the Project later could never join an earlier room (Nov 19: Grok and Collaboration).
extension ConversationStore {
    /// What a teammate added here will be able to see. Shown before adding, so joining
    /// never silently shares the room's backlog (Codex, Eve).
    static let roomJoinDisclosure = "They will see this room's earlier conversation and the Project's saved notes, just like everyone already here. A message you have already started keeps its current recipients."

    /// Built-in Project teammates who are not yet in this team room. Legacy rooms
    /// without an explicit member list already include the whole Project.
    var addableLocalRoomTeammates: [String] {
        guard conversation.focusedAgent == nil, !conversation.archived,
              let members = conversation.roomMembers, let project = activeProject else { return [] }
        return Self.liveTeam(project).filter { !RemoteTeammatePolicy.isRemote($0) && !members.contains($0) }
    }

    /// True when this teammate belongs to the Project but not to this room.
    func isProjectTeammateOutsideRoom(_ agent: String) -> Bool { addableLocalRoomTeammates.contains(agent) }

    func setLocalRoomMember(_ agent: String, included: Bool) throws {
        // Adding never interrupts replies in progress; removing waits until the room is idle.
        let allowed = included ? (storageError == nil && !connecting && !builderRunning) : canChangeConversation
        guard allowed, !conversation.archived, conversation.focusedAgent == nil,
              !RemoteTeammatePolicy.isRemote(agent), let project = activeProject,
              Self.liveTeam(project).contains(agent) else {
            throw nativeFailure("Change room members in an idle team room, for a teammate already in this Project.")
        }
        guard var members = conversation.roomMembers else {
            // Legacy rooms already include every Project teammate.
            if included { return }
            throw nativeFailure("This room includes the whole Project team. Create a new room to choose members.")
        }
        if included == members.contains(agent) { return }
        if !included && members.count == 1 { throw nativeFailure("A room needs at least one teammate.") }
        // The live room lets them go first; if it can't, nothing is saved (Codex review).
        if !included { try leaveLiveRoom(agent) }
        let previous = conversation.roomMembers
        let previousRemoved = conversation.removedRoomMembers
        let previousRecipient = conversation.recipient
        // A message already being written never silently gains the new teammate (Codex, Eve).
        let hasDraft = !conversation.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !conversation.draftAttachments.isEmpty
        if included && hasDraft && conversation.recipient == "team" {
            let current = targets
            if !current.isEmpty { conversation.recipient = current.joined(separator: ",") }
        }
        if !included && conversation.recipient != "team" {
            // Never leave a draft addressed to someone no longer in the room.
            let kept = conversation.recipient.split(separator: ",").map(String.init).filter { $0 != agent }
            conversation.recipient = kept.isEmpty ? "team" : kept.joined(separator: ",")
        }
        if included { members.append(agent) } else { members.removeAll { $0 == agent } }
        // Keep Project order so pills and reply order stay stable.
        conversation.roomMembers = Self.liveTeam(project).filter(Set(members).contains) + members.filter { !Self.liveTeam(project).contains($0) }
        conversation.recordRoomMembership(agent, included: included)
        guard save() else {
            conversation.roomMembers = previous; conversation.removedRoomMembers = previousRemoved; conversation.recipient = previousRecipient
            if !included { joinLiveRoom(agent) }
            throw nativeFailure("Could not save room membership.")
        }
        let name = names[agent] ?? agent
        // Only the newcomer connects (or the leaver disconnects); everyone else keeps their session.
        if included { joinLiveRoom(agent) }
        status = included ? "\(name) added to this room. Send a message to say hello." : "\(name) removed from this room."
    }
}
