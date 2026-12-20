import Foundation
import AppKit

// Rules behind the full-columns review fixes (Codex receipt C3A39C9C), tested without a
// window. No transports, no library, no pasteboard. The mounted behaviour is checked in the
// private agent-test app (see the handoff receipt), because the test core leaves out
// SilkwireApp.swift.
@main struct FullColumnsRulesTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ condition: Bool, _ label: String) {
            checks += 1
            if condition { print("PASS: " + label) } else { failures += 1; print("FAIL: " + label) }
        }

        // 1. A room's view state is the same object whichever room is being written in.
        do {
            let book = RoomUIBook(), a = UUID(), b = UUID(), c = UUID()
            let side = book.ui(b)
            side.userScrolledBack(); side.showTeamSettings = true; side.showOptions = true; side.showContext = true
            side.messageSearch = "needle"; side.showFind = true; side.hitIndex = 3; side.shownLimit = 400
            let anchor = UUID(); side.readingAnchor = anchor; side.newReplies = true
            // b becomes the room being written in, then a again; every deck sync keeps all three.
            for _ in [b, a, b, c, a] { book.keep([a, b, c]) }
            let again = book.ui(b)
            check(again === side, "making a room primary and back keeps its state object")
            check(again.followPaused && again.newReplies && again.readingAnchor == anchor && again.shownLimit == 400, "its reading pause, place and drawn history survive")
            check(again.messageSearch == "needle" && again.showFind && again.hitIndex == 3, "its Find state survives")
            check(again.showTeamSettings && again.showOptions && again.showContext, "its open panels survive")
            check(!book.ui(a).followPaused && !book.ui(a).showTeamSettings && book.ui(a).messageSearch.isEmpty, "none of it leaks into the other room")
            check(again.onScreenRoom(b) == b, "a room on screen is not retired")
        }

        // 5. Question jumps belong to their room.
        do {
            let book = RoomUIBook(), a = UUID(), b = UUID()
            let question = UUID()
            let ui = book.ui(b)
            ui.questionJumpSerial = 7
            let ticket = QuestionJump.Ticket(serial: 7, room: b, question: question)
            func current(_ ui: RoomUI) -> Bool { ticket.serial == ui.questionJumpSerial && ticket.room == ui.onScreenRoom(b) }
            check(current(ui), "a side room's jump is current")
            book.keep([a, b]); book.keep([b, a])
            check(current(book.ui(b)), "changing the room being written in leaves it current")
            let wasTask = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
            ui.resizeRestore = wasTask
            book.keep([a])
            check(!current(ui) && ui.retired && ui.onScreenRoom(b) == nil && ui.questionJumpSerial == 8, "the room leaving the screen revokes it")
            check(wasTask.isCancelled && ui.resizeRestore == nil && !ui.questionNav.isActive, "and stops that room's settling scrolls and stepping")
            check(book.ui(b) !== ui && !book.ui(b).retired, "a room opened again starts fresh")
        }

        // 3. A scrolling key pauses the transcript it actually scrolled, and no other.
        do {
            check(ScrollKeyOwner.watches(textEditor: false) && !ScrollKeyOwner.watches(textEditor: true), "a key in a text editor is watched in no transcript (caret movement pauses nothing)")
            check(ScrollKeyOwner.scrolledBack(before: 2064, after: 1616) && !ScrollKeyOwner.scrolledBack(before: 2064, after: 2064) && !ScrollKeyOwner.scrolledBack(before: 2064, after: 2104),
                  "only a move back toward older words counts: not standing still, not following newer words")
            check(!ScrollKeyOwner.scrolledBack(before: 2064, after: 2063.8), "sub-point jitter is not a scroll")
            check(ScrollKeyOwner.recipients(before: [2064, 1979, 2034], after: [2064, 1979, 2034]) == [], "a key that scrolls nothing pauses nothing, wherever the pointer and the focus are")
            check(ScrollKeyOwner.recipients(before: [2064, 1979, 2034], after: [1616, 1979, 2034]) == [0], "only the transcript the key scrolled")
            check(ScrollKeyOwner.recipients(before: [2064, 1979, 2034], after: [2064, 1979, 1552]) == [2], "only the transcript the key scrolled (another column)")
            check(ScrollKeyOwner.recipients(before: [2064, 1979, 2034], after: [2104, 1500, 2074]) == [1], "columns following newer words meanwhile are not paused")
            let left = CGRect(x: 0, y: 100, width: 300, height: 500), middle = CGRect(x: 310, y: 100, width: 300, height: 500), right = CGRect(x: 620, y: 100, width: 300, height: 500)
            let window = CGRect(x: 0, y: 0, width: 920, height: 700)
            for (index, frame) in [left, middle, right].enumerated() {
                check(ScrollKeyOwner.scrollView(under: frame.insetBy(dx: 4, dy: 4), among: [window, left, middle, right]) == index + 1, "each transcript watches its own scroll view, not an enclosing one (column \(index))")
            }
            check(ScrollKeyOwner.scrollView(under: CGRect(x: 1000, y: 0, width: 10, height: 10), among: [left, middle, right]) == nil, "an observer over no scroll view watches nothing")
        }

        // 6. Keyboard focus after the room being written in changes.
        do {
            let old = UUID(), fresh = UUID()
            check(ComposerFocus.honoursOnMount(true) && !ComposerFocus.honoursOnMount(false), "only the room being written in takes the keyboard for the request it is mounted with")
            check(ComposerFocus.shouldFocus(request: fresh, last: old) && ComposerFocus.shouldFocus(request: fresh, last: nil), "a new request is acted on")
            check(!ComposerFocus.shouldFocus(request: old, last: old) && !ComposerFocus.shouldFocus(request: nil, last: old), "a request already seen (or none) is not")
        }

        // 7. A column that changes size.
        do {
            check(RoomScroll.repinsOnResize(following: true), "a following column goes back to its newest words when it changes size")
            check(!RoomScroll.repinsOnResize(following: false), "a column being read (paused, or held by Find) keeps its place")
            check(RoomScroll.repinDelays.reduce(0, +) >= 1000 && RoomScroll.repinDelays.allSatisfy { $0 > 0 }, "the scroll back is repeated for over a second, while lazily laid-out rows settle")
        }

        // Source wiring: what the rules are attached to. Not a mounted test.
        do {
            let app = try String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)
            let support = try String(contentsOfFile: "Sources/Silkwire/ComposerSupport.swift", encoding: .utf8)
            let controls = try String(contentsOfFile: "Sources/Silkwire/RoomPaneControls.swift", encoding: .utf8)
            let storeSource = try String(contentsOfFile: "Sources/Silkwire/ConversationStore.swift", encoding: .utf8)
            guard let start = app.range(of: ".onChange(of: store.conversation.id)"), let end = app[start.upperBound...].range(of: "#if SILKWIRE_TESTING") else { throw nativeFailure("Room-switch handler not located") }
            let handler = String(app[start.lowerBound..<end.lowerBound])
            for reset in ["followPaused", "newReplies", "shownLimit", "messageSearch", "showFind", "showContext", "showOptions", "showTeamSettings", "readingAnchor", "questionNav", "questionJumpSerial", "hitIndex"] {
                check(!handler.contains(reset), "wiring: changing the room being written in does not touch \(reset)")
            }
            check(handler.contains("syncDeck()"), "wiring: it still syncs the deck, which retires rooms that left")
            check(app.contains("QuestionJump.Ticket(serial: questionJumpSerial, room: conversation.id, question: id)") && app.contains("room: ui.onScreenRoom(conversation.id), navigator: questionNav"), "wiring: a jump's ticket and its check name the column's own room")
            check(!app.contains("room: store.conversation.id"), "wiring: no jump is tied to the room being written in")
            check(support.contains("view.window?.firstResponder is NSTextView == false { self.pauseIfKeyScrolls(view) }"), "wiring: a key only arms a watch, and the text-editor guard stays")
            check(support.contains("ScrollKeyOwner.scrolledBack(before: before, after: clip.bounds.origin.y) else { return }\n                self.endKeyWatch(); self.pause()"), "wiring: the pause happens when this transcript's own scroll view moves back")
            check(!support.contains("mouseLocationOutsideOfEventStream") && !support.contains("ownsKey"), "wiring: the pointer plays no part in which transcript a key pauses")
            check(support.contains("if !ComposerFocus.honoursOnMount(focusOnMount) { context.coordinator.lastFocus = focusRequest }") && support.contains("if ComposerFocus.shouldFocus(request: focusRequest, last: context.coordinator.lastFocus) {"), "wiring: a writing space skips the request it is mounted with unless it belongs to the room being written in")
            check(app.contains("focusRequest: pane.composerFocusRequest,\n                           focusOnMount: false,") && !app.contains("focusOnMount: true"), "wiring: a side column's writing space never takes the keyboard just by being mounted")
            check(app.contains(".onChange(of: store.conversation.id) { _, _ in typingRoom = nil; syncDeck(); composerFocusRequest = UUID() }"), "wiring: changing the room being written in asks that room's writing space for the keyboard (and moves the highlight there, Rooms round)")
            check(support.contains("if view.bounds.contains(point), event.type == .scrollWheel, event.scrollingDeltaY > 0 { self.pause() }"), "wiring: wheel scrolling still pauses only the transcript under it")
            check(app.contains(".onChange(of: geometry.size.width) { _, _ in repinIfFollowing(proxy) }") && app.contains("                repinIfFollowing(proxy)\n                guard !following, let current = readingAnchor else { return }"),
                  "wiring: a column re-pins when its own width changes (another column opening) and when the window is resized")
            check(app.contains("guard RoomScroll.repinsOnResize(following: following) else { return }") && app.contains("guard following else { return }\n                proxy.scrollTo(\"bottom\", anchor: .bottom)"), "wiring: the scroll back stops the moment the column stops following")
            check(storeSource.contains("+ parkedSessions.map { $0.state.seats[agent]?.state ?? \"disconnected\" }") && !storeSource.contains("parkedSessions.filter { paneRooms.contains($0.roomID) }.map { $0.state.seats"), "wiring: connection is read from every live session, not from open columns")
            // 4. The capacity notice never changes the geometry of chips, controls or the box.
            let composerSource = support
            check(!controls.contains("lineLimit(4)") && controls.components(separatedBy: "Label(waitsLine, systemImage: \"hourglass\").font(.system(size: 12))").count == 2, "wiring: one notice, in full at normal size")
            guard let rowStart = controls.range(of: "struct RoomControlsRow: View"), let rowEnd = controls[rowStart.upperBound...].range(of: "@ViewBuilder private var sendButton") else { throw nativeFailure("Controls row not located") }
            let row = String(controls[rowStart.lowerBound..<rowEnd.lowerBound])
            check(!row.contains("Label(waitsLine") && !row.contains("if let waitsLine") && row.contains("Spacer(minLength: 4)"), "wiring: the controls row is drawn the same with or without the notice")
            check(app.contains("field.frame(height: CGFloat(composerFieldHeight))") && app.contains(".overlay(alignment: .bottom) {\n                        if let waits = state.waits {\n                            RoomCapacityNotice(waitsLine: waits, side: !isOpen)"),
                  "wiring: the notice is laid over the bottom of the writing space")
            check(app.contains("let composerFieldHeight = RoomCapacityNotice.fieldHeight(saved: CGFloat(self.composerFieldHeight), notice: state.waits == nil ? 0 : ui.waitsInset)"), "wiring: the writing space's height comes from the saved height and this room's notice")
            check(app.contains(".onGeometryChange(for: CGFloat.self) { $0.size.height } action: { ui.waitsInset = $0 }") && app.contains(".onChange(of: state.waits == nil) { _, gone in if gone { ui.waitsInset = 0 } }"), "wiring: the notice's height is kept by room, and cleared when it goes")
            check(app.contains("bottomInset: ui.waitsInset") && app.contains("bottomInset: pane.waitsInset") && composerSource.contains("scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: bottomInset, right: 0)") && composerSource.contains("field.scrollRangeToVisible(field.selectedRange())"),
                  "wiring: each room's text is inset by its own notice, so no line of the draft is hidden")
            check(controls.contains(".help(waitsLine).accessibilityLabel(waitsLine)"), "wiring: the full wording is also on hover and VoiceOver")
            check(RoomCapacityNotice.fieldHeight(saved: 120, notice: 57) == 120 && RoomCapacityNotice.fieldHeight(saved: 420, notice: 57) == 420 && RoomCapacityNotice.fieldHeight(saved: 120, notice: 80) == 120, "at the default height and above, the notice changes no height")
            check(RoomCapacityNotice.fieldHeight(saved: 70, notice: 57) == 97 && RoomCapacityNotice.fieldHeight(saved: 70, notice: 91) == 131, "a writing space dragged very small holds the whole notice and a line of the draft while waiting")
            check(RoomCapacityNotice.fieldHeight(saved: 70, notice: 0) == 70, "with no notice the saved height is used")
            check(!controls.contains("frame(maxHeight: limit") && controls.contains(".fixedSize(horizontal: false, vertical: true)") && controls.contains(".background(.regularMaterial).background(Color(nsColor: .windowBackgroundColor))"), "wiring: the notice is never cut short, and nothing shows through it")
            check(composerSource.contains("name: NSView.frameDidChangeNotification, object: scroll)") && composerSource.contains("scroll.contentInsets.bottom > 0, let field = scroll.documentView as? NSTextView else { return }"), "wiring: the caret is brought back into view when the writing space changes height under a notice")
            let book = RoomUIBook(), one = UUID(), two = UUID()
            book.ui(one).waitsInset = 52
            check(book.ui(two).waitsInset == 0 && book.ui(one).waitsInset == 52, "one room's notice never insets another room's text")
        } catch { check(false, "Source checks could not run: " + error.localizedDescription) }

        print("FullColumnsRulesTests: \(checks) checks, \(failures) failures; rules and source wiring only, no mounted view")
        if failures > 0 { exit(1) }
    }
}
