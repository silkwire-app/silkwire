import Foundation
import SwiftUI

// After Forget (Nov 16 memory review): an agent working from context made before the Forget
// must not put the forgotten fact back, through REMEMBER or a line on today's page, whether
// or not the fact ever reached a Today page.
//
// Silkwire cannot recognise a forgotten fact by its words without keeping them, and a word
// fingerprint misses paraphrases and can be guessed for predictable facts. So the check is
// about where a write came from, not what it says. A Forget records only its time and which
// rooms it reaches (MemoryForget). A teammate's reply in a room that holds anything from
// before a Forget reaching it (its transcript, its provider sessions, a request still in
// flight) was written with context that may carry the forgotten fact. Its memory writes have
// no authority to make on their own, so they are held on the reply, with a notice saying why,
// and only the user's Save puts one in. Replies in rooms opened after the Forget work from
// briefings that no longer carry the fact, and save as before.

/// One Forget: when it happened and which rooms it reaches. Never the forgotten words.
struct MemoryForget: Codable, Equatable {
    var at: Date
    /// The one-on-one a private note lived in (only that room ever saw it); nil for a shared note.
    var room: UUID?
    func reaches(_ room: UUID) -> Bool { self.room == nil || self.room == room }
}

/// A memory write held on a reply instead of saved (Message.heldMemory).
struct HeldMemoryWrite: Codable, Equatable, Identifiable {
    /// note: REMEMBER. today: a line for today's page. page: an ordinary Alexandria page
    /// (create, append or replace). future: an UPDATE_FUTURE proposal for the Future page.
    enum Kind: String, Codable { case note, today, page, future }
    var id = UUID()
    var kind: Kind
    /// For a note: its REMEMBER kind (decision, preference, …).
    var noteKind: String?
    /// What the user reviews: the note, the line, the page text to add or save, or a plain
    /// summary of a Future change.
    var text: String
    /// For a page or Future change: what it would do, in a few words ("add to “Decisions”").
    var target: String? = nil
    /// For a page or Future change: the teammate's proposal exactly as written. The user's Save
    /// checks it again against the Project as it is then, under the usual rules.
    var proposal: String? = nil
    /// For an append: the page revision it was held against. Save refuses if the page changed since.
    var pageRevision: Int? = nil
    /// For a page or Future change: the teammate who wrote it, who must still be in the room.
    var agent: String? = nil
}

enum MemoryProvenance {
    /// The Forget whose time precedes something this room's context holds, if any: a message
    /// (with an unknown time, or from before the Forget) in a room the Forget reaches. Such a
    /// room's teammates may be carrying the forgotten fact. Rooms with nothing from before it
    /// (opened afterwards, or empty until then) are clean.
    static func heldBy(_ room: Conversation, forgets: [MemoryForget]?) -> MemoryForget? {
        guard let forgets, !forgets.isEmpty else { return nil }
        return forgets.filter { $0.reaches(room.id) }.sorted { $0.at > $1.at }.first { mark in
            room.messages.contains { ($0.createdAt ?? .distantPast) <= mark.at }
        }
    }
    /// The record a Forget leaves: a private chain reaches only its own one-on-one.
    static func mark(forgetting chain: [MemoryNote], at now: Date) -> MemoryForget {
        let rooms = Set(chain.map(\.privateRoom))
        return MemoryForget(at: now, room: rooms.count == 1 ? rooms.first! : nil)
    }

