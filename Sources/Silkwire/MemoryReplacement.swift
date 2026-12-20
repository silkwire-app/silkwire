import Foundation

/// Which app a saved rule is about. A Staging rule never replaces a stable-app rule (Jason, Nov 26).
enum MemoryScope: String, Codable, CaseIterable {
    case staging, stable, general
    var label: String {
        switch self {
        // Inside Silkwire Beta the app a person uses is Silkwire itself.
        case .staging: return AppEdition.isBeta ? "Silkwire" : "Staging"
        case .stable: return AppEdition.isBeta ? "another Silkwire app" : "the stable app"
        case .general: return AppEdition.isBeta ? "every Silkwire app (general)" : "both apps (general)"
        }
    }
    /// The word a teammate writes for appliesTo. Inside Beta: this (Silkwire itself), other, general;
    /// stored the same as Staging's staging, stable, general (beta job 1, test 5).
    var promptWord: String {
        guard AppEdition.isBeta else { return rawValue }
        switch self { case .staging: return "this"; case .stable: return "other"; case .general: return "general" }
    }
    static var promptChoices: String { allCases.map(\.promptWord).joined(separator: "|") }
    static func fromPrompt(_ raw: String) -> MemoryScope? {
        MemoryScope(rawValue: raw) ?? allCases.first { $0.promptWord == raw }
    }
}

/// The user's own message a note records, found through room search. `room` is the live room;
/// the message may sit in one of its condensed (archived) parts.
struct MessageCitation: Codable, Equatable {
    var room: UUID
    var message: UUID
    var saidAt: Date?
    /// A short quote of the user's words, shown in Settings.
    var quote: String
}

/// Kept on the older note when the user confirms a teammate's proposal to replace it.
struct MemoryReplacementRecord: Codable, Equatable {
    /// The newer note.
    var by: UUID
    /// The teammate who asked for it.
    var teammate: String
    var at: Date
    /// The room the request came from.
    var room: UUID
    /// Set when the user undid it in Settings › Memory. The record stays, so the list keeps it.
    var undoneAt: Date? = nil
    /// The user edited the teammate's wording before confirming, so the new note is the user's words.
    var editedByUser: Bool? = nil
    /// The scope was unclear and the user picked it.
    var scopeChosenByUser: Bool? = nil
}

/// A teammate's request to retire a saved note in favour of the user's newer explicit decision.
struct MemoryReplacementRequest: Sendable, Equatable {
    var noteID: String
    var text: String
    var messageID: String
    var appliesTo: String?
    var kind: String?
}

/// A teammate's replacement waiting for the user (round 2, Nov 26): nothing changes until the
/// user confirms it in Settings › Memory. The old note keeps guiding teammates meanwhile.
struct MemoryReplacementProposal: Codable, Identifiable, Equatable {
    var id = UUID()
    /// The saved note it would replace.
    var oldNote: UUID
    /// The teammate's proposed wording: never shown or sent as the user's decision.
    var text: String
    var kind: String
    var citation: MessageCitation
    /// The scope the teammate named, if it did. A teammate's claim, not certainty.
    var teammateScope: MemoryScope?
    var teammate: String
    var at: Date
    /// The room the request came from.
    var room: UUID
    /// The one-on-one it came from; nil for a team room.
    var privateRoom: UUID?
}

