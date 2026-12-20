import Foundation
import AppKit

// Every open column is the same full room view (RoomColumn), whichever room it shows and
// wherever it sits.
//
//  1. three columns: three rooms with three drafts, tried in every left/middle/right order
//     with each room in turn as the one being written in. Each room keeps its own draft,
//     attachments, recipients (Eve's room shows only Eve), settings target and Send state.
//  2. close: closing a column, from any position and with any focus, keeps the other
//     columns in place and keeps the closed room, its draft and its attachments.
//  3. replies: a reply changes only its own room's scroll signal; a column follows it when
//     "Auto-scroll replies by default" is on and the reader hasn't scrolled up there.
//  4. waiting: with two rooms replying, a third column's Send is off and its one notice
//     says why; it comes back by itself when a room finishes, and the draft is untouched.
//     status: what a teammate is doing in a room (in chat, queued, replying) is read from
//     that room; the sidebar's word for a teammate is their connection only.
//  5. wiring: the app builds the open room and the rooms beside it from that one view.
//
// The column view itself lives in SilkwireApp.swift, which the test runner leaves out of the
// test core, so it can't be mounted here: what it does on screen is checked in the running
// app, and its rules and wiring here.
//
// Synthetic transports and fixture libraries under TMPDIR only. Nothing is sent, the Mac's
// clipboard is never touched, and no panel is shown.

@MainActor private final class FCTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String, roomID: String
    var requests: [String] = []
    var closed = false
    init(agent: String, roomID: String) { self.agent = agent; self.roomID = roomID }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        identity = saved ?? ProviderIdentity(id: "synthetic-column-" + UUID().uuidString.prefix(8), started: false); return identity!
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { requests.append(requestID) }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: "Synthetic Stop")) }
    func stopPrevious() async throws {}
    func close() { closed = true }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic inspection only") }
}

@MainActor private final class FCFixture {
    let root: URL
    var store: ConversationStore!
    /// A team room and two one-on-ones.
    let team: UUID, eve: UUID, claude: UUID
    var all: [UUID] { [team, eve, claude] }
    final class Box { var made: [FCTransport] = [] }
    let box = Box()

