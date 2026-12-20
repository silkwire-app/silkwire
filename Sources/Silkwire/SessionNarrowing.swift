import Foundation

/// When access narrows, a provider session may still hold what was removed.
/// Those sessions are never resumed. The room's history and team memory travel
/// with every message, so the conversation itself carries on.
enum SessionNarrowing {
    static let notice = "Access changed, so affected teammates start fresh sessions. Room history and saved notes still come with each message."

    static func agentsToReset(before: Project, after: Project) -> Set<String> {
        let kept = Set(after.connectedFolders.map { $0.id.uuidString + "\n" + $0.path })
        let folderRemoved = before.connectedFolders.contains { !kept.contains($0.id.uuidString + "\n" + $0.path) }
        let trustRemoved = before.trustedStaging == true && after.trustedStaging != true
        if folderRemoved || trustRemoved { return Set(before.participants).union(after.participants) }
        return Set(before.participants).subtracting(after.participants)
    }

    /// One teammate's saved session in one room is set aside: the next connect starts fresh.
    /// Returns whether there was a session to set aside.
    @discardableResult static func resetOne(_ conversation: inout Conversation, agent: String) -> Bool {
        guard let old = conversation.identities[agent] else { return false }
        conversation.identities[agent] = agent == "eve" ? ProviderIdentity(id: "", started: false, sessionEpoch: (old.sessionEpoch ?? 0) + 1) : nil
        conversation.historyContext?[agent] = nil
        return true
    }

    static func reset(_ conversation: inout Conversation, agents: Set<String>) {
        var hadStartedSession = false
        for agent in agents.sorted() {
            guard let old = conversation.identities[agent] else { continue }
            hadStartedSession = hadStartedSession || old.started == true
            // Eve's key is rebuilt from the conversation, so she needs a new number.
            conversation.identities[agent] = agent == "eve" ? ProviderIdentity(id: "", started: false, sessionEpoch: (old.sessionEpoch ?? 0) + 1) : nil
            conversation.historyContext?[agent] = nil
        }
        if hadStartedSession { conversation.messages.append(Message(author: "Silkwire", text: notice, state: "completed")) }
    }
}
