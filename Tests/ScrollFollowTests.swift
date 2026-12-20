import Foundation
import CoreGraphics

// Scroll ownership (Nov 16 scroll review, openclaw-eve/scroll-follow-states): only Jason turns
// following back on; one per-room ticket stands every pending automatic move down; the
// reading row and its on-screen offset are kept. These drive the same rules the room's view
// calls (RoomUI / ScrollIntent / ReadingPlace / TranscriptWindow / RoomScroll / ReplyScroll),
// event by event. They do not render SwiftUI or measure pixels in a window, and they say
// nothing about the blank-chat report, which is a separate finding.
@main struct ScrollFollowTests {
    static func main() throws {
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL " + label) }
        }
        let jason = ReplyScroll.userAuthor
        func message(_ author: String, _ text: String, state: String = "done") -> Message {
            Message(author: author, text: text, state: state)
        }
        func room(_ count: Int) -> [Message] { (0..<count).map { message($0 % 3 == 0 ? jason : "Claude", "row \($0)") } }

        // A room the way the column sees it: the same production rules, applied per event.
        // `moves` records every scroll the room would make on its own.
        final class Column {
            let ui = RoomUI()
            var messages: [Message]
            var moves: [String] = []
            var autoScroll = true
            var following: Bool { RoomScroll.follows(autoScroll: autoScroll, paused: ui.followPaused, searching: false) }
            init(_ messages: [Message]) { self.messages = messages }
            /// A reply revision (more streamed text, a state change): glideToLatest's rule.
            func revision() {
                let ticket = ui.scrollTicket
                if RoomScroll.onReply(autoScroll: autoScroll, paused: ui.followPaused, searching: false) == .follow, ui.isCurrentScroll(ticket), following { moves.append("glide") }
            }
            /// Rows appended (a teammate's next turn, or Jason's Send): the count handler's rule.
            func append(_ added: [Message]) {
                let old = messages.count; messages += added
                if ReplyScroll.sendResumesFollowing(oldCount: old, messages: messages, autoScroll: autoScroll) {
                    ui.resumeFollowing(.send); ui.shownLimit = RoomDisplayWindow.normal; moves.append("follow-bottom")
                } else {
                    let reading = ui.readingPlace.flatMap { place in messages.firstIndex { $0.id == place.id } }
                    ui.shownLimit = following ? TranscriptWindow.grown(limit: ui.shownLimit, oldCount: old, newCount: messages.count, following: true)
                        : TranscriptWindow.holding(limit: ui.shownLimit, oldCount: old, newCount: messages.count, readingIndex: reading)
                }
                revision()
            }
            var drawn: ArraySlice<Message> { TranscriptWindow.visible(messages, limit: ui.shownLimit) }
            var heldEdge: RoomDisplayWindow.HeldEdge { RoomDisplayWindow.heldEdge(steppingQuestions: false, pinnedToPrompt: false, reading: ui.followPaused) }
        }

