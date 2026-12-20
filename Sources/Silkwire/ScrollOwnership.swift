import Foundation
import CoreGraphics

/// Who owns a room's scroll position: Jason, or the room following its newest words.
///
/// Scrolling back pauses following, and so does a click or a selection in the transcript. Only Jason turns it back on: Latest / Back to recent,
/// Send, switching "Auto-scroll replies" on, closing Find on a row the normal window no
/// longer draws, or scrolling back to the real bottom himself. Layout saying "the end is on
/// screen" (a blank frame, a reflow, rows hiding) never resumes it on its own.
///
/// `ticket` is the room's one scroll-intent number. Every automatic or retried move (follow
/// retries, glides, resize re-pins and restores, question steps, Find and Show-earlier
/// landings, edge re-seats) remembers the ticket it was scheduled under and checks it before
/// every move and after every wait. Jason's own scrolling, a pause or a resume issues a new
/// ticket, so nothing scheduled before it can move the room afterwards, even once following
/// has come back on.
struct ScrollIntent: Equatable {
    /// Why following came back on (recorded, never inferred from geometry).
    enum Resume: String, Equatable { case latest, send, autoScrollOn, findClosed, opened, userScrolledToEnd }
    /// Why following paused.
    /// `reading`: Jason pressed the mouse in the transcript (a click, a selection, a link).
    /// `review`: Jason opened a held change's full review; the room goes to its first line.
    enum Pause: String, Equatable { case userScrolledBack, find, question, lastRead, design, review, showEarlier, reading }

    private(set) var paused = false
    private(set) var ticket = 0
    /// When Jason last moved this transcript toward its newest words himself (wheel,
    /// trackpad momentum, a scrolling key or the scroll bar), on a monotonic clock.
    private(set) var lastForward: TimeInterval?
    /// How long after Jason's own forward movement reaching the end still counts as his
    /// return to the bottom (trackpad momentum keeps refreshing it while it runs).
    static let forwardWindow: TimeInterval = 0.8

    /// Jason scrolled back toward older words: pause, and stand every pending move down.
    mutating func userScrolledBack() { paused = true; lastForward = nil; ticket += 1 }
    /// Jason scrolled toward newer words. While reading, this also stands pending moves down
    /// (it is his scroll); while following it changes nothing.
    mutating func userScrolledForward(at now: TimeInterval) {
        guard paused else { return }
        lastForward = now; ticket += 1
    }
    /// A deliberate jump that leaves the room paused (Find, a question, Last read).
    mutating func pause(_ reason: Pause) { paused = true; lastForward = nil; ticket += 1 }
    /// One of Jason's explicit ways back to newest.
    mutating func resume(_ reason: Resume) { paused = false; lastForward = nil; ticket += 1 }

    /// A reply took its place at the end and the view was put back where Jason was reading (ReplyPlace).
    /// That can bring the end on screen without any scroll of his, so a scroll just before it doesn't count.
    mutating func placeHeld() { lastForward = nil }

    /// A move scheduled under `ticket` may still happen.
    func isCurrent(_ scheduled: Int?) -> Bool { scheduled == ticket }

    /// The end of the content was measured on screen. Resumes following only when Jason
    /// himself was scrolling forward just now and real rows are drawn; a blank or reflowed
    /// layout that happens to put the end on screen resumes nothing. Returns true when it resumed.
    @discardableResult
    mutating func endMeasured(contentEnd: CGFloat?, viewport: CGFloat, rowsOnScreen: Bool, now: TimeInterval) -> Bool {
        guard paused, let contentEnd, viewport > 0, rowsOnScreen,
              TranscriptFlow.isAtEnd(contentEnd: contentEnd, viewport: viewport),
              let forward = lastForward, now >= forward, now - forward <= Self.forwardWindow else { return false }
        resume(.userScrolledToEnd)
        return true
    }
}

