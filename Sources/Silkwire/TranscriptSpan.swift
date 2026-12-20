import Foundation
import CoreGraphics

/// Which of a room's rows are drawn while Jason reads anywhere but the newest words
/// (windowed-1). The full history stays loaded and saved; only the rows near the reader are
/// drawn, and the drawn rows slide with him instead of growing.
///
/// `TranscriptWindow` still decides where the room's window starts (the newest `limit` rows,
/// widened by Show earlier, a question jump or Find). Inside it, while following is paused or a
/// Find match or question is being shown, the room draws at most `most` rows:
///
/// - Below: rows past the reader (or the match or question) are cut once the drawn rows pass
///   `most`. Nothing below the reader moves him: while he reads, the room holds its top edge
///   (RoomDisplayWindow.heldEdge). Replies arriving while he reads are not drawn at all until he
///   scrolls toward them; then the window slides down to them.
/// - Above: rows he has scrolled far past are released and stood in for by one empty block of
///   exactly the height they had (measured, spacing included), so nothing on screen moves. When he
///   scrolls back toward it, the released rows come back at that same height, batch by batch.
/// - A match or question far below the window's start is drawn with `around` rows above it; the
///   rows above those wait behind Show earlier, as rows above the window always have.
///
/// Rows are anchored by message ID, never by index, so arrivals and edits keep each bound on its
/// row. Any bound that no longer names a row in place is dropped. Following again (Latest, Send,
/// reaching the end) draws the normal window and forgets all of it.
struct TranscriptSpan: Equatable {
    /// The most rows drawn at once while reading, before the far side is trimmed.
    static let most = 50
    /// Rows kept beyond the first and last row on screen when trimming.
    static let around = 12
    /// Rows added or brought back at once when the reader nears a drawn edge.
    static let step = 25
    /// The reader is "near" an edge when it is within this many viewport heights of the screen.
    static let near: CGFloat = 1.5
    /// The transcript's spacing between rows (the VStack's).
    static let spacing: CGFloat = 10

    /// A block of released rows: the first one and how many, and the height they took.
    struct Released: Equatable { var first: UUID; var count: Int; var height: CGFloat }

    /// The first drawn row; nil = the window's first row.
    var top: UUID?
    /// Rows released just above `top`, oldest block first; drawn as one empty block of their height.
    var released: [Released] = []
    /// The column width the released heights were measured at.
    var releasedWidth: CGFloat?
    /// The last drawn row; nil = the newest message.
    var end: UUID?
    /// The Find match or question the span was last placed around.
    var focus: UUID?
    /// A row that stays drawn until it is on screen: after Show earlier, the row that was first in
    /// view, which the room scrolls back to once the earlier rows are laid out. Trimming in between
    /// must not cut it.
    var keep: UUID?
    /// The first row on screen at the last measured layout: the row Jason is reading.
    var reading: UUID?
    /// The match or question has been on screen since it was placed (or stepped to again): from
    /// then on the row being read, not the match or question, is the row that must stay drawn. Jason
    /// may read well above or below it with the bar or Find still open; a width change (which drops
    /// the released rows) or a trim must not start the span over around the match or question and
    /// cut his row (windowed app checks v1, resize with a question open).
    var readerLeads = false
    /// The column width at the last measured layout.
    var layoutWidth: CGFloat?
    /// The row being read when the column changed width: rows reflow under the old scroll offset
    /// until the resize re-seat scrolls it back, so the screen first shows some other row. Until
    /// it is on screen again, or the re-seat is over (RoomUI.endResizeHold), no trim may cut or
    /// release it (with nothing released, the first layout at the new width released it, and the
    /// re-seat had no row to land on).
    var resizeHold: UUID?

    /// What one redraw draws.
    struct Drawn: Equatable {
        /// Indices of the drawn rows.
        var range: Range<Int>
        /// Height of the empty block standing in for released rows (0 = none).
        var spacer: CGFloat
        /// Rows above everything drawn or stood in for (Show earlier reveals them).
        var hiddenAbove: Int
        /// Rows after the last drawn row (not drawn until the reader nears them).
        var newer: Int
        var count: Int { range.count }
    }

    var releasedRows: Int { released.reduce(0) { $0 + $1.count } }
    /// One line for the blank-chat recorder and agent-test reports.
    var report: String {
        func short(_ id: UUID?) -> String { id.map { String($0.uuidString.prefix(8)) } ?? "-" }
        return "top=\(short(top)) released=\(releasedRows)/\(Int(releasedHeight)) end=\(short(end)) focus=\(short(focus))"
    }
    var releasedHeight: CGFloat { released.reduce(0) { $0 + $1.height } }
    /// The spacer's own height: the released rows' total, less the spacing the spacer itself adds.
    var spacerHeight: CGFloat { released.isEmpty ? 0 : max(0, releasedHeight - Self.spacing) }

