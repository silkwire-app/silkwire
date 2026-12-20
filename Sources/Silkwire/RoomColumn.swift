import SwiftUI

/// One room's view state: where it is scrolled, whether it follows new replies, what is
/// drawn, and which of its panels are open. It belongs to the room, not to the column the
/// room happens to sit in, so moving a room left or right, or making it the room being
/// written in, keeps all of it. Nothing here is saved; closing a column forgets it.
@Observable final class RoomUI {
    /// Following is paused because Jason is reading further up. Only ScrollIntent changes it:
    /// layout and geometry never clear it (see ScrollOwnership.swift).
    /// Every change is also logged with its cause for the blank-chat recorder (Staging only).
    private(set) var followPaused = false {
        didSet { if followPaused != oldValue { followPausedChanged() } }
    }
    /// The room's scroll ownership and its one scroll-intent ticket. Not observed: the ticket
    /// changes on every wheel event and nothing is drawn from it.
    @ObservationIgnored var intent = ScrollIntent()
    /// Jason scrolled back toward older words: pause and stand every pending move down.
    func userScrolledBack() { intent.userScrolledBack(); mirror(.userScroll) }
    /// Jason scrolled toward newer words (only meaningful while reading).
    func userScrolledForward(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) { intent.userScrolledForward(at: now) }
    func pauseFollowing(_ reason: ScrollIntent.Pause, _ detail: @escaping @autoclosure () -> String = "") { intent.pause(reason); mirror(FollowCause(reason), detail) }
    func resumeFollowing(_ reason: ScrollIntent.Resume, _ detail: @escaping @autoclosure () -> String = "") { closeLinkNotice(); intent.resume(reason); mirror(FollowCause(reason), detail, resume: true) }
    /// The end of the transcript was measured; resumes only after Jason's own forward scroll.
    @discardableResult
    func endMeasured(contentEnd: CGFloat?, viewport: CGFloat, rowsOnScreen: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime, _ detail: @escaping @autoclosure () -> String = "") -> Bool {
        let resumed = intent.endMeasured(contentEnd: contentEnd, viewport: viewport, rowsOnScreen: rowsOnScreen, now: now); mirror(.reachedEnd, detail); return resumed
    }
    /// The ticket a move scheduled now carries; `isCurrentScroll` before every move and after every wait.
    var scrollTicket: Int { intent.ticket }
    func isCurrentScroll(_ ticket: Int?) -> Bool { !retired && intent.isCurrent(ticket) }
    /// The one place followPaused is written. The cause goes only to the blank-chat recorder;
    /// an explicit resume is logged even when the room was already following (it still issues a ticket).
    private func mirror(_ cause: FollowCause = .unattributed, _ detail: @escaping () -> String = { "" }, resume: Bool = false) {
        pendingCause = (cause, detail)
        if followPaused != intent.paused { followPaused = intent.paused }
        else if resume { noteFollow(cause, paused: false, detail, kept: true) }
        pendingCause = nil
    }
    var newReplies = false
    /// Your just-sent message, held at the top while replies arrive (ReplyScroll).
    var pinnedPrompt: UUID?
    /// Latest row frames, kept out of observation so reading them never redraws.
    @ObservationIgnored var rowFrames = TranscriptFrameBox()
    /// Jason's first prompt of the current set: the "stopper".
    var roundPrompt: UUID?
    @ObservationIgnored var transcriptEndY: CGFloat?
    /// Empty space above the words of a room short enough to fit on screen, whose words sit at the
    /// bottom while it follows (0 in a longer room).
    @ObservationIgnored var contentTop: CGFloat = 0
    /// That space, kept while Jason reads. A paused room holds its top edge, so without it his first
    /// click in a short room would slide every message to the top, out from under the pointer.
    var shortRoomLead: CGFloat = 0
    /// The least height of the room's words while a moved reply's reader is held in place: without it
    /// the view couldn't stay with a reply that is now the last one (ReplyPlace). Nil otherwise.
    var heldHeight: CGFloat?
    /// The message being read, and the scroll it was read under (ReplyPlace).
    @ObservationIgnored var reader: (row: UUID, ticket: Int)?
    @ObservationIgnored var hold: ReplyPlace.Hold?
    /// Every message of the room in order, as of the last redraw.
    @ObservationIgnored var order: [UUID] = []
    /// The first row of the window as last drawn; and, once a reply has moved while Jason reads, the
    /// row the window must still reach.
    @ObservationIgnored var windowFirst: UUID?
    @ObservationIgnored var moveReach: UUID?
    /// Rows drawn with a day divider above their message.
    @ObservationIgnored var dayRows: Set<UUID> = []
    func opensDay(_ row: UUID, _ opens: Bool) { if opens { dayRows.insert(row) } else if !dayRows.isEmpty { dayRows.remove(row) } }
    @ObservationIgnored var followGlide = false
    var readingAnchor: UUID?
    @ObservationIgnored var stableReadingAnchor: UUID?
    /// The reading row and its on-screen offset (readingAnchor plus where it sits). A blank
    /// or not-yet-laid-out frame keeps the last real place.
    @ObservationIgnored var readingPlace: ReadingPlace?
    @ObservationIgnored var stableReadingPlace: ReadingPlace?
    @ObservationIgnored var resizePlace: ReadingPlace?
    @ObservationIgnored var anchorSettlement: Task<Void, Never>?
    @ObservationIgnored var resizeAnchor: UUID?
    @ObservationIgnored var resizeRestore: Task<Void, Never>?
    var hitIndex = 0
    var messageSearch = ""
    var showFind = false
    var showContext = false
    var showOptions = false
    var showTeamSettings = false
    var teamSettingsAgent = "claude"
    var composerFocusRequest = UUID()
    /// How many of the newest messages the transcript draws (see TranscriptWindow).
    var shownLimit = TranscriptWindow.initial
    var questionNav = QuestionNavigator()
    var questionScroll = UUID()
    var recentRequest = UUID()
    var questionReach: UUID?
    /// Questions polish: the question just jumped to, outlined briefly (QuestionFlash), then nil.
    var questionFlash: UUID?
    @ObservationIgnored var questionFlashSerial = 0
    /// A message opened from a link (RoomMessageLink): the drawn rows reach back to it, and it is outlined.
    var linkReach: UUID?
    var linkTarget: UUID?
    @ObservationIgnored var handledMessageJump = 0
    /// Why the last link clicked here didn't open (RoomLinkClick), and the message it was in.
    private(set) var linkNotice: RoomLinkNotice?
    @ObservationIgnored private var linkSource: (message: UUID, y: CGFloat)?
    /// Where the mouse last went down in this transcript, from the top of its view.
    @ObservationIgnored var pressed: (y: CGFloat, at: TimeInterval)?
    func linkClicked(in message: UUID?) {
        if linkNotice != nil { linkNotice = nil }
        linkSource = message.map { id in
            let frame = rowFrames.frames[id], top = frame?.minY ?? 0
            // Opened from the keyboard or VoiceOver: there is no click to sit under, so the top of what shows.
            let recent = pressed.flatMap { ProcessInfo.processInfo.systemUptime - $0.at < 2 ? $0.y : nil } ?? max(0, top)
            return (id, min(max(0, recent - top), max(0, (frame?.height ?? 0) - 8)))
        }
    }
    func refuseLink(_ text: String) { if let linkSource { linkNotice = RoomLinkNotice(message: linkSource.message, text: text, y: linkSource.y) } }
    func closeLinkNotice() { if linkNotice != nil { linkNotice = nil } }
    @ObservationIgnored var questionJumpSerial = 0
    /// Bumped by every held-edge switch and every scroll by Jason: a pending re-seat stands down.
    @ObservationIgnored var edgeRestoreSerial = 0
    @ObservationIgnored var findReading = FindReadingRow()
    /// Which held-change reviews are open in this room (kept here, not in the row: see HeldReviewBook).
    let heldReviews = HeldReviewBook()
    /// The latest held-change review opened or left in this room (HeldReviewScroll).
    var reviewRequest: HeldReviewScroll.Request?
    /// The scroll ticket of a review landing still bringing a review's top into view; a held-edge
    /// re-seat stands down while it is current.
    @ObservationIgnored var reviewLandingTicket: Int?
    /// The reply each opened review belongs to (HeldReviewScroll.reviewRows).
    @ObservationIgnored var reviewMessages: [UUID: UUID] = [:]
    /// The last few review scroll steps (agent-test reports only): what was asked and what each move did.
    @ObservationIgnored private(set) var reviewLog: [String] = []
    func noteReview(_ line: String) { reviewLog.append(line); if reviewLog.count > 24 { reviewLog.removeFirst(reviewLog.count - 24) } }
    /// Each open review's frame in the viewport, as last measured.
    @ObservationIgnored var reviewFrames: [UUID: CGRect] = [:]
    /// Held-change controls' frames in the viewport (HeldControlFrames); agent-test reports only.
    @ObservationIgnored var heldControlFrames: [String: CGRect] = [:]
    /// The question badge's and question bar's controls in the window (QuestionControlFrame); agent-test reports only.
    @ObservationIgnored var questionControlFrames: [String: CGRect] = [:]
    func requestReview(_ event: HeldReviewScroll.Event, message: UUID) {
        reviewRequest = .init(serial: UUID(), message: message, event: event)
        noteReview("request \(event) ticket=\(scrollTicket) paused=\(followPaused)")
    }
    /// Height of the capacity notice over the bottom of this room's writing space (0 when
    /// there is none): the text is inset by this much so the notice hides no line of it.
    var waitsInset: CGFloat = 0
    /// Set once the room has left the screen (no column shows it any more).
    @ObservationIgnored private(set) var retired = false
    /// The room this state belongs to (RoomUIBook sets it). Read only by the blank-chat recorder.
    @ObservationIgnored var room: UUID?
    /// Rows the transcript was last asked to draw: the newest-messages window, and the rows
    /// in it that are actually listed (not held back or hidden). Blank-chat recorder only.
    @ObservationIgnored var drawPlan = BlankChatDrawPlan()
    /// The last pause or resume of following, with its cause (blank-chat recorder only).
    @ObservationIgnored private(set) var lastFollowChange: BlankChatFollowChange?
    /// The follow inputs when following last changed, to tell which one changed next time.
    @ObservationIgnored var followInputs: BlankChatFollowInputs?
    @ObservationIgnored private var pendingCause: (cause: FollowCause, detail: () -> String)?
    private func followPausedChanged() {
        shortRoomLead = followPaused ? max(contentTop, shortRoomLead) : 0
        if !followPaused { heldHeight = nil }
        let cause = pendingCause?.cause ?? .unattributed
        lastFollowChange = BlankChatFollowChange(cause: cause, paused: followPaused, at: Date())
        noteFollow(cause, paused: followPaused, pendingCause?.detail ?? { "" }, kept: false)
    }
    private func noteFollow(_ cause: FollowCause, paused: Bool, _ detail: @escaping () -> String, kept: Bool) {
        // Views change this on the main thread; anything else is simply not recorded.
        guard Thread.isMainThread else { return }
        let room = room, ticket = intent.ticket
        MainActor.assumeIsolated {
            guard BlankChatRecorder.enabled else { return }
            let kind = kept ? "follow-resume-kept" : (paused ? "follow-paused" : "follow-resumed")
            BlankChatRecorder.note(room, kind, "cause=" + cause.rawValue + " ticket=\(ticket)" + BlankChatReport.suffix(detail()))
        }
    }
    /// Rows on screen, top to bottom, as [id, top, height] (agent-test reports only).
    func onScreenRowsReport() -> [[String]] {
        let viewport = rowFrames.viewport
        return rowFrames.frames.filter { $0.value.height > 0 && $0.value.maxY > 0 && $0.value.minY < viewport }.sorted { $0.value.minY < $1.value.minY }
            .map { [$0.key.uuidString, String(format: "%.0f", Double($0.value.minY)), String(format: "%.0f", Double($0.value.height))] }
    }
    /// This room's recent blank-chat recorder lines (agent-test reports only; Staging records them).
    @MainActor func recorderReport() -> [String] {
        guard BlankChatRecorder.enabled, let room else { return [] }
        return BlankChatRecorder.recent(1500).filter { $0.room == room }.suffix(400).map { String(format: "%.3f ", $0.time.timeIntervalSince1970) + $0.kind + " " + $0.detail }
    }
    /// The first message the transcript drew, and the message count the arrival handler last
    /// handled. Replies arriving while Jason reads are first drawn before the handler runs; drawn
    /// then with the old window, the rows at its top dropped out for that frame and every row below
    /// jumped up by their height (an exact-height transcript shows that; a re-seat measured in that
    /// frame then scrolled to the wrong place). Until the handler has run, a paused room keeps its
    /// first drawn row, which is the window the handler is about to set (TranscriptWindow.holding).
    @ObservationIgnored private(set) var firstDrawn: UUID?
    @ObservationIgnored var handledCount: Int?
    func drew(_ first: UUID?) { firstDrawn = first }
    /// The transcript drew this window: its first row (above), and the display cache kept to it.
    /// One call from the transcript's builder, which is already at the type checker's limit.
    func drewWindow(_ window: ArraySlice<Message>) { drew(window.first?.id); keepDisplayed(window) }
    /// The oldest reply still being written that has words, when the normal window no longer reaches
    /// it: the window is widened to it, so a reply never leaves the page while it is being written,
    /// however many messages follow it. It is kept while Jason reads (the rows under him must not go
    /// when the reply ends) and let go once the room follows its newest words again.
    @ObservationIgnored private var writingReach: UUID?
    /// The furthest back the window is widened for that.
    static let writingReachLimit = 200
    func writingLimit(_ limit: Int, _ all: [Message], paused: Bool, isWriting: (Message) -> Bool) -> Int {
        if let index = all.suffix(Self.writingReachLimit).firstIndex(where: isWriting) {
            if !paused || writingReach.flatMap({ id in all.firstIndex { $0.id == id } }).map({ index < $0 }) != false { writingReach = all[index].id }
        } else if !paused { writingReach = nil }
        return RoomDisplayWindow.limit(base: RoomDisplayWindow.limit(base: limit, items: all, reaching: writingReach), items: all, reaching: moveReach)
    }
    func drawnLimit(_ limit: Int, _ all: [Message], paused: Bool) -> Int {
        guard let handled = handledCount else { handledCount = all.count; return limit }
        guard paused, all.count > handled, let first = firstDrawn, let index = all.lastIndex(where: { $0.id == first }) else { return limit }
        return max(limit, all.count - index)
    }
    /// The rows drawn while Jason reads (TranscriptSpan): the transcript's builder asks for them on
    /// every redraw, and every measured layout may slide them. Not observed itself; a slide bumps
    /// `spanRevision`, which is, so the transcript redraws only when the drawn rows change.
    @ObservationIgnored var span = TranscriptSpan()
    private(set) var spanRevision = 0
    /// What the last redraw drew (agent-test reports; whether the newest message is drawn).
    @ObservationIgnored private(set) var lastDrawn: TranscriptSpan.Drawn?
    func drawnRows(_ all: [Message], start: Int, anchor: Int?, focus: Bool, cut: Bool) -> TranscriptSpan.Drawn {
        _ = spanRevision
        windowFirst = all.indices.contains(start) ? all[start].id : nil
        let drawn = span.drawn(all.map(\.id), start: start, anchor: anchor, focus: focus, cut: cut)
        lastDrawn = drawn
        return drawn
    }
    /// A measured layout (any scroll included): slide the drawn rows toward the reader.
    func slideSpan(_ all: [Message], start: Int, width: CGFloat, cut: Bool) -> TranscriptSpan.Slide {
        let slide = span.slide(all.map(\.id), start: start, frames: rowFrames.frames, viewport: rowFrames.viewport, width: width, cut: cut)
        if slide != .none { spanRevision &+= 1 }
        return slide
    }
    /// Show earlier with released rows above: bring the nearest block back, as scrolling to it does.
    func restoreReleasedBlock() -> Bool {
        guard let last = span.released.last else { return false }
        span.released.removeLast(); span.top = last.first
        if span.released.isEmpty { span.releasedWidth = nil }
        spanRevision &+= 1; return true
    }
    /// Show earlier: the window's start moves up, so the drawn rows start there again.
    func showFromWindowStart(keeping row: UUID?) { span.top = nil; span.released = []; span.releasedWidth = nil; span.keep = row; spanRevision &+= 1 }
    /// Find's matches in this room, kept per message while its text is unchanged (windowed-1). Every
    /// read searched all of the room's text again: 4,000 messages, 5.7 MB, several reads a redraw and
    /// a redraw for every streamed word, so a room with Find open took over a second per word
    /// (blank-cache-2). An unchanged message's text is the same string storage, so the check is cheap;
    /// only the reply being written is searched again. Same matches, in the same order, as
    /// SearchHit.find(in:query:).
    @ObservationIgnored private var hitQuery = ""
    @ObservationIgnored private var hitRows: [UUID: (text: String, tidied: [String]?, hits: [SearchHit])] = [:]
    @ObservationIgnored private(set) var hitSearches = 0
    func searchHits(_ messages: [Message], query: String) -> [SearchHit] {
        guard !query.isEmpty else { if !hitRows.isEmpty { hitRows = [:] }; hitQuery = ""; return [] }
        if query != hitQuery { hitQuery = query; hitRows = [:] }
        if hitRows.count > messages.count + 64 { let ids = Set(messages.map(\.id)); hitRows = hitRows.filter { ids.contains($0.key) } }
        var out: [SearchHit] = []
        for message in messages {
            let tidied = message.replyDetails?.fragments
            if let kept = hitRows[message.id], kept.text == message.text, kept.tidied == tidied { out += kept.hits; continue }
            // A match is a line of the reply as it is drawn, without what moved to its Details.
            let hits = SearchHit.find(in: [ReplyTidy.shown(message)], query: query)
            hitSearches += 1
            hitRows[message.id] = (message.text, tidied, hits); out += hits
        }
        return out
    }
    /// Back to the normal window (Latest, Back to recent, Send, Find closed): forget the span.
    func resetSpan() {
        span = TranscriptSpan(); spanRevision &+= 1
        hold = nil; moveReach = nil
        if !followPaused { shortRoomLead = 0; heldHeight = nil }
    }
    /// The resize re-seat is over (done, or Jason scrolled): the row read at the width change no
    /// longer needs holding (TranscriptSpan.resizeHold).
    func endResizeHold() { span.resizeHold = nil }
    /// A question jump or Find step, even to the match or question already placed: once Jason has
    /// read away from it (the row being read leads), the drawn rows are placed around it again, as
    /// for a new one, so the jump has a drawn row to land on.
    func focusNavigated() { guard span.readerLeads else { return }; span = TranscriptSpan(); spanRevision &+= 1 }
    /// The last redraw drew the newest message (nothing newer is waiting below the drawn rows).
    var drawsNewest: Bool { (lastDrawn?.newer ?? 0) == 0 }
    /// Each drawn message as shown (Message.forDisplay parses its whole text for markers), kept
    /// while the message and who wrote it are unchanged: every row is laid out on every redraw,
    /// and only a streaming reply changes between them.
    ///
    /// What it holds follows what the room draws, not a count (blank-cache-1). A count that
    /// emptied the cache when full re-parsed every row on every redraw once a room drew more rows
    /// than it held (401 long replies: 0.7 ms became 450 ms a redraw), and evicting the oldest
    /// entry instead misses on every row of a sweep larger than the cache, since each redraw
    /// visits the rows in the same order. So:
    /// - every row the room draws stays cached while it is unchanged, however many there are
    ///   (while Jason reads, every reply that arrives stays drawn, so the full part grows);
    /// - a message that leaves the drawn window (Latest, Back to recent, Find closed) or the room
    ///   (the room left the screen) is let go at once (`keepDisplayed`, `retire`);
    /// - a hard limit on the parsed text kept: once reached, further rows are shown parsed but
    ///   not kept, so the rows already kept keep hitting and a room past the limit costs only
    ///   its extra rows, never a sudden re-parse of all of them.
    /// `shown` is nil when the display is the message itself (no marker to hide: most replies),
    /// so such a row keeps no second copy of its text.
    private struct Shown { let source: Message; let shown: Message?; let bytes: Int }
    @ObservationIgnored private var shown: [UUID: Shown] = [:]
    @ObservationIgnored private var shownBytes = 0
    /// The drawn window the cache was last trimmed to (count, first and last message).
    @ObservationIgnored private var keptWindow: (count: Int, first: UUID?, last: UUID?)?
    /// The most parsed display text kept for one room, counted with a small per-entry overhead.
    /// About 2,400 long (13 KB) replies whose display differs from their text; a reply with no
    /// marker to hide counts only the overhead (about 130,000 of them).
    static let displayCacheLimit = 32 << 20
    static let displayEntryOverhead = 256
    func displayed(_ message: Message) -> Message {
        guard message.displayHidesMarkers || ReplyTidy.applies(to: message) else { return message }
        if let cached = shown[message.id] {
            if cached.source == message { displayHits += 1; return cached.shown ?? message }
            shown[message.id] = nil; shownBytes -= cached.bytes  // changed (a streamed word, a new state): parse again
        }
        displayParses += 1
        let value = message.forDisplay
        let same = value == message
        let bytes = (same ? 0 : value.text.utf8.count) + Self.displayEntryOverhead
        if shownBytes + bytes <= Self.displayCacheLimit { shown[message.id] = Shown(source: message, shown: same ? nil : value, bytes: bytes); shownBytes += bytes }
        return same ? message : value
    }
    /// The transcript's drawn window, on every redraw: entries for messages outside it are let go.
    /// Trimming runs only when the window itself changes (its size or its ends), so an unchanged
    /// redraw costs a comparison.
    func keepDisplayed<Window: BidirectionalCollection<Message>>(_ window: Window) {
        let key = (count: window.count, first: window.first?.id, last: window.last?.id)
        if let kept = keptWindow, kept.count == key.count, kept.first == key.first, kept.last == key.last { return }
        keptWindow = key
        guard !shown.isEmpty else { return }
        let drawn = Set(window.lazy.map(\.id))
        guard shown.keys.contains(where: { !drawn.contains($0) }) else { return }
        shown = shown.filter { drawn.contains($0.key) }  // a new, right-sized table, so the old storage is freed too
        shownBytes = shown.values.reduce(0) { $0 + $1.bytes }
    }
    /// How the display cache is doing (agent-test reports and tests): its size, rows served from it, rows parsed.
    @ObservationIgnored private(set) var displayHits = 0
    @ObservationIgnored private(set) var displayParses = 0
    var displayCacheReport: [String: Int] {
        ["entries": shown.count, "bytes": shownBytes, "hits": displayHits, "parses": displayParses]
    }
    /// The room a question jump compares its ticket with: this room while it is on screen in
    /// any column, nothing once it has left. Which room is being written in plays no part.
    func onScreenRoom(_ id: UUID) -> UUID? { retired ? nil : id }
    /// The room left the screen: stop what was in flight for it (question jumps, settling
    /// scrolls). Its state is not reused; a room opened again starts fresh.
    func retire() {
        retired = true
        questionNav.end(); questionJumpSerial += 1
        anchorSettlement?.cancel(); anchorSettlement = nil
        resizeRestore?.cancel(); resizeRestore = nil; resizeAnchor = nil; resizePlace = nil
        shown = [:]; shownBytes = 0; keptWindow = nil
        span = TranscriptSpan(); lastDrawn = nil
        hitRows = [:]; hitQuery = ""
    }
}

