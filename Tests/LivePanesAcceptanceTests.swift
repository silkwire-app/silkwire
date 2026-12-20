import Foundation
import AppKit

// Reviewer: our Codex. Acceptance gate for room wiring step 5: two side-by-side rooms,
// BOTH fully live (Staging setting "Let one other room keep working").
// Run: swift Scripts/test.swift LivePanesAcceptanceTests
//
// Room A is open in the main column; room B is shown beside it as a live pane
// (store.showPanes, as the window reports it). Every pane action names its room ID
// (send(in:), stop(in:), pass(in:), escapePressed(in:), setTeamSetting(_:for:in:)).
// Synthetic transports only, one per room connection (keyed by the room ID the room
// factory passes in). Fixture libraries under TMPDIR, JSON and SQLite. Nothing real is sent.

@MainActor private final class LPTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String, roomID: String
    var requests: [String] = []
    var texts: [String] = []
    var stops = 0
    var closed = false
    init(agent: String, roomID: String) { self.agent = agent; self.roomID = roomID }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        identity = saved ?? ProviderIdentity(id: "synthetic-pane-" + roomID.prefix(8) + "-" + UUID().uuidString.prefix(8), started: false)
        return identity!
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { requests.append(requestID); texts.append(text) }
    func stop() async throws { stops += 1; eventHandler?(.finished(status: "interrupted", message: "Synthetic Stop")) }
    func stopPrevious() async throws {}
    func close() { closed = true }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic inspection only") }
}

@MainActor private final class LPFixture {
    let root: URL
    let sql: Bool
    var store: ConversationStore!
    let a: UUID, b: UUID, c: UUID
    final class Box { var values: [LPTransport] = [] }
    let box = Box()
    var signals: [String] = []
    var made: [LPTransport] { box.values }

