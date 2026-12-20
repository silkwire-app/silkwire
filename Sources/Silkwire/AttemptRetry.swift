import Foundation

/// eve-reply-wait-1: Retry on an interrupted attempt's Builder receipt.
///
/// It never sends anything. It puts that attempt's original brief back in the room's composer,
/// and the receipt and the original message stay as they are. When Jason presses Send, the room
/// starts a new attempt with its own request ID. Nothing from the old attempt carries over: a
/// late request from it is refused (NativeTrustedWorkspaces.Binding) or ignored (.attributed).
extension ConversationStore {
    @discardableResult func retryAttempt(_ receipt: Message, room: UUID) -> ComposerPlacement {
        guard let brief = Self.attemptBrief(receipt, in: savedConversation(room)?.messages ?? []) else {
            return .refused("This receipt doesn't record the brief it started from.")
        }
        return placeInComposer(brief, room: room)
    }
    /// The brief an attempt started from: the original message of the request the receipt
    /// names (Attempt: <request ID>), or else the receipt's own Task line.
    nonisolated static func attemptBrief(_ receipt: Message, in messages: [Message]) -> String? {
        let summary = BuilderSummary.parse(receipt.text)
        if !summary.attempt.isEmpty,
           let original = messages.first(where: { $0.requestId == summary.attempt && $0.author == ReplyScroll.userAuthor }),
           !original.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return original.text }
        let task = summary.task.trimmingCharacters(in: .whitespacesAndNewlines)
        return task.isEmpty ? nil : task
    }
}
