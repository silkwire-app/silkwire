import AppKit
import SwiftUI

/// Share a message, or one code block from it, with a teammate (Polish 3, Jason Nov 30).
///
/// The share icon beside Copy opens a small picker of teammates. Each one shows the room the
/// share lands in: their own one-on-one room in this Project, or, for a teammate without one
/// (Hedy), an explicit "Share in <team room>". The share lands as a labeled quote in that
/// room's composer. It is never sent: only the user's own Send sends it. A draft already in
/// that composer is never replaced; the quote goes after it.
enum MessageShare {
    enum Kind: Equatable { case message, code }

    /// What is shared and where it came from, for the quote's label.
    struct Piece: Equatable {
        var kind: Kind
        var text: String
        var author: String
        var roomTitle: String
        var at: Date?
    }

    /// Where a teammate's share lands.
    struct Destination: Identifiable, Equatable {
        var agent: String
        var name: String
        /// nil: they are in no room of this Project, so there is nowhere to put it.
        var room: UUID?
        var roomTitle: String
        /// True for the teammate's own one-on-one room; false for a team room they're in.
        var ownRoom: Bool
        var id: String { agent }
        /// What the picker says under the teammate's name.
        var line: String {
            guard room != nil else { return "No room with \(name) in this Project" }
            return ownRoom ? "In " + roomTitle : "Share in " + roomTitle
        }
    }

    /// The teammates a share can go to, in the app's usual teammate order, each with the room it
    /// would land in. `team` is the Project's teammates; remote teammates (Hedy) appear when
    /// they are in one of this Project's rooms.
    static func destinations(rooms: [Conversation], project: UUID?, current: UUID?, team: [String],
                             order: [String], names: [String: String], knownRemote: Set<String>) -> [Destination] {
        let open = rooms.filter { $0.projectID == project && !$0.archived }
        let remote = Set(open.flatMap { ($0.remoteParticipants ?? []) + [$0.focusedAgent].compactMap { $0 } })
            .filter { RemoteTeammatePolicy.isRemote($0) && knownRemote.contains($0) }
        let local = team.filter { !RemoteTeammatePolicy.isRemote($0) }
        let wanted = Set(local).union(remote)
        let ordered = order.filter(wanted.contains) + wanted.subtracting(order).sorted()
        return ordered.map { agent in
            let name = names[agent] ?? agent
            if let own = open.filter({ $0.focusedAgent == agent }).max(by: { $0.updatedAt < $1.updatedAt }) {
                return Destination(agent: agent, name: name, room: own.id, roomTitle: own.title, ownRoom: true)
            }
            // Team rooms they're in. The room being read comes first, then the one called
            // Collaboration, then the most recently used.
            let shared = open.filter { $0.focusedAgent == nil && inRoom(agent, $0, team: team, knownRemote: knownRemote) }
            let pick = shared.first { $0.id == current }
                ?? shared.filter { $0.title.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("Collaboration") == .orderedSame }.max { $0.updatedAt < $1.updatedAt }
                ?? shared.max { $0.updatedAt < $1.updatedAt }
            return Destination(agent: agent, name: name, room: pick?.id, roomTitle: pick?.title ?? "", ownRoom: false)
        }
    }

    /// Whether a teammate is in a team room, by the room roster's rules (RemoteTeammatePolicy.roster):
    /// a Project teammate unless the room lists its members; a remote teammate only where the
    /// room names them.
    static func inRoom(_ agent: String, _ room: Conversation, team: [String], knownRemote: Set<String>) -> Bool {
        let listed = room.roomMembers.map { $0.contains(agent) } ?? true
        if RemoteTeammatePolicy.isRemote(agent) { return knownRemote.contains(agent) && (room.remoteParticipants ?? []).contains(agent) && listed }
        return team.contains(agent) && listed
    }

