import Foundation

/// Jason's room-history cap (Nov 14): a room keeps its recent conversation live and moves
/// older messages, in batches, into one linked archived room. Nothing is deleted; the
/// archived room stays on this Mac, read-only and searchable.
enum RoomHistoryCap {
    /// A room this long is trimmed back to `keep` live messages.
    static let trigger = 150
    static let keep = 100
    /// Smaller moves aren't worth the work; wait for a bigger batch.
    static let minimumBatch = 25
    /// Messages still in motion. Archiving stops at the first one, so an exchange in progress
    /// is never split (Eve's acceptance criteria).
    static let unsettledStates: Set<String> = ["streaming", "queued", "running", "connecting", "needsStop", "blocked"]
    static let noteDetail = "History archived"

    /// How many of the oldest messages to move now (0 = leave the room alone).
    static func batch(_ messages: [Message]) -> Int {
        guard messages.count >= trigger else { return 0 }
        let wanted = messages.count - keep
        let stop = messages.prefix(wanted).firstIndex { unsettledStates.contains($0.state) || ($0.ask?.isOpen ?? false) } ?? wanted
        // Cut only where a new exchange begins: one of Jason's messages that is not an answer
        // to a question. A question, its answer and the replies to it always move together
        // or stay together (Eve's review, twice).
        // Every question and its answer, however far apart: a cut may never fall between them
        // (Codex review, 318B86C9).
        let spans = answerSpans(messages)
        guard let cut = (1...max(1, stop)).reversed().first(where: { c in
            c < messages.count && messages[c].author == ReplyScroll.userAuthor && !QuestionNavigator.isAnswer(messages[c], in: messages)
                && !spans.contains { $0.question < c && c <= $0.answer }
        }), cut <= stop else { return 0 }
        return cut >= minimumBatch ? cut : 0
    }
    /// (question index, answer index) for each of Jason's answers. An answer records only the
    /// question's wording, so when several identical questions came before it the span starts
    /// at the earliest: every plausible match stays with its answer (Codex review, 1E0B2B2F).
    static func answerSpans(_ messages: [Message]) -> [(question: Int, answer: Int)] {
        var spans: [(question: Int, answer: Int)] = []
        for (a, message) in messages.enumerated() where message.author == ReplyScroll.userAuthor {
            guard let q = messages[..<a].firstIndex(where: { m in m.id == message.answersAsk || (m.ask.map { message.text.hasPrefix(JasonAsks.opening(author: m.author, question: $0.question)) } ?? false) }) else { continue }
            spans.append((q, a))
        }
        return spans
    }
    static func archiveTitle(for title: String) -> String { title + " · earlier" }
    static func note(moved: Int, archiveTitle: String) -> String {
        "Silkwire moved \(moved) earlier messages to the archived room “\(archiveTitle)” to keep this room quick. Nothing was deleted: turn on Show archived conversations to read or search them."
    }
}
