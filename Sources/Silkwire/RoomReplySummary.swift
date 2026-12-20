import SwiftUI

struct RoomReplySummary: Equatable {
    static let completedStatus = "All replies received."
    /// The header says "All replies received" only when nothing in the room is waiting on
    /// Jason. While a teammate's question is open the sidebar says "Waiting on you", and the
    /// header must not contradict it (onboarding polish, Nov 26).
    static func showsCompleted(status: String, openAsks: Int) -> Bool {
        status == completedStatus && openAsks == 0
    }
    let replied: [String]
    let passed: [String]
    var everyonePassed: Bool { replied.isEmpty && !passed.isEmpty }

    @MainActor init?(conversation: Conversation) {
        let messages = conversation.messages
        guard let latest = messages.last(where: { $0.author == ReplyScroll.userAuthor || ConversationStore.isPassContinuation($0) }),
              let request = latest.requestId else { return nil }
        // A handoff has its own transport request. Group the outcomes under the
        // original user message, including any follow-up that ended in a pass.
        let rounds = conversation.rounds
        let exchange = rounds.flatMap { $0.owns(request) ? $0 : nil }
        let team = TeammateAuthors.all
        let replies = messages.filter { message in
            guard let id = message.requestId, team.contains(message.author) || message.isExplicitPass else { return false }
            return id == request || exchange?.owns(id) == true
        }
        guard !replies.isEmpty, replies.allSatisfy({ $0.state == "completed" }) else { return nil }
        var seenReplied: Set<String> = [], seenPassed: Set<String> = []
        replied = replies.filter { !$0.isExplicitPass }.map(\.author).filter { seenReplied.insert($0).inserted }
        passed = replies.filter(\.isExplicitPass).map(\.author).filter { seenPassed.insert($0).inserted }
    }
}

extension Message {
    var isExplicitPass: Bool {
        state == "completed" && detail == "Passed" && text == ConversationStore.passedText
    }

    var isPassReceipt: Bool {
        isExplicitPass || (author == "Silkwire" && detail == BackgroundJobText.everyonePassedDetail)
    }
}

struct RoomReplyDetails: View {
    let summary: RoomReplySummary
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 3) {
                if summary.everyonePassed { Text("Everyone's caught up") }
                if !summary.replied.isEmpty { Text("Replied: " + summary.replied.joined(separator: ", ")) }
                if !summary.passed.isEmpty { Text("Passed: " + summary.passed.joined(separator: ", ")) }
            }
            .padding(.top, 3)
            .fixedSize(horizontal: false, vertical: true)
        } label: {
            Text(RoomReplySummary.completedStatus)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.secondary)
    }
}
