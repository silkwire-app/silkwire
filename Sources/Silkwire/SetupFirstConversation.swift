import SwiftUI

extension SetupCopy {
    static func cleanPurpose(_ raw: String) -> String? {
        let text = limitedUTF16(raw.trimmingCharacters(in: .whitespacesAndNewlines), to: 2000)
        return text.isEmpty ? nil : text
    }
    /// Picking teammates never opts into a group. Account checks are not sends.
    static func firstFocus(participants: [String], confirmed: Set<String>, groupOptIn: Bool) -> String? {
        let ready = participants.filter(confirmed.contains)
        if groupOptIn && ready.count >= 2 { return nil }
        return ready.first ?? participants.first
    }
    static func groupAddition(focused: String?, participants: [String], confirmed: Set<String>) -> String? {
        guard let focused, participants.contains(focused), confirmed.contains(focused) else { return nil }
        return participants.first { $0 != focused && confirmed.contains($0) }
    }
}

/// An explicit, local choice. A group starts empty; the private conversation and
/// its history stay untouched, and neither accepting nor declining sends a turn.
struct GroupChatOfferView: View {
    @ObservedObject var store: ConversationStore
    @State private var declinedRoom: UUID?
    @State private var problem: String?
    private var addition: String? {
        guard !store.connectionsLoading, let project = store.activeProject,
              !store.conversation.archived else { return nil }
        return SetupCopy.groupAddition(focused: store.conversation.focusedAgent,
            participants: ConversationStore.liveTeam(project),
            confirmed: Set(store.connectionDetails.filter(\.signedIn).map(\.agent)))
    }
    var body: some View {
        if declinedRoom != store.conversation.id, let addition {
            VStack(alignment: .leading, spacing: 8) {
                Text("Add \(names[addition] ?? addition) to your group chat?").font(.headline)
                Text("Start a new group with your Project's teammates. Your one-on-one history stays private to that conversation. Nothing is sent until you press Send.").font(.callout).foregroundStyle(.secondary)
                HStack {
                    Button("Start group chat") {
                        // Recheck readiness at the click, not just when drawn.
                        guard self.addition == addition, store.canChangeConversation else { return }
                        if !store.newConversation(title: "Group chat") { problem = "Couldn't create the group. Your one-on-one is unchanged. Try again." }
                    }.disabled(!store.canChangeConversation)
                    Button("Not now") { declinedRoom = store.conversation.id; problem = nil }
                }
                if let problem { Text(problem).font(.caption).foregroundStyle(.orange) }
            }.padding(14).background(SilkwireTheme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        }
    }
}
