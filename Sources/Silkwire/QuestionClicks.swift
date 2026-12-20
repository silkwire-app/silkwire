import Foundation

/// Questions polish (Dec 2): what a click on a question's choice or Dismiss is doing before
/// anything is sent. Pure state; the store schedules and sends, the room draws.
///
/// - With an empty composer a click waits five seconds with Undo ("Sending to Eve… · Undo"),
///   then the store sends the answer line. Dismiss waits the same way.
/// - With words or attachments in the composer a click never touches them: it shows a separate
///   chip ("Answer Eve: 2. Folded sheet") with its own Send and Cancel.
/// - While a question's Undo shows, its choices and Dismiss take no second click.
struct QuestionClicks: Equatable {
    /// How long Undo stays before the click goes through (tests may shorten it).
    nonisolated(unsafe) static var undoSeconds: Double = 5

    enum Action: Equatable {
        /// Choice `number` (1-based, as drawn) of the question.
        case answer(choice: String, number: Int)
        case dismiss
    }

    /// One click waiting out its Undo.
    struct Pending: Equatable {
        let ask: UUID
        let room: UUID
        let author: String
        let action: Action
        /// Which click this is: an Undo and a later click on the same question never mix.
        let serial: Int
        /// "Sending to Eve…" or "Dismissing…".
        var line: String {
            switch action {
            // memory-part2: Silkwire's own memory question is answered here, not sent to anyone.
            case .answer: return author == DecisionConflicts.author ? "Saving your answer…" : "Sending to \(author)…"
            case .dismiss: return "Dismissing…"
            }
        }
    }

    /// The answer offered beside a draft, waiting for its own Send or Cancel. It stays until its
    /// answer is delivered (or Jason cancels it). Only a send known not to have gone ("didn't
    /// send") offers Send again; one whose delivery is unconfirmed may have arrived, so the chip
    /// stays with its note and offers no resend (fix round 2).
    struct Chip: Equatable {
        enum Outcome: Equatable { case notSent, unconfirmed }
        let ask: UUID
        let room: UUID
        let author: String
        let choice: String
        let number: Int
        /// How the last Send ended, when it didn't deliver. Nil before any Send, and while one travels.
        var outcome: Outcome? = nil
        /// One click sends it (again): never after an unconfirmed delivery.
        var canResend: Bool { outcome != .unconfirmed }
        var title: String { "Answer \(author): " + JasonAsks.answerLine(choice, number: number) }
        /// The line under the title: on its way, or why it can be sent again.
        func note(sending: Bool) -> String? {
            if sending { return "Sending to \(author)…" }
            switch outcome {
            case .notSent: return "It didn't send. Send again, or Cancel."
            case .unconfirmed: return "Delivery to \(author) is unconfirmed. It may have arrived, so it isn't offered again."
            case nil: return nil
            }
        }
    }

    /// Clicks waiting out their Undo, by question.
    private(set) var pending: [UUID: Pending] = [:]
    /// Answer chips, by room (one per room: a newer click replaces the older chip).
    private(set) var chips: [UUID: Chip] = [:]
    private var serial = 0

    /// Starts a click's Undo. Nil (nothing starts) while this question already has one.
    mutating func begin(ask: UUID, room: UUID, author: String, action: Action) -> Pending? {
        guard pending[ask] == nil else { return nil }
        serial += 1
        let value = Pending(ask: ask, room: room, author: author, action: action, serial: serial)
        pending[ask] = value
        return value
    }
    /// Undo: the click is forgotten and nothing is sent.
    mutating func undo(_ ask: UUID) { pending[ask] = nil }
    /// The Undo ran out: hands back the click to carry out, once, and only if it is still the
    /// same click (not undone, not replaced by a later one).
    mutating func take(_ ask: UUID, serial: Int) -> Pending? {
        guard let value = pending[ask], value.serial == serial else { return nil }
        pending[ask] = nil
        return value
    }
    func isPending(_ ask: UUID) -> Bool { pending[ask] != nil }

    mutating func offer(_ chip: Chip) { chips[chip.room] = chip }
    /// The chip's Send is on its way: any earlier failure note goes.
    mutating func chipSending(ask: UUID) { for (room, chip) in chips where chip.ask == ask { chips[room]?.outcome = nil } }
    /// The chip's answer didn't arrive: the chip stays, saying so, for another try.
    mutating func chipFailed(ask: UUID, _ outcome: Chip.Outcome) { for (room, chip) in chips where chip.ask == ask { chips[room]?.outcome = outcome } }
    /// The answer was delivered (by the chip or any other way): its chip goes.
    mutating func clearChips(ask: UUID) { for (room, chip) in chips where chip.ask == ask { chips[room] = nil } }
    mutating func clearChip(room: UUID) { chips[room] = nil }
    /// The chip for this room, if it still answers an open question there.
    func chip(for room: UUID) -> Chip? { chips[room] }
    /// Questions that closed (answered, dismissed, gone) take their Undo and chip with them.
    mutating func forget(closed: (UUID) -> Bool) {
        for (ask, _) in pending where closed(ask) { pending[ask] = nil }
        for (room, chip) in chips where closed(chip.ask) { chips[room] = nil }
    }
}
