import Foundation

/// An explicit user edit to Project memory, never a permission, task or test result.
/// Work on a value copy so rejected/stale edits leave the entire Project unchanged.
enum SharedMemoryCorrection {
    static func apply(to project: Project, original: MemoryNote, pageRevision: Int?, text: String,
                      claim: MemoryClaim, now: Date = Date()) throws -> (project: Project, correction: MemoryNote) {
        guard let index = project.memory?.firstIndex(where: { $0.id == original.id }),
              project.memory?[index] == original, !original.isOutdated else {
            throw nativeFailure("This note changed or was superseded. Reopen its current version before correcting it.")
        }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf16.count <= TeamMemory.noteLimit,
              text.caseInsensitiveCompare(original.text) != .orderedSame else {
            throw nativeFailure("Enter a different correction of 1–500 characters.")
        }
        var updated = project, pages = project.library ?? []
        let kind = claim == .jasonDecision ? "decision" : claim == .agentProposal ? "proposal" : claim == .estimate ? "estimate" : original.kind
        // A one-on-one note has no Alexandria page, and its correction stays in the same conversation.
        if let room = original.privateRoom {
            guard pageRevision == nil, !pages.contains(where: { $0.id == original.id }) else {
                throw nativeFailure("This private note unexpectedly has a shared page. Nothing was changed.")
            }
            let correction = MemoryNote(kind: kind, text: text, author: ReplyScroll.userAuthor, createdAt: now, claim: claim, corrects: original.id, privateRoom: room)
            updated.memory?[index].outdatedAt = now
            updated.memory?[index].replacedBy = correction.id
            updated.memory?.append(correction)
            // No shared page changes for a private note, not even today's: that would tell the team it
            // exists. Its own room's briefings still leave out lines restating it (DailyPage.obsolete).
            return (updated, correction)
        }
        if let page = pages.first(where: { $0.id == original.id }) {
            guard ProjectMemory.isRecord(page), !ProjectMemory.isOutdated(page), page.revision == pageRevision else {
                throw nativeFailure("Its Alexandria page changed. Reopen the note before correcting it.")
            }
        } else {
            guard pageRevision == nil else { throw nativeFailure("The original page is no longer available.") }
            // Old notes without a source page retain explicitly unknown provenance.
            pages = try ProjectMemory.updatedPages(pages, notes: [original], roomID: nil, requestID: nil, now: now)
        }
        let correction = MemoryNote(kind: kind, text: text, author: ReplyScroll.userAuthor, createdAt: now, claim: claim, corrects: original.id)
        pages = try ProjectMemory.updatedPages(pages, notes: [correction], roomID: nil, requestID: nil, now: now)
        guard let page = pages.first(where: { $0.id == original.id }) else { throw nativeFailure("The source page could not be preserved.") }
        let block = ProjectMemory.outdatedBlock(replacement: correction.text)
            + "\nCorrection page ID: " + correction.id.uuidString
            + "\n[View correction](" + Alexandria.pageLink(id: correction.id) + ")"
        guard case .saved = Alexandria.save(&pages, id: page.id, section: page.section, title: page.title,
                                            body: ProjectMemory.addingOutdatedBlock(block, to: page.body),
                                            author: ReplyScroll.userAuthor, baseRevision: page.revision, now: now),
              let p = pages.firstIndex(where: { $0.id == page.id }) else {
            throw nativeFailure("The original page could not be marked as superseded.")
        }
        pages[p].supersededBy = correction.id
        updated.memory?[index].outdatedAt = now
        updated.memory?[index].replacedBy = correction.id
        updated.memory?[index].outdatedBlock = block
        updated.memory?.append(correction)
        // Diary lines that restate the old version stay as struck history and leave briefings.
        pages = DailyPage.holding(pages, obsolete: [.init(text: original.text, replacement: text)], reason: .corrected, author: ReplyScroll.userAuthor, now: now)
        updated.library = try ProjectMemory.updatedPages(pages, notes: [], roomID: nil, requestID: nil, now: now)
        return (updated, correction)
    }
    static func isLinked(_ note: MemoryNote, in notes: [MemoryNote]) -> Bool {
        note.corrects != nil || notes.contains { $0.corrects == note.id }
    }
    /// Every note in this note's correction chain (earlier versions and later corrections), itself
    /// included. Forget removes the whole chain, so no earlier version is left to resurface.
    static func chain(of note: MemoryNote, in notes: [MemoryNote]) -> [MemoryNote] {
        var ids: Set<UUID> = [note.id], frontier = [note.id]
        while let id = frontier.popLast() {
            for other in notes where !ids.contains(other.id) {
                // Explicit corrections only; a plain "replaced by" pointer is not a chain.
                let current = notes.first { $0.id == id }
                if other.corrects == id || current?.corrects == other.id {
                    ids.insert(other.id); frontier.append(other.id)
                }
            }
        }
        return notes.filter { ids.contains($0.id) }
    }
    /// Words a teammate saved before the user corrected them, or the correction itself once the
    /// user said a newer decision replaces it. Saving them again would bring the old fact back as
    /// current, so a capture refuses them wherever the corrected note was visible: a shared
    /// correction binds every room, a private one only its own conversation.
    static func isCorrectedText(_ text: String, scope room: UUID?, in notes: [MemoryNote]) -> Bool {
        notes.contains { old in
            old.isOutdated && old.visible(in: room) && isLinked(old, in: notes)
                && old.text.caseInsensitiveCompare(text) == .orderedSame
        }
    }
}