/// Every open room's view state, by room.
final class RoomUIBook {
    private var rooms: [UUID: RoomUI] = [:]
    func ui(_ id: UUID) -> RoomUI {
        if let ui = rooms[id] { return ui }
        let ui = RoomUI(); ui.room = id; rooms[id] = ui; return ui
    }
    /// Rooms no longer open in any column are forgotten.
    func keep(_ open: Set<UUID>) {
        for (id, ui) in rooms where !open.contains(id) { ui.retire() }
        rooms = rooms.filter { open.contains($0.key) }
    }
    var known: Set<UUID> { Set(rooms.keys) }
    /// The book the window is drawing from. Read only by the private agent-test driver, to
    /// report what each room's column holds; nothing in the app's behaviour uses it.
    static weak var mounted: RoomUIBook?
    @MainActor func snapshot() -> [UUID: [String: Any]] {
        rooms.mapValues { ["followPaused": $0.followPaused, "newReplies": $0.newReplies, "showOptions": $0.showOptions, "showContext": $0.showContext,
                           "showTeamSettings": $0.showTeamSettings, "showFind": $0.showFind, "search": $0.messageSearch, "shownLimit": $0.shownLimit,
                           "questionActive": $0.questionNav.isActive, "questionTarget": $0.questionNav.target?.uuidString ?? "", "waitsInset": Double($0.waitsInset), "readingAnchor": $0.readingAnchor?.uuidString ?? "",
                           "openReviews": $0.heldReviews.open.keys.map(\.uuidString).sorted(), "reviewLog": $0.reviewLog, "reviewFrames": Dictionary(uniqueKeysWithValues: $0.reviewFrames.map { ($0.key.uuidString, [Double($0.value.minY), Double($0.value.height)]) }),
                           "reviewLanding": $0.reviewLandingTicket != nil && $0.isCurrentScroll($0.reviewLandingTicket),
                           "readingPlace": $0.readingPlace.map { [$0.id.uuidString, String(format: "%.1f", Double($0.offset))] } ?? [],
                           "questionControls": Dictionary(uniqueKeysWithValues: $0.questionControlFrames.map { ($0.key, [Double($0.value.minX), Double($0.value.minY), Double($0.value.width), Double($0.value.height)]) }),
                           "heldControls": Dictionary(uniqueKeysWithValues: $0.heldControlFrames.map { ($0.key, [Double($0.value.minX), Double($0.value.minY), Double($0.value.width), Double($0.value.height)]) }),
                           "rowsDrawn": $0.rowFrames.frames.count, "span": $0.span.report, "drawn": $0.lastDrawn.map { ["from": $0.range.lowerBound, "to": $0.range.upperBound, "rows": $0.count, "spacer": Double($0.spacer), "hiddenAbove": $0.hiddenAbove, "newer": $0.newer] as [String: Any] } ?? [:], "viewport": Double($0.rowFrames.viewport),
                           "rowsOnScreen": ReadingPlace.onScreenCount($0.rowFrames.frames, viewport: $0.rowFrames.viewport),
                           // Each row on screen by id, top to bottom, and the recorder's recent lines for
                           // this room (agent-test reports only).
                           "onScreenRows": $0.onScreenRowsReport(), "blankChatRecent": $0.recorderReport(),
                           // The display cache's size and how many rows it served or parsed (agent-test reports only).
                           "displayCache": $0.displayCacheReport] }
    }
}

