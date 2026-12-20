import AppKit
import Foundation
import SwiftUI

/// A room's arrival, departure and switch, in one modifier so the transcript's long
/// modifier chain stays cheap to type-check. Leaving or switching a room stands its
/// pending blank capture down (Eve's review).
struct BlankChatRoomLifecycle: ViewModifier {
    let room: UUID
    let appeared: () -> Void
    func body(content: Content) -> some View {
        content
            .onAppear(perform: appeared)
            .onDisappear { BlankChatRecorder.roomGone(room) }
            .onChange(of: room) { old, _ in BlankChatRecorder.roomGone(old); appeared() }
    }
}

// Blank-chat flight recorder (Jason, Nov 14). Diagnosis only: it never moves the view.
// Each room's scroll and layout events go into a small in-memory ring. When a room has
// messages but none of them on screen for half a second, or Jason chooses Help > Mark
// Blank Chat (Option-Command-B), the recent events and each room's scroll state are
// written to Staging's Diagnostics/Blank Chat folder. Only ids, counts and positions are
// kept: never message text, never keystrokes. Staging only; the working app records nothing.

struct BlankChatEvent: Equatable {
    let time: Date
    let room: UUID?
    let kind: String
    let detail: String
}

// Nov 17 upgrade (the 21:08:59 Nov 16 capture showed following=false, then true at the blank,
// with no reason logged). Every pause and resume of following now names its cause, and every
// follow change, message arrival, edge flip and zero-row moment carries the column's layout:
// room and column, rows it should draw against rows actually drawn, anchors and edge, and the
// real scroll offset. Still ids, counts, positions and fixed names only.

/// Why a room's following paused or resumed: the code path or the action that did it.
enum FollowCause: String, CaseIterable {
    // Resumes (ScrollIntent.Resume: only Jason's own ways back)
    /// Jason scrolled to the real bottom himself (ScrollIntent.endMeasured).
    case reachedEnd = "reached-end"
    /// Jason sent a message in this room.
    case sent
    /// Latest / Back to recent: the floating button or the question bar (the "back-to-recent" note says which).
    case latest
    /// Find closed and the row being read was no longer drawn, so the room went to the newest words.
    case findClosedToLatest = "find-closed-to-latest"
    /// Auto-scroll replies was turned on in room options.
    case autoScrollTurnedOn = "auto-scroll-turned-on"
    /// The room's window appeared (ConversationView.onAppear).
    case windowAppeared = "window-appeared"
    // Pauses (ScrollIntent.Pause)
    /// Jason scrolled back toward older words in this column.
    case userScroll = "user-scroll"
    /// Find opened with a search, or stepped to another match.
    case find
    /// The question badge's stepper or a question jump.
    case question
    /// The Last read button.
    case lastReadButton = "last-read-button"
    /// A held change's full review opened (it lands at its first line).
    case reviewOpened = "review-opened"
    /// Show earlier: Jason chose to read older messages (windowed-1).
    case showEarlier = "show-earlier"
    /// A click or a selection in the transcript.
    case transcriptClick = "transcript-click"
    /// A design or acceptance fixture (SILKWIRE_TESTING builds only).
    case testFixture = "test-fixture"
    /// A change that did not name its cause. Logged so no path changes following unrecorded.
    case unattributed

    init(_ reason: ScrollIntent.Resume) {
        switch reason {
        case .userScrolledToEnd: self = .reachedEnd
        case .send: self = .sent
        case .latest: self = .latest
        case .findClosed: self = .findClosedToLatest
        case .autoScrollOn: self = .autoScrollTurnedOn
        case .opened: self = .windowAppeared
        }
    }
    init(_ reason: ScrollIntent.Pause) {
        switch reason {
        case .userScrolledBack: self = .userScroll
        case .find: self = .find
        case .question: self = .question
        case .lastRead: self = .lastReadButton
        case .review: self = .reviewOpened
        case .design: self = .testFixture
        case .showEarlier: self = .showEarlier
        case .reading: self = .transcriptClick
        }
    }
}