    /// Where every bound sits now, or nil for each one that no longer names a row in place.
    struct Resolved: Equatable { var lower: Int; var upper: Int; var releasedFrom: Int? }
    /// Indices for the stored bounds. A top before `start`, released blocks that are not the rows
    /// right above `top`, or an end above the top are dropped (the room moved under them).
    mutating func resolve(_ ids: [UUID], start: Int) -> Resolved {
        let count = ids.count
        let start = min(max(0, start), count)
        var lower = start
        if let top {
            if let index = ids.firstIndex(of: top), index >= start { lower = index } else { self.top = nil; released = [] }
        }
        var releasedFrom: Int?
        if !released.isEmpty {
            let from = lower - releasedRows
            var at = from, fits = from >= start
            for block in released where fits {
                fits = ids.indices.contains(at) && ids[at] == block.first
                at += block.count
            }
            if fits { releasedFrom = from } else { released = []; releasedWidth = nil }
        }
        var upper = count
        if let end {
            if let index = ids.firstIndex(of: end), index >= lower { upper = index + 1 } else { self.end = nil }
        }
        return Resolved(lower: lower, upper: upper, releasedFrom: releasedFrom)
    }

    /// The rows this redraw draws. `anchor` is the row that must stay drawn: the Find match or
    /// question (`focus`) until it has been on screen, then the row being read (`reading`, as the
    /// last measured layout found it); with no match or question, the row being read. `cut` is
    /// false while the room follows its newest words: then the whole window is drawn and the span
    /// is forgotten.
    mutating func drawn(_ ids: [UUID], start: Int, anchor: Int?, focus: Bool, cut: Bool) -> Drawn {
        let count = ids.count
        let start = min(max(0, start), count)
        guard cut, count > 0 else {
            self = TranscriptSpan()
            return Drawn(range: start..<count, spacer: 0, hiddenAbove: start, newer: 0)
        }
        let anchor = anchor.flatMap { ids.indices.contains($0) ? $0 : nil }
        // A new match or question: place the span around it, `around` rows above when it is far
        // below the window's start, and down to `around` rows below (at least a normal window).
        if focus, let anchor, ids[anchor] != self.focus {
            self = TranscriptSpan(focus: ids[anchor])
            if anchor - start > Self.most - Self.around { top = ids[anchor - Self.around] }
        } else if !focus {
            self.focus = nil; readerLeads = false
        }
        var at = resolve(ids, start: start)
        // Once the match or question has been shown, the row being read leads.
        let leads = focus && readerLeads
        let lead = leads ? (reading.flatMap { ids.firstIndex(of: $0) }.flatMap { $0 >= start ? $0 : nil } ?? anchor) : anchor
        // The anchor outside what is drawn (it moved, or the reader is somewhere new): start over.
        if let lead, !(at.lower..<at.upper).contains(lead), !(at.releasedFrom.map { ($0..<at.lower).contains(lead) } ?? false) {
            let keepFocus = self.focus, keepReading = reading
            self = TranscriptSpan(focus: keepFocus, reading: keepReading, readerLeads: leads)
            at = resolve(ids, start: start)
            if focus, !leads, lead - start > Self.most - Self.around { top = ids[lead - Self.around]; at = resolve(ids, start: start) }
        }
        // Too many rows: cut below the anchor (never above it here; rows above the reader are
        // released only with their measured heights, by `slide`).
        if end == nil, at.upper - at.lower > Self.most {
            let reach = max(lead ?? (at.upper - 1), [keep, resizeHold].compactMap { $0.flatMap { ids.firstIndex(of: $0) } }.max() ?? -1)
            let upper = min(at.upper, max(reach + Self.around + 1, at.lower + TranscriptWindow.initial))
            if upper < count { end = ids[upper - 1]; at.upper = upper }
        }
        return Drawn(range: at.lower..<at.upper, spacer: spacerHeight, hiddenAbove: at.releasedFrom ?? at.lower, newer: count - at.upper)
    }

    /// What a measured layout asks for.
    enum Slide: Equatable {
        case none
        /// The bounds changed: redraw.
        case changed
        /// The released heights no longer hold (the column changed width): draw from `top` with
        /// the released rows above the window instead (the room's start becomes `top`).
        case hideReleased(start: Int)
    }