/// The rules every column's transcript follows, in one place so they can be tested
/// without a window.
enum RoomScroll {
    /// A column follows new words when "Auto-scroll replies by default" is on, the reader
    /// hasn't scrolled up in that column, and Find isn't holding it on a match.
    static func follows(autoScroll: Bool, paused: Bool, searching: Bool) -> Bool { autoScroll && !paused && !searching }
    /// A column that changes size (the window, or another column opening or closing) goes
    /// back to its newest words only when it is following; a column being read keeps its place.
    static func repinsOnResize(following: Bool) -> Bool { following }
    /// Waits (ms) between the scrolls back to the newest words after a resize.
    static let repinDelays = [50, 100, 150, 300, 600]
    static func newestIsVisible(contentEnd: CGFloat?, viewport: CGFloat, drawsNewest: Bool, searching: Bool) -> Bool {
        guard drawsNewest, !searching, let contentEnd, contentEnd >= 0, viewport > 0 else { return false }
        return TranscriptFlow.isAtEnd(contentEnd: contentEnd, viewport: viewport)
    }

    /// Changes whenever the room's newest words change: a new message, or more text in a
    /// reply still arriving. Each column watches only its own room's signal, so a reply in
    /// one room never moves another room's column.
    static func signal(_ messages: [Message]) -> UInt64 {
        var hasher = Hasher()
        hasher.combine(messages.count)
        for message in messages.suffix(6) { hasher.combine(message.id); hasher.combine(message.text.utf16.count); hasher.combine(message.state) }
        return UInt64(bitPattern: Int64(hasher.finalize()))
    }
    /// What a column does when its room's signal changes.
    enum Arrival: Equatable { case follow, stay }
    static func onReply(autoScroll: Bool, paused: Bool, searching: Bool) -> Arrival {
        follows(autoScroll: autoScroll, paused: paused, searching: searching) ? .follow : .stay
    }
}

