import AppKit

/// What happened when text was offered to a room's composer.
enum ComposerPlacement: Equatable {
    /// The room is open with the text in its composer, unsent.
    case placed
    /// The composer already held exactly this text; the room is open.
    case alreadyThere
    /// The room is open, but its composer already held Jason's own draft, which is kept as it was.
    case draftKept
    /// The room couldn't be opened (the reason is shown in the room, too).
    case refused(String)
}

/// The one entry point that puts text into a room's composer (Workbench's Send).
/// It opens the room and fills an EMPTY composer only: a draft already there (words, attachments
/// or an answer in progress), in the saved room or in its editor on screen, is never replaced or added to. It never sends: only Jason's Send
/// in that composer starts a request.
extension ConversationStore {
    @discardableResult func placeInComposer(_ text: String, room id: UUID) -> ComposerPlacement {
        // Typing not yet committed belongs to its room before anything is compared.
        composerFlush?()
        paneComposerFlush?(id)
        guard let target = savedConversation(id), !target.archived else { return .refused("That room isn’t available.") }
        // The room's real editor, wherever it is on screen, counts as much as the saved draft:
        // letters typed a moment ago (or still being composed) may not have reached the draft yet.
        let wanted = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let held = target.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = NSApp?.windows.lazy.compactMap { ComposerFocus.field(for: id, in: $0) }.first
            .map { $0.string.trimmingCharacters(in: .whitespacesAndNewlines) }
        let outcome: ComposerPlacement
        if held == wanted && (shown == nil || shown == wanted) && target.draftAttachments.isEmpty { outcome = .alreadyThere }
        else if !held.isEmpty || !(shown ?? "").isEmpty || !target.draftAttachments.isEmpty || target.draftAskID != nil { outcome = .draftKept }
        else { outcome = .placed }
        if conversation.id != id, !selectConversation(id) {
            return .refused(roomSwitchNotice ?? status)
        }
        if outcome == .placed {
            setDraft(text, for: id)
            scheduleSave()
        }
        return outcome
    }
}
