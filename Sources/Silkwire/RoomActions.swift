import Foundation

/// Sidebar fix 2 (Jason, Dec 4): the room's own commands, on the room itself (right-click it in the
/// sidebar). They used to sit in the room top bar's "…⌄" menu, which is gone. Each one acts on the
/// room it was chosen on, whichever room is open.
/// "Install in Staging…" was in that menu too. Jason's decision (Dec 3 addendum): that entry is gone
/// with the menu and isn't added anywhere else. The installer itself (StagingInstallView, the
/// `stagingInstallPresented` sheet) is unchanged.
enum RoomAction: Hashable, CaseIterable {
    case rename, archive, exportMarkdown, deletePermanently

    /// The room menu, in order.
    static let menu: [RoomAction] = [.rename, .archive, .exportMarkdown, .deletePermanently]

    func title(archived: Bool) -> String {
        switch self {
        case .rename: return "Rename…"
        case .archive: return archived ? "Restore room" : "Archive room"
        case .exportMarkdown: return "Export Markdown…"
        case .deletePermanently: return "Delete permanently…"
        }
    }

    /// The delete confirmation names the room it deletes.
    static func deleteTitle(_ room: String) -> String { "Permanently delete “\(room)”?" }
    static let deleteMessage = "This removes the saved transcript, draft and session references from this Mac’s library. It does not delete provider-side sessions. Archive instead if you may want to return."
}