    static let reason = "written with context from before you forgot a note, so Silkwire can't tell it isn't the forgotten note coming back"
    static func heldNotice(notes: Int, lines: Int, pages: Int = 0, future: Int = 0) -> String {
        var parts: [String] = []
        if notes > 0 { parts.append("\(notes) team note\(notes == 1 ? "" : "s")") }
        if lines > 0 { parts.append("\(lines) line\(lines == 1 ? "" : "s") for today's page") }
        if pages > 0 { parts.append("\(pages) Alexandria page change\(pages == 1 ? "" : "s")") }
        if future > 0 { parts.append("\(future) Future change\(future == 1 ? "" : "s")") }
        let one = notes + lines + pages + future == 1
        return "Held, not saved: " + parts.joined(separator: " and ") + " · " + reason + " · Save \(one ? "it" : "them") yourself if you want \(one ? "it" : "them")"
    }
    /// For an automatic Today line whose room can't be established (no addressing room).
    static let unknownRoomRefusal = "not added: Silkwire couldn't tell which conversation this line came from · add it yourself if you want it"
    static let todayRefusal = "not added: " + reason + " · add it yourself if you want it"
    /// Save on a page or Future change that the user hasn't opened in full.
    static let reviewFirst = "Not saved: open Review to see the whole change first."
    /// Save on a review that no longer matches what Save would write (the page changed meanwhile).
    static let reviewChanged = "Not saved: this change reads differently now. The review has been refreshed; check it again."
}

extension ConversationStore {
    /// Whether automatic memory writes from `room` are held (MemoryProvenance.heldBy).
    func memoryWritesHeld(room id: UUID?, project projectID: UUID?) -> Bool {
        guard let id, let room = savedConversation(id) else { return true }
        return MemoryProvenance.heldBy(room, forgets: projectID.flatMap(savedProject)?.memoryForgets) != nil
    }
    /// The user's Save on a held write: it goes in as if the teammate's write had been allowed,
    /// under the same rules (one-on-one notes stay private, corrected words are refused, today's
    /// line is signed by the user, who chose it). Returns nil on success, or why it wasn't saved.
    ///
    /// `reviewed` is the full review the user had in front of them (heldMemoryReview). A page or
    /// Future change is saved only with one, and only if the change, worked out again now, reads
    /// exactly the same: Save never approves words the user wasn't shown.
    @discardableResult func saveHeldMemory(room id: UUID, messageID: UUID, item itemID: UUID, reviewed: HeldMemoryReview? = nil) -> String? {
        guard let room = savedConversation(id), let projectID = room.projectID, let project = savedProject(projectID),
              let message = room.messages.first(where: { $0.id == messageID }),
              let item = message.heldMemory?.first(where: { $0.id == itemID }) else { return "That held item is no longer there." }
        if !HeldMemoryReview.compactIsComplete(item) {
            guard let reviewed else { return MemoryProvenance.reviewFirst }
            guard reviewed == heldMemoryReview(room: id, messageID: messageID, item: itemID) else { return MemoryProvenance.reviewChanged }
        }
        switch item.kind {
        case .note:
            let scope: UUID? = room.focusedAgent == nil ? nil : id
            let existing = project.memory ?? []
            if SharedMemoryCorrection.isCorrectedText(item.text, scope: scope, in: existing) { return "Not saved: you corrected it earlier · see Settings › Memory" }
            let kind = TeamMemory.kinds.contains(item.noteKind ?? "") ? item.noteKind! : "done"
            if !existing.contains(where: { !$0.isOutdated && $0.visible(in: id) && $0.kind == kind && $0.text.caseInsensitiveCompare(item.text) == .orderedSame }) {
                let note = MemoryNote(kind: kind, text: item.text, author: message.author, privateRoom: scope)
                let before = project.memory
                guard updateProject(projectID, { $0.memory = TeamMemory.merge($0.memory ?? [], adding: [note]) }) else { return "Not saved: the Project couldn't be updated." }
                guard refreshProjectMemory(room: id, project: projectID, adding: note.isPrivate ? [] : [note], sourceRequest: message.requestId) else {
                    _ = updateProject(projectID) { $0.memory = before }
                    return storageError ?? "Not saved: the Project's memory couldn't be written."
                }
                // memory-part2: a held decision saved now is checked like any other new one.
                askMemoryQuestions(saved: [note.id], projectID: projectID, room: id)
            }
        case .today:
            switch addToDailyPage(item.text, project: projectID, author: ReplyScroll.userAuthor) {
            case .saved, .unchanged: break
            case .invalid(let why): return why
            default: return "Not added to today's page."
            }
        case .page, .future:
            // Checked again now, exactly as the teammate's write would be: the teammate is still in
            // this room, the target still exists and takes this change, and its revision is the
            // one the proposal was written against. The edit stays the teammate's.
            guard let proposal = item.proposal, let agent = item.agent else { return "That held item can't be read." }
            guard !RemoteTeammatePolicy.isRemote(agent), participants(in: room, project: project).contains(agent) else {
                return "Not saved: that teammate is no longer in this conversation."
            }
            if let why = item.kind == .page ? saveHeldAlexandriaWrite(proposal, appendRevision: item.pageRevision, project: projectID, author: message.author)
                                            : saveHeldFutureProposal(proposal, project: projectID, author: message.author) { return why }
        }
        let done: String
        switch item.kind {
        case .note: done = "Saved by you"
        case .today: done = "Added to today's page by you"
        case .page: done = "Saved to Alexandria by you"
        case .future: done = "Saved to Future by you"
        }
        dropHeld(room: id, messageID: messageID, item: itemID, note: done)
        return nil
    }
    /// The user's Discard on a held write: it is dropped from the reply.
    func discardHeldMemory(room id: UUID, messageID: UUID, item itemID: UUID) {
        dropHeld(room: id, messageID: messageID, item: itemID, note: nil)
    }
    private func dropHeld(room id: UUID, messageID: UUID, item itemID: UUID, note: String?) {
        updateConversation(id) { room in
            guard let m = room.messages.firstIndex(where: { $0.id == messageID }) else { return }
            room.messages[m].heldMemory?.removeAll { $0.id == itemID }
            if room.messages[m].heldMemory?.isEmpty == true { room.messages[m].heldMemory = nil }
            if let note { room.messages[m].detail = (room.messages[m].detail.map { $0 + " · " } ?? "") + note }
        }
        saveSoon()
    }
}