/// Teammates propose replacing outdated notes only with the user's own cited words, only within
/// the same scope, and a one-on-one never reaches shared memory. Only the user's Confirm retires
/// a note. Works on value copies, so a refused request leaves the Project exactly as it was.
enum MemoryReplacement {
    static let action = "memory_replace"
    static let quoteLimit = 240
    static let allowedKeys: Set<String> = ["action", "noteId", "text", "messageId", "appliesTo", "kind"]
    static var capabilities: String { "PROPOSE REPLACING AN OUTDATED NOTE: When \(UserIdentity.prompt) has explicitly decided something newer that contradicts a saved team note, first find his message with room_search, then respond ONLY with <<READ_PROJECT {\"action\":\"\(action)\",\"noteId\":\"the saved note's id\",\"text\":\"one sentence recording \(UserIdentity.possessive()) newer decision\",\"messageId\":\"\(UserIdentity.possessive()) message id from room_search\",\"appliesTo\":\"\(MemoryScope.promptChoices)\"}>>. Silkwire checks that the message is \(UserIdentity.possessive()) own, in this room's history, and newer than the note, and that both are about the same app: \(AppEdition.isBeta ? "a rule about Silkwire never replaces one about another Silkwire app" : "a Staging rule never replaces a stable-app rule"). This only PROPOSES the change: the old note stays current and keeps reaching teammates until \(UserIdentity.prompt) confirms, edits or rejects it in Settings › Memory, and your sentence is shown to him as your wording, not his. In a one-on-one you can only propose replacing notes private to it. Never propose on your own judgment, a teammate's words or disagreement: only \(UserIdentity.possessive()) explicit, cited words. One request per response; shares the six-request budget. A new REMEMBER decision that replaces an earlier saved note can say so with \"replaces\":\"that note's id\": Silkwire asks \(UserIdentity.prompt) once, and the earlier note stays current until \(UserIdentity.prompt) says yes." }
    /// What a confirmed replacement in a teammate's words is called everywhere. Never "User's decision".
    static let teammateWordingLabel = "Teammate's wording, confirmed by the user"

    /// The scope a note's words name for certain: exactly one app. Neither or both: nil, never a guess.
    static func explicitScope(_ text: String) -> MemoryScope? {
        let lower = text.lowercased()
        let staging = lower.contains("staging")
        let stable = lower.range(of: #"\bstable\b"#, options: .regularExpression) != nil
            || ["working app", "working silkwire", "silkwire dev", "production app"].contains { lower.contains($0) }
        switch (staging, stable) {
        case (true, false): return .staging
        case (false, true): return .stable
        default: return nil
        }
    }
    /// A saved note's certain scope: stated when it was saved or confirmed, or named by its words.
    static func scope(of note: MemoryNote) -> MemoryScope? { note.appliesTo ?? explicitScope(note.text) }
    /// The scope both notes certainly share, or nil when either can't be determined for certain.
    static func certainScope(old: MemoryNote, text: String) -> MemoryScope? {
        guard let a = scope(of: old), let b = explicitScope(text), a == b else { return nil }
        return a
    }
    /// The scopes the user may pick when the scope is unclear: never one that contradicts a scope
    /// either note names for certain. The teammate's appliesTo is only a hint; the user decides.
    static func scopeChoices(old: MemoryNote, text: String) -> [MemoryScope] {
        let known = Set([scope(of: old), explicitScope(text)].compactMap { $0 })
        guard known.count <= 1 else { return [] }
        return known.isEmpty ? MemoryScope.allCases : Array(known)
    }
    /// Refuses when anything known disagrees: the old note, the new words, the teammate's appliesTo.
    static func checkScopes(old: MemoryNote, text: String, teammate: MemoryScope?, chosen: MemoryScope? = nil, nothing: String) throws {
        let named: [(MemoryScope?, String)] = [(scope(of: old), "the saved note is about"), (explicitScope(text), "the newer decision is about"), (teammate, "the teammate said it is about"), (chosen, "you picked")]
        let known = named.compactMap { pair in pair.0.map { ($0, pair.1) } }
        if let first = known.first, let other = known.first(where: { $0.0 != first.0 }) {
            throw nativeFailure("Different scope: \(first.1) \(first.0.label) and \(other.1) \(other.0.label). \(AppEdition.isBeta ? "A rule about Silkwire never replaces one about another Silkwire app" : "A Staging rule never replaces a stable-app rule"), or the other way round. \(nothing)")
        }
    }

    /// A short, single-line quote with protocol markers defanged.
    static func quote(_ text: String, limit: Int = quoteLimit) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return limitedUTF16(RoomHistorySearch.defang(line), to: limit)
    }

    /// The note's added block on its shared page: names and links the replacement. Contains the
    /// superseded status line, so the page reads as outdated everywhere (ProjectMemory.isOutdated).
    static func replacedBlock(replacement: MemoryNote, teammate: String, at: Date) -> String {
        let words = replacement.text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return "\n\nReplaced by: [" + words + "](" + Alexandria.pageLink(id: replacement.id) + ")"
            + "\nReplaced at " + ISO8601DateFormatter().string(from: at) + ": proposed by " + MemoryNames.label(teammate) + " citing the user's message, confirmed by the user in Settings › Memory, where the user can undo it."
            + "\n" + ProjectMemory.outdatedMarker
    }
    static let undoneBlock = "\n\nUndone: the user undid this replacement in Settings › Memory; the note it replaced is current again.\n" + ProjectMemory.outdatedMarker

