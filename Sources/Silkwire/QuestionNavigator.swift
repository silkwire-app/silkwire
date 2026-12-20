import Foundation

/// The room's "N questions" badge as a stepper: each click goes to the next open
/// question ("Question 2 of 5"), Previous/Next step either way and wrap around.
/// Questions are numbered oldest first, the order they appear in the room.
/// Pure state; the view scrolls and draws.
struct QuestionNavigator: Equatable {
    /// The question last stepped to. It may since have been answered or dismissed;
    /// `reconcile` then moves on to the next one still open.
    private(set) var target: UUID?
    /// The question bar is showing (from the first badge click until Back to recent).
    private(set) var isActive = false

    enum Status: Equatable {
        /// On question `position` (1-based) of `total` open questions.
        case at(position: Int, total: Int)
        /// Every question has been answered or dismissed.
        case allAnswered
        /// Not navigating.
        case idle
    }

    /// Open questions, oldest first.
    static func openIDs(_ messages: [Message]) -> [UUID] {
        messages.compactMap { ($0.ask?.isOpen ?? false) ? $0.id : nil }
    }

    // MARK: Questions ↑ N (Questions polish, Dec 2)

    enum Arrow: String, Equatable { case up = "↑", down = "↓" }

    /// The open question a Questions click goes to, like Find Next: the first open question after
    /// `from` (the question last jumped to, or the row being read), wrapping to the oldest. The
    /// `from` row may itself be closed by now; its place in the room still counts.
    static func next(from: UUID?, in messages: [Message]) -> UUID? {
        let open = openIDs(messages)
        guard !open.isEmpty else { return nil }
        guard let from, let at = messages.firstIndex(where: { $0.id == from }) else { return open.first }
        let index = Dictionary(messages.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        return open.first { (index[$0] ?? 0) > at } ?? open.first
    }
    /// Which way the next question is from `from`: down when it is later in the room, else up.
    /// Nothing to measure from (or nothing open) points up, where older questions are.
    static func arrow(from: UUID?, to: UUID?, in messages: [Message]) -> Arrow {
        guard let from, let to, let a = messages.firstIndex(where: { $0.id == from }), let b = messages.firstIndex(where: { $0.id == to }) else { return .up }
        return b > a ? .down : .up
    }
    /// Where the next click starts from: the question last jumped to, else the row being read.
    func origin(reading: UUID?) -> UUID? { isActive ? (target ?? reading) : reading }
    /// The button's words: "Questions ↑ 3". N is every open question in the room and never
    /// changes with clicking; the arrow points toward the question the next click goes to.
    static func buttonLabel(open: Int, arrow: Arrow) -> String { "Questions \(arrow.rawValue) \(open)" }
    /// One click: goes to the next open question from `origin` and opens the navigation.
    /// Returns where to scroll, or nil when nothing is open.
    @discardableResult
    mutating func jumpNext(reading: UUID?, in messages: [Message]) -> UUID? {
        guard let next = Self.next(from: origin(reading: reading), in: messages) else { return nil }
        isActive = true
        target = next
        return next
    }

    /// Steps one question forward (+1) or back (-1), wrapping past either end, and
    /// shows the bar. The first click goes to the first open question. Returns where
    /// to scroll, or nil when nothing is open.
    @discardableResult
    mutating func step(_ offset: Int, in messages: [Message]) -> UUID? {
        isActive = true
        let open = Self.openIDs(messages)
        guard !open.isEmpty else { target = nil; return nil }
        let index: [UUID: Int] = Dictionary(messages.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard let current = target, let from = index[current] else {
            target = offset < 0 ? open.last : open.first
            return target
        }
        if offset < 0 {
            target = open.last(where: { (index[$0] ?? 0) < from }) ?? open.last
        } else {
            target = open.first(where: { (index[$0] ?? 0) > from }) ?? open.first
        }
        return target
    }

    /// Answering or dismissing the question being shown advances to the next open one
    /// (wrapping), so the count and position follow along. Returns the new target when
    /// it moved, so the room can scroll there; nil when nothing changed.
    @discardableResult
    mutating func reconcile(_ messages: [Message]) -> UUID? {
        guard isActive, let current = target else { return nil }
        let open = Self.openIDs(messages)
        if open.contains(current) { return nil }
        // The last one answered: keep it as the target so the room still reaches back
        // to the row Jason is reading. The bar says no questions are waiting.
        guard !open.isEmpty else { return nil }
        if let from = messages.firstIndex(where: { $0.id == current }) {
            let later = messages[(from + 1)...].first { $0.ask?.isOpen ?? false }?.id
            target = later ?? open.first
        } else {
            target = open.first
        }
        return target
    }

    func status(in messages: [Message]) -> Status {
        guard isActive else { return .idle }
        let open = Self.openIDs(messages)
        guard !open.isEmpty else { return .allAnswered }
        guard let target, let position = open.firstIndex(of: target) else { return .at(position: 0, total: open.count) }
        return .at(position: position + 1, total: open.count)
    }

    static func label(_ status: Status) -> String {
        switch status {
        case .at(let position, let total) where position > 0: return "Question \(position) of \(total)"
        case .at(_, let total): return total == 1 ? "1 question waiting" : "\(total) questions waiting"
        case .allAnswered: return "No questions waiting"
        case .idle: return ""
        }
    }

    /// The question to highlight: the target, while it is still open.
    func highlighted(in messages: [Message]) -> UUID? {
        guard isActive, let target, messages.contains(where: { $0.id == target && ($0.ask?.isOpen ?? false) }) else { return nil }
        return target
    }

    /// Open the bar at the question named by a sidebar row.
    mutating func reveal(_ id: UUID) { target = id; isActive = true }

    /// Back to recent: the bar closes and nothing is targeted. History is untouched.
    mutating func end() { target = nil; isActive = false }

    /// A message Jason just sent that answers one of the room's questions (a choice
    /// click or Something else…). The room stays with the questions instead of
    /// following to the end; the answered question then advances the bar.
    static func isAnswer(_ message: Message, in messages: [Message]) -> Bool {
        // Questions polish: a click's line ("2. Folded sheet") names its question directly.
        if let asked = message.answersAsk { return messages.contains { $0.id == asked } }
        return isAnswer(message.text, in: messages)
    }
    static func isAnswer(_ text: String, in messages: [Message]) -> Bool {
        messages.contains { message in
            guard let ask = message.ask else { return false }
            return text.hasPrefix(JasonAsks.opening(author: message.author, question: ask.question))
        }
    }
}

/// How far back the room draws while a question jump or Find is showing an older
/// message, and where it lands when that ends. The full history always stays loaded;
/// only the number of drawn rows changes.
enum RoomDisplayWindow {
    /// The normal window: the newest messages only.
    static let normal = TranscriptWindow.initial

    /// The window needed to draw `target` as well as the current window: it reaches
    /// back to the target and no further. No target (or one not in the room) leaves
    /// the window as it is.
    static func limit<T>(base: Int, items: [T], reaching target: T.ID?) -> Int where T: Identifiable {
        guard let target, let index = items.firstIndex(where: { $0.id == target }) else { return base }
        return reaching(index: index, count: items.count, base: base)
    }
    static func reaching(index: Int, count: Int, base: Int) -> Int {
        guard index >= 0, index < count else { return base }
        return max(base, count - index)
    }

    /// The window is wider than normal (a jump, Find or Show earlier reached back).
    static func isExpanded(limit: Int, count: Int) -> Bool {
        min(limit, count) > min(normal, count)
    }

    enum Landing: Equatable {
        /// The row being read is still inside the normal window: shrink and stay there.
        case stay
        /// It is older: shrink and go to the newest messages.
        case latest
    }
    /// Where the room goes once Find closes and the window shrinks back to normal.
    static func landing(readingIndex: Int?, count: Int) -> Landing {
        guard let readingIndex, readingIndex >= 0, readingIndex < count else { return .latest }
        return TranscriptWindow.range(count: count, limit: normal).contains(readingIndex) ? .stay : .latest
    }

    /// The question is older than every row drawn now, so the room must widen to reach it.
    /// Widening while the room sits mid-window (a centered question among the newest
    /// messages) left the lazy rows above the document's top edge, out of reach of any
    /// scroll. The room first goes to the top of what is drawn, then widens.
    static func needsWidening(targetIndex: Int, count: Int, limit: Int) -> Bool {
        targetIndex >= 0 && targetIndex < count && targetIndex < TranscriptWindow.hiddenCount(count: count, limit: limit)
    }

    enum JumpLanding: Equatable {
        /// The question is the oldest row drawn: show the room's top (Show earlier and the
        /// whole question). Centering a first row clamps to an offset the lazy rows above it
        /// may not have settled yet, which clipped the question's header.
        case roomTop
        /// Center the question.
        case center
    }
    static func jumpLanding(targetIndex: Int, count: Int, limit: Int) -> JumpLanding {
        guard targetIndex >= 0, targetIndex < count else { return .center }
        return TranscriptWindow.hiddenCount(count: count, limit: limit) == targetIndex ? .roomTop : .center
    }

    enum HeldEdge: Equatable { case top, bottom }
    /// The edge the room holds still while row heights change. Normally the newest words
    /// (bottom). After a jump back to an older question, the rows below it are still
    /// settling from estimated to real heights; holding the bottom then pushes the question
    /// up out of view. So while stepping through questions the room holds its top edge.
    /// While Jason reads further up (following paused) it holds the top too: holding the
    /// bottom would push his rows up as a reply below him streams, completes or hands off.
    static func heldEdge(steppingQuestions: Bool, pinnedToPrompt: Bool, reading: Bool = false) -> HeldEdge {
        steppingQuestions || pinnedToPrompt || reading ? .top : .bottom
    }
    enum EdgeRestore: Equatable { case bottom, top(UUID), none }
    /// Switching the held edge while rows are arriving can leave the room showing empty space
    /// past its content until something scrolls: the blank chat after an answer click or a
    /// pinned prompt (Jason, Nov 6 and Nov 14), which a small manual scroll always fixed. After
    /// every switch the room scrolls once to where it should be, doing that scroll for him.
    static func restoreAfterEdgeChange(to edge: HeldEdge, following: Bool, question: UUID?, reading: UUID?) -> EdgeRestore {
        if edge == .top, let question { return .top(question) }
        if following { return .bottom }
        return reading.map { .top($0) } ?? .none
    }
    /// A pending re-seat runs only if nothing happened since it was scheduled: no newer switch,
    /// no scroll by Jason, and the room is still the one on screen (Codex review, Nov 14).
    static func edgeRestoreStillCurrent(serial: Int, latest: Int, room: UUID, onScreen: UUID?) -> Bool {
        serial == latest && onScreen == room
    }
}

/// The row Jason was reading while Find was open. Closing Find shrinks the room in the
/// same update, so the top row measured afterwards is a row of the smaller window, not the
/// one he was reading. The room remembers the last row seen while Find was still open and
/// uses it once, when Find closes.
struct FindReadingRow: Equatable {
    private(set) var row: UUID?
    mutating func observe(top: UUID?, findOpen: Bool) {
        if findOpen, let top { row = top }
    }
    /// The remembered row (or `fallback` when none was seen); clears it.
    mutating func take(fallback: UUID?) -> UUID? {
        defer { row = nil }
        return row ?? fallback
    }
}

/// One question jump: the scrolls a badge click, Previous/Next, or the bar moving on after
/// an answer schedules, and the pause before each. The view runs the steps; this decides
/// which step comes next and whether the jump may still take it.
struct QuestionJump: Equatable {
    /// Which jump this is, and the room and question it was started for.
    struct Ticket: Equatable {
        let serial: Int
        let room: UUID
        let question: UUID
    }

    enum Action: Equatable {
        /// Go to the top of what is drawn, before widening to reach an older question.
        case toDrawnTop
        /// Widen the room's window back to the question.
        case widen
        /// Land on the question (centered, or the room's top when it is the oldest drawn row).
        case land
    }

    struct Step: Equatable {
        /// Milliseconds after the previous step (0: as soon as the jump runs).
        let delay: Int
        let action: Action
    }

    /// Reaching an older question goes to the top of what is drawn first, then widens one
    /// beat later. Then it lands once the question is drawn, and again as rows settle.
    static func plan(widening: Bool) -> [Step] {
        (widening ? [Step(delay: 0, action: .toDrawnTop), Step(delay: 40, action: .widen)] : [Step(delay: 0, action: .widen)])
            + [40, 120, 300].map { Step(delay: $0, action: .land) }
    }

    let ticket: Ticket
    private(set) var remaining: [Step]

    init(ticket: Ticket, widening: Bool) {
        self.ticket = ticket
        remaining = Self.plan(widening: widening)
    }

    /// The pause before the next step, or nil once the jump is over (done or cancelled).
    var nextDelay: Int? { remaining.first?.delay }

    /// The pause before the next step has passed. Returns the step to take, or nil when the
    /// jump is over. Checked before every step, the first one included (a jump starts a turn
    /// after the click, and the room may have changed by then). A jump that is no longer
    /// current is cancelled: it takes no more steps.
    mutating func fire(stillCurrent: Bool) -> Action? {
        guard let step = remaining.first else { return nil }
        guard stillCurrent else { remaining = []; return nil }
        remaining.removeFirst()
        return step.action
    }

    /// Whether `ticket`'s jump may still move the room: it is the newest jump (`latest`; a
    /// later click, Back to recent or a room switch issues a new number), the room it started
    /// in is still the one on screen, and the bar is still open on its question. The room is
    /// compared directly because the store switches rooms before the view's onChange runs.
    static func isCurrent(_ ticket: Ticket, latest: Int, room: UUID?, navigator: QuestionNavigator) -> Bool {
        ticket.serial == latest && ticket.room == room && navigator.isActive && navigator.target == ticket.question
    }
}