/// What a teammate is doing in one room, shown on that room's own chip. It is read from
/// the room's own messages, so the same teammate can be replying in one column and simply
/// in the chat in the column beside it.
enum RoomTeammateStatus: String, Equatable {
    case inChat = "in chat", queued, replying
    static func of(_ agent: String, messages: [Message], working: Bool) -> RoomTeammateStatus {
        guard working, let name = names[agent] else { return .inChat }
        var queued = false
        for message in messages.suffix(40).reversed() where message.author == name {
            if message.state == "streaming" { return .replying }
            if message.state == "queued" { queued = true }
        }
        return queued ? .queued : .replying
    }
}

/// A teammate's connection relative to the room where the user is writing.
enum TeammateConnection: Equatable {
    case connected, connecting, needsStop, disconnectedHere, offHere, notConnected, unknown

    var label: String {
        switch self {
        case .connected: return "Connected"
        case .connecting: return "Connecting…"
        case .needsStop: return "Previous reply unconfirmed"
        case .disconnectedHere: return "Disconnected here"
        case .offHere: return "Off in this room"
        case .notConnected: return "Not connected"
        case .unknown: return "Connection unconfirmed"
        }
    }
    static func label(_ states: [String]) -> String {
        if states.contains("connected") { return "Connected" }
        if states.contains("connecting") { return "Connecting…" }
        if states.contains("needsStop") { return "Previous reply unconfirmed" }
        return "Not connected"
    }
}
struct TeammateConnectionLine: View {
    let status: TeammateConnection
    var retry: (() -> Void)?
    var retryDisabled = false

