import Foundation

/// Quiet chat: the conversation shows only conversation unless Jason asks to see the machinery.
/// Questions, permissions, errors, stopped builds and running builds are never hidden here.
@MainActor enum BehindTheScenes {
    static let key = "chat.showBehindTheScenes"
    static func hides(_ message: Message) -> Bool {
        if message.ask != nil { return false }
        // A web check that didn't work gets no card (older rooms still hold some).
        if WebCheckCard.isFailed(message) { return true }
        // Only a build that finished cleanly is machinery; running, stopped and failing builds stay.
        if message.author == "Builder" { return BuilderSummary.cached(message).headline(messageState: message.state) == "Ready for review" }
        if message.author == "Silkwire", message.detail == BackgroundJobText.everyonePassedDetail { return true }
        // Silkwire's own turn deliveries (rounds, chime-ins, task and job follow-ups) are mail
        // to the teammates, not conversation. Hide them from their first frame: matching only
        // "sent" let a tall "Sending" bubble (with Jason's screenshots) flash in and vanish,
        // jolting the list (Jason's screenshot, Nov 14). A delivery that failed stays visible.
        if ConversationStore.isPassContinuation(message) { return message.state != "failed" && message.state != "unconfirmed" }
        return false
    }
}