/// Which button took the room back to its newest words (the "back-to-recent" note).
enum RecentButton: String {
    case latestButton = "latest-button"
    case questionBarBackToRecent = "question-bar-back-to-recent"
}

struct BlankChatFollowChange: Equatable {
    let cause: FollowCause
    let paused: Bool
    let at: Date
}

/// What decides whether a column follows (RoomScroll.follows), kept to tell which of them changed.
struct BlankChatFollowInputs: Equatable {
    var paused: Bool
    var find: Bool
    var autoScroll: Bool
}

/// The rows a transcript was last asked to draw: its newest-messages window, and the rows in
/// that window it lists (held-back replies and hidden machinery lines are left out).
struct BlankChatDrawPlan: Equatable {
    var window = 0
    var eligible = 0
}

/// The transcript scroll view's real geometry, read only when something is recorded.
struct BlankChatClip: Equatable {
    var offset: Double
    var document: Double
    var visible: Double
    var fromBottom: Double { document - offset - visible }
    @MainActor init?(_ scroll: NSScrollView?) {
        guard let scroll, let document = scroll.documentView else { return nil }
        offset = Double(scroll.contentView.bounds.origin.y); self.document = Double(document.frame.height); visible = Double(scroll.contentView.bounds.height)
    }
    init(offset: Double, document: Double, visible: Double) { self.offset = offset; self.document = document; self.visible = visible }
}

/// One column's layout at one moment. Only ids, counts, positions and fixed names can be
/// stored here: there is deliberately no field that could hold message or note text.
struct BlankChatLayout: Equatable {
    enum Column: String { case open, side }
    // Room and column
    var room: UUID
    var column: Column
    var writing: Bool
    var x: Double
    var width: Double
    // Rows: what the chat should draw, and what it drew
    var messages: Int
    var drawnLimit: Int
    var hidden: Int
    var plan: BlankChatDrawPlan
    var measured: Int
    var onScreen: Int
    var topRow: UUID?
    // Following
    var following: Bool
    var paused: Bool
    var find: Bool
    var autoScroll: Bool
    var lastChange: BlankChatFollowChange?
    var lastUserScroll: Date?
    // Anchors and edge
    var edge: RoomDisplayWindow.HeldEdge
    var questions: Bool
    var prompt: UUID?
    var pinned: UUID?
    var reading: UUID?
    var stableReading: UUID?
    var viewport: Double
    var contentEnd: Double?
    var clip: BlankChatClip?
    /// The room's scroll-intent ticket (ScrollIntent): every pause, resume or own scroll issues a new one.
    var ticket = 0

    var atEnd: Bool? { contentEnd.map { TranscriptFlow.isAtEnd(contentEnd: CGFloat($0), viewport: CGFloat(viewport)) } }