    private var light: Color {
        switch status {
        case .connected: return Color(red: 0.40, green: 0.77, blue: 0.57)
        case .connecting, .needsStop: return .orange
        case .disconnectedHere: return .red
        case .offHere, .notConnected, .unknown: return .gray
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(light).frame(width: 5, height: 5).padding(.horizontal, 4).accessibilityHidden(true)
            if status == .disconnectedHere, let retry {
                let button = Button("Reconnect", action: retry).buttonStyle(.link).disabled(retryDisabled)
                    .help("Reconnect this teammate in the focused room")
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 4) {
                        Text(status.label + " ·").foregroundStyle(.secondary)
                        button
                    }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(status.label).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                        button
                    }
                }
            } else {
                Text(status.label).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.font(.system(size: 10))
    }
}

/// The view state the open room's bars and every column's body share, by name.
protocol RoomScoped {
    var ui: RoomUI { get }
    var roomMessages: [Message] { get }
}
extension RoomScoped {
    /// Read-only here: pause with pauseFollowing, resume only through one of Jason's ways back.
    var followPaused: Bool { ui.followPaused }
    func pauseFollowing(_ reason: ScrollIntent.Pause) { ui.pauseFollowing(reason) }
    func resumeFollowing(_ reason: ScrollIntent.Resume) { ui.resumeFollowing(reason) }
    var readingPlace: ReadingPlace? { get { ui.readingPlace } nonmutating set { ui.readingPlace = newValue } }
    var stableReadingPlace: ReadingPlace? { get { ui.stableReadingPlace } nonmutating set { ui.stableReadingPlace = newValue } }
    var resizePlace: ReadingPlace? { get { ui.resizePlace } nonmutating set { ui.resizePlace = newValue } }
    var newReplies: Bool { get { ui.newReplies } nonmutating set { ui.newReplies = newValue } }
    var pinnedPrompt: UUID? { get { ui.pinnedPrompt } nonmutating set { ui.pinnedPrompt = newValue } }
    var rowFrames: TranscriptFrameBox { ui.rowFrames }
    var roundPrompt: UUID? { get { ui.roundPrompt } nonmutating set { ui.roundPrompt = newValue } }
    var transcriptEndY: CGFloat? { get { ui.transcriptEndY } nonmutating set { ui.transcriptEndY = newValue } }
    var followGlide: Bool { get { ui.followGlide } nonmutating set { ui.followGlide = newValue } }
    var readingAnchor: UUID? { get { ui.readingAnchor } nonmutating set { ui.readingAnchor = newValue } }
    var stableReadingAnchor: UUID? { get { ui.stableReadingAnchor } nonmutating set { ui.stableReadingAnchor = newValue } }
    var anchorSettlement: Task<Void, Never>? { get { ui.anchorSettlement } nonmutating set { ui.anchorSettlement = newValue } }
    var resizeAnchor: UUID? { get { ui.resizeAnchor } nonmutating set { ui.resizeAnchor = newValue } }
    var resizeRestore: Task<Void, Never>? { get { ui.resizeRestore } nonmutating set { ui.resizeRestore = newValue } }
    var hitIndex: Int { get { ui.hitIndex } nonmutating set { ui.hitIndex = newValue } }
    var messageSearch: String { get { ui.messageSearch } nonmutating set { ui.messageSearch = newValue } }
    var showFind: Bool { get { ui.showFind } nonmutating set { ui.showFind = newValue } }
    var showContext: Bool { get { ui.showContext } nonmutating set { ui.showContext = newValue } }
    var showOptions: Bool { get { ui.showOptions } nonmutating set { ui.showOptions = newValue } }
    var showTeamSettings: Bool { get { ui.showTeamSettings } nonmutating set { ui.showTeamSettings = newValue } }
    var teamSettingsAgent: String { get { ui.teamSettingsAgent } nonmutating set { ui.teamSettingsAgent = newValue } }
    var composerFocusRequest: UUID { get { ui.composerFocusRequest } nonmutating set { ui.composerFocusRequest = newValue } }
    var shownLimit: Int { get { ui.shownLimit } nonmutating set { ui.shownLimit = newValue } }
    var questionNav: QuestionNavigator { get { ui.questionNav } nonmutating set { ui.questionNav = newValue } }
    var questionScroll: UUID { get { ui.questionScroll } nonmutating set { ui.questionScroll = newValue } }
    var recentRequest: UUID { get { ui.recentRequest } nonmutating set { ui.recentRequest = newValue } }
    var questionReach: UUID? { get { ui.questionReach } nonmutating set { ui.questionReach = newValue } }
    var questionJumpSerial: Int { get { ui.questionJumpSerial } nonmutating set { ui.questionJumpSerial = newValue } }
    var edgeRestoreSerial: Int { get { ui.edgeRestoreSerial } nonmutating set { ui.edgeRestoreSerial = newValue } }
    var findReading: FindReadingRow { get { ui.findReading } nonmutating set { ui.findReading = newValue } }

