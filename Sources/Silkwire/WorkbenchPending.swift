import Foundation
import AppKit

/// A card's prompt waiting, unsent, in a teammate's composer. It is saved beside the boards
/// (Features/pending-prompts.json in the library) so the card keeps its link to the draft across
/// quit and reopen, like the draft itself. It never marks work as started and isn't on the board.
struct WorkbenchPendingPrompt: Codable, Equatable {
    let projectID: UUID?
    let roomID: UUID
    let cardID: String
    let to: String
    let version: Int
    let prompt: String
    let title: String
    let at: Date
    static func marker(card: String, version: Int) -> String { "Forge card " + card + " · brief v\(version)" }
    /// The same line as written before the Dec 11 rename: a draft placed by an older build keeps its link.
    static func formerMarker(card: String, version: Int) -> String { "Workbench card " + card + " · brief v\(version)" }
    var marker: String { Self.marker(card: cardID, version: version) }

    /// Text that still carries this card's prompt: its marker line, or the prompt as it was put there.
    func carried(by text: String) -> Bool {
        text.contains(marker) || text.contains(Self.formerMarker(card: cardID, version: version)) || text.trimmingCharacters(in: .whitespacesAndNewlines) == prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    enum Outcome: Equatable {
        /// Still in the composer (or on its way): keep the link.
        case wait
        /// Jason's own Send delivered it: link this message to the card.
        case link(UUID)
        /// The prompt was cleared or replaced, Jason sent something else, or the room is gone.
        case drop(String)
    }

    /// What became of the prompt, read from the room as saved. Only the first message Jason sent
    /// there since the prompt was placed can carry it: once he sends anything else (or clears or
    /// replaces the draft) the link is gone for good, so that message never marks the card sent.
    func outcome(in room: Conversation?) -> Outcome {
        guard let room, !room.archived else { return .drop("the room is no longer available") }
        for message in room.messages where message.author == ReplyScroll.userAuthor && (message.createdAt ?? .distantPast) >= at {
            guard carried(by: message.text) else { return .drop("\(UserIdentity.display) sent something else in that room first") }
            switch message.state {
            case "sent", "completed": return .link(message.id)
            // Not delivered: the words come back to the composer, where the draft decides.
            case "failed", "cancelled": continue
            default: return .wait // queued, sending, or not yet confirmed
            }
        }
        return carried(by: room.draft) ? .wait : .drop("the prompt was cleared or replaced in the composer")
    }
}

/// The saved list of waiting prompts. Written whole and atomically; a missing file is an empty list.
struct WorkbenchPendingFile {
    static let name = "pending-prompts.json"
    let url: URL
    init(library: URL) { url = library.appendingPathComponent("Features", isDirectory: true).appendingPathComponent(Self.name) }

    func read() throws -> [WorkbenchPendingPrompt] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        // Dates keep their full precision (the default encoding): "since the prompt was placed"
        // must not reach back to a message sent a fraction of a second earlier.
        return try JSONDecoder().decode([WorkbenchPendingPrompt].self, from: Data(contentsOf: url))
    }

    func write(_ prompts: [WorkbenchPendingPrompt]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(prompts).write(to: url, options: .atomic)
    }
}

/// Workbench asking the window to show a room's composer fully and (after Send placed a prompt
/// in it) put the keyboard there. A new token each time, so the same room can be asked again.
struct ComposerReveal: Equatable {
    let room: UUID
    /// False when Workbench stays open (a draft was kept): the room is shown, the keyboard stays put.
    var focus = true
    let token = UUID()
}

/// Where the keyboard goes when Workbench closes (X, Esc, the anvil, ⌘[, or a step that closes
/// it). It goes back to the composer Jason was typing in when Workbench opened, or to the room a
/// Workbench step just took him to ("Open Claude’s room", Send). It is never left on nothing,
/// where AppKit or SwiftUI would pick the next field on its own: the Search box at the top.
@MainActor enum WorkbenchFocus {
    /// The composer that had the keyboard when Workbench opened.
    private(set) static var room: UUID?
    /// A room a Workbench step sent Jason to: closing puts the keyboard there instead.
    static var target: UUID?
    /// The open room's composer, when the keyboard wasn't in a composer at all.
    static var fallback: () -> UUID? = { nil }
    private static var open = false
    private static var generation = 0

    static func remember() {
        open = true; target = nil
        // No app (a headless check) means no windows and nothing to remember.
        room = (NSApp?.windows ?? []).lazy.compactMap { ComposerFocus.focusedRoom(in: $0) }.first
        if AgentTestWorkbench.recording { AgentTestWorkbench.events.append("focus remember \(room.map { $0.uuidString } ?? "-")") }
    }

    static func restore() {
        open = false
        let goal = target ?? room ?? fallback()
        target = nil
        generation += 1
        let mine = generation
        guard let goal else { return }
        // Now, and again once the panel has left the window (its views give up the keyboard
        // as they go). Later tries only pick the keyboard up if it was left on nothing.
        for (index, delay) in [0.0, 0.12, 0.35].enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard !open, mine == generation else { return }
                place(goal, force: index == 0)
            }
        }
    }

    private static func place(_ goal: UUID, force: Bool) {
        for window in NSApp?.windows ?? [] {
            guard let field = ComposerFocus.field(for: goal, in: window) else { continue }
            if window.firstResponder === field { return }
            if force || adrift(window.firstResponder) {
                let placed = window.makeFirstResponder(field)
                if AgentTestWorkbench.recording { AgentTestWorkbench.events.append("focus restore \(goal.uuidString) \(placed)") }
            }
            return
        }
    }

    /// The keyboard on nothing in particular: the window, its root view, or the Search box it fell to.
    static func adrift(_ responder: NSResponder?) -> Bool {
        guard let responder else { return true }
        if responder is NSWindow { return true }
        if let editor = responder as? NSTextView, editor.isFieldEditor, let field = editor.delegate as? NSTextField {
            return (field.placeholderString ?? "").hasPrefix("Search")
        }
        return String(describing: type(of: responder)).contains("HostingView")
    }
}