    func line(now: Date) -> String {
        func id(_ value: UUID?) -> String { BlankChatReport.short(value) }
        func n(_ value: Double) -> String { String(format: "%.0f", value) }
        func ago(_ date: Date?) -> String { date.map { String(format: "%.2fs ago", now.timeIntervalSince($0)) } ?? "never" }
        var change = "none"
        if let lastChange { change = (lastChange.paused ? "paused:" : "resumed:") + lastChange.cause.rawValue + " " + ago(lastChange.at) }
        var clipText = "unread"
        if let clip { clipText = ["offset=" + n(clip.offset), "doc=" + n(clip.document), "visible=" + n(clip.visible), "fromBottom=" + n(clip.fromBottom)].joined(separator: " ") }
        let end: String = contentEnd.map(n) ?? "-"
        let atEndText: String = atEnd.map { $0 ? "true" : "false" } ?? "-"
        // The first group keeps the earlier recorder's names, so old and new captures compare.
        let earlier: [String] = ["messages=\(messages)", "drawnLimit=\(drawnLimit)", "following=\(following)", "paused=\(paused)", "edge=\(edge)",
                                 "questions=\(questions)", "prompt=" + id(prompt), "find=\(find)", "viewport=" + n(viewport), "contentEnd=" + end]
        let columnPart: [String] = ["column=" + column.rawValue, "writing=\(writing)", "x=" + n(x), "w=" + n(width)]
        let rowsPart: [String] = ["rows: window=\(plan.window)", "eligible=\(plan.eligible)", "hidden=\(hidden)", "measured=\(measured)", "onScreen=\(onScreen)", "top=" + id(topRow)]
        let followPart: [String] = ["follow: auto=\(autoScroll)", "last=" + change, "userScroll=" + ago(lastUserScroll), "ticket=\(ticket)"]
        let anchorPart: [String] = ["anchor: pinned=" + id(pinned), "reading=" + id(reading), "stable=" + id(stableReading), "atEnd=" + atEndText, "clip: " + clipText]
        return [earlier, columnPart, rowsPart, followPart, anchorPart].map { $0.joined(separator: " ") }.joined(separator: " || ")
    }
}

/// A one-point view inside a transcript's scroll content (Staging only). It draws nothing,
/// takes no clicks and changes no layout; it only lets the recorder find the scroll view.
struct BlankChatScrollProbe: NSViewRepresentable {
    let box: TranscriptFrameBox
    func makeNSView(context: Context) -> NSView { let view = PassThroughView(); box.probe = view; return view }
    func updateNSView(_ view: NSView, context: Context) { if box.probe !== view { box.probe = view } }
}

/// The newest `capacity` events, oldest first when read.
struct BlankChatRing {
    let capacity: Int
    private(set) var items: [BlankChatEvent] = []
    private var start = 0
    init(capacity: Int) { self.capacity = max(1, capacity) }
    mutating func append(_ event: BlankChatEvent) {
        if items.count < capacity { items.append(event) } else { items[start] = event; start = (start + 1) % capacity }
    }
    var ordered: [BlankChatEvent] { Array(items[start...]) + Array(items[..<start]) }
}

enum BlankChatVisibility: Equatable {
    /// The room has no messages, so an empty view is correct.
    case empty
    /// The view hasn't been measured yet.
    case unmeasured
    /// This many message rows overlap the visible area.
    case showing(Int)
    /// Messages exist but no row overlaps the visible area; `drawn` rows exist off screen.
    case blank(drawn: Int)

    /// Row frames are in the transcript's own viewport coordinates (0 = top edge).
    static func of(frames: [UUID: CGRect], viewport: CGFloat, messageCount: Int) -> BlankChatVisibility {
        of(onScreen: scan(frames, viewport: viewport).onScreen, drawn: frames.count, viewport: viewport, messageCount: messageCount)
    }
    static func of(onScreen: Int, drawn: Int, viewport: CGFloat, messageCount: Int) -> BlankChatVisibility {
        guard messageCount > 0 else { return .empty }
        guard viewport > 0 else { return .unmeasured }
        return onScreen > 0 ? .showing(onScreen) : .blank(drawn: drawn)
    }
    /// One pass over the row frames: rows with height overlapping the view, and the topmost
    /// row overlapping it (any height), as the recorder has always reported them.
    static func scan(_ frames: [UUID: CGRect], viewport: CGFloat) -> (onScreen: Int, top: UUID?) {
        var onScreen = 0, top: UUID?, topY = CGFloat.infinity
        for (id, frame) in frames where frame.maxY > 0 && frame.minY < viewport {
            if frame.height > 0 { onScreen += 1 }
            if frame.minY < topY { topY = frame.minY; top = id }
        }
        return (onScreen, top)
    }
    var isBlank: Bool { if case .blank = self { return true }; return false }
    var label: String {
        switch self {
        case .empty: return "empty-room"
        case .unmeasured: return "unmeasured"
        case .showing(let n): return "showing \(n)"
        case .blank(let drawn): return "BLANK (\(drawn) rows drawn off screen)"
        }
    }
}

