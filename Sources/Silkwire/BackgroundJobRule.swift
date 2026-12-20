import Foundation

/// How a background job ended, read only from its saved card.
enum BackgroundJobOutcome: Equatable { case passed, failed, timedOut, stopped, notStarted, unknown }

/// The one decision about a teammate after a room starts a background job. It reads nothing but
/// the saved cards and messages, so it answers the same while the job runs, when it ends, and after
/// Silkwire closes and opens again. RoomFollowUps, the task strip and the chime all ask here.
///
/// - A job queued or running: its teammate waits. No automatic notes.
/// - A job that ended: one line in the room (`BackgroundJobDesk`), then one turn for that teammate.
/// - Stopped, timed out or unknown: after that, nothing automatic until the user writes.
enum BackgroundJobRule {
    enum Step: Equatable {
        /// Nothing here holds this teammate back: an ordinary task may continue.
        case clear
        /// A job is queued or running ("Waiting for build").
        case waiting(UUID)
        /// A result is in the room and its one turn hasn't been given yet.
        case result(UUID)
        /// The last job was stopped, timed out, ended unknown or used its automatic turns.
        case held(UUID)
    }
    static func step(for agent: String, in room: Conversation) -> Step {
        let mine = (room.backgroundJobs ?? []).filter { $0.agent == agent }
        if let owed = owedTurns(in: room).first(where: { $0.agent == agent }) { return .result(owed.id) }
        if let live = mine.last(where: { !$0.isEnded }) { return .waiting(live.id) }
        // Only jobs this build reported: an older library's finished cards hold nobody back.
        guard let last = mine.last(where: { $0.reported != nil }), let outcome = last.outcome else { return .clear }
        guard last.turn == .held || [.stopped, .timedOut, .unknown].contains(outcome) else { return .clear }
        return userWrote(after: last.endedAt ?? last.submittedAt, in: room) ? .clear : .held(last.id)
    }
    /// Results in the room whose teammate hasn't had its turn, oldest first.
    static func owedTurns(in room: Conversation) -> [BackgroundJobCard] {
        (room.backgroundJobs ?? []).filter { $0.turn == .owed && $0.reported == true }
            .sorted { ($0.endedAt ?? $0.submittedAt) < ($1.endedAt ?? $1.submittedAt) }
    }
    static func userWrote(after date: Date, in room: Conversation) -> Bool {
        room.messages.contains { $0.author == ReplyScroll.userAuthor && ($0.createdAt ?? .distantPast) > date }
    }

    // MARK: The same build twice

    /// Older teammate sessions may still send this with a run. It asks for nothing and is ignored:
    /// only Retry on the job itself runs it again.
    static let againKey = "again"
    /// The job this run would only repeat, or nil when it may start. No message is read, whoever
    /// wrote it: a later one can't be told apart from a request. A job that never started doesn't count.
    static func repeated(_ args: [String: Any], revision: String, in room: Conversation) -> BackgroundJobCard? {
        let wanted = commands(args)
        let alike = (room.backgroundJobs ?? []).filter { $0.sourceRevision == revision && $0.outcome != .notStarted && !wanted.isDisjoint(with: commands($0.work)) }
        // One still going; or the same job, ended; or the last one to run any of it ran out of time.
        return alike.last { !$0.isEnded } ?? alike.last { commands($0.work) == wanted } ?? alike.last.flatMap { $0.outcome == .timedOut ? $0 : nil }
    }
    static func repeats(_ args: [String: Any], revision: String, in room: Conversation) -> String? {
        guard let same = repeated(args, revision: revision, in: room) else { return nil }
        let who = names[same.agent] ?? same.agent, short = String(revision.prefix(7))
        if !same.isEnded {
            let state = [.submitting, .queued].contains(same.phase) ? "queued" : "running"
            return "Not started: The same command is already \(state) for revision \(short) (\(who)’s job). Its result will be posted here, and that teammate gets a turn with it."
        }
        let why: String
        switch same.outcome {
        case .passed: why = "already finished"
        case .timedOut: why = "just timed out"
        case .stopped: why = "was stopped"
        case .failed: why = "already ran and didn't pass"
        default: why = "already ran, and how it ended isn't known,"
        }
        return "Not started: The same command \(why) for revision \(short) (\(who)’s job). Use that result. Only \(UserIdentity.prompt) can run the same job again, with Retry on it. Different work, or a new revision, starts normally."
    }
    static func withoutAgain(_ args: [String: Any]) -> [String: Any] { args.filter { $0.key != againKey } }

    // MARK: Retry

    /// Why this job can't be retried, or nil when Retry may start it once more. One job starts at
    /// most one other: `retriedBy` is saved with the new job's card, before the host is asked.
    static func retryProblem(_ card: BackgroundJobCard, in room: Conversation) -> String? {
        if card.retriedBy != nil { return "This job was already retried." }
        if !card.isEnded || card.holdsWorkspace || !card.physicalChecked { return "This job hasn't fully ended yet." }
        guard let revision = card.sourceRevision else { return "This job has no saved revision, so it can't be run again exactly." }
        let wanted = commands(card.work)
        if (room.backgroundJobs ?? []).contains(where: { !$0.isEnded && $0.sourceRevision == revision && !wanted.isDisjoint(with: commands($0.work)) }) { return "The same command is already queued or running." }
        return nil
    }
    private static func commands(_ work: String) -> Set<String> {
        ((try? JSONSerialization.jsonObject(with: Data(work.utf8))) as? [String: Any]).map { commands($0) } ?? []
    }
    /// Each command in a run step, compared by what it runs: spacing doesn't matter, and neither does
    /// a leading check that the revision is the expected one.
    static func commands(_ args: [String: Any]) -> Set<String> {
        let raw = [args["command"] as? String].compactMap { $0 } + (args["checks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String }
        return Set(raw.map { command in
            var text = command.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            while let guarded = text.range(of: #"^(test|\[) [^&|;]*git rev-parse[^&|;]*&& "#, options: .regularExpression) { text.removeSubrange(guarded) }
            return text
        }.filter { !$0.isEmpty })
    }
}

extension BackgroundJobCard {
    /// The one turn a job's teammate gets with its result.
    enum ResultTurn: String, Codable, Sendable {
        case owed, given
        /// The chain used its automatic turns; the room offers Continue.
        case held
        /// No turn: the user stopped the job, or its teammate or access is gone (`turnNote`).
        case none
        // A value from a newer build never stops the library from opening.
        init(from decoder: Decoder) throws { self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .none }
    }
    var outcome: BackgroundJobOutcome? {
        guard isEnded else { return nil }
        if phase == .completed { return .passed }
        if stopRequested || stopRecorded { return .stopped }
        if phase == .notAccepted || refusal != nil { return .notStarted }
        if note.hasPrefix(BackgroundJobText.timedOutLead) { return .timedOut }
        if phase == .failed || note.hasPrefix(BackgroundJobText.failedLead) { return .failed }
        return .unknown
    }
}