    /// The labeled quote put in the composer. A message is quoted line by line; a code block
    /// keeps its exact text and indentation inside a fence long enough not to be closed by it.
    static func quote(_ piece: Piece) -> String {
        let when = piece.at.map { " (" + $0.formatted(date: .abbreviated, time: .shortened) + ")" } ?? ""
        let source = piece.author + " in " + piece.roomTitle + when
        switch piece.kind {
        case .message:
            let lines = piece.text.trimmingCharacters(in: .newlines).components(separatedBy: "\n")
            return "Quoting " + source + ":\n" + lines.map { $0.isEmpty ? ">" : "> " + $0 }.joined(separator: "\n")
        case .code:
            var fence = "```"
            while piece.text.contains(fence) { fence += "`" }
            return "Code from " + source + ":\n" + fence + "\n" + piece.text + "\n" + fence
        }
    }

    /// The composer text after a share: the quote alone in an empty composer, otherwise after
    /// the draft with a blank line between. The draft itself is never changed. Ends with a blank
    /// line so the user can write under the quote.
    static func appended(_ quote: String, to draft: String) -> String {
        let kept = draft.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        return (kept.isEmpty ? "" : kept + "\n\n") + quote + "\n\n"
    }

    enum Outcome: Equatable {
        /// The quote is the composer's only text.
        case placed
        /// The quote went after a draft that was already there.
        case afterDraft
        /// The same quote already ends that composer's text (a second click); nothing added.
        case alreadyThere
        /// Nothing was added.
        case refused(String)
        /// Added, but that room couldn't be opened yet (a reply still running here).
        case addedNotOpened(String)
    }
}

/// What a transcript row needs to offer Share. Holds IDs and closures, never a room.
struct MessageShareContext: Equatable {
    let room: UUID
    let message: UUID
    var author: String
    var at: Date?
    var destinations: () -> [MessageShare.Destination]
    var share: (MessageShare.Destination, MessageShare.Piece) -> Void
    var roomTitle: () -> String
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.room == rhs.room && lhs.message == rhs.message && lhs.author == rhs.author && lhs.at == rhs.at }
}

private struct MessageShareKey: EnvironmentKey { static let defaultValue: MessageShareContext? = nil }
extension EnvironmentValues {
    /// Set on a chat message's text so its code blocks can offer Share too. nil elsewhere
    /// (Alexandria pages, search results).
    var messageShare: MessageShareContext? {
        get { self[MessageShareKey.self] }
        set { self[MessageShareKey.self] = newValue }
    }
}

/// A code block's Share, shown only inside a chat message (the row sets `messageShare`).
struct CodeBlockShare: View {
    let text: String
    @Environment(\.messageShare) private var share
    var body: some View {
        if let share { MessageShareButton(kind: .code, text: text, context: share) }
    }
}

/// The share icon (a box with an arrow) and its teammate picker.
struct MessageShareButton: View {
    let kind: MessageShare.Kind
    let text: String
    let context: MessageShareContext
    @State private var open = false
    @State private var choices: [MessageShare.Destination] = []
    private var what: String { kind == .code ? "code" : "message" }
    var body: some View {
        Button { choices = context.destinations(); open = true } label: { Image(systemName: "square.and.arrow.up") }
            .font(.caption).buttonStyle(.borderless).foregroundStyle(.secondary)
            .help("Share this \(what) with a teammate")
            .accessibilityLabel(kind == .code ? "Share code" : "Share message")
            .popover(isPresented: $open, arrowEdge: .trailing) { picker }
    }
    private var picker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(kind == .code ? "Share code with" : "Share message with").font(.headline)
            Text("It lands as a quote in that room's writing box. Nothing is sent until you press Send.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if choices.isEmpty { Text("No teammates in this Project yet.").font(.callout).foregroundStyle(.secondary) }
            ForEach(choices) { choice in
                Button {
                    open = false
                    context.share(choice, MessageShare.Piece(kind: kind, text: text, author: context.author, roomTitle: context.roomTitle(), at: context.at))
                } label: {
                    HStack(spacing: 9) {
                        InitialCircle(name: choice.name, size: 22)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(choice.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(SilkwireTheme.identity(choice.name))
                            Text(choice.line).font(.caption).foregroundStyle(choice.ownRoom ? Color.secondary : SilkwireTheme.accent)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "arrow.right").font(.caption).foregroundStyle(.tertiary)
                    }.padding(.vertical, 5).padding(.horizontal, 6).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(choice.room == nil)
                .accessibilityLabel(choice.name + ". " + choice.line)
            }
        }.padding(14).frame(width: 300)
    }
}

