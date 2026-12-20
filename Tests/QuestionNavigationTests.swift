import Foundation

// The room's question badge as a stepper, and the display window during a jump or
// Find. Pure checks on synthetic messages: no app, no providers, no library on disk.
// Does not measure rendered SwiftUI scrolling; the view wiring is checked by source.
@main struct QuestionNavigationTests {
    static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL " + label) }
        }
        func message(_ text: String, author: String = "Claude", ask: String? = nil) -> Message {
            var m = Message(author: author, text: text, state: "completed")
            if let ask { m.ask = JasonAsk(question: ask, choices: ["Yes", "No"]) }
            return m
        }
        /// 200 messages; five open questions at 20, 60, 100, 150 and 190.
        func room() -> [Message] {
            let asked = [20: "Q1?", 60: "Q2?", 100: "Q3?", 150: "Q4?", 190: "Q5?"]
            return (0..<200).map { i in message("Message \(i)", author: i % 3 == 0 && asked[i] == nil ? "Jason" : "Claude", ask: asked[i]) }
        }
        let pristine = room()
        var messages = pristine
        let q = QuestionNavigator.openIDs(messages)
        check(q.count == 5 && q == [20, 60, 100, 150, 190].map { messages[$0].id }, "open questions are listed oldest first")

        // Stepping.
        var nav = QuestionNavigator()
        check(nav.status(in: messages) == .idle && !nav.isActive, "before the badge is clicked there is no bar")
        check(nav.step(1, in: messages) == q[0], "first badge click goes to the first open question")
        check(nav.isActive && nav.status(in: messages) == .at(position: 1, total: 5), "bar shows Question 1 of 5")
        check(QuestionNavigator.label(nav.status(in: messages)) == "Question 1 of 5", "label reads Question 1 of 5")
        check(nav.step(1, in: messages) == q[1] && QuestionNavigator.label(nav.status(in: messages)) == "Question 2 of 5", "second badge click steps to Question 2 of 5")
        check(nav.step(1, in: messages) == q[2] && nav.step(1, in: messages) == q[3] && nav.step(1, in: messages) == q[4], "each click steps to the next")
        check(nav.status(in: messages) == .at(position: 5, total: 5), "last question is 5 of 5")
        check(nav.highlighted(in: messages) == q[4], "the target question is highlighted")

        // Wrap-around both ways.
        check(nav.step(1, in: messages) == q[0] && nav.status(in: messages) == .at(position: 1, total: 5), "Next past the last wraps to Question 1")
        check(nav.step(-1, in: messages) == q[4] && nav.status(in: messages) == .at(position: 5, total: 5), "Previous before the first wraps to the last")
        check(nav.step(-1, in: messages) == q[3], "Previous steps back one")
        var fresh = QuestionNavigator()
        check(fresh.step(-1, in: messages) == q[4], "Previous as the first action starts from the newest")
        var single = QuestionNavigator()
        let one = [message("a"), message("b", ask: "Only?"), message("c")]
        check(single.step(1, in: one) == one[1].id && single.step(1, in: one) == one[1].id && single.step(-1, in: one) == one[1].id, "with one question Next and Previous stay on it")
        check(QuestionNavigator.label(single.status(in: one)) == "Question 1 of 1", "one question reads 1 of 1")

        // Answering or dismissing advances the count and the target.
        nav = QuestionNavigator()
        nav.step(1, in: messages); nav.step(1, in: messages)                     // on Q2
        messages[60].ask?.answer = "Yes"; messages[60].ask?.answeredAt = Date()  // answer Q2
        check(nav.highlighted(in: messages) == nil, "an answered question is no longer highlighted")
        check(nav.reconcile(messages) == q[2], "answering the current question advances to the next")
        check(nav.status(in: messages) == .at(position: 2, total: 4), "count drops: now Question 2 of 4")
        check(nav.highlighted(in: messages) == q[2], "the next question is highlighted")
        messages[100].ask?.dismissed = true                                       // dismiss Q3
        check(nav.reconcile(messages) == q[3] && nav.status(in: messages) == .at(position: 2, total: 3), "dismissing advances too: Question 2 of 3")
        check(nav.reconcile(messages) == nil, "nothing moves when the target is still open")
        messages[20].ask?.answer = "No"                                           // answer an earlier one
        check(nav.reconcile(messages) == nil && nav.status(in: messages) == .at(position: 1, total: 2), "answering another question renumbers but keeps the target")
        messages[190].ask?.dismissed = true; messages[150].ask?.answer = "Done"   // last two
        check(nav.reconcile(messages) == nil && nav.status(in: messages) == .allAnswered, "answering the last one leaves No questions waiting")
        check(QuestionNavigator.label(.allAnswered) == "No questions waiting", "all-answered label")
        check(nav.target == q[3], "after the last answer the room still reaches back to the row being read")
        messages = pristine
        nav = QuestionNavigator(); nav.step(-1, in: messages)                    // on Q5, the newest
        messages[190].ask?.answer = "Yes"
        check(nav.reconcile(messages) == q[0] && nav.status(in: messages) == .at(position: 1, total: 4), "answering the newest wraps to the oldest still open")
        messages[190].ask?.answer = nil                                           // Reopen
        check(nav.status(in: messages) == .at(position: 1, total: 5), "a reopened question counts again")
        var idle = QuestionNavigator()
        check(idle.reconcile(messages) == nil && idle.status(in: messages) == .idle, "answers never open the bar on their own")
        var empty = QuestionNavigator()
        check(empty.step(1, in: [message("no questions")]) == nil && empty.status(in: [message("no questions")]) == .allAnswered, "with nothing open the badge goes nowhere")

        // A sent answer is recognized, so the room stays with the questions.
        let answer = JasonAsks.opening(author: "Claude", question: "Q2?") + "Yes"
        check(QuestionNavigator.isAnswer(answer, in: messages), "an answer to a room question is recognized")
        check(!QuestionNavigator.isAnswer("Ship the build", in: messages), "an ordinary message is not an answer")

        // The display window: reach back to the target only, then shrink back.
        messages = pristine
        let normal = RoomDisplayWindow.normal
        check(normal == TranscriptWindow.initial, "normal window is the transcript's initial window")
        check(RoomDisplayWindow.limit(base: normal, items: messages, reaching: nil) == normal, "no jump: normal window")
        let toQ1 = RoomDisplayWindow.limit(base: normal, items: messages, reaching: q[0])
        check(toQ1 == 180 && TranscriptWindow.visible(messages, limit: toQ1).first?.id == q[0], "jump to Q1 draws back to Q1 and no further")
        check(TranscriptWindow.hiddenCount(count: messages.count, limit: toQ1) == 20, "history before the question stays undrawn")
        let toQ4 = RoomDisplayWindow.limit(base: normal, items: messages, reaching: q[3])
        check(toQ4 == 50 && TranscriptWindow.visible(messages, limit: toQ4).first?.id == q[3], "jump to Q4 draws back to Q4 only")
        check(RoomDisplayWindow.limit(base: normal, items: messages, reaching: q[4]) == normal, "a question already in the window does not widen it")
        check(RoomDisplayWindow.limit(base: 120, items: messages, reaching: q[3]) == 120, "a wider Show earlier window is kept during a jump")
        check(RoomDisplayWindow.limit(base: normal, items: messages, reaching: UUID()) == normal, "an unknown target leaves the window alone")
        check(RoomDisplayWindow.isExpanded(limit: toQ1, count: 200) && !RoomDisplayWindow.isExpanded(limit: normal, count: 200), "a jump widens the room; normal does not")
        check(!RoomDisplayWindow.isExpanded(limit: 200, count: 12), "a short room is never widened")

        // Stepping through all five then Back to recent: window back to normal, history kept.
        nav = QuestionNavigator()
        var widest = normal
        for _ in 0..<5 { nav.step(1, in: messages); widest = max(widest, RoomDisplayWindow.limit(base: normal, items: messages, reaching: nav.target)) }
        check(widest == 180, "stepping never draws more than back to the oldest open question")
        nav.end()
        let afterEnd = RoomDisplayWindow.limit(base: normal, items: messages, reaching: nav.isActive ? nav.target : nil)
        check(!nav.isActive && nav.target == nil && afterEnd == normal, "Back to recent restores the normal window")
        check(messages.count == 200 && QuestionNavigator.openIDs(messages).count == 5, "Back to recent keeps history and open questions")
        check(nav.step(1, in: messages) == q[0], "after Back to recent the badge starts again at Question 1")

        // Find: reaches back to the current match only, then lands sensibly on close.
        let hits = SearchHit.find(in: messages, query: "Message 30")
        check(!hits.isEmpty && RoomDisplayWindow.limit(base: normal, items: messages, reaching: hits.first?.messageID) == 170, "Find draws back to the current match, not the whole history")
        check(RoomDisplayWindow.landing(readingIndex: 190, count: 200) == .stay, "closing Find on a recent row stays there")
        check(RoomDisplayWindow.landing(readingIndex: 30, count: 200) == .latest, "closing Find on an old row returns to the newest")
        check(RoomDisplayWindow.landing(readingIndex: nil, count: 200) == .latest, "closing Find with no row read returns to the newest")
        check(RoomDisplayWindow.landing(readingIndex: 175, count: 200) == .stay && RoomDisplayWindow.landing(readingIndex: 174, count: 200) == .latest, "the boundary is the normal window")

        // Seen in the running app (visual check of d6d6a11): closing Find on an old match
        // shrinks the room in the same update, and the top row measured after the shrink
        // (A-099 of 120) replaced the row being read (A-015). The room then stayed mid-window
        // instead of going to the newest words. The row read while Find was open must win.
        let small = Array(pristine.prefix(120))
        var reading = FindReadingRow()
        reading.observe(top: small[15].id, findOpen: true)
        reading.observe(top: small[99].id, findOpen: false)
        let taken = reading.take(fallback: small[99].id)
        check(taken == small[15].id, "the row read while Find was open survives the shrink that closing Find causes")
        check(RoomDisplayWindow.landing(readingIndex: small.firstIndex { $0.id == taken }, count: small.count) == .latest, "closing Find on an old match goes to the newest words")
        check(RoomDisplayWindow.landing(readingIndex: 99, count: 120) == .stay, "(the post-shrink row alone would wrongly stay mid-window)")
        check(reading.row == nil && reading.take(fallback: small[110].id) == small[110].id, "the remembered row is used once; with none, the current row is used")
        reading.observe(top: small[110].id, findOpen: true); reading.observe(top: small[112].id, findOpen: true)
        check(reading.take(fallback: nil) == small[112].id, "while Find is open the latest row read is remembered")

        // Seen in the running app: after stepping back or wrapping to an old question, rows
        // below it settled to their real heights and, with the room holding its bottom edge,
        // pushed the question's header up out of view. While stepping, the room holds its top.
        check(RoomDisplayWindow.heldEdge(steppingQuestions: false, pinnedToPrompt: false) == .bottom, "normally the room holds the newest words")
        check(RoomDisplayWindow.heldEdge(steppingQuestions: true, pinnedToPrompt: false) == .top, "while stepping through questions the room holds its top edge")
        check(RoomDisplayWindow.heldEdge(steppingQuestions: false, pinnedToPrompt: true) == .top, "a pinned prompt still holds the top edge")
        // Blank chat (Nov 14): every switch of the held edge re-seats the view.
        let edgeQ = UUID(), edgeR = UUID()
        check(RoomDisplayWindow.restoreAfterEdgeChange(to: .top, following: false, question: edgeQ, reading: edgeR) == .top(edgeQ), "stepping onto a question re-seats at that question")
        check(RoomDisplayWindow.restoreAfterEdgeChange(to: .top, following: true, question: nil, reading: edgeR) == .bottom, "a pinned prompt while following stays at the live end")
        check(RoomDisplayWindow.restoreAfterEdgeChange(to: .bottom, following: true, question: nil, reading: edgeR) == .bottom, "answering the last question while following returns to the live end")
        check(RoomDisplayWindow.restoreAfterEdgeChange(to: .bottom, following: false, question: nil, reading: edgeR) == .top(edgeR), "while reading back, the view stays on the row being read")
        check(RoomDisplayWindow.restoreAfterEdgeChange(to: .bottom, following: false, question: nil, reading: nil) == .none, "nothing known: leave the view alone")
        let edgeRoom = UUID()
        check(RoomDisplayWindow.edgeRestoreStillCurrent(serial: 3, latest: 3, room: edgeRoom, onScreen: edgeRoom), "an undisturbed re-seat runs")
        check(!RoomDisplayWindow.edgeRestoreStillCurrent(serial: 3, latest: 4, room: edgeRoom, onScreen: edgeRoom), "Jason scrolled (or the edge switched again): the re-seat stands down")
        check(!RoomDisplayWindow.edgeRestoreStillCurrent(serial: 3, latest: 3, room: edgeRoom, onScreen: nil), "the room left the screen: the re-seat stands down")
        check(!RoomDisplayWindow.edgeRestoreStillCurrent(serial: 3, latest: 3, room: edgeRoom, onScreen: UUID()), "another room is on screen: the re-seat stands down")
        // Question A then B with the edge staying top: B's jump bumps the serial, so A's
        // pending re-seat (scheduled at serial 3) can never pull the view back to A.
        var serial = 3; let scheduledForA = serial; serial += 1 // jump to B
        check(!RoomDisplayWindow.edgeRestoreStillCurrent(serial: scheduledForA, latest: serial, room: edgeRoom, onScreen: edgeRoom), "question A to B on the same edge: A's pending re-seat stands down")
        let wiring = (try? String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)) ?? ""
        // The handler runs up to its last step (Questions polish removed the answer auto-scroll
        // whose comment used to end this slice).
        let jumpEnd = "guard performQuestionJump(action, to: id, proxy) else { return }"
        let jumpHandler = wiring.components(separatedBy: ".onChange(of: questionScroll, initial: true)").dropFirst().first?
            .components(separatedBy: jumpEnd).first.map { $0 + jumpEnd } ?? ""
        check(jumpHandler.contains("guard let id = questionNav.target") && jumpHandler.contains("edgeRestoreSerial += 1"),
              "every question jump invalidates pending re-seats")
        check(wiring.contains(".onChange(of: currentHit?.id) { _, _ in edgeRestoreSerial += 1;"), "every Find jump invalidates pending re-seats")
        check(wiring.contains("ScrollIntentObserver(pause: {") && wiring.contains("ui.userScrolledBack(); edgeRestoreSerial += 1;"), "Jason's own scrolling invalidates pending re-seats")
        // Seen in the running app after holding the top edge: wrapping from Question 5 (in the
        // newest 25) to Question 1 (the oldest drawn row, 113 rows back) still clipped its
        // header. Centering a first row clamps to an offset the lazy rows above it had not
        // settled yet. A question that is the oldest drawn row lands on the room's top instead.
        let reach0 = RoomDisplayWindow.limit(base: normal, items: messages, reaching: q[0])
        check(RoomDisplayWindow.jumpLanding(targetIndex: 20, count: 200, limit: reach0) == .roomTop, "a question that is the oldest drawn row lands on the room's top, Show earlier in view")
        check(RoomDisplayWindow.jumpLanding(targetIndex: 190, count: 200, limit: normal) == .center, "a question inside the newest messages is centered")
        check(RoomDisplayWindow.jumpLanding(targetIndex: 100, count: 200, limit: 150) == .center, "a question below rows already drawn (Show earlier) is centered")
        check(RoomDisplayWindow.jumpLanding(targetIndex: 300, count: 200, limit: normal) == .center, "an index outside the room is centered (nothing to reach)")
        // Seen in the running app after landing on the room's top: from Question 5 centered in
        // the newest messages, widening to Question 1 or 4 still left the lazy rows above the
        // document's top edge (scrolling to offset 0 did not reveal Show earlier). Widening
        // from the top of what is drawn landed correctly, so the room goes there first.
        check(RoomDisplayWindow.needsWidening(targetIndex: 20, count: 200, limit: normal), "a question older than the drawn rows needs the room to widen")
        check(!RoomDisplayWindow.needsWidening(targetIndex: 190, count: 200, limit: normal), "a question already drawn does not")
        check(!RoomDisplayWindow.needsWidening(targetIndex: 20, count: 200, limit: reach0), "once the window reaches it, it is drawn")
        check(!RoomDisplayWindow.needsWidening(targetIndex: -1, count: 200, limit: normal) && !RoomDisplayWindow.needsWidening(targetIndex: 200, count: 200, limit: normal), "indexes outside the room never widen")

        // A jump's plan: widening goes to the top of what is drawn, widens one beat later,
        // then lands once the question is drawn and twice more as rows settle.
        check(QuestionJump.plan(widening: true) == [.init(delay: 0, action: .toDrawnTop), .init(delay: 40, action: .widen), .init(delay: 40, action: .land), .init(delay: 120, action: .land), .init(delay: 300, action: .land)], "an older question: top of what is drawn, widen 40 ms later, then land at 40, 120 and 300 ms")
        check(QuestionJump.plan(widening: false) == [.init(delay: 0, action: .widen), .init(delay: 40, action: .land), .init(delay: 120, action: .land), .init(delay: 300, action: .land)], "a question already drawn: reach it, then land at 40, 120 and 300 ms")

        // Scheduling probes (Codex review 179D082E): an old jump scrolled after a room switch
        // or Back to recent, because its first scroll ran before any check. A fake clock runs
        // jumps the way the room view does: each starts on a later turn, sleeps between steps
        // and asks QuestionJump.isCurrent before each one. Events between turns are Jason's.
        struct Fired: Equatable { let serial: Int; let room: UUID; let action: QuestionJump.Action; let at: Int }
        struct RoomSim {
            var rooms: [UUID: [Message]]
            var room: UUID
            var nav = QuestionNavigator()
            var serial = 0, now = 0
            var pending: [(jump: QuestionJump, due: Int)] = []
            var fired: [Fired] = []
            /// A badge click, Previous or Next: the bar steps and the view starts a jump.
            @discardableResult mutating func step(_ offset: Int) -> UUID? {
                guard let id = nav.step(offset, in: rooms[room]!) else { return nil }
                serial += 1
                pending.append((QuestionJump(ticket: .init(serial: serial, room: room, question: id), widening: true), now))
                return id
            }
            /// The store switches rooms; the view's onChange (bar closed, jumps revoked) runs
            /// with it, or a moment later when `viewCaughtUp` is false.
            mutating func switchRoom(to other: UUID, viewCaughtUp: Bool = true) { room = other; if viewCaughtUp { roomChanged() } }
            mutating func roomChanged() { nav.end(); serial += 1 }
            mutating func backToRecent() { nav.end(); serial += 1 }
            mutating func advance(by ms: Int) {
                let end = now + ms
                while let i = pending.indices.filter({ pending[$0].due <= end }).min(by: { pending[$0].due < pending[$1].due }) {
                    now = pending[i].due
                    var jump = pending[i].jump
                    let current = QuestionJump.isCurrent(jump.ticket, latest: serial, room: room, navigator: nav)
                    if let action = jump.fire(stillCurrent: current) { fired.append(Fired(serial: jump.ticket.serial, room: room, action: action, at: now)) }
                    if let delay = jump.nextDelay { pending[i] = (jump, now + delay) } else { pending.remove(at: i) }
                }
                now = end
            }
        }
        let roomA = UUID(), roomB = UUID()
        let otherRoom = (0..<60).map { i in message("B \(i)", ask: i == 12 || i == 50 ? "B\(i)?" : nil) }
        func sim() -> RoomSim { RoomSim(rooms: [roomA: pristine, roomB: otherRoom], room: roomA) }
        let fullPlan: [QuestionJump.Action] = [.toDrawnTop, .widen, .land, .land, .land]

        var plain = sim(); plain.step(1); plain.advance(by: 1000)
        check(plain.fired.map(\.action) == fullPlan && plain.fired.map(\.at) == [0, 40, 80, 200, 500] && plain.fired.allSatisfy { $0.room == roomA }, "an uninterrupted jump takes every step in its own room, at 0, 40, 80, 200 and 500 ms")

        var switched = sim(); switched.step(1); switched.switchRoom(to: roomB); switched.advance(by: 1000)
        check(switched.fired.isEmpty, "switching rooms before a jump's first scroll: it never scrolls")
        var switchedLater = sim(); switchedLater.step(1); switchedLater.advance(by: 20); switchedLater.switchRoom(to: roomB); switchedLater.advance(by: 1000)
        check(switchedLater.fired.map(\.action) == [.toDrawnTop] && !switchedLater.fired.contains { $0.room == roomB }, "switching rooms before the 40 ms delay fires: nothing after it, nothing in the other room")
        var racing = sim(); racing.step(1); racing.switchRoom(to: roomB, viewCaughtUp: false); racing.advance(by: 100); racing.roomChanged(); racing.advance(by: 1000)
        check(racing.fired.isEmpty, "a jump never moves another room, even before the room switch reaches the view")
        var racingLater = sim(); racingLater.step(1); racingLater.advance(by: 20); racingLater.switchRoom(to: roomB, viewCaughtUp: false); racingLater.advance(by: 100); racingLater.roomChanged(); racingLater.advance(by: 1000)
        check(!racingLater.fired.contains { $0.room == roomB }, "after its first scroll, a jump still never moves the room switched to")
        var roundTrip = sim(); roundTrip.step(1); roundTrip.switchRoom(to: roomB); roundTrip.switchRoom(to: roomA); roundTrip.advance(by: 1000)
        check(roundTrip.fired.isEmpty, "switching away and back before it fires: the old jump stays cancelled")

        var back = sim(); back.step(1); back.backToRecent(); back.advance(by: 1000)
        check(back.fired.isEmpty, "Back to recent before a jump's first scroll: it never scrolls")
        var backLater = sim(); backLater.step(1); backLater.advance(by: 20); backLater.backToRecent(); backLater.advance(by: 1000)
        check(backLater.fired.map(\.action) == [.toDrawnTop], "Back to recent before the 40 ms delay fires: nothing after it")
        var backAgain = sim(); backAgain.step(1); backAgain.advance(by: 20); backAgain.backToRecent(); backAgain.step(1); backAgain.advance(by: 1000)
        check(!backAgain.fired.contains { $0.serial == 1 && $0.at >= 20 } && backAgain.fired.filter { $0.serial == backAgain.serial }.map(\.action) == fullPlan, "Back to recent, then the badge again to the same question: only the new jump moves the room")

        var queued = sim(); queued.step(1); queued.step(1); queued.step(1); queued.step(1); queued.advance(by: 1000)
        check(queued.nav.target == q[3] && queued.fired.allSatisfy { $0.serial == 4 } && queued.fired.map(\.action) == fullPlan, "four rapid clicks before any jump runs: only the last one scrolls, and it takes every step")
        var rapid = sim()
        rapid.step(1); rapid.advance(by: 5); rapid.step(1); rapid.advance(by: 5); rapid.step(1); rapid.advance(by: 5); rapid.step(-1); rapid.advance(by: 5); rapid.step(-1); rapid.advance(by: 1000)
        let clicks = [0, 5, 10, 15, 20]
        let lastWins = rapid.fired.allSatisfy { fired in fired.serial == 5 || fired.at < clicks[fired.serial] }
        check(rapid.nav.target == q[0] && lastWins && rapid.fired.filter { $0.serial == 5 }.map(\.action) == fullPlan, "rapid clicks over several questions, back to the first: no jump moves the room after a later click; the last one wins")

        // isCurrent and fire, directly.
        var live = QuestionNavigator(); let liveTarget = live.step(1, in: pristine)!
        let ticket = QuestionJump.Ticket(serial: 3, room: roomA, question: liveTarget)
        check(QuestionJump.isCurrent(ticket, latest: 3, room: roomA, navigator: live), "the newest jump, in its room, on its question, is current")
        check(!QuestionJump.isCurrent(ticket, latest: 4, room: roomA, navigator: live), "a newer jump revokes it")
        check(!QuestionJump.isCurrent(ticket, latest: 3, room: roomB, navigator: live), "another room on screen revokes it")
        var moved = live; moved.step(1, in: pristine)
        check(!QuestionJump.isCurrent(ticket, latest: 3, room: roomA, navigator: moved), "the bar on another question revokes it")
        var ended = live; ended.end()
        check(!QuestionJump.isCurrent(ticket, latest: 3, room: roomA, navigator: ended), "a closed bar (Back to recent, Send, Find) revokes it")
        var stopped = QuestionJump(ticket: ticket, widening: false)
        check(stopped.fire(stillCurrent: false) == nil && stopped.nextDelay == nil && stopped.fire(stillCurrent: true) == nil, "a jump stopped at its first step stays stopped")

        // The room view is wired to these (SilkwireApp.swift is not in the test core).
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let candidates = [root.appendingPathComponent("Sources/Silkwire/SilkwireApp.swift"), URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Sources/Silkwire/SilkwireApp.swift")]
        if let app = candidates.lazy.compactMap({ try? String(contentsOf: $0, encoding: .utf8) }).first {
            check(!app.contains("shownLimit = max(shownLimit, store.conversation.messages.count)"), "the badge no longer expands to the entire history")
            check(!app.contains("messageSearch.isEmpty ? shownLimit : all.count"), "Find no longer expands to the entire history")
            check(app.contains("Button(QuestionNavigator.buttonLabel(open: openQuestions, arrow: arrow)) { stepQuestion() }"), "Questions ↑ N steps to the next question")
            check(app.contains("RoomDisplayWindow.limit(base: shownLimit"), "the room draws the jump/Find window")
            check(!app.contains("RoomQuestionBar") && !app.contains("Label(\"Back to recent\""), "the question bar is gone (Questions polish); Latest still returns to recent")
            check(app.contains("Button(widened ? \"Back to recent ↓\" : \"Latest ↓\") { returnToRecent(proxy, .latestButton) }"), "Latest also shrinks the room when widened")
            check(app.contains("if !wasEmpty && isEmpty { findEnded(proxy) }"), "closing Find returns the room to normal")
            check(app.contains("let highlightedQuestion = ui.questionFlash.flatMap"), "the target question is highlighted briefly")
            check(app.contains(".defaultScrollAnchor(RoomDisplayWindow.heldEdge(steppingQuestions: questionNav.isActive, pinnedToPrompt: roundPrompt != nil, reading: followPaused) == .top ? .top : .bottom)"), "the room holds its top edge while stepping through questions (and while reading)")
            check(!app.contains(".defaultScrollAnchor(roundPrompt == nil ? .bottom : .top)"), "the old bottom-holding anchor is gone")
            check(app.contains(".frame(maxWidth: .infinity).id(\"top\")") && app.contains("proxy.scrollTo(\"top\", anchor: .top)"), "the room has a top to land on (Show earlier)")
            check(app.contains("RoomDisplayWindow.jumpLanding(targetIndex: index, count: all.count, limit: displayLimit)"), "a question jump chooses its landing")
            check(app.contains("var jump = QuestionJump(ticket: ticket, widening: widening)"), "a question jump runs its plan (settling once more after lazy rows are measured)")
            check(app.contains("RoomDisplayWindow.needsWidening(targetIndex: $0, count: all.count, limit: displayLimit)"), "a jump to an older question is recognized")
            check(app.contains("case .toDrawnTop: proxy.scrollTo(\"top\", anchor: .top)") && app.contains("case .widen: questionReach = id"), "the room goes to the top of what is drawn before widening")
            // Beta 16 polish: the line gained a link target for when no question jump is active
            // (ui.linkReach); during a jump the window still reaches only the widened question.
            check(app.contains("questionNav.isActive ? questionReach : ui.linkReach") && app.contains("case .widen: questionReach = id"), "the window reaches the question only after that")
            check(app.contains("if !questionNav.isActive { questionReach = nil }"), "a new run of stepping never reuses an old reach")
            check(app.contains("findReading.observe(top: visible, findOpen: !messageSearch.isEmpty)"), "the room remembers the row read while Find is open")
            check(app.contains("let tracked = findReading.take(fallback: readingAnchor)"), "closing Find lands on the row read while Find was open")
            // Every scroll of a question jump goes through its check, the first one included.
            check(!jumpHandler.isEmpty && !jumpHandler.contains("proxy.scrollTo") && !jumpHandler.contains("questionReach ="), "the jump handler never scrolls or widens directly")
            // The room compared is the column's own (full columns, review C3A39C9C): a jump belongs
            // to its room, not to whichever room is being written in.
            check(jumpHandler.contains("guard let action = jump.fire(stillCurrent: QuestionJump.isCurrent(ticket, latest: questionJumpSerial, room: ui.onScreenRoom(conversation.id), navigator: questionNav)) else { return }\n                        guard performQuestionJump(action, to: id, proxy)"), "each step is checked, then taken")
            check(jumpHandler.contains("QuestionJump.Ticket(serial: questionJumpSerial, room: conversation.id, question: id)") && !jumpHandler.contains("store.conversation.id"), "a jump's ticket names its own room")
            check(app.contains("messageSearch = \"\"; questionNav.end(); questionJumpSerial += 1;"), "Back to recent revokes any jump in flight")
            // A room that leaves the screen is retired, which revokes its jump; a room that stays
            // on screen keeps its jump when the room being written in changes.
            let columnState = (try? String(contentsOfFile: "Sources/Silkwire/RoomColumn.swift", encoding: .utf8)) ?? ""
            check(columnState.contains("retired = true\n        questionNav.end(); questionJumpSerial += 1") && columnState.contains("for (id, ui) in rooms where !open.contains(id) { ui.retire() }")
                  && app.contains(".onChange(of: store.conversation.id) { _, _ in typingRoom = nil; syncDeck(); composerFocusRequest = UUID() }"), "a room leaving the screen revokes any jump in flight")
            let book = RoomUIBook(), staying = UUID(), leaving = UUID()
            for id in [staying, leaving] { let ui = book.ui(id); ui.questionJumpSerial = 1 }
            let stays = book.ui(staying), leaves = book.ui(leaving)
            book.keep([staying])
            check(stays.onScreenRoom(staying) == staying && stays.questionJumpSerial == 1 && leaves.onScreenRoom(leaving) == nil && leaves.questionJumpSerial == 2, "only the room that left is revoked")
        } else { check(false, "room view source is readable") }

        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { exit(1) }
    }
}