/// When a room went blank and whether it came back. Only a shown row ends a blank spell.
struct BlankChatWatch: Equatable {
    enum Change: Equatable { case none, wentBlank(epoch: Int), recovered(after: TimeInterval) }
    private(set) var blankSince: Date?
    private(set) var epoch = 0
    mutating func update(_ visibility: BlankChatVisibility, now: Date) -> Change {
        switch visibility {
        case .blank:
            guard blankSince == nil else { return .none }
            blankSince = now; epoch += 1
            return .wentBlank(epoch: epoch)
        case .showing, .empty:
            guard let since = blankSince else { return .none }
            blankSince = nil
            return .recovered(after: now.timeIntervalSince(since))
        case .unmeasured:
            return .none
        }
    }
    /// Still the same blank spell that started at `epoch`.
    func stillBlank(epoch: Int) -> Bool { blankSince != nil && self.epoch == epoch }
    /// The room left the screen: any spell in progress (and its pending capture) is over.
    /// The epoch moves on, so a capture scheduled earlier can never match a later spell.
    mutating func retire() { blankSince = nil; epoch += 1 }
}

enum BlankChatReport {
    static let eventsPerSnapshot = 500
    static let keptSnapshots = 40
    /// No event detail is kept longer than this (characters); longer ones end in "…".
    static let maxDetail = 700
    /// No snapshot file is larger than this; the oldest event lines give way first.
    /// With keptSnapshots, the folder never holds more than 40 × 400 KB = 16 MB.
    static let maxSnapshotBytes = 400_000

    static func clipped(_ detail: String) -> String {
        detail.count <= maxDetail ? detail : String(detail.prefix(maxDetail - 1)) + "…"
    }
    /// " " + detail, or nothing when there is none.
    static func suffix(_ detail: String) -> String { detail.isEmpty ? "" : " " + detail }
    /// Which inputs changed between two follow states, by name: the cause of a pause or
    /// resume for `paused`, otherwise Find or the auto-scroll setting.
    static func followWhy(_ now: BlankChatFollowInputs, before: BlankChatFollowInputs?, last: BlankChatFollowChange?) -> String {
        guard let before else { return "first-measure" }
        var parts: [String] = []
        if now.paused != before.paused { parts.append(last.map { $0.paused == now.paused ? $0.cause.rawValue : FollowCause.unattributed.rawValue } ?? FollowCause.unattributed.rawValue) }
        if now.find != before.find { parts.append(now.find ? "find-opened" : "find-closed") }
        if now.autoScroll != before.autoScroll { parts.append(now.autoScroll ? "auto-scroll-on" : "auto-scroll-off") }
        return parts.isEmpty ? "unchanged" : parts.joined(separator: "+")
    }
    /// Automatic snapshots for one room at most this often; Jason's marks always save.
    static let autoInterval: TimeInterval = 20
    static let settle: Duration = .milliseconds(500)

    static func short(_ id: UUID?) -> String { id.map { String($0.uuidString.prefix(8)) } ?? "-" }

    static func line(_ event: BlankChatEvent, formatter: DateFormatter) -> String {
        let detail = event.detail.isEmpty ? "" : " " + event.detail
        return formatter.string(from: event.time) + " " + short(event.room) + " " + event.kind + detail
    }