extension ConversationStore {
    /// The picker's teammates for a message in `source`, from the rooms as they are now.
    func shareDestinations(from source: UUID) -> [MessageShare.Destination] {
        let rooms = [conversation] + conversations.filter { $0.id != conversation.id }
        let projectID = (rooms.first { $0.id == source } ?? conversation).projectID
        let team = projects.first { $0.id == projectID }.map(Self.liveTeam) ?? []
        return MessageShare.destinations(rooms: rooms, project: projectID, current: source, team: team.filter { agents.contains($0) || RemoteTeammatePolicy.isRemote($0) },
                                         order: agents, names: names, knownRemote: Set(RemoteOpenClawCatalog.records.map(\.agent)))
    }

    /// Puts the labeled quote in the destination room's composer and opens that room. Never
    /// sends, never replaces a draft (MessageShare.appended).
    @discardableResult func shareToComposer(_ piece: MessageShare.Piece, to destination: MessageShare.Destination) -> MessageShare.Outcome {
        guard let id = destination.room else { return .refused("\(destination.name) isn't in a room in this Project yet.") }
        guard storageError == nil else { return .refused("Nothing was added: the library can't save right now.") }
        // Typing not yet committed belongs to its room before anything is added after it.
        composerFlush?()
        paneComposerFlush?(id)
        guard let target = savedConversation(id), !target.archived else { return .refused("That room isn't available.") }
        let quote = MessageShare.quote(piece)
        let held = target.draft
        let outcome: MessageShare.Outcome
        if held.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(quote) { outcome = .alreadyThere }
        else {
            outcome = held.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .placed : .afterDraft
            setDraft(MessageShare.appended(quote, to: held), for: id)
            scheduleSave()
        }
        if conversation.id != id, !selectConversation(id) {
            let reason = roomSwitchNotice ?? "Finish or stop the current reply before opening another room."
            status = "Added to \(destination.roomTitle)'s writing box. " + reason
            return .addedNotOpened(reason)
        }
        if outcome == .afterDraft { status = "Added after your draft in \(destination.roomTitle). Nothing was sent." }
        return outcome
    }
}

/// After a share: the keyboard goes to that room's writing box, at the end of its text.
@MainActor enum MessageShareFocus {
    static func land(in room: UUID, attempts: Int = 8) {
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        if let field = ComposerFocus.field(for: room, in: window), ComposerFocus.focus(room, in: window) {
            let end = NSRange(location: (field.string as NSString).length, length: 0)
            field.setSelectedRange(end); field.scrollRangeToVisible(end)
            if attempts > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { settle(field, room: room, attempts: min(attempts - 1, 4)) } }
            return
        }
        guard attempts > 0 else { return }
        // The room's column may only be laid out in the next pass.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { land(in: room, attempts: attempts - 1) }
    }
    /// The writing box takes the room's new text a moment after the store does; keep the caret at its end.
    private static func settle(_ field: NSTextView, room: UUID, attempts: Int) {
        guard field.window != nil, ComposerFocus.room(of: field) == room else { land(in: room, attempts: attempts); return }
        let end = NSRange(location: (field.string as NSString).length, length: 0)
        if field.selectedRange() != end, field.window?.firstResponder === field, field.selectedRange().location < end.location {
            field.setSelectedRange(end); field.scrollRangeToVisible(end)
        }
        if attempts > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { settle(field, room: room, attempts: attempts - 1) } }
    }
}

/// The row's Share: put the quote in place, say what happened, and hand the keyboard to that
/// room's writing box when it opened.
@MainActor enum MessageShareAction {
    static func run(_ store: ConversationStore, _ destination: MessageShare.Destination, _ piece: MessageShare.Piece) {
        let outcome = store.shareToComposer(piece, to: destination)
        switch outcome {
        case .refused(let reason): store.status = reason
        case .addedNotOpened: break
        case .placed, .afterDraft, .alreadyThere: if let room = destination.room { MessageShareFocus.land(in: room) }
        }
    }
}