        // 1. Scroll up while a reply streams, completes and hands off to the next teammate.
        do {
            let column = Column(room(200))
            column.ui.shownLimit = 50
            column.messages.append(message("Claude", "Streaming…", state: "streaming"))
            column.revision()
            check(column.moves == ["glide"], "streaming: a following room glides to the newest words")
            // Pending automatic moves from before the scroll: a follow-bottom retry, a resize re-pin.
            let pendingRetry = column.ui.scrollTicket
            column.moves.removeAll()
            column.ui.userScrolledBack()
            let readingRow = column.messages[160]
            column.ui.readingPlace = ReadingPlace(id: readingRow.id, offset: -37)
            let ticket = column.ui.scrollTicket, firstDrawn = column.drawn.first?.id, edge = column.heldEdge
            check(!column.ui.isCurrentScroll(pendingRetry), "scrolling up stands the pending follow-bottom retry down")
            check(edge == .top, "reading further up holds the top edge, even with no pinned prompt (a reply below cannot push the rows up)")
            // The reply keeps streaming…
            for n in 1...12 { column.messages[column.messages.count - 1].text += " more \(n)"; column.revision() }
            // …completes…
            column.messages[column.messages.count - 1].state = "done"; column.revision()
            check(!column.ui.endMeasured(contentEnd: 640, viewport: 900, rowsOnScreen: true, now: 1_000), "completion shrinking the content onto the screen does not resume following")
            // …and hands off to the next teammate (a Pass continuation row, then their stream).
            var pass = message("Silkwire", "Pass"); pass.detail = "Pass continuation"
            column.append([pass, message("Codex", "Next turn", state: "streaming")])
            for n in 1...8 { column.messages[column.messages.count - 1].text += " next \(n)"; column.revision() }
            column.messages[column.messages.count - 1].state = "done"; column.revision()
            check(column.moves.isEmpty, "the view does not move: no glide, follow-bottom or re-pin through stream, completion and handoff")
            check(column.ui.followPaused && !column.following, "following stays paused through it all")
            check(column.ui.scrollTicket == ticket, "automatic arrivals never issue a ticket (nothing counts as Jason's action)")
            check(column.drawn.contains { $0.id == readingRow.id } && column.drawn.first?.id == firstDrawn, "the reading row stays drawn and nothing is added or removed above it")
            check(column.heldEdge == edge && column.ui.readingPlace == ReadingPlace(id: readingRow.id, offset: -37), "same held edge, same reading row and on-screen offset")
        }

        // 2. Blank or reflowed geometry never resumes following.
        do {
            let ui = RoomUI()
            ui.userScrolledBack()
            let ticket = ui.scrollTicket
            // The recorded incident's numbers (blank-20261116-081732): marker 1081 in a 1128 viewport.
            check(!ui.endMeasured(contentEnd: 1081, viewport: 1128, rowsOnScreen: false, now: 50), "a blank frame with the end marker on screen does not resume")
            check(!ui.endMeasured(contentEnd: 1081, viewport: 1128, rowsOnScreen: true, now: 50), "rows reflowing so the end fits on screen does not resume")
            check(!ui.endMeasured(contentEnd: 0, viewport: 1128, rowsOnScreen: false, now: 50), "an empty measurement does not resume")
            check(!ui.endMeasured(contentEnd: nil, viewport: 0, rowsOnScreen: false, now: 50), "no viewport does not resume")
            ui.userScrolledForward(at: 100)
            check(!ui.endMeasured(contentEnd: 1081, viewport: 1128, rowsOnScreen: true, now: 101), "the end arriving by layout well after Jason's last scroll does not resume")
            ui.userScrolledForward(at: 200)
            check(!ui.endMeasured(contentEnd: 1081, viewport: 1128, rowsOnScreen: false, now: 200.2), "a blank frame during Jason's own scroll still does not resume")
            check(!ui.endMeasured(contentEnd: 1300, viewport: 1128, rowsOnScreen: true, now: 200.2), "scrolling down but not to the end stays paused")
            check(ui.followPaused, "following is still paused")
            check(!ui.isCurrentScroll(ticket), "Jason's forward scroll is his too: it also stands older pending moves down")
            check(TranscriptFlow.isAtEnd(contentEnd: 1081, viewport: 1128), "(the old geometry-only rule would have resumed here)")
            // A blank frame keeps the last real reading place.
            check(ReadingPlace.measure([:], viewport: 1128) == nil, "a blank frame measures no place (the column keeps its last one)")
            let below = UUID(), above = UUID()
            check(ReadingPlace.measure([below: CGRect(x: 0, y: 1200, width: 600, height: 80), above: CGRect(x: 0, y: -400, width: 600, height: 300)], viewport: 1128) == nil,
                  "rows only above or below the view are not a reading place (the old rule picked the row below the view)")
            check(ReadingPlace.measure([UUID(): .zero], viewport: 1128) == nil, "zero-height placeholder rows are not a reading place")
        }