    init(sql: Bool = false, setting: Bool = true) throws {
        self.sql = sql
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("LivePanes-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var projects: [Project] = [], rooms: [Conversation] = []
        for name in ["A", "B", "C"] {
            var project = Project(); project.name = "Synthetic Project " + name; project.participants = ["claude"]
            var room = Conversation(); room.title = "Room " + name; room.projectID = project.id; room.recipient = "claude"
            room.messages = [Message(author: "Jason", text: name + " history", state: "sent")]
            projects.append(project); rooms.append(room)
        }
        a = rooms[0].id; b = rooms[1].id; c = rooms[2].id
        var workspace = ConversationWorkspace(activeID: a, conversations: rooms, projects: projects); workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        store = makeStore()
        guard store.storageError == nil else { throw nativeFailure(store.storageError!) }
        if setting { store.setBackgroundRoom(true) }
    }
    func makeStore() -> ConversationStore {
        let environment = WorkspaceEnvironment(staging: true, library: root), box = self.box
        let value = ConversationStore(directory: root, transportFactory: { agent, roomID in
            let fake = LPTransport(agent: agent, roomID: roomID); box.values.append(fake); return fake
        }, environment: environment, workspaceSandbox: environment, sqlite: sql)
        value.completionHandler = { [weak self] title in self?.signals.append(title) }
        value.builderCompletionHandler = {}
        return value
    }
    func wait(_ label: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<800 { if predicate() { return }; try await Task.sleep(for: .milliseconds(10)) }
        throw nativeFailure("Fixture timeout: " + label)
    }
    /// A open and connected, B shown beside it as a live pane and connected.
    func open() async throws {
        store.connect()
        try await wait("A ready") { !self.store.connecting && self.store.seats["claude"]?.state == "connected" }
        store.showPanes([b])
        try await paneReady()
    }
    func paneReady() async throws {
        try await wait("B pane ready") { self.store.paneStates[self.b].map { !$0.connecting && !$0.needsConnection } == true }
    }
    func pane(_ id: UUID) -> ConversationStore.RoomPaneState? { store.paneStates[id] }
    func transport(_ request: String) -> LPTransport? { made.first { $0.requests.contains(request) } }
    func roomTransport(_ id: UUID) -> LPTransport? { made.last { $0.roomID == id.uuidString.lowercased() && !$0.closed } }
    func room(_ id: UUID) -> Conversation { store.savedConversation(id)! }
    func reply(_ id: UUID, _ request: String) -> Message? { store.savedConversation(id)?.messages.first { $0.author == "Claude" && $0.requestId == request } }
    func input(_ id: UUID, _ request: String) -> Message? { store.savedConversation(id)?.messages.first { ($0.author == "Jason" || $0.author == "Silkwire") && $0.requestId == request } }
    func holds(_ id: UUID, _ request: String) -> Bool { store.savedConversation(id)?.messages.contains { $0.requestId == request } == true }
    func lastRequest(_ id: UUID) -> String? { store.savedConversation(id)?.messages.last { $0.author == "Jason" || $0.author == "Silkwire" }?.requestId }
    /// Send in the room open in the main column (its own composer and Send).
    func sendA(_ text: String) async throws -> String {
        store.conversation.draft = text
        guard store.canSend else { throw nativeFailure("A cannot send: " + store.status) }
        store.send()
        guard let request = lastRequest(a) else { throw nativeFailure("A's Send reserved nothing") }
        try await wait("A dispatched " + text) { self.transport(request) != nil && self.reply(self.a, request)?.state == "streaming" }
        return request
    }
    /// Send in the pane beside it: its own draft and its own Send, by room ID.
    func sendB(_ text: String) async throws -> String {
        store.setDraft(text, for: b)
        try await wait("B can send") { self.pane(self.b)?.canSend == true }
        store.send(in: b)
        guard let request = lastRequest(b), input(b, request)?.text == text else { throw nativeFailure("B's Send reserved nothing: " + (pane(b)?.status ?? "")) }
        try await wait("B dispatched " + text) { self.transport(request) != nil && self.reply(self.b, request)?.state == "streaming" }
        return request
    }
    func emit(_ request: String, _ event: NativeAgentEvent) throws {
        guard let t = transport(request), let handler = t.eventHandler else { throw nativeFailure("No live transport for request") }
        handler(event)
    }
    func quitAndReopen() async throws {
        store.completionHandler = nil
        store.shutdown(); _ = await store.saveDurably()
        weak var previous = store
        store = nil
        for _ in 0..<300 { if previous == nil { break }; try await Task.sleep(for: .milliseconds(10)) }
        store = makeStore()
        guard store.storageError == nil else { throw nativeFailure(store.storageError!) }
    }
    func close() async {
        if let store { store.completionHandler = nil; store.shutdown(); _ = await store.saveDurably() }
        store = nil
        try? FileManager.default.removeItem(at: root)
    }
}

@main struct LivePanesAcceptanceTests {
    @MainActor static func main() async {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS: " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let only = ProcessInfo.processInfo.environment["SILKWIRE_LIVE_PANES_ONLY"]
        func scenario(_ label: String, sql: Bool = false, setting: Bool = true, open: Bool = true, _ body: (LPFixture) async throws -> Void) async {
            if let only, !label.contains(only) { return }
            print("SCENARIO: " + label)
            var fixture: LPFixture?
            do {
                let f = try LPFixture(sql: sql, setting: setting); fixture = f
                if open { try await f.open() }
                try await body(f)
            } catch { check(false, label + " fixture error: " + error.localizedDescription) }
            if let fixture { await fixture.close() }
        }
        let opus = RoomTeammateSetting(model: "Opus 5.5", effort: "high", speed: nil)
        let sonnet = RoomTeammateSetting(model: "Sonnet 5.5", effort: nil, speed: "fast")
        let haiku = RoomTeammateSetting(model: "Haiku 5.5", effort: "low", speed: nil)

        await scenario("both panes are live, each with its own connection") { f in
            check(f.store.paneRooms == [f.b] && f.store.conversation.id == f.a, "A is open, B is shown beside it as a live pane")
            let ta = f.roomTransport(f.a), tb = f.roomTransport(f.b)
            check(ta != nil && tb != nil && ta !== tb, "A and B each have their own synthetic connection")
            check(f.pane(f.b)?.pills == ["claude"] && f.pane(f.b)?.targets == ["claude"], "B's pane has its own recipient chips")
            check(f.store.backgroundRoomActivities.isEmpty, "a pane on screen is not listed as working in the background")
        }

        // Codex's key test: start a send in A, immediately click/type in B, then Stop A.
        await scenario("send in A, type in B at once, then Stop A: nothing follows focus into B") { f in
            f.store.setTeamSetting(opus, for: "claude", in: f.a)
            f.store.setTeamSetting(haiku, for: "claude", in: f.b)
            f.store.conversation.draft = "A question"
            f.store.send()
            guard let ra = f.lastRequest(f.a) else { throw nativeFailure("A reserved nothing") }
            // Immediately: type in B and change settings in both rooms while A's message is still saving.
            f.store.setDraft("B is being typed", for: f.b)
            f.store.setTeamSetting(sonnet, for: "claude", in: f.a)
            f.store.setTeamSetting(opus, for: "claude", in: f.b)
            try await f.wait("A dispatched") { f.transport(ra) != nil && f.reply(f.a, ra)?.state == "streaming" }
            let ta = f.transport(ra)!, tb = f.roomTransport(f.b)!
            check(ta.roomID == f.a.uuidString.lowercased() && tb.requests.isEmpty, "A's message went to A's connection; B's received nothing")
            check(f.input(f.a, ra)?.text == "A question" && !f.holds(f.b, ra), "the message is in A only")
            check(f.input(f.a, ra)?.settings?["claude"] == opus, "A's message keeps the settings captured at Send (Opus/high), not the later change")
            f.store.stop(in: f.a)
            try await f.wait("A stopped") { !f.store.busy }
            check(ta.stops == 1 && tb.stops == 0, "Stop A reached A's connection only")
            check(["interrupted", "cancelled"].contains(f.reply(f.a, ra)?.state ?? ""), "A's reply is stopped in A")
            check(f.room(f.b).messages.count == 1 && f.room(f.b).draft == "B is being typed", "B's transcript is untouched and its draft is exactly what was typed")
            check(f.pane(f.b)?.busy == false && f.pane(f.b)?.stopping == false && f.store.conversation.id == f.a, "B never became busy or stopping, and A is still the open room")
            check(f.store.teamSetting("claude", in: f.a) == sonnet && f.store.teamSetting("claude", in: f.b) == opus, "each room keeps its own settings")
            // The later change applies to A's NEXT message only.
            let ra2 = try await f.sendA("A again")
            check(f.input(f.a, ra2)?.settings?["claude"] == sonnet && f.input(f.a, ra)?.settings?["claude"] == opus, "A's next message captures A's new settings; the first is unchanged")
            check(f.room(f.b).draft == "B is being typed" && tb.requests.isEmpty, "B's draft and connection are still untouched")
            try f.emit(ra2, .finished(status: "completed", message: nil))
        }

        // The mirror case: start a send in B, immediately type in A, then Stop B.
        await scenario("mirror: send in B, type in A at once, then Stop B: nothing follows focus into A") { f in
            f.store.setTeamSetting(haiku, for: "claude", in: f.b)
            f.store.setDraft("B question", for: f.b)
            try await f.wait("B can send") { f.pane(f.b)?.canSend == true }
            f.store.send(in: f.b)
            guard let rb = f.lastRequest(f.b), f.input(f.b, rb)?.text == "B question" else { throw nativeFailure("B reserved nothing") }
            f.store.conversation.draft = "A is being typed"
            f.store.setTeamSetting(sonnet, for: "claude", in: f.b)
            f.store.setTeamSetting(opus, for: "claude", in: f.a)
            try await f.wait("B dispatched") { f.transport(rb) != nil && f.reply(f.b, rb)?.state == "streaming" }
            let tb = f.transport(rb)!, ta = f.roomTransport(f.a)!
            check(tb.roomID == f.b.uuidString.lowercased() && ta.requests.isEmpty, "B's message went to B's connection; A's received nothing")
            check(!f.holds(f.a, rb) && f.input(f.b, rb)?.settings?["claude"] == haiku, "the message is in B only, with B's settings at Send (Haiku/low)")
            check(f.room(f.b).draft.isEmpty && f.store.conversation.draft == "A is being typed", "Send emptied B's composer only; A's draft is what was typed")
            check(f.pane(f.b)?.busy == true && !f.store.busy, "B is replying in its pane; A is idle")
            f.store.stop(in: f.b)
            try await f.wait("B stopped") { f.pane(f.b)?.busy == false }
            check(tb.stops == 1 && ta.stops == 0, "Stop B reached B's connection only")
            check(["interrupted", "cancelled"].contains(f.reply(f.b, rb)?.state ?? ""), "B's reply is stopped in B")
            check(f.room(f.a).messages.count == 1 && f.store.conversation.draft == "A is being typed" && !f.store.busy && !f.store.stopping, "A's transcript, draft and state are untouched")
            check(f.store.conversation.id == f.a && f.store.paneRooms == [f.b], "nothing moved: A is open, B is still beside it")
            let rb2 = try await f.sendB("B again")
            check(f.input(f.b, rb2)?.settings?["claude"] == sonnet && f.input(f.b, rb)?.settings?["claude"] == haiku, "B's next message captures B's new settings; the first is unchanged")
            try f.emit(rb2, .finished(status: "completed", message: nil))
        }

        for sql in [false, true] {
            await scenario("both panes replying at once, Stops independent, right rooms in memory and after reopen (\(sql ? "SQLite" : "JSON"))", sql: sql) { f in
                f.store.workingRoomLimitSetting = 2 // the waiting path, with the limit lowered from five to two
                f.store.setTeamSetting(opus, for: "claude", in: f.a); f.store.setTeamSetting(haiku, for: "claude", in: f.b)
                let ra = try await f.sendA("A question")
                let rb = try await f.sendB("B question")
                let ta = f.transport(ra)!, tb = f.transport(rb)!
                check(ta !== tb && f.store.busy && f.pane(f.b)?.busy == true, "A and B both have replies in flight, on their own connections")
                try f.emit(ra, .delta("A one.")); try f.emit(rb, .delta("B one.")); try f.emit(ra, .delta(" A two.")); try f.emit(rb, .delta(" B two."))
                try await f.wait("both streams") { f.reply(f.a, ra)?.text == "A one. A two." && f.reply(f.b, rb)?.text == "B one. B two." }
                check(!f.holds(f.a, rb) && !f.holds(f.b, ra) && f.room(f.c).messages.count == 1, "interleaved text lands in each room only")
                // A third room's Send waits while both panes reply.
                let waits = f.store.inRoom(f.c) { f.store.roomCapacityNotice } ?? nil
                check(waits?.contains("Room A") == true && waits?.contains("Room B") == true, "a third room's Send waits: " + (waits ?? "nil"))
                // B's Stop.
                f.store.stop(in: f.b)
                try await f.wait("B stopped") { f.pane(f.b)?.busy == false }
                check(tb.stops == 1 && ta.stops == 0 && f.store.busy && f.reply(f.a, ra)?.state == "streaming", "B's Stop stopped B only; A keeps replying")
                try f.emit(ra, .delta(" A three."))
                try await f.wait("A after B's Stop") { f.reply(f.a, ra)?.text == "A one. A two. A three." }
                // B again, then A's Stop.
                let rb2 = try await f.sendB("B second")
                f.store.stop(in: f.a)
                try await f.wait("A stopped") { !f.store.busy }
                check(ta.stops == 1 && tb.stops == 1 && f.pane(f.b)?.busy == true && f.reply(f.b, rb2)?.state == "streaming", "A's Stop stopped A only; B's second reply keeps going")
                try f.emit(rb2, .delta("B answer.")); try f.emit(rb2, .finished(status: "completed", message: nil))
                try await f.wait("B settled") { f.pane(f.b)?.busy == false && f.input(f.b, rb2)?.state == "sent" }
                check(f.reply(f.b, rb2)?.state == "completed" && f.reply(f.b, rb2)?.text == "B answer.", "B's second reply completes in B")
                check(f.signals == ["Room B"], "the finish chime names Room B")
                // Unread follows the same rule as the open room (here the test app is never active).
                check(f.room(f.b).unread == !NSApplication.shared.isActive, "a pane's finish counts as on screen, like the open room's")
                check(ta.requests == [ra] && tb.requests == [rb, rb2], "every request was sent exactly once, to its own room's connection")
                // On disk, then a NEW store.
                guard await f.store.saveDurably() else { throw nativeFailure("Save failed") }
                let sentBefore = f.made.map(\.requests)
                try await f.quitAndReopen()
                check(f.store.storageError == nil && f.store.savesToSQLite == sql, "the library reopens (\(sql ? "SQLite" : "JSON"))")
                check(f.store.conversation.id == f.a, "the open room after reopening is A (the main column), not the pane")
                check(f.reply(f.a, ra)?.text == "A one. A two. A three." && ["interrupted", "cancelled"].contains(f.reply(f.a, ra)?.state ?? ""), "reopened: A's stopped reply and text are in A")
                check(f.reply(f.b, rb)?.text == "B one. B two." && f.reply(f.b, rb2)?.text == "B answer." && f.reply(f.b, rb2)?.state == "completed", "reopened: B's replies are in B")
                check(!f.holds(f.a, rb) && !f.holds(f.a, rb2) && !f.holds(f.b, ra) && f.room(f.c).messages.count == 1, "reopened: nothing crossed rooms")
                check(f.input(f.a, ra)?.settings?["claude"] == opus && f.input(f.b, rb)?.settings?["claude"] == haiku, "reopened: each message kept the settings captured at Send")
                check(f.made.dropFirst(sentBefore.count).allSatisfy { $0.requests.isEmpty } && f.made.prefix(sentBefore.count).map(\.requests) == sentBefore, "reopening sent nothing")
            }
        }

        await scenario("Pass in the pane keeps going in that pane (follow-ups per room)") { f in
            let rb = try await f.sendB("B question")
            try f.emit(rb, .delta("B has a plan.")); try f.emit(rb, .finished(status: "completed", message: nil))
            try await f.wait("B settled") { f.pane(f.b)?.busy == false && f.input(f.b, rb)?.state == "sent" }
            try await f.wait("B can pass") { f.pane(f.b)?.canPass == true }
            let tb = f.roomTransport(f.b)!, ta = f.roomTransport(f.a)!
            f.store.pass(in: f.b)
            try await f.wait("B's Pass dispatched") { tb.requests.count == 2 }
            check(tb.texts.last?.contains("Pass.") == true && ta.requests.isEmpty, "Pass in B sent B's Pass round on B's connection only")
            let first = tb.requests[1]
            try f.emit(first, .delta("Step two done.")); try f.emit(first, .finished(status: "completed", message: nil))
            try await f.wait("automatic continuation in B") { tb.requests.count == 3 }
            check(tb.texts.last?.contains("Automatic continuation") == true, "the next Pass round started in the pane by itself (not deferred: B is on screen)")
            check(!f.store.busy && ta.requests.isEmpty && f.room(f.a).messages.count == 1, "A stayed idle and untouched")
            f.store.stop(in: f.b)
            try await f.wait("B's Pass stopped") { f.pane(f.b)?.busy == false }
            check(f.pane(f.b)?.relayActive == false && tb.stops == 1, "B's Stop ended B's Pass")
        }

        await scenario("Esc in a pane stops that pane only") { f in
            let ra = try await f.sendA("A question")
            let rb = try await f.sendB("B question")
            let ta = f.transport(ra)!, tb = f.transport(rb)!
            f.store.escapePressed(in: f.b)
            check(f.pane(f.b)?.stopArmed == true || f.store.paneStates[f.b] == nil, "first Esc in B arms B's Stop")
            try await f.wait("B armed") { f.pane(f.b)?.stopArmed == true }
            check(!f.store.stopArmed, "A's Stop is not armed")
            f.store.escapePressed(in: f.b)
            try await f.wait("B stopped") { f.pane(f.b)?.busy == false }
            check(tb.stops == 1 && ta.stops == 0 && f.store.busy, "the second Esc in B stopped B only")
            try f.emit(ra, .finished(status: "completed", message: nil))
        }

        await scenario("opening the pane as the main room keeps both working") { f in
            let ra = try await f.sendA("A question")
            let rb = try await f.sendB("B question")
            let ta = f.transport(ra)!, tb = f.transport(rb)!, made = f.made.count
            check(f.store.selectConversation(f.b), "B (working, in the pane) becomes the open room while A works")
            check(f.store.conversation.id == f.b && f.store.busy && f.store.paneRooms.isEmpty && f.store.backgroundRoomActivities.map(\.id) == [f.a], "B is open with its replies; A works behind it")
            f.store.showPanes([f.a])
            check(f.store.paneRooms == [f.a] && f.store.backgroundRoomActivities.isEmpty, "the window shows A beside it: A is a live pane again")
            check(f.made.count == made && ta.stops == 0 && tb.stops == 0 && !ta.closed && !tb.closed && ta.requests == [ra] && tb.requests == [rb], "nothing reconnected, stopped or resent")
            try f.emit(ra, .delta("A text.")); try f.emit(rb, .delta("B text."))
            try await f.wait("both after the swap") { f.reply(f.a, ra)?.text == "A text." && f.reply(f.b, rb)?.text == "B text." }
            check(!f.holds(f.a, rb) && !f.holds(f.b, ra), "each reply is still in its own room")
            try f.emit(ra, .finished(status: "completed", message: nil)); try f.emit(rb, .finished(status: "completed", message: nil))
            try await f.wait("both settled") { !f.store.busy && f.pane(f.a)?.busy == false }
        }

        await scenario("setting off: no live panes, the old lock", setting: false, open: false) { f in
            f.store.connect()
            try await f.wait("A ready") { !f.store.connecting && f.store.seats["claude"]?.state == "connected" }
            f.store.showPanes([f.b])
            check(f.store.paneRooms.isEmpty && f.store.paneStates.isEmpty && !f.store.livePanes, "with the setting off nothing beside the open room is live")
            check(!f.made.contains { $0.roomID == f.b.uuidString.lowercased() }, "no connection was opened for B (made: \(f.made.map { String($0.roomID.prefix(8)) }))")
            let ra = try await f.sendA("A question")
            check(!f.store.selectConversation(f.b), "a working room can't be left (as before)")
            try f.emit(ra, .finished(status: "completed", message: nil))
        }

        print("LivePanesAcceptanceTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