    var searchHits: [SearchHit] { ui.searchHits(roomMessages, query: messageSearch) }
    var currentHit: SearchHit? { searchHits.indices.contains(hitIndex) ? searchHits[hitIndex] : nil }
    func moveHit(_ offset: Int) { guard !searchHits.isEmpty else { return }; pauseFollowing(.find); hitIndex = (hitIndex + offset + searchHits.count) % searchHits.count }
}

/// The routing cue belongs to the draft, independent of the recipient chips.
struct DraftAnswerNotice: View {
    let author: String
    var problem: String? = nil
    /// Teammates who might have asked, when Silkwire can't tell which one did (teammate-names-1,
    /// round 3). Each sends this draft to that teammate only; nothing goes until Jason picks one.
    var choices: [ConversationStore.AskerChoice] = []
    var choose: (String) -> Void = { _ in }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Answering \(author)").foregroundStyle(SilkwireTheme.accent)
                .help("This message goes only to \(author). Your selected recipients stay the same for your next ordinary message.")
            if let problem { Text(problem).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            ForEach(choices) { choice in
                Button { choose(choice.agent) } label: {
                    Label("Send only to " + choice.label, systemImage: "arrowshape.turn.up.left").lineLimit(2).multilineTextAlignment(.leading)
                }
                .buttonStyle(.link).disabled(!choice.ready)
                .help(choice.ready ? "Sends this answer to this teammate only." : "\(choice.label) isn't connected in this room.")
                .accessibilityIdentifier("composer.answering.to." + choice.agent)
            }
        }.font(.caption).frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("composer.answering")
    }
}