    struct Proposed {
        var project: Project
        var proposal: MemoryReplacementProposal
        var result: [String: Any]
    }
    struct Applied {
        var project: Project
        var old: MemoryNote
        var note: MemoryNote
    }

    /// The old note's own checks, at proposal time and again at Confirm.
    private static func replaceable(_ old: MemoryNote, in project: Project, privateRoom: UUID?, nothing: String) throws {
        guard !old.isOutdated else { throw nativeFailure("That note is already outdated or replaced. \(nothing)") }
        guard !SharedMemoryCorrection.isLinked(old, in: project.memory ?? []) else {
            throw nativeFailure("That note is part of the user's own correction in Settings. Only the user changes it. \(nothing)")
        }
        // Privacy: a one-on-one's decision retires only that one-on-one's own notes.
        guard old.privateRoom == privateRoom else {
            throw nativeFailure(privateRoom != nil
                ? "A decision from this one-on-one can only replace notes private to it. That note is shared with the team, so it stays as it is. \(nothing)"
                : "No saved note with that noteId is visible in this room. \(nothing)")
        }
    }
    private static func cleaned(_ text: String, old: MemoryNote, nothing: String) throws -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
        guard !text.isEmpty, text.utf16.count <= TeamMemory.noteLimit, text.caseInsensitiveCompare(old.text) != .orderedSame else {
            throw nativeFailure("Give the newer decision as one different sentence of 1–500 characters. \(nothing)")
        }
        return text
    }

    /// A teammate's request becomes a pending proposal. Nothing about the old note changes.
    /// `history`: the room itself first, then its condensed parts (ConversationStore.roomHistoryChain).
    static func propose(to project: Project, request: MemoryReplacementRequest, actor: String, history: [Conversation], now: Date = Date()) throws -> Proposed {
        let nothing = "Nothing was proposed."
        guard let room = history.first, room.projectID == project.id else { throw nativeFailure("This room's Project is not available. \(nothing)") }
        let oneOnOne = room.focusedAgent != nil
        // A note this room can't see gets the same answer as a missing one: nothing about it leaks.
        guard let oldID = UUID(uuidString: request.noteID.trimmingCharacters(in: .whitespaces)),
              let old = project.memory?.first(where: { $0.id == oldID && $0.visible(in: room.id) }) else {
            throw nativeFailure("No saved note with that noteId is visible in this room. \(nothing)")
        }
        try replaceable(old, in: project, privateRoom: oneOnOne ? room.id : nil, nothing: nothing)
        guard !(project.memoryProposals ?? []).contains(where: { $0.oldNote == old.id }) else {
            throw nativeFailure("A replacement for that note is already waiting for \(UserIdentity.prompt) in Settings › Memory. \(nothing)")
        }
        // The cited message: Jason's own, in this room's saved history, and newer than the note.
        guard let messageID = UUID(uuidString: request.messageID.trimmingCharacters(in: .whitespaces)),
              let message = history.lazy.flatMap(\.messages).first(where: { $0.id == messageID }) else {
            throw nativeFailure("Cite \(UserIdentity.possessive()) message by the messageId room_search returned. That message is not in this room's history. \(nothing)")
        }
        guard message.author == ReplyScroll.userAuthor else {
            throw nativeFailure("That message is not \(UserIdentity.possessive()). Only \(UserIdentity.possessive()) own explicit words can replace a note. \(nothing)")
        }
        guard let said = message.createdAt, said > old.createdAt else {
            throw nativeFailure("That message is not newer than the note. Only a newer decision of \(UserIdentity.possessive()) can replace it. \(nothing)")
        }
        let text = try cleaned(request.text, old: old, nothing: nothing)
        let teammateScope: MemoryScope?
        if let raw = request.appliesTo?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty {
            guard let value = MemoryScope.fromPrompt(raw) else { throw nativeFailure("appliesTo must be \(MemoryScope.allCases.map(\.promptWord).joined(separator: ", ")). \(nothing)") }
            teammateScope = value
        } else { teammateScope = nil }
        try checkScopes(old: old, text: text, teammate: teammateScope, nothing: nothing)
        let kind = request.kind.map { $0.lowercased() }.flatMap { ["decision", "preference"].contains($0) ? $0 : nil }
            ?? (["decision", "preference"].contains(old.kind) ? old.kind : "decision")
        let proposal = MemoryReplacementProposal(oldNote: old.id, text: text, kind: kind,
                                                 citation: MessageCitation(room: room.id, message: message.id, saidAt: said, quote: quote(message.text)),
                                                 teammateScope: teammateScope, teammate: actor, at: now, room: room.id, privateRoom: oneOnOne ? room.id : nil)
        var updated = project
        updated.memoryProposals = (updated.memoryProposals ?? []) + [proposal]
        let certain = certainScope(old: old, text: text)
        let result: [String: Any] = [
            "action": action, "state": "proposed", "proposalId": proposal.id.uuidString, "oldNoteId": old.id.uuidString,
            "scope": certain?.rawValue ?? "unclear", "private": oneOnOne, "citedMessageId": message.id.uuidString,
            "note": "Proposed only. The old note stays current and keeps reaching teammates until \(UserIdentity.prompt) confirms, edits or rejects this in Settings › Memory."
                + (certain == nil ? " The scope is unclear, so \(UserIdentity.prompt) will pick it before confirming." : "")
        ]
        return Proposed(project: updated, proposal: proposal, result: result)
    }

    /// Reject: the proposal goes away and nothing else changes.
    static func reject(in project: Project, proposalID: UUID) throws -> Project {
        guard let i = project.memoryProposals?.firstIndex(where: { $0.id == proposalID }) else { throw nativeFailure("That proposal was already handled.") }
        var updated = project
        updated.memoryProposals?.remove(at: i)
        if updated.memoryProposals?.isEmpty == true { updated.memoryProposals = nil }
        return updated
    }

    /// Confirm: only now is the old note retired. `text` is the user's edit, if any: an edited note is
    /// the user's own words; an unedited one stays the teammate's wording. `scope` is required when
    /// either note's scope can't be determined for certain.
    static func confirm(in project: Project, proposalID: UUID, text edited: String? = nil, scope chosen: MemoryScope? = nil, now: Date = Date()) throws -> Applied {
        let nothing = "Nothing changed."
        guard let proposal = project.memoryProposals?.first(where: { $0.id == proposalID }) else { throw nativeFailure("That proposal was already handled.") }
        guard let index = project.memory?.firstIndex(where: { $0.id == proposal.oldNote }) else { throw nativeFailure("The note it would replace is no longer saved. Reject the proposal.") }
        let old = project.memory![index]
        try replaceable(old, in: project, privateRoom: proposal.privateRoom, nothing: nothing)
        let byUser = edited.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) != proposal.text } ?? false
        let text = try cleaned(byUser ? edited! : proposal.text, old: old, nothing: nothing)
        // The teammate's appliesTo was checked when it proposed; the user's pick may overrule it.
        try checkScopes(old: old, text: text, teammate: nil, chosen: chosen, nothing: nothing)
        guard let scope = certainScope(old: old, text: text) ?? chosen else {
            throw nativeFailure("Scope unclear: pick which app this is about before confirming. \(nothing)")
        }
        let teammate = proposal.teammate
        let note = MemoryNote(kind: proposal.kind, text: text, author: byUser ? ReplyScroll.userAuthor : teammate, createdAt: now,
                              claim: byUser ? .jasonDecision : nil, privateRoom: proposal.privateRoom, appliesTo: scope, citation: proposal.citation)
        var updated = project
        var marked = old
        marked.outdatedAt = now
        marked.replacedBy = note.id
        marked.replacement = MemoryReplacementRecord(by: note.id, teammate: teammate, at: now, room: proposal.room, editedByUser: byUser ? true : nil, scopeChosenByUser: certainScope(old: old, text: text) == nil ? true : nil)
        if proposal.privateRoom == nil {
            // Shared memory: the new note gets its page (citing a team-room message), the old page is labeled.
            var pages = updated.library ?? []
            if !pages.contains(where: { $0.id == old.id }) {
                pages = try ProjectMemory.updatedPages(pages, notes: [old], roomID: nil, requestID: nil, now: now)
            }
            pages = try ProjectMemory.updatedPages(pages, notes: [note], roomID: proposal.room, requestID: nil, now: now)
            guard let page = pages.first(where: { $0.id == old.id }), ProjectMemory.isRecord(page) else { throw nativeFailure("The note's page could not be kept. \(nothing)") }
            let block = replacedBlock(replacement: note, teammate: teammate, at: now)
            guard case .saved = Alexandria.save(&pages, id: page.id, section: page.section, title: page.title, body: ProjectMemory.addingOutdatedBlock(block, to: page.body),
                                                author: ReplyScroll.userAuthor, baseRevision: page.revision, now: now),
                  let p = pages.firstIndex(where: { $0.id == page.id }) else { throw nativeFailure("The note's page could not be labeled. \(nothing)") }
            pages[p].supersededBy = note.id
            marked.outdatedBlock = block
            pages = DailyPage.holding(pages, obsolete: [.init(text: old.text, replacement: text)], reason: .outdated, author: ReplyScroll.userAuthor, now: now)
            updated.library = try ProjectMemory.updatedPages(pages, notes: [], roomID: nil, requestID: nil, now: now)
        }
        // A private note has no page, and nothing shared changes: not even today's page.
        updated.memory?[index] = marked
        updated.memory?.append(note)
        updated = try reject(in: updated, proposalID: proposalID)
        return Applied(project: updated, old: marked, note: note)
    }

    /// Undo: the older note is current again, the newer one becomes history. The record stays.
    static func undo(in project: Project, oldID: UUID, now: Date = Date()) throws -> Project {
        guard let i = project.memory?.firstIndex(where: { $0.id == oldID }), let record = project.memory?[i].replacement, record.undoneAt == nil,
              project.memory?[i].replacedBy == record.by, project.memory?[i].isOutdated == true else {
            throw nativeFailure("This replacement was already undone or has changed.")
        }
        guard let n = project.memory?.firstIndex(where: { $0.id == record.by }) else { throw nativeFailure("Its replacement note is gone, so it can't be undone here. Use Put back on the note.") }
        guard project.memory?[n].isOutdated == false else {
            throw nativeFailure("A later change already replaced the newer note. Undo that one first.")
        }
        var updated = project
        let old = updated.memory![i], new = updated.memory![n]
        if !old.isPrivate {
            var pages = updated.library ?? []
            if let page = pages.first(where: { $0.id == old.id }), let block = old.outdatedBlock {
                guard let restored = ProjectMemory.removingOutdatedBlock(block, from: page.body) else { throw nativeFailure("Its page was edited after it was replaced, so it can't be restored exactly.") }
                guard case .saved = Alexandria.save(&pages, id: page.id, section: page.section, title: page.title, body: restored, author: ReplyScroll.userAuthor, baseRevision: page.revision, now: now),
                      let p = pages.firstIndex(where: { $0.id == page.id }) else { throw nativeFailure("Its page could not be restored.") }
                pages[p].supersededBy = nil
            }
            if let page = pages.first(where: { $0.id == new.id }) {
                guard case .saved = Alexandria.save(&pages, id: page.id, section: page.section, title: page.title, body: ProjectMemory.addingOutdatedBlock(undoneBlock, to: page.body),
                                                    author: ReplyScroll.userAuthor, baseRevision: page.revision, now: now) else { throw nativeFailure("The replacement's page could not be labeled.") }
                updated.memory?[n].outdatedBlock = undoneBlock
            }
            pages = DailyPage.releasing(pages, note: old.text, author: ReplyScroll.userAuthor)
            pages = DailyPage.holding(pages, obsolete: [.init(text: new.text, replacement: old.text)], reason: .outdated, author: ReplyScroll.userAuthor, now: now)
            updated.library = try ProjectMemory.updatedPages(pages, notes: [], roomID: nil, requestID: nil, now: now)
        }
        updated.memory?[i].outdatedAt = nil
        updated.memory?[i].replacedBy = nil
        updated.memory?[i].outdatedBlock = nil
        updated.memory?[i].replacement?.undoneAt = now
        updated.memory?[n].outdatedAt = now
        return updated
    }
}