/// The user's choices on a held write. `review` works out the full change as it stands now;
/// `save` takes the review the user saw (nil for a note or line shown whole in its line).
struct HeldMemoryActions {
    var save: (UUID, HeldMemoryReview?) -> String?
    var discard: (UUID) -> Void
    var review: (UUID) -> HeldMemoryReview?
    /// A review opened or was left (HeldReviewScroll): the room decides where to scroll.
    var scroll: (HeldReviewScroll.Event) -> Void = { _ in }
    /// Where each open review's top sits in the room's view, as last measured.
    var reviewTop: (UUID) -> CGFloat? = { _ in nil }
    /// The room's record of which reviews are open (RoomUI.heldReviews). Kept by the room, not
    /// the row: the lazy transcript may let a tall reply's row go and make it again while
    /// replies arrive, and a review must not close on its own when that happens.
    var book: HeldReviewBook? = nil
}
/// Which held changes' reviews are open, and the review each one is showing. Save sends that
/// review and the store refuses it unless it still matches the change as it is now, so a review
/// kept here across redraws can never approve something different from what it shows.
@Observable final class HeldReviewBook {
    var open: [UUID: HeldMemoryReview] = [:]
}
/// Held writes under a reply: each with a compact line, and either Save beside it (a note or a
/// line, shown whole) or Review, which opens the complete change with its Save inside.
struct HeldMemoryList: View {
    let items: [HeldMemoryWrite]
    let actions: HeldMemoryActions
    @State private var problem: String?
    /// Used only where no room keeps the book (nothing in the app today).
    @State private var ownBook = HeldReviewBook()
    private var book: HeldReviewBook { actions.book ?? ownBook }
    var body: some View {
        let open = book.open
        VStack(alignment: .leading, spacing: 4) {
            ForEach(items) { item in
              VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(Self.label(item))
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    if HeldMemoryReview.compactIsComplete(item) {
                        Button(Self.saveTitle(item.kind)) { problem = actions.save(item.id, nil) }
                            .buttonStyle(.link).font(.caption).accessibilityIdentifier("held.save")
                    } else {
                        Button(open[item.id] == nil ? Self.reviewTitle : Self.hideTitle) { toggle(item.id) }
                            .buttonStyle(.link).font(.caption).accessibilityIdentifier("held.review.open")
                            .background(HeldControlFrame(key: "review:" + item.id.uuidString))
                    }
                    Button("Discard") { discard(item.id) }.buttonStyle(.link).font(.caption).accessibilityIdentifier("held.discard")
                        .background(HeldControlFrame(key: "discard:" + item.id.uuidString))
                }
                if let review = open[item.id] {
                    HeldMemoryReviewPanel(review: review, saveTitle: Self.saveTitle(item.kind),
                                          save: { save(item.id, review) }, discard: { discard(item.id, fromReview: true) }, close: { close(item.id) }, controlKey: item.id.uuidString)
                        .background(GeometryReader { geometry in Color.clear.preference(key: HeldReviewFrames.self, value: [item.id: geometry.frame(in: .named("transcript-viewport"))]) })
                }
              }
              // The item's line and its review: an opened review lands with this line at the top,
              // so its title, Hide review and Discard are on screen above the first line of the change.
              .id(HeldReviewScroll.anchor(item.id))
            }
            if let problem { Text(problem).font(.caption).foregroundStyle(.orange) }
            if let endAnchor { Color.clear.frame(height: 0).id(endAnchor) }
        }
    }
    /// The scroll target at the end of this list (HeldReviewScroll.listEndAnchor), when the room gives one.
    var endAnchor: String? = nil
    private func toggle(_ id: UUID) {
        if book.open[id] != nil { book.open[id] = nil; return }
        book.open[id] = actions.review(id); problem = book.open[id] == nil ? "That held item is no longer there." : nil
        // Opening a review starts it at its first line (HeldReviewScroll).
        if book.open[id] != nil { actions.scroll(.opened(item: id)) }
    }
    private func save(_ id: UUID, _ review: HeldMemoryReview) {
        let top = actions.reviewTop(id)
        problem = actions.save(id, review)
        if problem == nil { book.open[id] = nil; actions.scroll(.left(item: id, panelTop: top)) }
        // Refused because the change reads differently now: show the change as it is now, from its top.
        else if problem == MemoryProvenance.reviewChanged { book.open[id] = actions.review(id); if book.open[id] != nil { actions.scroll(.opened(item: id)) } }
    }
    private func close(_ id: UUID) {
        let top = actions.reviewTop(id)
        book.open[id] = nil; actions.scroll(.left(item: id, panelTop: top))
    }
    /// A refusal shown for an item goes with it.
    private func discard(_ id: UUID, fromReview: Bool = false) {
        let top = fromReview ? actions.reviewTop(id) : nil
        actions.discard(id); book.open[id] = nil; problem = nil
        if fromReview { actions.scroll(.left(item: id, panelTop: top)) }
    }
    static let reviewTitle = "Review…"
    static let hideTitle = "Hide review"
    static let previewLimit = 600
    static func label(_ item: HeldMemoryWrite) -> String {
        let text = item.text.count > previewLimit ? String(item.text.prefix(previewLimit)) + "…" : item.text
        switch item.kind {
        case .note: return "Held note" + (item.noteKind.map { " (\($0))" } ?? "") + ": " + text
        case .today: return "Held line for today: " + text
        case .page: return "Held page change" + (item.target.map { " (\($0))" } ?? "") + ": " + text
        case .future: return "Held Future change: " + text
        }
    }
    static func saveTitle(_ kind: HeldMemoryWrite.Kind) -> String {
        switch kind {
        case .note: return "Save note"
        case .today: return "Add to today"
        case .page: return "Save page"
        case .future: return "Save to Future"
        }
    }
}