        // 3. A real scroll by Jason back to the bottom resumes following.
        do {
            let ui = RoomUI()
            ui.userScrolledBack()
            ui.userScrolledForward(at: 10)
            let before = ui.scrollTicket
            check(ui.endMeasured(contentEnd: 1081, viewport: 1128, rowsOnScreen: true, now: 10.3), "Jason scrolling to the real bottom resumes following")
            check(!ui.followPaused && RoomScroll.onReply(autoScroll: true, paused: ui.followPaused, searching: false) == .follow, "and new words are followed again")
            check(ui.scrollTicket != before, "resuming issues a new ticket")
            // Trackpad momentum keeps the forward scroll alive while it runs.
            let momentum = RoomUI()
            momentum.userScrolledBack()
            for t in stride(from: 20.0, through: 21.2, by: 0.4) { momentum.userScrolledForward(at: t) }
            check(momentum.endMeasured(contentEnd: 1100, viewport: 1128, rowsOnScreen: true, now: 21.9), "momentum landing on the bottom resumes")
            // Already at the bottom and scrolling down: resumes at once (the column checks at the event).
            let atEnd = RoomUI()
            atEnd.userScrolledBack(); atEnd.userScrolledForward(at: 5)
            check(atEnd.endMeasured(contentEnd: 900, viewport: 900, rowsOnScreen: true, now: 5), "a forward scroll while the end is already on screen resumes")
            // While following, a forward scroll changes nothing (no ticket churn for pending follow retries).
            let follower = RoomUI(), t0 = follower.scrollTicket
            follower.userScrolledForward(at: 1)
            check(follower.isCurrentScroll(t0) && !follower.followPaused, "a forward scroll while following leaves its follow retries alone")
            // Another room is unaffected.
            let book = RoomUIBook(), a = UUID(), b = UUID()
            book.ui(a).userScrolledBack(); book.ui(b).userScrolledBack()
            book.ui(a).userScrolledForward(at: 3); _ = book.ui(a).endMeasured(contentEnd: 800, viewport: 900, rowsOnScreen: true, now: 3.1)
            check(!book.ui(a).followPaused && book.ui(b).followPaused, "one room resuming leaves another room paused")
        }

        // 4. One ticket per room: scrolling up invalidates every pending automatic or retry move.
        do {
            let ui = RoomUI()
            let kinds = ["follow-bottom retry", "Latest retry", "glide", "resize re-pin", "resize restore", "question step", "Find retry", "Find-close restore", "Show earlier", "edge re-seat"]
            let pending = kinds.map { ($0, ui.scrollTicket) }
            check(pending.allSatisfy { ui.isCurrentScroll($0.1) }, "pending moves are current until something happens")
            ui.userScrolledBack()
            for (kind, ticket) in pending { check(!ui.isCurrentScroll(ticket), "scrolling up stands down the pending \(kind)") }
            ui.resumeFollowing(.latest)
            check(pending.allSatisfy { !ui.isCurrentScroll($0.1) }, "a later Latest does not revive any move from before the scroll")
            let latestRetry = ui.scrollTicket
            ui.userScrolledBack()
            check(!ui.isCurrentScroll(latestRetry), "scrolling up during Latest's own retries wins")
            for reason in [ScrollIntent.Pause.find, .question, .lastRead, .review] {
                let t = ui.scrollTicket; ui.pauseFollowing(reason)
                check(!ui.isCurrentScroll(t) && ui.followPaused, "a deliberate \(reason.rawValue) jump pauses and starts a new ticket")
            }
            let book = RoomUIBook(), room = UUID()
            let column = book.ui(room), t = column.scrollTicket
            book.keep([])
            check(!column.isCurrentScroll(t), "a room leaving the screen stands its pending moves down")
            let other = RoomUIBook(), x = UUID(), y = UUID(), tx = other.ui(x).scrollTicket
            other.ui(y).userScrolledBack()
            check(other.ui(x).isCurrentScroll(tx), "scrolling one room never stands another room's moves down")
        }

