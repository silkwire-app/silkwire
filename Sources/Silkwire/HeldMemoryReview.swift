import Foundation
import SwiftUI

// Pass-5 memory review (Codex, receipt EEE0945F): Save on a held page or Future change must not
// approve words the user never saw. The compact line under a reply says what kind of change it
// is; a page's text was clipped at 600 characters and a Future change said only "changes “X”",
// even when Save would rewrite X's details. Now page and Future changes have a full review that
// shows everything Save would write, and their Save lives inside it. The store's Save takes the
// review the user saw and refuses if the change, worked out again at Save time, reads any
// differently, so a page edited while the review was open can't slip something unseen through.

/// Everything one held write would do, worked out against the Project as it is now.
struct HeldMemoryReview: Equatable {
    struct Entry: Equatable {
        enum Mark: String { case added = "New", changed = "Changed", removed = "Removed", moved = "Moved", same = "Unchanged", info = "" }
        var mark: Mark = .info
        var label: String
        /// Complete text, never clipped. Empty when the label says it all.
        var text: String = ""
    }
    struct Section: Equatable {
        var heading: String
        var entries: [Entry]
    }
    var title: String
    /// Where Save would write, in plain words, including the page and revision it checks.
    var destination: String
    var sections: [Section]
    /// Why Save would be refused now, if it would; the review still shows the whole proposal.
    var problem: String?

    /// Whether the compact line under the reply already shows the whole write. Notes and Today
    /// lines do (their limits are under the preview size); page and Future changes never count,
    /// since the line names the change but not every word of it.
    static func compactIsComplete(_ item: HeldMemoryWrite) -> Bool {
        switch item.kind {
        case .note, .today: return item.text.count <= HeldMemoryList.previewLimit
        case .page, .future: return false
        }
    }

