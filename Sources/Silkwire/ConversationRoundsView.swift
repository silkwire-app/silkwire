import SwiftUI

struct ConversationRoundsSettings: View {
    @ObservedObject var store: ConversationStore
    /// The room these settings belong to (any open column's); nil is the open room.
    var room: UUID? = nil
    private var conversation: Conversation { room.flatMap(store.savedConversation) ?? store.conversation }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Max rounds", selection: Binding(get: {
                conversation.conversationRounds ?? store.preferences.conversationRounds
            }, set: { store.setConversationRounds($0, room: conversation.id) })) {
                ForEach(ConversationRounds.choices, id: \.self) { Text("\($0)").tag($0) }
            }
            HStack {
                Picker("Room setting", selection: Binding(get: { conversation.conversationRounds != nil }, set: {
                    store.setConversationRounds($0 ? store.preferences.conversationRounds : nil, room: conversation.id)
                })) {
                    Text("Use default").tag(false)
                    Text("Override for this room").tag(true)
                }.labelsHidden()
                Button("Reset") { store.setConversationRounds(nil, room: conversation.id) }
                    .disabled(conversation.conversationRounds == nil)
            }
            Picker("Max rounds (default)", selection: Binding(get: { store.preferences.conversationRounds }, set: { store.setDefaultConversationRounds($0) })) {
                ForEach(ConversationRounds.choices, id: \.self) { Text("\($0)").tag($0) }
            }
            Text("Round 1 gives each invited teammate a turn. Later turns share one allowance for handoffs and teammate questions. The room can finish before the maximum.")
                .font(.caption).foregroundStyle(.secondary)
        }.disabled(conversation.archived || store.storageError != nil)
    }
}

/// Rest is a statement about discussion, independent of task/build completion.
struct ConversationRoundsStatus: View {
    @ObservedObject var store: ConversationStore
    /// A column passes its own room, so its questions never show (or act on) the room
    /// open beside it.
    var room: UUID? = nil
    @State private var showQuestions = false
    private var shown: Conversation? { room.flatMap(store.savedConversation) ?? (room == nil ? store.conversation : nil) }
    private var roomBusy: Bool { room.map { store.paneStates[$0]?.busy ?? false } ?? store.busy }
    private var archived: Bool { shown?.archived ?? true }
    var body: some View {
        // Questions polish: no "Questions for you" card. Every question stays on its own message.
        restBody
    }
    @ViewBuilder private var restBody: some View {
        // Silence means nobody is replying (Jason, Nov 13): no rest line and no Continue.
        // Only a teammate's unanswered question to another teammate is still listed.
        if let conversation = shown, let rounds = conversation.rounds, rounds.restText != nil, !roomBusy, rounds.questions.contains(where: \.isOpen) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(rounds.questions.enumerated()).filter { $0.element.isOpen }, id: \.offset) { index, ask in
                    HStack(alignment: .firstTextBaseline) {
                        Text("Unanswered: \(names[ask.from] ?? ask.from) → \(names[ask.to] ?? ask.to): \(ask.question)")
                            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        Button("Dismiss") { store.dismissTeammateQuestion(room: rounds.roomID, message: rounds.messageID, index: index) }
                            .controlSize(.small).disabled(store.storageError != nil || archived)
                            .accessibilityLabel("Dismiss unanswered question: " + ask.question)
                    }
                }
            }.padding(.horizontal, 16).padding(.vertical, 8)
        }
    }
}