    static func render(reason: String, now: Date, build: String, rooms: [(UUID, String)], events: [BlankChatEvent]) -> String {
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "HH:mm:ss.SSS"
        let stamp = ISO8601DateFormatter().string(from: now)
        var lines = ["Silkwire blank-chat snapshot", "reason: " + reason, "time: " + stamp, "build: " + build, "", "rooms (scroll state when last measured):"]
        if rooms.isEmpty { lines.append("  none measured yet") }
        for (room, state) in rooms { lines.append("  " + short(room) + " " + state) }
        lines.append("")
        lines.append("events, oldest first (time room kind detail):")
        var eventLines = events.suffix(eventsPerSnapshot).map { "  " + line($0, formatter: clock) }
        // Bounded: drop the oldest event lines until the whole snapshot fits.
        var size = lines.reduce(0) { $0 + $1.utf8.count + 1 } + eventLines.reduce(0) { $0 + $1.utf8.count + 1 }
        var dropped = 0
        // 200 bytes stay free for the line saying how many were left out.
        while size > maxSnapshotBytes - 200, !eventLines.isEmpty { size -= eventLines.removeFirst().utf8.count + 1; dropped += 1 }
        if dropped > 0 { lines.append("  (\(dropped) older events left out to keep this file under \(maxSnapshotBytes / 1000) KB)") }
        lines += eventLines
        return lines.joined(separator: "\n") + "\n"
    }

    static func fileName(now: Date, reason: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let tag = reason.hasPrefix("marked") ? "marked" : "auto"
        return "blank-" + f.string(from: now) + "-" + tag + ".txt"
    }

    /// Snapshot names (oldest first) beyond the newest `keep`; only our own files count.
    static func pruned(_ names: [String], keep: Int = keptSnapshots) -> [String] {
        let ours = names.filter { $0.hasPrefix("blank-") && $0.hasSuffix(".txt") }.sorted()
        return Array(ours.dropLast(keep))
    }

    static func dueForAuto(last: Date?, now: Date) -> Bool {
        guard let last else { return true }
        return now.timeIntervalSince(last) >= autoInterval
    }

    /// Writes one snapshot and trims old ones. True only when the file is really on disk.
    static func write(_ text: String, named name: String, in folder: URL) -> Bool {
        let fm = FileManager.default
        let file = folder.appendingPathComponent(name)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file, options: .atomic)
        } catch {
            NSLog("Silkwire blank-chat snapshot not saved: %@", String(describing: error))
            return false
        }
        let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        for old in pruned(names) { try? fm.removeItem(at: folder.appendingPathComponent(old)) }
        return fm.fileExists(atPath: file.path)
    }
}

@MainActor enum BlankChatRecorder {
    private(set) static var enabled = false
    private(set) static var folder: URL?
    private static var ring = BlankChatRing(capacity: 4000)
    private static var watches: [UUID: BlankChatWatch] = [:]
    private static var states: [UUID: String] = [:]
    private static var lastRows: [UUID: RowsKey] = [:]
    private static var lastAuto: [UUID: Date] = [:]
    private static var lastUserScroll: [UUID: Date] = [:]
    /// What the last "rows" line said for a room; a new line is written only when it changes.
    private struct RowsKey: Equatable { let visibility: BlankChatVisibility; let top: UUID?; let drawn: Int; let messages: Int }

    static var build: String { Bundle.main.object(forInfoDictionaryKey: "SilkwireGitRevision") as? String ?? "unknown" }

    /// Staging only. The working app never records.
    static func configure(staging: Bool, library: URL) {
        guard staging, !enabled else { return }
        enabled = true
        folder = library.appendingPathComponent("Diagnostics", isDirectory: true).appendingPathComponent("Blank Chat", isDirectory: true)
        note(nil, "recorder-start", "build=" + build)
    }

    static func note(_ room: UUID?, _ kind: String, _ detail: @autoclosure () -> String = "") {
        guard enabled else { return }
        let now = Date()
        if kind == "user-scroll", let room { lastUserScroll[room] = now }
        ring.append(BlankChatEvent(time: now, room: room, kind: kind, detail: BlankChatReport.clipped(detail())))
    }
    /// When Jason last scrolled this room himself (wheel up or a scrolling key), if ever.
    static func userScrolled(_ room: UUID) -> Date? { lastUserScroll[room] }
    /// The newest events, oldest first (tests and the agent-test driver read these).
    static func recent(_ count: Int) -> [BlankChatEvent] { Array(ring.ordered.suffix(count)) }