    init(sql: Bool, history: Int = 1) throws {
        root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("FullColumns-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var project = Project(); project.name = "Synthetic Project"; project.participants = ["eve", "claude", "codex"]
        func room(_ title: String, recipient: String, focused: String? = nil) -> Conversation {
            var value = Conversation(); value.title = title; value.projectID = project.id; value.recipient = recipient; value.focusedAgent = focused
            value.messages = (0..<history).map { Message(author: $0 % 2 == 0 ? "Jason" : "Eve", text: title + " line \($0). " + String(repeating: "Synthetic words to fill the row. ", count: 6), state: $0 % 2 == 0 ? "sent" : "completed") }
            return value
        }
        let rooms = [room("Team", recipient: "eve,claude,codex"), room("Eve · one on one", recipient: "eve", focused: "eve"), room("Claude · one on one", recipient: "claude", focused: "claude")]
        team = rooms[0].id; eve = rooms[1].id; claude = rooms[2].id
        var workspace = ConversationWorkspace(activeID: team, conversations: rooms, projects: [project]); workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let environment = WorkspaceEnvironment(staging: true, library: root), box = self.box
        store = ConversationStore(directory: root, transportFactory: { agent, roomID in
            let fake = FCTransport(agent: agent, roomID: roomID); box.made.append(fake); return fake
        }, environment: environment, workspaceSandbox: environment, sqlite: sql)
        store.completionHandler = { _ in }; store.builderCompletionHandler = {}
        guard store.storageError == nil else { throw nativeFailure(store.storageError!) }
        store.setBackgroundRoom(true)
    }
    func wait(_ label: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<800 { if predicate() { return }; try await Task.sleep(for: .milliseconds(10)) }
        throw nativeFailure("Fixture timeout: " + label)
    }
    func settle() async { for _ in 0..<30 { try? await Task.sleep(for: .milliseconds(10)) } }
    func room(_ id: UUID) -> Conversation { store.savedConversation(id)! }
    func state(_ id: UUID) -> ConversationStore.RoomPaneState? { store.columnState(id) }
    /// `open` is the room being written in; the rest of `order` are shown beside it.
    func arrange(_ order: [UUID], open: UUID) async throws {
        if store.conversation.id != open { guard store.selectConversation(open) else { throw nativeFailure("could not open room: " + store.status) } }
        let beside = order.filter { $0 != open }
        if store.openRoomState.needsConnection { store.connect() }
        try await wait("open room ready") { !self.store.connecting && !self.store.openRoomState.needsConnection }
        store.showPanes(beside)
        try await wait("columns ready") { !self.store.connecting && beside.allSatisfy { self.store.paneStates[$0].map { !$0.connecting && !$0.needsConnection } == true } }
        await settle()
    }
    func setDraft(_ text: String, in id: UUID) { if id == store.conversation.id { store.conversation.draft = text } else { store.setDraft(text, for: id) } }
    func lastRequest(_ id: UUID) -> String? { room(id).messages.last { $0.author == "Jason" }?.requestId }
    func transport(_ request: String) -> FCTransport? { box.made.first { $0.requests.contains(request) } }
    /// Sends what is drafted in `id` from its own column and waits for the reply to start.
    func send(_ text: String, in id: UUID) async throws -> String {
        setDraft(text, in: id)
        try await wait("can send in " + room(id).title) { self.state(id)?.canSend == true }
        store.send(in: id)
        guard let request = lastRequest(id) else { throw nativeFailure("Send reserved nothing in " + room(id).title) }
        try await wait("dispatched in " + room(id).title) { self.transport(request) != nil && self.room(id).messages.contains { $0.requestId == request && $0.state == "streaming" } }
        return request
    }
    /// Every teammate the request went to answers with `event`.
    func emit(_ request: String, _ event: NativeAgentEvent) throws {
        let handlers = box.made.filter { $0.requests.contains(request) }.compactMap(\.eventHandler)
        guard !handlers.isEmpty else { throw nativeFailure("No live transport for request") }
        for handler in handlers { handler(event) }
    }
    /// Every teammate in the room answers whatever it is sent (the first request and any
    /// turns that follow from it) until the room rests.
    func finish(_ request: String, in id: UUID) async throws {
        var done = Set<String>()
        let key = id.uuidString.lowercased()
        for _ in 0..<1500 {
            if state(id)?.busy == false { return }
            for transport in box.made where transport.roomID == key && !transport.closed {
                for sent in transport.requests where !done.contains(transport.agent + sent) {
                    done.insert(transport.agent + sent)
                    transport.eventHandler?(.delta("Synthetic reply. ")); transport.eventHandler?(.finished(status: "completed", message: nil))
                }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw nativeFailure("Fixture timeout: finishing in " + room(id).title)
    }
    func close() async {
        if let store { store.completionHandler = nil; store.shutdown(); _ = await store.saveDurably() }
        store = nil
        try? FileManager.default.removeItem(at: root)
    }
}

@main struct FullColumnsTests {
    @MainActor static func main() async {
        setbuf(stdout, nil)
        var checks = 0, failures = 0, skipped = 0
        func skip(_ label: String) { skipped += 1; print("SKIP: " + label) }
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS: " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let only = ProcessInfo.processInfo.environment["SILKWIRE_FULL_COLUMNS_ONLY"]
        func scenario(_ label: String, sql: Bool = false, history: Int = 1, _ body: (FCFixture) async throws -> Void) async {
            if let only, !label.contains(only) { return }
            print("SCENARIO: " + label)
            var fixture: FCFixture?
            do { let f = try FCFixture(sql: sql, history: history); fixture = f; try await body(f) }
            catch { check(false, label + " fixture error: " + error.localizedDescription) }
            if let fixture { await fixture.close() }
        }
        func source(_ name: String) -> String { (try? String(contentsOfFile: "Sources/Silkwire/" + name, encoding: .utf8)) ?? "" }
        func permutations(_ items: [UUID]) -> [[UUID]] {
            guard items.count > 1 else { return [items] }
            return items.indices.flatMap { i -> [[UUID]] in var rest = items; let head = rest.remove(at: i); return permutations(rest).map { [head] + $0 } }
        }
        let places = ["left", "middle", "right"]
        _ = NSApplication.shared
        let image = NSImage(size: NSSize(width: 40, height: 30)); image.lockFocus(); NSColor.blue.setFill(); NSRect(x: 0, y: 0, width: 40, height: 30).fill(); image.unlockFocus()
        guard let png = try? Attachment.fromImage(image) else { print("FAIL: test image"); exit(1) }

        for sql in [false, true] {
            let kind = sql ? "SQLite" : "JSON"

            await scenario("three columns " + kind, sql: sql) { f in
                let name = [f.team: "Team", f.eve: "Eve's room", f.claude: "Claude's room"]
                let drafts = [f.team: "a note for the whole team", f.eve: "a question for Eve", f.claude: "a sketch for Claude"]
                let book = RoomUIBook()
                try await f.arrange(f.all, open: f.team)
                for id in f.all { f.setDraft(drafts[id]!, in: id) }
                try f.store.addAttachment(png, to: f.eve)
                // The reader scrolled up in Eve's room; its options are open; Claude's room is stepping nothing.
                book.ui(f.eve).userScrolledBack(); book.ui(f.eve).showOptions = true
                let eveUI = book.ui(f.eve)
                var round = 0
                for order in permutations(f.all) {
                    for open in f.all {
                        round += 1
                        try await f.arrange(order, open: open)
                        let label = order.map { name[$0]! }.joined(separator: " | ") + ", writing in " + name[open]!
                        check(f.all.allSatisfy { f.room($0).draft == drafts[$0]! }, label + ": each room keeps its own draft")
                        check(f.room(f.eve).draftAttachments.count == 1 && f.room(f.team).draftAttachments.isEmpty && f.room(f.claude).draftAttachments.isEmpty, label + ": the picture stays with Eve's room")
                        check(f.state(f.eve)?.pills == ["eve"] && f.state(f.eve)?.targets == ["eve"], label + ": Eve's room shows only Eve")
                        check(f.state(f.claude)?.pills == ["claude"] && f.state(f.team)?.pills == ["eve", "claude", "codex"], label + ": Claude's room shows only Claude, the team room everyone")
                        check(f.all.allSatisfy { f.state($0)?.canSubmit == true && f.state($0)?.busy == false && f.state($0)?.id == $0 }, label + ": every column's Send is ready for its own draft")
                        // Settings follow the room, not the place it sits in: change the room in each place in turn.
                        let place = round % 3, target = order[place], rounds = 2 + round % 3
                        f.store.setConversationRounds(rounds, room: target)
                        var setting = RoomTeammateSetting(); setting.effort = "effort-\(round)"
                        // Claude in every room: Eve is OpenClaw-managed and takes no Silkwire room override
                        // (Settings redesign step 1; TeammateDefaultsTests checks that refusal).
                        let agent = "claude"
                        f.store.setTeamSetting(setting, for: agent, in: target)
                        check(f.room(target).conversationRounds == ConversationRounds.setting(rounds) && f.store.teamSetting(agent, in: target).effort == "effort-\(round)",
                              label + ": settings opened in the \(places[place]) column change \(name[target]!)")
                        check(order.filter { $0 != target }.allSatisfy { f.store.teamSetting(agent, in: $0).effort != "effort-\(round)" }, label + ": and no other room")
                        // Scroll state belongs to the room.
                        check(book.ui(f.eve) === eveUI && book.ui(f.eve).followPaused && book.ui(f.eve).showOptions && !book.ui(f.team).followPaused && !book.ui(f.claude).followPaused,
                              label + ": Eve's room is still the one scrolled up, with its options open, in the \(places[order.firstIndex(of: f.eve)!]) column")
                        check(RoomScroll.onReply(autoScroll: f.store.preferences.autoScrollReplies, paused: book.ui(f.eve).followPaused, searching: false) == .stay
                              && RoomScroll.onReply(autoScroll: f.store.preferences.autoScrollReplies, paused: book.ui(f.team).followPaused, searching: false) == .follow,
                              label + ": a reply would move the team room's column and leave Eve's where it is being read")
                    }
                }
                // A room's own Send, Stop and Pass: send from the right-hand column while writing in the left.
                try await f.arrange([f.team, f.eve, f.claude], open: f.team)
                let request = try await f.send("for Claude only", in: f.claude)
                check(f.state(f.claude)?.busy == true && f.state(f.team)?.busy == false && f.state(f.eve)?.busy == false, "sending in the right column makes only that room busy")
                check(f.room(f.claude).draft.isEmpty && f.room(f.team).draft == drafts[f.team]! && f.room(f.eve).draft == drafts[f.eve]!, "and clears only that room's draft")
                f.store.stop(in: f.claude)
                try await f.wait("Claude's room stopped") { f.state(f.claude)?.busy == false }
                check(f.room(f.claude).messages.contains { $0.requestId == request } && f.state(f.team)?.busy == false, "its Stop stops that room only")
            }

            await scenario("close " + kind, sql: sql) { f in
                let drafts = [f.team: "team draft", f.eve: "Eve draft", f.claude: "Claude draft"]
                try await f.arrange(f.all, open: f.team)
                for id in f.all { f.setDraft(drafts[id]!, in: id) }
                try f.store.addAttachment(png, to: f.claude)
                for order in permutations(f.all) {
                    for open in f.all {
                        for (place, closing) in order.enumerated() where closing != open {
                            try await f.arrange(order, open: open)
                            let deck = ConversationDeck(openIDs: order, focusedID: open)
                            guard let after = SiloNavigator.closingColumn(deck, id: closing, current: open) else { check(false, "close the \(places[place]) column"); continue }
                            check(after.openIDs == order.filter { $0 != closing } && after.focusedID == open, "closing the \(places[place]) column leaves the other two in place and the room being written in open")
                            f.store.showPanes(after.openIDs.filter { $0 != open }); await f.settle()
                            let kept = f.room(closing)
                            check(kept.draft == drafts[closing]! && !kept.archived && kept.draftAttachments.count == (closing == f.claude ? 1 : 0) && f.store.conversations.contains { $0.id == closing },
                                  "the closed room is still in the library with its draft and attachments")
                        }
                        let deck = ConversationDeck(openIDs: order, focusedID: open)
                        check(SiloNavigator.closingColumn(deck, id: open, current: open) == nil && SiloNavigator.closing(deck, current: open)?.deck.openIDs == order.filter { $0 != open },
                              "the room being written in closes by its own rule and slides to a neighbour")
                    }
                }
                check(SiloNavigator.closingColumn(ConversationDeck(openIDs: [f.team, f.eve], focusedID: f.team), id: f.claude, current: f.team) == nil, "a room that isn't open has no column to close")
                // A room with a reply in flight keeps working after its column is closed.
                try await f.arrange([f.team, f.eve, f.claude], open: f.team)
                let request = try await f.send("keep going", in: f.eve)
                f.store.showPanes([f.claude]); await f.settle()
                try f.emit(request, .delta("Eve's answer, after her column closed"))
                try f.emit(request, .finished(status: "completed", message: nil))
                try await f.wait("Eve's reply lands") { f.room(f.eve).messages.contains { $0.requestId == request && $0.author != "Jason" && $0.state == "completed" } }
                check(f.room(f.eve).messages.contains { $0.text.contains("after her column closed") }, "a room replying when its column is closed still gets its reply")
            }

            await scenario("replies " + kind, sql: sql) { f in
                try await f.arrange(f.all, open: f.team)
                @MainActor func signals() -> [UUID: UInt64] { Dictionary(uniqueKeysWithValues: f.all.map { ($0, RoomScroll.signal(f.room($0).messages)) }) }
                var before = signals()
                let request = try await f.send("Eve, a question", in: f.eve)
                var after = signals()
                check(after[f.eve] != before[f.eve] && after[f.team] == before[f.team] && after[f.claude] == before[f.claude], "sending in Eve's room changes only Eve's room's signal")
                before = after
                try f.emit(request, .delta("The first words of Eve's reply. "))
                try await f.wait("Eve's words land") { f.room(f.eve).messages.contains { $0.text.contains("first words") } }
                after = signals()
                check(after[f.eve] != before[f.eve], "a reply arriving in Eve's room changes Eve's room's signal")
                check(after[f.team] == before[f.team] && after[f.claude] == before[f.claude], "and leaves the other two rooms' signals alone: nothing there moves")
                before = after
                try f.emit(request, .delta("More of it. "))
                try await f.wait("more words land") { f.room(f.eve).messages.contains { $0.text.contains("More of it") } }
                check(signals()[f.eve] != before[f.eve], "more text in the same reply changes the signal again")
                try f.emit(request, .finished(status: "completed", message: nil))
                try await f.wait("Eve done") { f.state(f.eve)?.busy == false }
                // The rule each column applies to its own signal.
                check(RoomScroll.onReply(autoScroll: true, paused: false, searching: false) == .follow, "auto-scroll on, not scrolled up: the column goes to the new reply")
                check(RoomScroll.onReply(autoScroll: true, paused: true, searching: false) == .stay, "scrolled up to read: the column stays where it is")
                check(RoomScroll.onReply(autoScroll: false, paused: false, searching: false) == .stay, "\"Auto-scroll replies by default\" off: no column moves")
                check(RoomScroll.onReply(autoScroll: true, paused: false, searching: true) == .stay, "Find holding a match: the column stays on it")
                f.store.setAutoScroll(false)
                check(!RoomScroll.follows(autoScroll: f.store.preferences.autoScrollReplies, paused: false, searching: false), "the saved setting is the one every column reads")
                f.store.setAutoScroll(true)
            }

            await scenario("waiting " + kind, sql: sql) { f in
                f.store.workingRoomLimitSetting = 2 // the waiting path, with the limit lowered from five to two
                try await f.arrange(f.all, open: f.team)
                f.setDraft("third room's words", in: f.claude)
                await f.settle()
                check(f.state(f.claude)?.canSubmit == true && f.state(f.claude)?.waits == nil, "with nothing replying, the third column's Send is ready")
                let first = try await f.send("team question", in: f.team)
                let second = try await f.send("Eve question", in: f.eve)
                try await f.wait("third column waits") { f.state(f.claude)?.waits != nil }
                check(f.state(f.claude)?.canSubmit == false && f.state(f.claude)?.canSend == false, "two rooms replying: the third column's Send is off")
                let notice = f.state(f.claude)?.waits ?? ""
                check(notice.contains("only two rooms can reply at once") && notice.contains("Your draft is kept") && notice.contains("“Team”") && notice.contains("“Eve · one on one”"),
                      "it says why, naming the two rooms: the one existing notice (\"…only two rooms can reply at once… Your draft is kept.\")")
                check(f.room(f.claude).draft == "third room's words", "its draft is untouched while it waits")
                f.store.send(in: f.claude); await f.settle()
                check(f.room(f.claude).draft == "third room's words" && !f.room(f.claude).messages.contains { $0.text == "third room's words" }, "pressing Send anyway sends nothing and keeps the draft")
                try f.emit(second, .delta("Eve answers. ")); try f.emit(second, .finished(status: "completed", message: nil))
                try await f.wait("third column free again") { f.state(f.claude)?.waits == nil && f.state(f.claude)?.canSubmit == true }
                check(f.room(f.claude).draft == "third room's words", "when one room finishes, Send comes back by itself with the draft as it was")
                let third = try await f.send("third room's words", in: f.claude)
                check(f.room(f.claude).messages.contains { $0.requestId == third && $0.text == "third room's words" }, "and then it sends")
                // The same when the waiting room is the one being written in.
                try await f.finish(first, in: f.team); try await f.finish(third, in: f.claude)
                try await f.wait("all idle") { f.all.allSatisfy { f.state($0)?.busy == false } }
                let a = try await f.send("again", in: f.eve), b = try await f.send("again", in: f.claude)
                f.store.conversation.draft = "open room's words"
                check(f.store.roomCapacityNotice != nil && !f.store.canSubmit && f.store.openRoomState.waits != nil, "the room being written in waits the same way")
                try await f.finish(a, in: f.eve)
                try await f.wait("open room free") { f.store.roomCapacityNotice == nil && f.store.canSubmit }
                check(f.store.conversation.draft == "open room's words", "and gets Send back with its draft")
                try await f.finish(b, in: f.claude)
            }

            await scenario("status " + kind, sql: sql) { f in
                try await f.arrange(f.all, open: f.claude)
                @MainActor func status(_ agent: String, in id: UUID) -> RoomTeammateStatus {
                    RoomTeammateStatus.of(agent, messages: f.room(id).messages, working: f.state(id)?.working.contains(agent) == true)
                }
                check(f.all.allSatisfy { id in (f.state(id)?.pills ?? []).allSatisfy { status($0, in: id) == .inChat } }, "at rest, every teammate on every column's chips is \"in chat\"")
                check(f.store.seats["eve"]?.message.hasPrefix("Not in this one-on-one") == true, "writing in Claude's one-on-one, the open room's own seat for Eve says she is not in that chat")
                check(TeammateConnection.label(f.store.connectionStates(of: "eve")) == "Connected" && TeammateConnection.label(f.store.connectionStates(of: "claude")) == "Connected",
                      "the sidebar shows Eve and Claude as connected, whichever room is being written in")
                let request = try await f.send("for the whole team", in: f.team)
                try f.emit(request, .delta("First teammate's words. "))
                try await f.wait("someone replies") { (f.state(f.team)?.pills ?? []).contains { status($0, in: f.team) == .replying } }
                let teamNow = (f.state(f.team)?.pills ?? []).map { status($0, in: f.team) }
                check(teamNow.contains(.replying) && !teamNow.contains(.inChat) , "in the team room's column, teammates are replying or queued: " + teamNow.map(\.rawValue).joined(separator: ", "))
                check(status("eve", in: f.eve) == .inChat && status("claude", in: f.claude) == .inChat, "in the same moment Eve's and Claude's own rooms show them simply in chat")
                check(TeammateConnection.label(f.store.connectionStates(of: "eve")) == "Connected", "and the sidebar still says only that Eve is connected")
                check(!["Replying", "Queued", "Not in this chat", "Working"].contains(TeammateConnection.label(["connected", "disconnected"])) && TeammateConnection.label(["disconnected"]) == "Not connected"
                      && TeammateConnection.label(["disconnected", "connecting"]) == "Connecting…", "the sidebar's wording is connection only")
                try await f.finish(request, in: f.team)
                check((f.state(f.team)?.pills ?? []).allSatisfy { status($0, in: f.team) == .inChat }, "when the team room rests, its chips go back to \"in chat\"")
            }
        }

        await scenario("wiring") { _ in
            let app = source("SilkwireApp.swift"), paneControls = source("RoomPaneControls.swift"), column = source("RoomColumn.swift")
            check(app.components(separatedBy: "struct RoomColumn: View").count == 2, "there is one room column view")
            check(app.contains("private func openSilo(width: CGFloat) -> RoomColumn") && app.contains("private func companionSilo(_ other: Conversation, width: CGFloat) -> RoomColumn"),
                  "the room being written in and the rooms beside it are both built as that view")
            check(app.contains("(room.id == store.conversation.id ? openSilo(width: columnWidth) : companionSilo(room, width: columnWidth)).id(room.id)"), "every open room gets one, keyed by its room")
            check(!app.contains("other.messages.suffix(25)") && !app.contains("private var activeRoomHeader"), "the separate, simpler side pane is gone")
            check(paneControls.components(separatedBy: "struct RoomControlsRow: View").count == 2 && app.contains("RoomControlsRow(state: store.openRoomState") && paneControls.contains("RoomControlsRow(state: state"),
                  "one row of controls (paperclip, emoji, Team, Send) serves the open room and the rooms beside it")
            check(!paneControls.contains("Text(\"Saved on this Mac\")") && paneControls.contains("Label(\"Team\", systemImage: \"slider.horizontal.3\")"), "that row carries Team; routine \"Saved on this Mac\" is gone (Jason, Nov 11)")
            check(app.contains("accessibilityIdentifier(\"room.column.settings\")") && app.contains("accessibilityIdentifier(\"room.column.close\")"), "every column has a settings button and a close button")
            check(app.contains("ConversationRoundsStatus(store: store, room: isOpen ? nil : conversation.id)"), "held questions are drawn in every column, for its own room")
            check(app.contains("ConversationRoundsSettings(store: store, room: conversation.id)") && paneControls.contains("TeamSettingsPanel(store: store, selected:") && paneControls.contains("room: room, close:"),
                  "settings opened in a column are that room's")
            check(column.contains("final class RoomUI") && app.contains("roomUI.ui(other.id)") && app.contains("var ui: RoomUI { roomUI.ui(store.conversation.id) }"), "scroll and panel state is kept by room")
            check(app.contains("private var following: Bool { RoomScroll.follows(autoScroll: store.preferences.autoScrollReplies, paused: followPaused, searching: !messageSearch.isEmpty) }"),
                  "every column reads the one auto-scroll setting and its own pause")
            check(app.components(separatedBy: "roomCapacityNotice").count == 2 && app.contains("waitsLine: store.roomCapacityNotice") && paneControls.contains("waitsLine: state.waits")
                  && paneControls.contains("Label(waitsLine, systemImage: \"hourglass\").font(.system(size: 12))"), "the capacity notice is drawn once per column, in full, at normal size beside Send")
            check(app.contains("store.sidebarConnectionDetails(agent, project: project)") && app.contains("store.sidebarAccountAction(agent)"),
                  "the sidebar's Participants list puts room connection details in the teammate menu")
            check(paneControls.contains("accessibilityValue(selected ? \"selected, \" + status.rawValue") && app.contains("status: RoomTeammateStatus.of(agent, messages: store.conversation.messages") && paneControls.contains("status: RoomTeammateStatus.of(agent, messages: store.savedConversation(room)?.messages"),
                  "each column's chips carry that room's own status for each teammate")
            // Jason, Nov 12: no checkmarks or "in chat"; a filled chip is selected; Stop is a red square in a fixed slot.
            check(paneControls.contains("}.frame(width: Self.slot, height: Self.slot)") && !paneControls.contains("Image(systemName: \"checkmark\")") && !paneControls.contains("Text(status.rawValue)"),
                  "a chip keeps one fixed slot for its Stop square, with no checkmark or status text, so chips stay tight and don't shift when a reply starts")
            let composerBody = app.components(separatedBy: "private var composer: some View {").dropFirst().first ?? ""
            let order = ["strips", "ConversationRoundsStatus(store: store", "if showOptions { optionsPanel }", "notices", "chips\n                Spacer(minLength: 0)", "field.frame(height: CGFloat(composerFieldHeight))", "controls.padding"].map { composerBody.range(of: $0)?.lowerBound }
            check(!order.contains { $0 == nil } && zip(order, order.dropFirst()).allSatisfy { $0.0! < $0.1! }, "everything that comes and goes is laid out above the chips; the chips sit directly on the writing box and the controls at its foot")
            // Jason, Nov 13: a quiet chat. Silence means nobody is replying.
            let roundsView = source("ConversationRoundsView.swift")
            check(!paneControls.contains("Text(\"Pass\")") && !paneControls.contains("var pass: () -> Void") && !app.contains("store.pass()") && !paneControls.contains("store.pass(in:"), "no column offers Pass")
            check(!roundsView.contains("Button(\"Continue\")") && !roundsView.contains("\"Resting · \"") && roundsView.contains("Button(\"Dismiss\")"), "no rest line and no Continue; a teammate's unanswered question can still be dismissed")
            check(RoomReplyingLine.text(busy: false, replying: ["Claude"], stopping: false) == nil && RoomReplyingLine.text(busy: true, replying: [], stopping: false) == nil && RoomReplyingLine.text(busy: false, replying: [], stopping: true) == nil, "when nobody is replying the line is gone, whatever the room's status text says")
            check(RoomReplyingLine.text(busy: true, replying: ["Claude"], stopping: false) == "Claude is replying" && RoomReplyingLine.text(busy: true, replying: ["Claude", "Codex"], stopping: false) == "Claude and Codex are replying" && RoomReplyingLine.text(busy: true, replying: ["Eve", "Claude", "Codex"], stopping: false) == "Eve, Claude and Codex are replying", "the line names who is replying, and three names read naturally")
            check(RoomReplyingLine.text(busy: true, replying: ["Claude"], stopping: true) == "Stopping…" && RoomReplyingLine.text(busy: true, replying: [], stopping: true) == "Stopping…" && !app.contains("status: state.status, reduceMotion") && app.contains("stopping: state.stopping, reduceMotion: store.preferences.reduceMotion)"), "after Stop the line says Stopping; it never repeats other room status")
            check(paneControls.contains("messages.suffix(60).filter { ($0.state == \"streaming\" || $0.state == \"sending\") && $0.author != ReplyScroll.userAuthor && !ConversationStore.isPassContinuation($0) }.map(\\.author)") && app.contains("replying: RoomReplyingLine.replying(in: roomMessages, row: state.pills)"), "only teammates' replies being sent or arriving count: a teammate still queued, or Jason's own message, is not named as replying")
            // Rooms round (Nov 21): the note comes from RoomStatusNote for every column, the open one
            // included; while a room replies it says nothing (the replying line says it all).
            check(paneControls.contains("statusNote: live ? RoomStatusNote.note(status: state.status, busy: state.busy,") && app.contains("statusNote: RoomStatusNote.note(status: store.status, busy: store.busy,")
                  && ["Stopping the current reply and remaining queue…", "Stopping Claude. The rest of the team keeps going.", "The team is discussing…", "Pass noted."].allSatisfy { RoomStatusNote.note(status: $0, busy: true, connecting: false, needsConnection: false) == nil },
                  "the controls row does not repeat the replying line")
            let headerBody = app.components(separatedBy: "private var header: some View {").dropFirst().first?.components(separatedBy: "private var composerResizeGesture").first ?? ""
            check(headerBody.contains("headerTrailing\n") && headerBody.contains("closeControl.padding(.vertical, -8).padding(.trailing, -8)") && !composerBody.contains("closeControl") && !app.contains("chipsTrailing"),
                  "each column's close button is at the right end of its title bar, not beside the chips")
            check(app.contains("closeControl: AnyView(siloControls)") && app.contains("closeControl: AnyView(Button { closingColumnID = other.id } label: {"), "the main room and the rooms beside it both hand their close button to the title bar")
            // Jason, Nov 13: a small light-red circle with a white ×, brighter on hover and when pressed.
            let closeStyle = source("CloseColumnConfirmation.swift")
            check(app.components(separatedBy: ".buttonStyle(CloseColumnButtonStyle())").count == 3, "both close buttons (the main room's and every room beside it) use the circular close style")
            check(app.components(separatedBy: ".help(\"Close column\")").count == 3 && app.components(separatedBy: ".accessibilityLabel(\"Close column\")").count == 3,
                  "both close buttons say \"Close column\" as their tooltip and to VoiceOver")
            check(!app.contains("Close this conversation's silo") && !app.contains("'s column\").accessibilityIdentifier"), "the old square ✕ wording is gone")
            check(closeStyle.contains("Circle().fill(fill)") && closeStyle.contains("foregroundStyle(.white)")
                  && closeStyle.contains("configuration.isPressed ? CloseColumnButtonStyle.pressed : hovering && enabled ? CloseColumnButtonStyle.hover : CloseColumnButtonStyle.rest"),
                  "the style is a red circle with a white ×, brighter on hover and brighter still while pressed")
            check(closeStyle.contains(".animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: fill)") && closeStyle.contains(".frame(width: 30, height: 30)"),
                  "the colour change is instant with Reduce Motion, and the click area stays 30 × 30")
            check(app.contains(".strokeBorder(SilkwireTheme.line, lineWidth: 1)") &&
                  !app.contains("SilkwireTheme.activeLine") && !app.contains("strokeBorder(isWriting") &&
                  app.contains("isOpen: true, isWriting: highlightedRoomID == room.id,") &&
                  app.contains("isOpen: false, isWriting: highlightedRoomID == other.id,"),
                  "the room uses the same normal outline regardless of which composer the sidebar highlights")
            // Jason, Nov 13: the option to send with Return, with Shift+Return for a new line.
            let composerSupport = source("ComposerSupport.swift")
            check(AttachmentTextView.sends(keyCode: 36, modifiers: [.command], returnSends: false, composing: false) && !AttachmentTextView.sends(keyCode: 36, modifiers: [], returnSends: false, composing: false) && !AttachmentTextView.sends(keyCode: 76, modifiers: [], returnSends: false, composing: false), "with the option off, only Command+Return sends")
            check(AttachmentTextView.sends(keyCode: 36, modifiers: [], returnSends: true, composing: false) && AttachmentTextView.sends(keyCode: 76, modifiers: [.numericPad], returnSends: true, composing: false) && AttachmentTextView.sends(keyCode: 36, modifiers: [.command], returnSends: true, composing: false), "with it on, Return, keypad Enter and Command+Return send")
            check(!AttachmentTextView.sends(keyCode: 36, modifiers: [.shift], returnSends: true, composing: false) && !AttachmentTextView.sends(keyCode: 36, modifiers: [.option], returnSends: true, composing: false) && !AttachmentTextView.sends(keyCode: 36, modifiers: [.control], returnSends: true, composing: false), "with it on, Shift+Return and Option+Return still add a line")
            check(!AttachmentTextView.sends(keyCode: 36, modifiers: [], returnSends: true, composing: true) && !AttachmentTextView.sends(keyCode: 0, modifiers: [], returnSends: true, composing: false), "Return never sends while an input method is composing, and no other key sends")
            check(!AttachmentTextView.sends(keyCode: 36, modifiers: [.command], returnSends: true, composing: true) && !AttachmentTextView.sends(keyCode: 36, modifiers: [.command], returnSends: false, composing: true) && !AttachmentTextView.sends(keyCode: 76, modifiers: [], returnSends: true, composing: true), "Command+Return and keypad Enter do not send while an input method is composing either")
            check(WorkspacePreferences().returnSends == false && composerSupport.contains("field.send = send; field.returnSends = returnSends;") && app.components(separatedBy: "returnSends: store.preferences.returnSends,").count == 3,
                  "the option is off unless chosen, and every column's writing space follows it")
            check(app.contains(".onChange(of: replyRevision) { _, _ in glideToLatest(proxy) }") && app.contains("private var replyRevision: UInt64 { RoomScroll.signal(roomMessages) }"),
                  "each column goes to new words on its own room's signal")
        }

        print("FullColumnsTests: \(checks) checks, \(failures) failures, \(skipped) skipped; synthetic transports and fixture libraries only")
        exit(failures == 0 ? 0 : 1)
    }
}
