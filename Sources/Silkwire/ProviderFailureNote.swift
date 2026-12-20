import SwiftUI

struct ProviderFailureNote: View {
    let failure: ProviderTurnFailure
    let hasPartial: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(failure.summary).textSelection(.enabled)
            if hasPartial, failure.kind != .incomplete { Text("Partial reply · stopped by the provider").fontWeight(.medium) }
            DisclosureGroup("Details") { Text(failure.details).textSelection(.enabled) }
        }.font(.caption).foregroundStyle(.secondary)
    }
}

extension ProviderTurnFailure {
    static func fromEvent(_ event: [String: Any]) -> Self? {
        guard let object = event["providerFailure"] as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

extension ConversationStore {
    /// Called only after layout measured the newest reply in the focused viewport.
    /// A cached measurement for an older message cannot clear a newer arrival.
    func replyBecameVisible(in id: UUID, newest: UUID?, focused: Bool, appActive: Bool, newestVisible: Bool) {
        guard focused, appActive, newestVisible, let room = savedConversation(id),
              room.messages.last?.id == newest, room.unread || ReadMarks.unreadCount(room.messages) > 0 else { return }
        _ = updateConversation(id) { room in
            ReadMarks.markAllRead(&room.messages); room.unread = false
        }
        saveSoon()
    }
}