    /// All of it as plain text, in reading order: what a test or a screen reader gets.
    var plainText: String {
        var lines: [String] = [title, destination]
        if let problem { lines.append("Save would be refused: " + problem) }
        for section in sections {
            lines.append(section.heading)
            for entry in section.entries {
                let mark = entry.mark == .info ? "" : entry.mark.rawValue + ": "
                lines.append(mark + entry.label)
                if !entry.text.isEmpty { lines.append(entry.text) }
            }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Builders

    static func note(_ item: HeldMemoryWrite, privateRoom: Bool) -> HeldMemoryReview {
        HeldMemoryReview(title: "Held team note", destination: privateRoom ? "This one-on-one's private notes" + (item.noteKind.map { " · \($0)" } ?? "") : "This Project's team notes" + (item.noteKind.map { " · \($0)" } ?? ""),
                         sections: [Section(heading: "Note", entries: [Entry(label: "Complete text", text: item.text)])])
    }
    static func today(_ item: HeldMemoryWrite) -> HeldMemoryReview {
        HeldMemoryReview(title: "Held line for today", destination: "Today's team page, signed by you",
                         sections: [Section(heading: "Line", entries: [Entry(label: "Complete text", text: item.text)])])
    }

    /// An Alexandria page write: where it goes, its complete text and, for a replacement, the
    /// complete text it would replace.
    static func page(_ item: HeldMemoryWrite, pages: [LibraryPage]) -> HeldMemoryReview {
        guard let json = item.proposal, let proposal = try? JSONDecoder().decode(AlexandriaAgentWrite.Proposal.self, from: Data(json.utf8)) else {
            return HeldMemoryReview(title: "Held page change", destination: item.target ?? "Unknown page", sections: [], problem: "That held item can't be read.")
        }
        let current = proposal.pageID.flatMap { id in pages.first { $0.id == id } }
        func place(_ section: String?, _ title: String?) -> String {
            (LibrarySection(rawValue: section ?? "").map(\.title) ?? section ?? "?") + " › “" + (title ?? "?") + "”"
        }
        var sections: [Section] = []
        var destination: String
        var problem: String?
        switch AlexandriaAgentWrite.plan(proposal, pages: pages) {
        case .refused(let why): problem = why
        case .write(let plan):
            if plan.append, let page = current, let held = item.pageRevision, page.revision != held {
                problem = "“\(page.title)” has been edited since this was held (revision \(held), now \(page.revision))."
            } else if !plan.append, let base = plan.baseRevision, let page = current, page.revision != base {
                problem = "“\(page.title)” has been edited since this was written (revision \(base), now \(page.revision))."
            }
        }
        let append = proposal.mode?.lowercased() == "append"
        if let page = current {
            let to = place(proposal.section ?? page.section, proposal.title ?? page.title)
            if append {
                destination = "Add to the end of \(place(page.section, page.title)) · page ID \(page.id.uuidString) · held at revision \(item.pageRevision.map(String.init) ?? "?"), page now at revision \(page.revision)"
            } else {
                destination = "Replace all of \(place(page.section, page.title))" + (to == place(page.section, page.title) ? "" : ", saved as \(to)")
                    + " · page ID \(page.id.uuidString) · written against revision \(proposal.baseRevision.map(String.init) ?? "none"), page now at revision \(page.revision)"
            }
        } else if let id = proposal.pageID {
            destination = (append ? "Add to" : "Replace") + " page ID \(id.uuidString), which no longer exists"
        } else {
            destination = "New page \(place(proposal.section, proposal.title?.trimmingCharacters(in: .whitespacesAndNewlines)))"
        }
        let label = append ? "Text added at the end (\(proposal.body.count) characters, complete)" : "Proposed page text (\(proposal.body.count) characters, complete)"
        sections.append(Section(heading: append ? "Addition" : "Proposed text", entries: [Entry(label: label, text: proposal.body.isEmpty ? "(empty)" : proposal.body)]))
        if append, current != nil {
            sections.append(Section(heading: "Rest of the page", entries: [Entry(label: "Everything already on the page stays, above this addition.")]))
        } else if !append, let page = current {
            sections.append(Section(heading: "Text it replaces", entries: [Entry(mark: .removed, label: "Current page text, revision \(page.revision) (\(page.body.count) characters, complete)", text: page.body.isEmpty ? "(empty)" : page.body)]))
        }
        return HeldMemoryReview(title: "Held page change", destination: destination, sections: sections, problem: problem)
    }

    /// An UPDATE_FUTURE proposal against the Future page as it is now: every card Save would
    /// leave, with each changed title, details and completion shown in full beside the old ones;
    /// every removed card in full; the order before and after; and North Stars before and after.
    static func future(_ item: HeldMemoryWrite, project: Project?) -> HeldMemoryReview {
        guard let json = item.proposal, let proposal = FutureProposalPlan.decode(json) else {
            return HeldMemoryReview(title: "Held Future change", destination: "Future", sections: [], problem: "That held item can't be read.")
        }
        let plan = FutureProposalPlan(json, project: project)
        let page = (project?.library ?? []).first { $0.id == proposal.pageID }
        var problem: String?
        if plan == nil { problem = page == nil ? "That Future page no longer exists." : FutureProposalPlan.invalid }
        else if let page, page.revision != proposal.baseRevision {
            problem = "Future has been edited since this was written (revision \(proposal.baseRevision), now \(page.revision))."
        }
        let destination = page.map { "\(LibrarySection(rawValue: $0.section)?.title ?? $0.section) › “\($0.title)” · page ID \($0.id.uuidString) · written against revision \(proposal.baseRevision), page now at revision \($0.revision)" }
            ?? "Future page ID \(proposal.pageID.uuidString), which no longer exists"
        let existing = plan?.existing ?? page.flatMap { try? FutureMarkdown.decodePage($0.body) } ?? FuturePage(preamble: "", items: [])
        func status(_ item: FutureItem) -> String { item.completed ? "done" : "open" }
        func details(_ text: String) -> String { text.isEmpty ? "(no details)" : text }
        let before = Dictionary(existing.items.enumerated().map { ($1.id, ($0, $1)) }, uniquingKeysWith: { a, _ in a })
        let keptBefore = existing.items.map(\.id).filter { id in proposal.items.contains { $0.id == id } }
        let keptAfter = proposal.items.map(\.id).filter { before[$0] != nil }

        var cards: [Entry] = []
        for (index, card) in proposal.items.enumerated() {
            let heading = "\(index + 1). [\(card.completed ? "x" : " ")] \(card.title)"
            guard let (oldIndex, old) = before[card.id] else {
                cards.append(Entry(mark: .added, label: heading + " · \(status(card))", text: "Details:\n" + details(card.details))); continue
            }
            var lines: [String] = []
            if old.title != card.title { lines.append("Title was: “\(old.title)”") }
            if old.completed != card.completed { lines.append("Status: \(status(old)) → \(status(card))") }
            if old.details != card.details { lines.append("Details now:\n" + details(card.details) + "\n\nDetails before:\n" + details(old.details)) }
            let moved = keptBefore.firstIndex(of: card.id) != keptAfter.firstIndex(of: card.id)
            if lines.isEmpty {
                cards.append(Entry(mark: moved ? .moved : .same, label: heading + (moved ? " · was \(oldIndex + 1)." : ""), text: "Details:\n" + details(card.details)))
            } else {
                if moved { lines.insert("Position was \(oldIndex + 1).", at: 0) }
                cards.append(Entry(mark: .changed, label: heading, text: lines.joined(separator: "\n")))
            }
        }
        if cards.isEmpty { cards.append(Entry(label: "No cards: Save would leave Future with no cards.")) }
        var sections = [Section(heading: "Cards after Save (\(proposal.items.count), in order)", entries: cards)]

        let removed = existing.items.filter { old in !proposal.items.contains { $0.id == old.id } }
        sections.append(Section(heading: "Removed cards (\(removed.count))", entries: removed.isEmpty ? [Entry(label: "None.")] : removed.map { old in
            Entry(mark: .removed, label: "\(before[old.id].map { "\($0.0 + 1). " } ?? "")[\(old.completed ? "x" : " ")] \(old.title) · \(status(old))", text: "Details:\n" + details(old.details))
        }))

        let order: [Entry]
        if existing.items.map(\.id) == proposal.items.map(\.id) { order = [Entry(label: "Unchanged.")] }
        else {
            func list(_ items: [FutureItem]) -> String { items.isEmpty ? "(none)" : items.enumerated().map { "\($0 + 1). \($1.title)" }.joined(separator: "\n") }
            order = [Entry(label: "Before", text: list(existing.items)), Entry(label: "After", text: list(proposal.items))]
        }
        sections.append(Section(heading: "Order", entries: order))

        let stars = FutureMarkdown.northStars(in: existing.preamble)
        if let proposed = proposal.northStars, proposed.trimmingCharacters(in: .whitespacesAndNewlines) != (stars ?? "") {
            sections.append(Section(heading: "North Stars", entries: [
                Entry(mark: .changed, label: "After", text: proposed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "(empty)" : proposed.trimmingCharacters(in: .whitespacesAndNewlines)),
                Entry(label: "Before", text: stars.map { $0.isEmpty ? "(empty)" : $0 } ?? "(no North Stars section)")]))
        } else {
            sections.append(Section(heading: "North Stars", entries: [Entry(label: "Unchanged." + (stars.map { $0.isEmpty ? "" : " Current:" } ?? " (no North Stars section)"), text: stars ?? "")]))
        }
        sections.append(Section(heading: "Everything else", entries: [Entry(label: "Other text above the cards stays exactly as it is.")]))
        return HeldMemoryReview(title: "Held Future change", destination: destination, sections: sections, problem: problem)
    }
}

extension ConversationStore {
    /// The full review of one held write, against the Project as it is now. nil when it's gone.
    func heldMemoryReview(room id: UUID, messageID: UUID, item itemID: UUID) -> HeldMemoryReview? {
        guard let room = savedConversation(id), let item = room.messages.first(where: { $0.id == messageID })?.heldMemory?.first(where: { $0.id == itemID }) else { return nil }
        let project = room.projectID.flatMap(savedProject)
        switch item.kind {
        case .note: return .note(item, privateRoom: room.focusedAgent != nil)
        case .today: return .today(item)
        case .page: return .page(item, pages: project?.library ?? [])
        case .future: return .future(item, project: project)
        }
    }
}

/// The full review, shown under the held item's compact line. Its Save is the only Save for a
/// page or Future change.
struct HeldMemoryReviewPanel: View {
    let review: HeldMemoryReview
    let saveTitle: String
    let save: () -> Void
    let discard: () -> Void
    let close: () -> Void
    /// The held item's id, naming this review's controls for HeldControlFrames.
    var controlKey: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(review.title).font(.callout.weight(.semibold))
            Text(review.destination).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            if let problem = review.problem {
                Text("Save would be refused: " + problem).font(.caption).foregroundStyle(.orange)
            }
            // No inner scroll area: every line lies in the transcript itself, so nothing can sit
            // unseen below a nested fold (the first real-app check found the end of a review cut
            // off that way). A long change makes a tall reply; the transcript scrolls as usual.
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(review.sections.enumerated()), id: \.offset) { _, section in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(section.heading).font(.caption.weight(.semibold))
                        ForEach(Array(section.entries.enumerated()), id: \.offset) { _, entry in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    if entry.mark != .info {
                                        Text(entry.mark.rawValue).font(.caption2.weight(.semibold)).foregroundStyle(Self.tint(entry.mark))
                                    }
                                    Text(entry.label).font(.caption)
                                }
                                if !entry.text.isEmpty {
                                    Text(entry.text).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                                        .background(RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.08)))
                                }
                            }
                        }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 12) {
                Button(saveTitle, action: save).accessibilityIdentifier("held.review.save")
                    .background { if let controlKey { HeldControlFrame(key: "save:" + controlKey) } }
                Button("Discard", action: discard).accessibilityIdentifier("held.review.discard")
                    .background { if let controlKey { HeldControlFrame(key: "review-discard:" + controlKey) } }
                Button("Close", action: close).buttonStyle(.link).accessibilityIdentifier("held.review.close")
                    .background { if let controlKey { HeldControlFrame(key: "close:" + controlKey) } }
            }.font(.caption)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.35)))
        .accessibilityIdentifier("held.review")
    }
    static func tint(_ mark: HeldMemoryReview.Entry.Mark) -> Color {
        switch mark {
        case .added: return .green
        case .removed: return .red
        case .changed, .moved: return .orange
        case .same, .info: return .secondary
        }
    }
}

