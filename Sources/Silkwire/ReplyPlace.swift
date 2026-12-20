import AppKit

/// Keeping the reader's place when a reply takes its place (TranscriptFlow.placeFirstWords).
///
/// A reply that starts again after a tool moves to the end of the room. Whoever is following sees it
/// arrive there. Whoever is reading keeps the message he reads at the same height on screen: when it is
/// the reply itself, the view goes with it; when it is any other message, that one stays where it is.
enum ReplyPlace {
    /// A message to bring back to `y` points from the top of the view once the new order is laid out.
    struct Hold: Equatable { let row: UUID; let y: CGFloat; let ticket: Int; var tries = 0 }
    /// Layouts a hold may take. One is usual; a second when the view needs room above or below.
    static let mostTries = 6

    /// The messages of `old` that now come after one they came before. Nil when `new` is `old` with
    /// at most new messages at its end (nothing on screen can have moved), or when a message is gone.
    static func moved(_ old: [UUID], _ new: [UUID]) -> Set<UUID>? {
        guard new.count >= old.count, !new.starts(with: old), Set(old).isSubset(of: new) else { return nil }
        let known = Set(old)
        var moved = Set<UUID>(), at = new.startIndex
        for id in old {
            while at < new.endIndex, moved.contains(new[at]) || !known.contains(new[at]) { at += 1 }
            if at < new.endIndex, new[at] == id { at += 1 } else { moved.insert(id) }
        }
        return moved
    }
    /// The row that stands where `id` stood: itself, or the next one that stayed.
    static func standIn(for id: UUID?, in old: [UUID], moved: Set<UUID>) -> UUID? {
        guard let id, let index = old.firstIndex(of: id) else { return nil }
        return old[index...].first { !moved.contains($0) }
    }
}

extension RoomUI {
    // MARK: What Jason is reading

    /// He chose this message (a click, a link, a question, a Find match): it is the one he reads until
    /// he scrolls or goes somewhere else.
    func reads(_ message: UUID) { reader = (message, scrollTicket) }
    func reads(at y: CGFloat) {
        if let row = rowFrames.frames.first(where: { $0.value.height > 0 && $0.value.minY <= y && y < $0.value.maxY })?.key { reads(row) }
    }
    /// The message he is reading. Worked out once after each scroll of his and kept until the next:
    /// when the reply he reads moves, other messages come to stand above it on screen.
    private func readingRow() -> UUID? {
        if let reader, isCurrentScroll(reader.ticket), rowFrames.frames[reader.row].map({ $0.height > 0 && $0.maxY > 0 && $0.minY < rowFrames.viewport }) ?? false { return reader.row }
        guard let row = ReadingPlace.reading(rowFrames.frames, viewport: rowFrames.viewport) else { return nil }
        reads(row)
        return row
    }
    private func clipY(_ scroll: NSScrollView) -> CGFloat { TranscriptFrameBox.clipY(scroll) }
    /// The top of a row's message: below the day divider when the row opens a day.
    private func wordsTop(_ row: UUID, _ frame: CGRect) -> CGFloat { frame.minY + (dayRows.contains(row) ? TranscriptDayDivider.height + TranscriptSpan.spacing : 0) }

    // MARK: Holding the place

    /// Called with the room's messages at the start of every redraw, before any row is laid out: the
    /// measured frames are still those of the old order.
    func keepPlace(_ all: [Message], following: Bool) {
        if following { moveReach = nil; hold = nil }
        if order.count == all.count, zip(order, all).allSatisfy({ $0 == $1.id }) { return }
        let old = order
        order = all.map(\.id)
        guard !following, !old.isEmpty, let moved = ReplyPlace.moved(old, order) else { return }
        intent.placeHeld()
        // The drawn rows still start where they did, and the bounds of the drawn span with them.
        if let first = ReplyPlace.standIn(for: moveReach ?? windowFirst, in: old, moved: moved) { moveReach = first }
        span.moved(moved, from: old)
        if let hold, isCurrentScroll(hold.ticket) { span.reading = hold.row; return }
        // A room that fits on screen and that nobody has touched sits at the bottom of its view by itself.
        guard followPaused || contentTop == 0, let row = readingRow(), let frame = rowFrames.frames[row] else { return }
        hold = ReplyPlace.Hold(row: row, y: wordsTop(row, frame), ticket: scrollTicket)
        span.reading = row
    }
    /// The new order is laid out: scrolls the message being read back to its height on screen, before
    /// anything is drawn. Where the room has too little above or below it for that, it gets the missing
    /// space, until the room follows again. False while another layout is on its way.
    func settlePlace() -> Bool {
        guard let held = hold else { return true }
        guard isCurrentScroll(held.ticket), held.tries < ReplyPlace.mostTries, let frame = rowFrames.frames[held.row], frame.height > 0,
              let scroll = rowFrames.handle?.enclosingScrollView else { hold = nil; return true }
        let off = wordsTop(held.row, frame) - held.y
        guard abs(off) >= 0.5 else { hold = nil; return true }
        let at = clipY(scroll), to = at + off
        hold?.tries += 1
        if to < 0 {
            // Not enough above it: the missing space is added there and nothing scrolls.
            shortRoomLead -= off; heldHeight = max(heldHeight ?? 0, at + rowFrames.viewport)
            return false
        }
        heldHeight = to + rowFrames.viewport
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: to - scroll.contentInsets.top))
        scroll.reflectScrolledClipView(clip)
        rowFrames.scrolled(to: clipY(scroll))
        return false
    }
}

extension TranscriptSpan {
    /// Messages moved to the end: a bound that named one names its neighbour that stayed.
    mutating func moved(_ gone: Set<UUID>, from old: [UUID]) {
        if let top, gone.contains(top) { self.top = ReplyPlace.standIn(for: top, in: old, moved: gone) }
        if let end, gone.contains(end), let index = old.firstIndex(of: end) { self.end = old[..<index].last { !gone.contains($0) } }
        // A released block's height included the reply that left it: those rows go back above the window.
        if !released.isEmpty, let top = old.firstIndex(of: released[0].first), old[top...].prefix(releasedRows).contains(where: gone.contains) { released = []; releasedWidth = nil }
    }
}