/// Where Jason is reading: the top row on screen and how far its top sits from the top of
/// the view (negative when it starts above it, as in the middle of a tall message).
struct ReadingPlace: Equatable {
    let id: UUID
    let offset: CGFloat
    /// The row's height when it was measured (nil when not known). Not part of equality: the
    /// place is the row and where its top sits.
    var height: CGFloat? = nil
    static func == (a: ReadingPlace, b: ReadingPlace) -> Bool { a.id == b.id && a.offset == b.offset }

    /// The top row actually on screen (it overlaps the viewport), or nil when nothing drawn
    /// is on screen (a blank or not-yet-laid-out frame keeps the last place instead).
    static func measure(_ frames: [UUID: CGRect], viewport: CGFloat) -> ReadingPlace? {
        guard viewport > 0 else { return nil }
        let onScreen = frames.filter { $0.value.height > 0 && $0.value.maxY > 0 && $0.value.minY < viewport }
        guard let top = onScreen.min(by: { $0.value.minY < $1.value.minY || ($0.value.minY == $1.value.minY && $0.key.uuidString < $1.key.uuidString) }) else { return nil }
        return ReadingPlace(id: top.key, offset: top.value.minY, height: top.value.height)
    }
    /// The message Jason is reading when he scrolled here and nothing else says which: the first one
    /// on screen showing at least half of itself, or filling a third of the view. The tail of a message
    /// he has scrolled past isn't it. With no such row, the one showing the most.
    static func reading(_ frames: [UUID: CGRect], viewport: CGFloat) -> UUID? {
        guard viewport > 0 else { return nil }
        func shown(_ frame: CGRect) -> CGFloat { min(frame.maxY, viewport) - max(frame.minY, 0) }
        let onScreen = frames.filter { $0.value.height > 0 && shown($0.value) > 0 }.sorted { $0.value.minY < $1.value.minY }
        return (onScreen.first { shown($0.value) >= min($0.value.height / 2, viewport / 3) } ?? onScreen.max { shown($0.value) < shown($1.value) })?.key
    }
    static func rowsOnScreen(_ frames: [UUID: CGRect], viewport: CGFloat) -> Bool { measure(frames, viewport: viewport) != nil }
    /// How many drawn rows overlap the viewport (agent-test reports).
    static func onScreenCount(_ frames: [UUID: CGRect], viewport: CGFloat) -> Int { frames.values.filter { $0.height > 0 && $0.maxY > 0 && $0.minY < viewport }.count }

    /// The scroll anchor that puts this row's top back at `offset` from the view's top,
    /// given the row's current height. ScrollViewProxy.scrollTo(id, anchor: a) lines up the
    /// point `a.y` down the row with the point `a.y` down the view, so the row's top lands
    /// at a.y × (viewport − height); solve for a.y. Nil when that has no answer (a row
    /// exactly the view's height) or nothing is known; the caller then aligns the top.
    func anchorY(rowHeight: CGFloat?, viewport: CGFloat) -> CGFloat? {
        guard let rowHeight, rowHeight > 0, viewport > 0 else { return nil }
        let span = viewport - rowHeight
        guard abs(span) > 0.5 else { return abs(offset) < 0.5 ? 0 : nil }
        return offset / span
    }
    /// The same place after the row reflowed to `rowHeight` (the column changed width). A row whose
    /// top sits above the view keeps the same share of itself above it, so the lines being read
    /// stay in view: the same offset in a row that got shorter could put all of it above the view
    /// (2,230 pt row read at its last 38 pt, 1,700 pt after widening: the view showed the row
    /// after the next one).
    func reflowed(rowHeight: CGFloat?) -> ReadingPlace {
        guard offset < 0, let height, height > 0, let rowHeight, rowHeight > 0, abs(rowHeight - height) > 0.5 else { return self }
        return ReadingPlace(id: id, offset: offset * rowHeight / height, height: rowHeight)
    }
    /// Where the row's top lands for anchor `y` (the inverse, for checking).
    static func landedOffset(anchorY y: CGFloat, rowHeight: CGFloat, viewport: CGFloat) -> CGFloat { y * (viewport - rowHeight) }
}