/// Questions polish: a choice clicked while the composer had words or attachments. It never
/// goes into the draft; it waits here with its own Send and Cancel, and either one leaves the
/// draft's text, attachments and recipients exactly as they are.
struct AnswerChipView: View {
    let chip: QuestionClicks.Chip
    /// Its answer is on its way: nothing to click until it lands or fails.
    var sending = false
    let send: () -> Void
    let cancel: () -> Void
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "arrowshape.turn.up.left").font(.system(size: 11, weight: .semibold)).foregroundStyle(SilkwireTheme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(chip.title).font(.system(size: 13, weight: .medium)).foregroundStyle(SilkwireTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let note = chip.note(sending: sending) {
                    Text(note).font(.system(size: 12)).foregroundStyle(chip.outcome == nil || sending ? Color.secondary : Color.orange)
                        .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("answerChip.note")
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            // After an unconfirmed delivery there is no resend here, only Close (fix round 2).
            if chip.canResend {
                Button(chip.outcome == nil || sending ? "Send" : "Send again", action: send).buttonStyle(SoftAccentButtonStyle(small: true)).tint(SilkwireTheme.accent)
                    .help("Send this answer to \(chip.author) only. Your draft stays as it is.").accessibilityIdentifier("answerChip.send")
                    .disabled(sending)
            }
            Button(chip.canResend ? "Cancel" : "Close", action: cancel).buttonStyle(.borderless).font(.system(size: 12)).foregroundStyle(.secondary)
                .help(chip.canResend ? "Don't send this answer. Your draft stays as it is." : "Remove this note. Nothing is sent. Your draft stays as it is.").accessibilityIdentifier("answerChip.cancel")
                .disabled(sending)
        }
        .padding(.horizontal, 11).padding(.vertical, 7)
        .background(SilkwireTheme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(SilkwireTheme.accent.opacity(0.4)))
        .accessibilityElement(children: .contain).accessibilityLabel(chip.title)
    }
}

/// How long a question jumped to stays outlined before the outline fades (Questions polish).
enum QuestionFlash {
    nonisolated(unsafe) static var milliseconds = 1600
}
