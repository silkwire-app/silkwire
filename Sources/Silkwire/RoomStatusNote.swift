import Foundation

/// What a room's column says about its own session, beside its Send button (Rooms round,
/// Nov 21). The window header used to carry the open room's status ("Conversation opened.
/// Its replies are still coming in."); room activity now shows only in that room's column.
///
/// Routine words are never shown: they describe something Jason just did or can already
/// see. Who is replying shows at the bottom of the chat, so reply-in-progress words are not
/// repeated here either. Everything else (connecting, needs a connection, a refusal, an error)
/// is shown in the room it belongs to.
enum RoomStatusNote {
    /// Words that only confirm what just happened.
    static let routine: Set<String> = [
        "", "Saved on this Mac",
        "Conversation opened. Its replies are still coming in.",
        "Conversation opened. Its agents are still connected.",
        "Conversation opened. Connect your team to continue.",
        "Room created. Nothing has been sent.",
        "Connect your team to continue.",
        RoomReplySummary.completedStatus,
    ]
    /// Words for a reply in progress, already shown by the chat's own "replying" line.
    static func replying(_ status: String) -> Bool {
        status == "The team is discussing…" || status == "Saving your message…" || status == "Saving…"
            || status.hasPrefix("Asking ") || status.hasSuffix(" is starting…")
    }
    static let notConnected = "Your team isn't connected in this room yet."
    /// - notice: why a click on another room was just refused (`roomSwitchNotice`). It shows
    ///   even mid-reply, as long as nothing newer has replaced it: no click is refused silently.
    ///   Otherwise nothing shows while the room replies; the replying line says it all.
    static func note(status: String, busy: Bool, connecting: Bool, needsConnection: Bool, notice: String? = nil) -> String? {
        let text = status.trimmingCharacters(in: .whitespacesAndNewlines)
        if let notice, !notice.isEmpty, text == notice { return notice }
        if busy { return nil }
        if connecting { return routine.contains(text) ? "Connecting your team…" : text }
        if needsConnection { return routine.contains(text) ? notConnected : text }
        if routine.contains(text) || replying(text) { return nil }
        return text
    }
}