    /// Called with every measured layout (scrolling included). Slides the drawn rows toward the
    /// reader and trims the far side, one step at a time:
    /// - the drawn end within `near` viewports of the screen, with newer rows not drawn: draw
    ///   `step` more;
    /// - the released block within `near` viewports: bring its last block back;
    /// - more than `most` rows drawn: cut rows that are both more than `around` rows past the last
    ///   row on screen and more than `far` viewports below it, or release rows that are both more
    ///   than `around` rows before the first row on screen and more than `far` viewports above it,
    ///   if each of those is measured (or not listed) and they all lie above every row kept.
    /// `far` is twice `near`, so a row just drawn or brought back is never trimmed again by the
    /// next layout, and a trimmed edge is never within reach of the next slide.
    mutating func slide(_ ids: [UUID], start: Int, frames: [UUID: CGRect], viewport: CGFloat, width: CGFloat, cut: Bool) -> Slide {
        guard cut, viewport > 0, !ids.isEmpty else { return .none }
        // The column changed width: hold the row being read through the reflow (resizeHold).
        if let layoutWidth, abs(layoutWidth - width) > 0.5, let reading, ids.contains(reading) { resizeHold = reading }
        layoutWidth = width
        if !released.isEmpty, let releasedWidth, abs(releasedWidth - width) > 0.5 {
            let at = resolve(ids, start: start)
            released = []; self.releasedWidth = nil
            return .hideReleased(start: at.lower)
        }
        let at = resolve(ids, start: start)
        let drawn = at.lower..<at.upper
        let measured = drawn.compactMap { i in frames[ids[i]].flatMap { $0.height > 0 ? (i, $0) : nil } }
        guard !measured.isEmpty else { return .none }
        let onScreen = measured.filter { $0.1.maxY > 0 && $0.1.minY < viewport }.map(\.0)
        if let first = onScreen.min() { reading = ids[first] }
        if let focus, let f = ids.firstIndex(of: focus), onScreen.contains(f) { readerLeads = true }
        let firstMinY = measured.map(\.1.minY).min() ?? 0
        let lastMaxY = measured.map(\.1.maxY).max() ?? 0
        // Newer rows not drawn and the drawn end near the screen: draw more.
        if at.upper < ids.count, lastMaxY < viewport * (1 + Self.near) {
            let upper = at.upper + Self.step
            end = upper >= ids.count ? nil : ids[upper - 1]
            return .changed
        }
        // The released block near the screen: bring its last block back.
        if let last = released.last, firstMinY > -viewport * Self.near {
            released.removeLast()
            top = last.first
            if released.isEmpty { releasedWidth = nil }
            return .changed
        }
        if let keep, let k = ids.firstIndex(of: keep), onScreen.contains(k) { self.keep = nil }
        if let resizeHold, let h = ids.firstIndex(of: resizeHold), onScreen.contains(h) { self.resizeHold = nil }
        let held = [keep, resizeHold].compactMap { $0.flatMap { ids.firstIndex(of: $0) } }
        let kept = held.max()
        guard drawn.count > Self.most, let firstOn = onScreen.min(), let lastOnScreen = onScreen.max() else { return .none }
        let lastOn = max(lastOnScreen, kept ?? lastOnScreen)
        let far = viewport * Self.near * 2
        // Rows far below the screen: cut from the first one that is far by count and by distance.
        if let cutFrom = measured.first(where: { $0.0 > lastOn + Self.around && $0.1.minY > viewport + far })?.0 {
            end = ids[cutFrom - 1]
            return .changed
        }
        // Rows far above the screen: release up to the last one that is far by count and distance.
        let firstKept = min(firstOn, held.min() ?? firstOn)
        guard let lastGone = measured.last(where: { $0.0 < firstKept - Self.around && $0.1.maxY < -far })?.0 else { return .none }
        let cutAt = lastGone + 1
        let gone = measured.filter { $0.0 < cutAt }.map(\.1)
        let stay = measured.filter { $0.0 >= cutAt }.map(\.1)
        guard let goneTop = gone.map(\.minY).min(), let goneBottom = gone.map(\.maxY).max(), let keptTop = stay.map(\.minY).min(), goneBottom <= keptTop + 0.5 else { return .none }
        // From the first released row's top to the first kept row's top: the rows and their spacing.
        released.append(Released(first: ids[at.lower], count: cutAt - at.lower, height: keptTop - goneTop))
        if released.count == 1 { releasedWidth = width }
        top = ids[cutAt]
        return .changed
    }
}