/// Where the room goes when a held change's review opens or closes.
///
/// Opening it is Jason asking to read it from the top: following pauses (ScrollIntent.Pause
/// .review, so replies arriving below never pull the room away) and the review's first line
/// is brought to the top of the view. Closing, saving or discarding from inside a review whose
/// top has scrolled away keeps that reply in view instead of leaving the room wherever the
/// shorter content happens to fall. Nothing here resumes following: only Jason's own ways
/// back (Latest, Send, scrolling to the end) do.
enum HeldReviewScroll {
    enum Event: Equatable {
        case opened(item: UUID)
        /// Closed, saved or discarded from the review; `panelTop` is where the review's top sat
        /// in the view when that happened (nil when it was not measured).
        case left(item: UUID, panelTop: CGFloat?)
    }
    struct Request: Equatable {
        let serial: UUID
        let message: UUID
        let event: Event
    }
    /// The review's scroll target inside its reply.
    static func anchor(_ item: UUID) -> String { "held-review-" + item.uuidString }
    /// The end of a reply's list of held changes.
    static func listEndAnchor(_ message: UUID) -> String { "held-list-end-" + message.uuidString }
    /// Where the end of the held list lands after leaving a review: three quarters down the view,
    /// with the lines above it on screen and clear of the floating Latest buttons below.
    static let listEndLanding: CGFloat = 0.75
    /// Waits (ms) between the moves after leaving a review: two moves, then checks that move
    /// again only while the reply is not on screen.
    static let leaveDelays = [30, 120, 250, 500, 900]
    /// The reply's measured row overlaps the view (its held list is near its end, so a reply
    /// whose end is on screen shows it).
    static func replyOnScreen(_ frame: CGRect?, viewport: CGFloat) -> Bool {
        guard let frame, viewport > 0, frame.height > 0 else { return false }
        return frame.maxY > 40 && frame.maxY <= viewport + 1 || (frame.minY < viewport - 40 && frame.maxY > viewport)
    }
    /// Waits (ms) between re-seats of the row being read when replies arrive below it while one
    /// of its reviews is open (the lazy transcript can otherwise move a tall row on re-layout).
    static let arrivalHoldDelays = [40, 120, 260, 500]
    /// The rows that hold an open review, from the open items and the reply each was opened in.
    static func reviewRows(open: Set<UUID>, messageOf: [UUID: UUID]) -> Set<UUID> { Set(open.compactMap { messageOf[$0] }) }
    /// Waits (ms) between the moves that bring an opened review's top to the top of the view:
    /// once it is laid out, and again as the rows around it reach their real heights. Each
    /// move checks the room's scroll ticket first, so Jason's own scrolling stops the rest.
    static let landingDelays = [30, 90, 200, 400]
    /// After leaving a review: bring the end of its reply's held list back into view (clear of the
    /// floating Latest buttons), only when the review's top had scrolled above the view (Jason was
    /// reading further down it, by its Save or Close).
    static func keepsReplyInView(panelTop: CGFloat?) -> Bool { (panelTop ?? 0) < 0 }
}

/// Each open review's frame in the transcript's viewport, for HeldReviewScroll and the
/// private agent-test reports.
struct HeldReviewFrames: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) { value.merge(nextValue()) { $1 } }
}

/// Where each held-change control sits in the transcript's viewport ("review:<item>",
/// "discard:<item>", and inside an open review "save:", "review-discard:", "close:"). Read only by
/// the private agent-test reports, so a check can press the real control.
struct HeldControlFrames: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) { value.merge(nextValue()) { $1 } }
}
struct HeldControlFrame: View {
    let key: String
    var body: some View { GeometryReader { geometry in Color.clear.preference(key: HeldControlFrames.self, value: [key: geometry.frame(in: .named("transcript-viewport"))]) } }
}