    /// Called whenever a room's row positions change. Logs only when what's on screen
    /// changes, and saves a snapshot when the room stays blank for half a second.
    static func observeRows(room: UUID, frames: [UUID: CGRect], viewport: CGFloat, messageCount: Int, state: @autoclosure () -> String) {
        guard enabled else { return }
        // Called on every layout pass (each streamed word too), so this part stays one pass
        // over the frames and a comparison; text is only built when what's on screen changed.
        let scan = BlankChatVisibility.scan(frames, viewport: viewport)
        let visibility = BlankChatVisibility.of(onScreen: scan.onScreen, drawn: frames.count, viewport: viewport, messageCount: messageCount)
        let key = RowsKey(visibility: visibility, top: scan.top, drawn: frames.count, messages: messageCount)
        var summary: String { visibility.label + " top=" + BlankChatReport.short(scan.top) + " drawn=\(frames.count) of \(messageCount)" }
        if lastRows[room] != key {
            lastRows[room] = key
            let full = summary + " | " + state()
            states[room] = full
            // A zero-row moment carries the whole layout; an ordinary change stays one short line.
            note(room, "rows", visibility.isBlank ? full : summary)
        }
        var watch = watches[room] ?? BlankChatWatch()
        let change = watch.update(visibility, now: Date())
        watches[room] = watch
        switch change {
        case .none: return
        case .recovered(let after):
            note(room, "blank-ended", String(format: "after %.2fs", after))
        case .wentBlank(let epoch):
            states[room] = summary + " | " + state()
            note(room, "blank-started", states[room] ?? "")
            Task { @MainActor in
                try? await Task.sleep(for: BlankChatReport.settle)
                guard watches[room]?.stillBlank(epoch: epoch) == true else { return }
                let now = Date()
                guard BlankChatReport.dueForAuto(last: lastAuto[room], now: now) else { note(room, "blank-held", "snapshot skipped (one taken recently)"); return }
                lastAuto[room] = now
                note(room, "blank-held", "saving snapshot")
                save(reason: "auto: room " + BlankChatReport.short(room) + " had messages but none on screen for 0.5s")
            }
        }
    }

    /// The room's column closed or switched rooms: a pending automatic capture stands down,
    /// so leaving a room is never mistaken for a blank chat (Eve's review).
    static func roomGone(_ room: UUID) {
        guard enabled else { return }
        watches[room]?.retire()
        lastRows[room] = nil
        BlankChatTrace.stop(room)
        note(room, "room-disappeared")
    }

    /// Help > Mark Blank Chat. Saves everything recent, for every room. The tink plays
    /// only once the file is really on disk; a failed save beeps instead (Eve's review).
    static func mark() {
        guard enabled else { NSSound.beep(); return }
        note(nil, "jason-marked")
        save(reason: "marked by " + (UserIdentity.name.isEmpty ? "you" : UserIdentity.name)) { saved in
            if saved { NSSound(named: "Tink")?.play() } else { NSSound.beep() }
        }
    }

    private static func save(reason: String, done: (@MainActor (Bool) -> Void)? = nil) {
        guard let folder else { done?(false); return }
        let now = Date()
        let text = BlankChatReport.render(reason: reason, now: now, build: build, rooms: states.sorted { $0.key.uuidString < $1.key.uuidString }.map { ($0.key, $0.value) }, events: ring.ordered)
        let name = BlankChatReport.fileName(now: now, reason: reason)
        Task { @MainActor in
            let saved = await Task.detached(priority: .utility) { BlankChatReport.write(text, named: name, in: folder) }.value
            note(nil, saved ? "snapshot-saved" : "snapshot-failed", name)
            done?(saved)
        }
    }
}