        // 4b. Opening a held change's review starts it at its first line (HeldReviewScroll).
        do {
            let ui = RoomUI(), message = UUID(), item = UUID(), other = UUID()
            ui.requestReview(.opened(item: item), message: message)
            let first = ui.reviewRequest
            ui.requestReview(.opened(item: item), message: message)
            check(first != nil && ui.reviewRequest != first && ui.reviewRequest?.message == message && ui.reviewRequest?.event == .opened(item: item),
                  "every open is its own request, so reopening the same review lands it again")
            ui.pauseFollowing(.review); ui.reviewLandingTicket = ui.scrollTicket
            check(ui.followPaused && ui.isCurrentScroll(ui.reviewLandingTicket), "opening a review pauses following and its landing owns the view")
            ui.userScrolledBack()
            check(!ui.isCurrentScroll(ui.reviewLandingTicket) && ui.followPaused, "Jason's own scroll stands the landing down; the room stays paused")
            ui.resumeFollowing(.send)
            check(!ui.isCurrentScroll(ui.reviewLandingTicket), "a landing never comes back after Send")
            let book = ui.heldReviews
            book.open[item] = HeldMemoryReview(title: "t", destination: "d", sections: [], problem: nil)
            check(ui.heldReviews === book && ui.heldReviews.open[item] != nil,
                  "the room keeps which reviews are open, so a reply row made again shows its review still open")
            check(HeldReviewScroll.listEndAnchor(message) != HeldReviewScroll.anchor(item) && HeldReviewScroll.listEndAnchor(message).hasSuffix(message.uuidString)
                  && HeldReviewScroll.listEndLanding > 0.5 && HeldReviewScroll.listEndLanding < 0.85,
                  "a reply's held list has its own end target, landed above the floating Latest buttons")
            check(HeldReviewScroll.replyOnScreen(CGRect(x: 0, y: -900, width: 10, height: 1200), viewport: 496)
                  && HeldReviewScroll.replyOnScreen(CGRect(x: 0, y: 100, width: 10, height: 900), viewport: 496)
                  && !HeldReviewScroll.replyOnScreen(CGRect(x: 0, y: -1400, width: 10, height: 1200), viewport: 496)
                  && !HeldReviewScroll.replyOnScreen(CGRect(x: 0, y: 480, width: 10, height: 900), viewport: 496)
                  && !HeldReviewScroll.replyOnScreen(nil, viewport: 496),
                  "after leaving a review, the reply counts as on screen only when its end (or a real part of it) is in view")
            check(HeldReviewScroll.reviewRows(open: [item], messageOf: [item: message, other: UUID()]) == [message]
                  && HeldReviewScroll.reviewRows(open: [], messageOf: [item: message]).isEmpty,
                  "only replies with a review open now are held in place as replies arrive")
            check(HeldReviewScroll.anchor(item) != HeldReviewScroll.anchor(other) && HeldReviewScroll.anchor(item).hasSuffix(item.uuidString),
                  "each review has its own scroll target")
            check(HeldReviewScroll.keepsReplyInView(panelTop: -240) && !HeldReviewScroll.keepsReplyInView(panelTop: 0)
                  && !HeldReviewScroll.keepsReplyInView(panelTop: 120) && !HeldReviewScroll.keepsReplyInView(panelTop: nil),
                  "leaving a review moves the room only when its top had scrolled away")
            check(HeldReviewScroll.landingDelays.count >= 2 && HeldReviewScroll.landingDelays == HeldReviewScroll.landingDelays.sorted(),
                  "the landing re-checks as rows settle, in order")
            let app = (try? String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)) ?? ""
            check(app.contains("pauseFollowing(.review)") && app.contains("proxy.scrollTo(HeldReviewScroll.anchor(item), anchor: .top)")
                  && app.contains("if let landing = ui.reviewLandingTicket, ui.isCurrentScroll(landing)") && app.contains("holdReviewRow(place, proxy)"),
                  "the transcript pauses, lands the review's top, holds edge re-seats off while landing, and holds a review row as replies arrive")
        }

        // 5. Only Jason's explicit ways back resume following.
        do {
            for reason in [ScrollIntent.Resume.latest, .send, .autoScrollOn, .findClosed, .userScrolledToEnd] {
                var intent = ScrollIntent(); intent.userScrolledBack(); intent.resume(reason)
                check(!intent.paused, "\(reason.rawValue) resumes following")
            }
            let column = Column(room(60)); column.ui.userScrolledBack()
            column.append([message("Claude", "a teammate's reply"), message("Eve", "another")])
            check(column.ui.followPaused, "teammates' replies arriving never count as Send")
            column.append([message(jason, "my next message")])
            check(!column.ui.followPaused && column.moves.contains("follow-bottom"), "Send resumes following and goes to the live end")
        }

        // 6. Keep the reader's place: the row AND its on-screen offset.
        do {
            let id = UUID()
            for (offset, height, viewport) in [(CGFloat(120), CGFloat(200), CGFloat(900)), (-1500, 3000, 1000), (-37, 140, 1128), (0, 300, 900), (40, 1200, 900)] {
                let place = ReadingPlace(id: id, offset: offset)
                guard let y = place.anchorY(rowHeight: height, viewport: viewport) else { check(false, "an anchor exists for offset \(offset)"); continue }
                check(abs(ReadingPlace.landedOffset(anchorY: y, rowHeight: height, viewport: viewport) - offset) < 0.01, "restoring puts the row's top back at \(offset) (row \(height), view \(viewport))")
            }
            check(ReadingPlace(id: id, offset: 0).anchorY(rowHeight: 900, viewport: 900) == 0 && ReadingPlace(id: id, offset: 12).anchorY(rowHeight: 900, viewport: 900) == nil,
                  "a row exactly the view's height has an answer only at offset 0 (the column then falls back to its top)")
            check(ReadingPlace(id: id, offset: 10).anchorY(rowHeight: nil, viewport: 900) == nil, "an undrawn row falls back to its top edge")
            let tall = UUID(), next = UUID()
            check(ReadingPlace.measure([tall: CGRect(x: 0, y: -620, width: 600, height: 1400), next: CGRect(x: 0, y: 790, width: 600, height: 90)], viewport: 900) == ReadingPlace(id: tall, offset: -620),
                  "halfway through a tall message, the place is that message and how far up it starts")
            // windowed-resize-1: after a width change the row being read keeps the same share of itself
            // above the view, so the lines being read stay in view.
            let read = ReadingPlace.measure([tall: CGRect(x: 0, y: -2192, width: 464, height: 2230)], viewport: 455)
            let wide = read?.reflowed(rowHeight: 1700)
            check(read?.height == 2230 && wide.map { abs($0.offset - (-2192 * 1700 / 2230)) < 0.01 && $0.offset + 1700 > 0 } == true,
                  "a tall row read at its last lines, then 25% shorter: its top moves up in proportion and the row stays on screen (\(wide.map { Int($0.offset) } ?? 0))")
            check(ReadingPlace(id: id, offset: 40, height: 300).reflowed(rowHeight: 200).offset == 40 && ReadingPlace(id: id, offset: -50).reflowed(rowHeight: 200).offset == -50
                  && ReadingPlace(id: id, offset: -50, height: 300).reflowed(rowHeight: 300).offset == -50,
                  "a row whose top is in view, a place without a height, or an unchanged height keeps its offset")
        }

        // 7. The reading row stays drawn when 6 or more arrive at once (and when more than the window does).
        do {
            let items = Array(0..<200), limit = 50
            for arrivals in [6, 12, 49, 120] {
                let count = items.count + arrivals
                let kept = TranscriptWindow.holding(limit: limit, oldCount: items.count, newCount: count, readingIndex: 152)
                check(TranscriptWindow.range(count: count, limit: kept).contains(152), "\(arrivals) arrivals at once keep reading row 152 drawn")
                check(TranscriptWindow.range(count: count, limit: kept).lowerBound == 150, "\(arrivals) arrivals at once keep the drawn rows above it unchanged")
            }
            check(TranscriptWindow.holding(limit: 50, oldCount: 200, newCount: 199, readingIndex: nil) == 50, "deleted rows never grow the window")
            check(TranscriptWindow.holding(limit: 50, oldCount: 200, newCount: 206, readingIndex: nil) == TranscriptWindow.grown(limit: 50, oldCount: 200, newCount: 206, following: false), "with no reading row, a paused room grows exactly as Codex's six-arrival check expects")
            check(TranscriptWindow.keeping(limit: 50, readingIndex: nil, count: 300) == 50 && TranscriptWindow.keeping(limit: 50, readingIndex: 400, count: 300) == 50, "no reading row (or a stale one) changes nothing")
            check(TranscriptWindow.grown(limit: 50, oldCount: 200, newCount: 206, following: true) == 50, "following keeps the window small")
        }

        // 8. Wiring: the column uses these rules at every move.
        do {
            let app = try String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)
            let support = try String(contentsOfFile: "Sources/Silkwire/ComposerSupport.swift", encoding: .utf8)
            check(!app.contains("followPaused = false") && !app.contains("followPaused = true"), "wiring: nothing sets the pause directly; every change goes through ScrollIntent")
            check(!app.contains("TranscriptFlow.isAtEnd("), "wiring: geometry reaches following only through endMeasured (Jason's own forward scroll)")
            check(app.components(separatedBy: "ui.endMeasured(contentEnd:").count - 1 == 2, "wiring: the end is checked when it is measured and at Jason's forward scroll")
            for (site, needle) in [("Latest retries", "guard ui.isCurrentScroll(ticket), !followPaused, messageSearch.isEmpty else { return }"),
                                   ("follow-bottom retries", "guard ui.isCurrentScroll(ticket), following, messageSearch.isEmpty else { return }"),
                                   ("glide", "guard ui.isCurrentScroll(ticket), following else { return }"),
                                   ("resize re-pin", "guard ui.isCurrentScroll(ticket) else { return }\n                guard following else { return }"),
                                   ("resize restore", "guard !Task.isCancelled, ui.isCurrentScroll(ticket), !following else { return }"),
                                   ("question steps", "guard ui.isCurrentScroll(scrollTicket) else { return }\n                        guard let action = jump.fire(stillCurrent: QuestionJump.isCurrent("),
                                   ("Find retry", "if ui.isCurrentScroll(ticket), currentHit?.id == hit.id {"),
                                   ("Find-close restore", "try? await Task.sleep(for: .milliseconds(40)); guard ui.isCurrentScroll(ticket) else { return }; proxy.scrollTo(anchor, anchor: .top)"),
                                   ("Show earlier", "guard ui.isCurrentScroll(ticket) else { return }; proxy.scrollTo(firstID, anchor: .top)"),
                                   ("edge re-seat", "guard ui.isCurrentScroll(ticket), RoomDisplayWindow.edgeRestoreStillCurrent(")] {
                check(app.contains(needle), "wiring: \(site) check the room's scroll ticket after every wait")
            }
            check(app.contains("ui.userScrolledBack(); edgeRestoreSerial += 1;") && app.contains("ui.userScrolledForward(); edgeRestoreSerial += 1;"), "wiring: Jason's scrolling either way issues the ticket")
            check(app.contains("heldEdge(steppingQuestions: questionNav.isActive, pinnedToPrompt: roundPrompt != nil, reading: followPaused) == .top ? .top : .bottom"), "wiring: reading holds the top edge")
            check(app.contains(": TranscriptWindow.holding(limit: shownLimit, oldCount: handled, newCount: new, readingIndex: readingIndex(in: all))") && app.contains("let handled = ui.handledCount ?? old"), "wiring: arrivals keep the reading row drawn")
            check(app.contains("if let place { readingPlace = place }"), "wiring: a blank frame keeps the last reading place")
            check(support.contains("event.scrollingDeltaY < 0 { self.forward() }") && support.contains("self.endKeyWatch(); self.forward()") && support.contains("watchScrollerDrag(scroller, view)"),
                  "wiring: wheel, keys and the scroll bar report Jason's forward scroll")
        }

        print("\(checks - failures) of \(checks) checks passed")
        if failures > 0 { exit(1) }
    }
}
