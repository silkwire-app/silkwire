import Foundation
import AppKit
import Observation

// Blank-chat recorder, Nov 17 upgrade. The 21:08:59 Nov 16 capture showed following=false
// just before the blank and following=true at it, with no reason logged. Now every pause and
// resume names its cause, and follow changes and zero-row moments carry the column's layout.
// Pure checks: no window, no provider, a throwaway folder only.
@main struct BlankChatCauseTests {
    @MainActor static func main() {
        var checks = 0, failures = 0
        func check(_ value: Bool, _ message: String) {
            checks += 1
            if value { print("PASS: " + message) } else { failures += 1; print("FAIL: " + message) }
        }
        func kinds(_ events: [BlankChatEvent]) -> [String] { events.map { $0.kind } }

        // Causes: fixed names, one per path.
        let names = FollowCause.allCases.map { $0.rawValue }
        check(Set(names).count == names.count && names.allSatisfy { !$0.isEmpty && !$0.contains(" ") }, "every cause has its own one-word name")

        // Off (the working app): the write is the same and nothing is recorded.
        let book = RoomUIBook()
        let room = UUID(uuidString: "1C4954EB-0000-4000-8000-000000000001")!
        let ui = book.ui(room)
        check(ui.room == room, "a room's view state knows its room (for the recorder)")
        ui.userScrolledBack()
        check(ui.followPaused && BlankChatRecorder.recent(10).isEmpty, "recorder off: the pause happens and nothing is logged")
        ui.resumeFollowing(.send)
        check(!ui.followPaused, "recorder off: the resume happens")

        // On (Staging), in a throwaway library.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("BlankChatCauseTests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        BlankChatRecorder.configure(staging: true, library: folder)
        check(BlankChatRecorder.enabled, "Staging turns the recorder on")

        // Every pause and resume names its cause; repeats and unnamed writes are still honest.
        var observed = 0
        func watch() { withObservationTracking { _ = ui.followPaused } onChange: { observed += 1 } }
        watch()
        ui.userScrolledBack()
        check(ui.followPaused && observed == 1, "a named pause is the same observable write as before")
        var last = BlankChatRecorder.recent(1).first
        check(last?.kind == "follow-paused" && last?.detail == "cause=user-scroll ticket=\(ui.scrollTicket)" && last?.room == room, "a pause is logged with its cause, ticket and room")
        check(ui.lastFollowChange?.cause == .userScroll && ui.lastFollowChange?.paused == true, "the room remembers its last pause and why")
        let before = BlankChatRecorder.recent(4000).count
        ui.pauseFollowing(.find)
        check(BlankChatRecorder.recent(4000).count == before && ui.lastFollowChange?.cause == .userScroll, "pausing an already paused room logs nothing and keeps the real cause")
        // Layout alone putting the end on screen resumes nothing (ScrollIntent) and logs nothing.
        check(!ui.endMeasured(contentEnd: 1004, viewport: 1027, rowsOnScreen: true, now: 100, "contentEnd=1100->1004") && ui.followPaused && BlankChatRecorder.recent(4000).count == before, "the end coming on screen by layout resumes nothing and logs nothing")
        ui.userScrolledForward(at: 100)
        check(ui.endMeasured(contentEnd: 1004, viewport: 1027, rowsOnScreen: true, now: 100.2, "contentEnd=1100->1004"), "Jason scrolling to the end himself resumes")
        last = BlankChatRecorder.recent(1).first
        check(last?.kind == "follow-resumed" && last?.detail == "cause=reached-end ticket=\(ui.scrollTicket) contentEnd=1100->1004", "a resume is logged with its cause, ticket and the detail its path gives")
        ui.resumeFollowing(.latest)
        last = BlankChatRecorder.recent(1).first
        check(last?.kind == "follow-resume-kept" && last?.detail == "cause=latest ticket=\(ui.scrollTicket)", "an explicit resume while already following is still logged (it issues a ticket)")
        // Every ScrollIntent reason has its own cause; the mapping is a total switch.
        let pauses: [ScrollIntent.Pause] = [.userScrolledBack, .find, .question, .lastRead, .design, .review, .showEarlier, .reading]
        let resumes: [ScrollIntent.Resume] = [.latest, .send, .autoScrollOn, .findClosed, .opened, .userScrolledToEnd]
        let mapped = pauses.map(FollowCause.init) + resumes.map(FollowCause.init)
        check(Set(mapped).count == mapped.count && !mapped.contains(.unattributed) && Set(mapped).union([.unattributed]) == Set(FollowCause.allCases), "each pause and resume reason maps to its own named cause, and every cause is reachable")

        // Which input turned following on or off.
        let on = BlankChatFollowInputs(paused: false, find: false, autoScroll: true)
        let change = BlankChatFollowChange(cause: .reachedEnd, paused: false, at: Date())
        check(BlankChatReport.followWhy(on, before: BlankChatFollowInputs(paused: true, find: false, autoScroll: true), last: change) == "reached-end", "following on: the resume's cause")
        check(BlankChatReport.followWhy(on, before: BlankChatFollowInputs(paused: false, find: true, autoScroll: true), last: change) == "find-closed", "following on: Find closed")
        check(BlankChatReport.followWhy(on, before: BlankChatFollowInputs(paused: false, find: false, autoScroll: false), last: nil) == "auto-scroll-on", "following on: auto-scroll turned on")
        check(BlankChatReport.followWhy(on, before: BlankChatFollowInputs(paused: true, find: true, autoScroll: true), last: change) == "reached-end+find-closed", "two inputs at once are both named")
        check(BlankChatReport.followWhy(on, before: BlankChatFollowInputs(paused: true, find: false, autoScroll: true), last: BlankChatFollowChange(cause: .userScroll, paused: true, at: Date())) == "unattributed", "a stale cause is never reused for the opposite change")
        check(BlankChatReport.followWhy(on, before: nil, last: nil) == "first-measure", "the first measurement says so")

        // The layout line: room and column, rows expected vs drawn, follow, anchors, edge, offset.
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let prompt = UUID(uuidString: "41C7B854-0000-4000-8000-000000000002")!, reading = UUID(uuidString: "186ED802-0000-4000-8000-000000000003")!
        let blankLayout = BlankChatLayout(room: room, column: .side, writing: true, x: 312, width: 640,
                                          messages: 124, drawnLimit: 29, hidden: 95, plan: BlankChatDrawPlan(window: 29, eligible: 27), measured: 0, onScreen: 0, topRow: nil,
                                          following: true, paused: false, find: false, autoScroll: true,
                                          lastChange: BlankChatFollowChange(cause: .reachedEnd, paused: false, at: t0.addingTimeInterval(-0.42)), lastUserScroll: t0.addingTimeInterval(-12.5),
                                          edge: .top, questions: false, prompt: prompt, pinned: nil, reading: reading, stableReading: reading,
                                          viewport: 1027, contentEnd: 1004, clip: BlankChatClip(offset: 10075, document: 10843, visible: 750))
        let text = blankLayout.line(now: t0)
        print("  sample layout line (\(text.count) chars): " + text)
        for token in ["messages=124", "drawnLimit=29", "following=true", "paused=false", "edge=top", "prompt=41C7B854", "find=false", "viewport=1027", "contentEnd=1004",
                      "column=side", "writing=true", "x=312", "w=640",
                      "rows: window=29", "eligible=27", "hidden=95", "measured=0", "onScreen=0", "top=-",
                      "follow: auto=true", "last=resumed:reached-end 0.42s ago", "userScroll=12.50s ago", "ticket=0",
                      "anchor: pinned=-", "reading=186ED802", "stable=186ED802", "atEnd=true", "clip: offset=10075 doc=10843 visible=750 fromBottom=18"] {
            check(text.contains(token), "layout line has " + token)
        }
        check(text.hasPrefix("messages=124 drawnLimit=29 following=true paused=false edge=top questions=false prompt=41C7B854 find=false viewport=1027 contentEnd=1004 ||"), "the earlier recorder's fields come first, in the same order, so captures compare")
        var unread = blankLayout; unread.clip = nil; unread.contentEnd = nil; unread.lastChange = nil; unread.lastUserScroll = nil
        let sparse = unread.line(now: t0)
        check(sparse.contains("contentEnd=-") && sparse.contains("atEnd=-") && sparse.contains("clip: unread") && sparse.contains("last=none") && sparse.contains("userScroll=never"), "missing measurements say so instead of guessing")
        check(text.count < BlankChatReport.maxDetail, "a full layout line fits inside one event's limit")

        // Private content cannot get in: the layout has no field that holds text.
        func hasString(_ value: Any) -> Bool {
            if value is String || value is Substring { return true }
            return Mirror(reflecting: value).children.contains { hasString($0.value) }
        }
        check(!hasString(blankLayout), "the layout holds ids, counts, positions and fixed names only (no String field anywhere)")

        // Zero-row moments carry the whole layout; ordinary changes stay one short line.
        let other = UUID()
        func frames(_ ys: [CGFloat]) -> [UUID: CGRect] { Dictionary(uniqueKeysWithValues: ys.enumerated().map { (UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", $0.offset))!, CGRect(x: 0, y: $0.element, width: 500, height: 120)) }) }
        var stateBuilt = 0
        func state() -> String { stateBuilt += 1; return "STATE" }
        BlankChatRecorder.observeRows(room: other, frames: frames([10, 140, 270]), viewport: 1027, messageCount: 124, state: state())
        last = BlankChatRecorder.recent(1).first
        check(last?.kind == "rows" && last?.detail.hasPrefix("showing 3") == true && last?.detail.contains("STATE") == false, "rows on screen: one short line")
        let count = BlankChatRecorder.recent(4000).count
        for _ in 0..<50 { BlankChatRecorder.observeRows(room: other, frames: frames([10, 140, 270]), viewport: 1027, messageCount: 124, state: state()) }
        check(BlankChatRecorder.recent(4000).count == count && stateBuilt == 1, "an unchanged layout pass logs nothing and builds no text")
        BlankChatRecorder.observeRows(room: other, frames: [:], viewport: 1027, messageCount: 124, state: state())
        let zero = BlankChatRecorder.recent(2)
        check(kinds(zero) == ["rows", "blank-started"], "zero rows drawn: logged at once, and the blank spell starts")
        check(zero.first?.detail == "BLANK (0 rows drawn off screen) top=- drawn=0 of 124 | STATE", "the zero-row line carries the whole layout")
        check(zero.last?.detail.hasSuffix("| STATE") == true, "the blank start carries it too")
        BlankChatRecorder.roomGone(other)

        // Cheap while replies stream: each layout pass is one scan and a comparison.
        let thirty = frames((0..<30).map { CGFloat($0 * 130 - 2000) })
        let passes = 200_000
        let clock = ContinuousClock()
        let fresh = UUID()
        BlankChatRecorder.observeRows(room: fresh, frames: thirty, viewport: 1027, messageCount: 124, state: "x")
        let new = clock.measure { for _ in 0..<passes { BlankChatRecorder.observeRows(room: fresh, frames: thirty, viewport: 1027, messageCount: 124, state: "x") } }
        // The same unchanged pass as the recorder did it before (two filters, a sort-free min and a summary string every time).
        var tops: [UUID: String] = [:]
        let old = clock.measure {
            for _ in 0..<passes {
                let visibility = BlankChatVisibility.of(frames: thirty, viewport: 1027, messageCount: 124)
                let top = thirty.filter { $0.value.maxY > 0 && $0.value.minY < 1027 }.min { $0.value.minY < $1.value.minY }?.key
                let summary = visibility.label + " top=" + BlankChatReport.short(top) + " drawn=\(thirty.count) of 124"
                if tops[fresh] != summary { tops[fresh] = summary }
            }
        }
        func micro(_ d: Duration) -> Double { Double(d.components.seconds) * 1e6 / Double(passes) + Double(d.components.attoseconds) / 1e12 / Double(passes) }
        print(String(format: "  cost per unchanged layout pass, 30 rows drawn: before %.2f µs, now %.2f µs", micro(old), micro(new)))
        check(micro(new) < 10, "an unchanged layout pass costs under 10 µs (measured above)")
        check(micro(new) <= micro(old) * 1.5, "and costs no more than the recorder it replaces")
        let lines = clock.measure { for _ in 0..<10_000 { _ = blankLayout.line(now: t0) } }
        print(String(format: "  cost of one full layout line (built only when something is recorded): %.1f µs", Double(lines.components.attoseconds) / 1e12 / 10_000 + Double(lines.components.seconds) * 1e6 / 10_000))

        // Bounded: each event, each snapshot and the folder.
        BlankChatRecorder.note(room, "huge", String(repeating: "9", count: 50_000))
        let huge = BlankChatRecorder.recent(1).first?.detail ?? ""
        check(huge.count == BlankChatReport.maxDetail && huge.hasSuffix("…"), "an event's detail is cut at \(BlankChatReport.maxDetail) characters")
        let many = (0..<4000).map { BlankChatEvent(time: t0.addingTimeInterval(Double($0)), room: room, kind: "rows", detail: String(repeating: "7", count: BlankChatReport.maxDetail)) }
        // 500 maximal events alone stay under the cap; many open rooms' states on top push past it.
        let crowd = (0..<100).map { _ in (UUID(), String(repeating: "5", count: BlankChatReport.maxDetail)) }
        let big = BlankChatReport.render(reason: "auto: x", now: t0, build: "abc", rooms: crowd, events: many)
        check(big.utf8.count <= BlankChatReport.maxSnapshotBytes, "a snapshot never exceeds \(BlankChatReport.maxSnapshotBytes / 1000) KB (\(big.utf8.count) bytes with 4,000 maximal events)")
        check(big.contains("older events left out") && big.hasSuffix(String(repeating: "7", count: 20) + "\n"), "when cut, the newest events stay and the file says how many went")
        check(BlankChatReport.keptSnapshots * BlankChatReport.maxSnapshotBytes <= 16_000_000, "the Blank Chat folder holds at most 40 snapshots: 16 MB")
        let small = BlankChatReport.render(reason: "auto: x", now: t0, build: "abc", rooms: [], events: Array(many.prefix(3)))
        check(!small.contains("left out"), "a small snapshot is written whole")

        // The Nov 16 shape, replayed through the recorder: the next blank says why it followed.
        let team = UUID(uuidString: "1C4954EB-0000-4000-8000-0000000000AA")!
        let teamUI = book.ui(team)
        BlankChatRecorder.note(team, "user-scroll")
        teamUI.userScrolledBack()
        BlankChatRecorder.note(team, "messages", "120->122 | following=false")
        teamUI.userScrolledForward(at: 50)
        teamUI.endMeasured(contentEnd: 1012, viewport: 1027, rowsOnScreen: true, now: 50.1, "contentEnd=1460->1012 | " + blankLayout.line(now: Date()))
        BlankChatRecorder.observeRows(room: team, frames: [:], viewport: 1027, messageCount: 124, state: blankLayout.line(now: Date()))
        let snapshot = BlankChatReport.render(reason: "auto: room 1C4954EB had messages but none on screen for 0.5s", now: Date(), build: "head", rooms: [(team, blankLayout.line(now: Date()))], events: BlankChatRecorder.recent(500))
        let teamLines = snapshot.components(separatedBy: "\n").filter { $0.contains(" 1C4954EB ") }
        let resumed = teamLines.firstIndex { $0.range(of: #"follow-resumed cause=reached-end ticket=\d+ contentEnd=1460->1012"#, options: .regularExpression) != nil }
        let blank = teamLines.firstIndex { $0.contains(" rows BLANK") && $0.contains("eligible=27") && $0.contains("measured=0") }
        check(resumed != nil && blank != nil && resumed! < blank!, "a snapshot shows the resume, its cause and how far the end moved, before the zero-row line with rows expected vs drawn")
        check(teamLines.contains { $0.contains("follow-paused cause=user-scroll") }, "and the earlier pause and its cause")

        // Wiring: every write names its cause, at its own path.
        let source = { (name: String) in (try? String(contentsOfFile: "Sources/Silkwire/" + name, encoding: .utf8)) ?? "" }
        let app = source("SilkwireApp.swift"), column = source("RoomColumn.swift"), recorder = source("BlankChatRecorder.swift")
        check(!app.isEmpty && !column.isEmpty && !recorder.isEmpty, "sources found for the wiring checks")
        let everything = (try? FileManager.default.contentsOfDirectory(atPath: "Sources/Silkwire"))?.filter { $0.hasSuffix(".swift") }.map { source($0) }.joined(separator: "\n") ?? ""
        let rawWrites = everything.components(separatedBy: "\n").filter { $0.range(of: #"followPaused = "#, options: .regularExpression) != nil && !$0.contains("var followPaused = false {") && !$0.contains("if followPaused != intent.paused { followPaused = intent.paused }") }
        check(rawWrites.isEmpty, "followPaused is written only by RoomUI.mirror, which names the cause (\(rawWrites.count) other writes found)")
        check(!column.contains("mirror()"), "every mirror call names its cause")
        for reason in ["pauseFollowing(.design)", "pauseFollowing(.find)", "pauseFollowing(.question)", "pauseFollowing(.lastRead)", "pauseFollowing(.review)", "ui.userScrolledBack()",
                       "resumeFollowing(.opened)", "resume(.autoScrollOn)", "resume(.latest)", "resume(.findClosed)", "resume(.send)", "ui.endMeasured("] {
            check(app.contains(reason) || column.contains(reason), "cause named at its path: " + reason)
        }
        check(app.contains("\"contentEnd=\" + (before.map"), "reaching the end records how far the end moved")
        check(app.contains("returnToRecent(proxy, .latestButton)") && app.contains("returnToRecent(proxy, .questionBarBackToRecent)"), "Latest and Back to recent each name their button")
        check(app.contains(".onChange(of: following) { _, enabled in if enabled { newReplies = false }; recordFollowing(enabled) }"), "every change of following is logged with its layout")
        check(app.contains("let _ = noteDrawPlan(window: shown.count, eligible: ready.count)"), "the rows the chat should draw are taken from the same list it draws")
        check(app.contains("if store.environment.staging { BlankChatScrollProbe(box: rowFrames)"), "the scroll probe exists in Staging only")
        check(app.contains("BlankChatRecorder.note(conversation.id, \"messages\", \"\\(old)->\\(new) | \" + blankChatState)"), "each message arrival carries the layout")
        let builder = app.components(separatedBy: "private var blankChatLayout: BlankChatLayout {").last?.components(separatedBy: "private var blankChatState").first ?? ""
        check(!builder.isEmpty && !builder.contains(".text") && !builder.contains("title") && !builder.contains("draft"), "the layout is built from ids and numbers, never message text, titles or drafts")
        check(!recorder.contains("scrollTo") && !recorder.contains(".text"), "the recorder never scrolls and never reads message text")

        print("BlankChatCauseTests: \(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