/// A short, fine-grained trace of one column's real scroll state (Staging only), started by an
/// arrival, an edge flip, a follow change or a blank, and kept running while the room stays
/// blank. Each sample: ms since the trace started, the scroll view's offset, document and
/// visible heights, the lazy stack's laid-out top and height in the document, rows SwiftUI
/// reported (measured) and on screen, and the top row. A line is written only when a value
/// changed, so a still room writes nothing. Ids and numbers only.
@MainActor enum BlankChatTrace {
    private final class Run { var start = Date(); var until = Date(); var last = ""; var reason = ""; var timer: Timer?; var wasBlank = false; var blankUntil: Date? }
    private static var runs: [UUID: Run] = [:]
    /// How long one trigger traces, and the longest a blank keeps it running.
    static let window: TimeInterval = 3, blankLimit: TimeInterval = 20, interval: TimeInterval = 1.0 / 120

    static func kick(_ room: UUID, _ box: TranscriptFrameBox, _ reason: String) {
        guard BlankChatRecorder.enabled else { return }
        let now = Date()
        let run = runs[room] ?? Run()
        if run.timer == nil { run.start = now; run.last = ""; run.wasBlank = false; run.blankUntil = nil }
        run.until = max(run.until, now.addingTimeInterval(window))
        let changed = run.timer == nil || run.reason != reason
        run.reason = reason
        runs[room] = run
        if changed { BlankChatRecorder.note(room, "trace-kick", reason) }
        guard run.timer == nil else { return }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak box] _ in
            MainActor.assumeIsolated { tick(room, box) }
        }
        RunLoop.main.add(timer, forMode: .common)
        run.timer = timer
        tick(room, box)
    }
    static func stop(_ room: UUID) { runs[room]?.timer?.invalidate(); runs[room] = nil }

    /// One sample's text (exposed for tests).
    static func line(ms: Int, offset: Double, document: Double, visible: Double, stackTop: Double?, stackHeight: Double?, measured: Int, onScreen: Int, top: UUID?) -> String {
        func n(_ v: Double) -> String { String(format: "%.0f", v) }
        let stack = stackTop.map { n($0) + "+" + n(stackHeight ?? 0) } ?? "-"
        return "+\(ms)ms off=" + n(offset) + " doc=" + n(document) + " vis=" + n(visible) + " fromBottom=" + n(document - offset - visible) + " stack=" + stack + " rows=\(measured)/\(onScreen) top=" + BlankChatReport.short(top)
    }

    private static func tick(_ room: UUID, _ box: TranscriptFrameBox?) {
        guard let run = runs[room] else { return }
        let now = Date()
        guard let box, let probe = box.probe, let scroll = probe.enclosingScrollView, let document = scroll.documentView else {
            run.timer?.invalidate(); runs[room] = nil; return
        }
        let scan = BlankChatVisibility.scan(box.frames, viewport: box.viewport)
        let blank = scan.onScreen == 0
        if blank && !run.wasBlank { run.blankUntil = now.addingTimeInterval(blankLimit) }
        if !blank && run.wasBlank { run.until = max(run.until, now.addingTimeInterval(1)) }
        run.wasBlank = blank
        let stack = probe.convert(probe.bounds, to: document)
        let text = line(ms: Int(now.timeIntervalSince(run.start) * 1000), offset: Double(scroll.contentView.bounds.origin.y), document: Double(document.frame.height), visible: Double(scroll.contentView.bounds.height),
                        stackTop: Double(stack.minY), stackHeight: Double(stack.height), measured: box.frames.count, onScreen: scan.onScreen, top: scan.top)
        // Compare without the time, so an unchanged room writes nothing.
        let key = String(text.drop { $0 != " " })
        if key != run.last { run.last = key; BlankChatRecorder.note(room, "trace", text) }
        let end = blank ? max(run.until, run.blankUntil ?? run.until) : run.until
        if now >= end { BlankChatRecorder.note(room, "trace-end", blank ? "still blank" : "drawn"); run.timer?.invalidate(); runs[room] = nil }
    }
}
