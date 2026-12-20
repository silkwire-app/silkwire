import AppKit
import SwiftUI

/// Why a link in a message didn't open, shown right under the words that were clicked.
struct RoomLinkNotice: Equatable {
    /// The message the link is in.
    let message: UUID
    let text: String
    /// How far down that message the click was.
    let y: CGFloat
}

/// A link clicked in a room's messages. It does its own job (a link to a message shows that message,
/// a link to a file opens it in Ariadne, a web link opens as the system opens it) and nothing else:
/// the click is marked as a link's, so it never also moves the cursor to the typing box (TypeToRoom).
/// Only a web address is ever handed to the Mac. A link that can't open says why beside it.
@MainActor enum RoomLinkClick {
    /// `message`: the message the link is in. `openFile` opens an allowed file, or says why not.
    static func open(_ url: URL, store: ConversationStore, from room: UUID, message: UUID? = nil, ui: RoomUI? = nil, openFile: ((URL) -> String?)? = nil) -> OpenURLAction.Result {
        TypeToRoom.noteLinkOpened()
        ui?.linkClicked(in: message)
        if RoomMessageLink.parse(url) != nil {
            if let why = store.followMessageLink(url, from: room) { ui?.refuseLink(cantShow(why)) }
            return .handled
        }
        if ["http", "https"].contains(url.scheme?.lowercased() ?? "") { return .systemAction }
        guard ProjectFileLink.isFileLink(url) else { return .discarded }
        let why = openFile.map { $0(url) } ?? "Files can't be opened from here."
        if let why {
            let name = url.lastPathComponent, text = "Can’t open “\(name.isEmpty ? "that file" : name)”: \(why)"
            if ui == nil || message == nil { store.status = text } else { ui?.refuseLink(text) }
        }
        return .handled
    }
    static func cantShow(_ why: String) -> String { "Can’t show that message: " + why }

    /// Why a message that is in the room has no words on the page, or nil when it shows.
    static func hiddenReason(_ message: Message) -> String? {
        let name = SetupModel.shared.label(for: message.author)
        if message.isPassReceipt { return "\(name) passed, so there are no words to show." }
        if BehindTheScenes.hides(message), !SilkwireDefaults.store.bool(forKey: BehindTheScenes.key) { return "it’s a behind-the-scenes line, and those are turned off in Settings." }
        if message.workspaceNotice == nil, TranscriptFlow.isHeld(message.author, state: message.state, agentNames: TeammateAuthors.all, text: message.text) { return "\(name) hasn’t written anything there yet." }
        return nil
    }
}

/// The notice itself: over the message, just below the click, so no row changes height and nothing
/// being read moves.
struct RoomLinkNoticeView: View {
    let notice: RoomLinkNotice
    let close: () -> Void
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.circle").foregroundStyle(SilkwireTheme.attention).accessibilityHidden(true)
            Text(notice.text).fixedSize(horizontal: false, vertical: true)
            Button(action: close) { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Dismiss")
        }
        .font(.callout).padding(.horizontal, 12).padding(.vertical, 9)
        .background(SilkwireTheme.canvas, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(SilkwireTheme.attention.opacity(0.7)))
        .frame(maxWidth: 460, alignment: .leading)
        .typeToRoomKeepsClick()
        .accessibilityElement(children: .contain)
    }
}
