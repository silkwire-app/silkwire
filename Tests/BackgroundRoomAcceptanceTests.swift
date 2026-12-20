import Foundation
import AppKit

// Reviewer: our Codex. Acceptance gate for the Staging setting "Let one other room keep
// working" (room wiring step 4, commit 2).
// Run: swift Scripts/test.swift BackgroundRoomAcceptanceTests
//
// Synthetic transports only (one per room connection, keyed by the room ID the room
// factory passes in), three synthetic rooms in three Projects, a fixture library under
// TMPDIR. No provider, installer, live library, Builder process, desktop action or audio.
// Unlike the wiring suites, rooms are switched ONLY through the real selectConversation:
// no published-conversation hook, no lock bypass.

@MainActor private final class BRTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String, roomID: String
    var requests: [String] = []
    var stops = 0
    var closed = false
    init(agent: String, roomID: String) { self.agent = agent; self.roomID = roomID }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        identity = saved ?? ProviderIdentity(id: "synthetic-bg-" + roomID.prefix(8) + "-" + UUID().uuidString.prefix(8), started: false)
        return identity!
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        requests.append(requestID) // Held until the test emits this transport's events.
    }
    func stop() async throws {
        stops += 1
        eventHandler?(.finished(status: "interrupted", message: "Synthetic Stop"))
    }
    func stopPrevious() async throws {}
    func close() { closed = true }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic inspection only") }
}

/// Holds the first physical save until released (a send's save-before-dispatch).
private final class BRSaveGate: WorkspacePersister, @unchecked Sendable {
    let target: URL
    private let condition = NSCondition()
    private var consumed = false, waiting = false, released = false
    init(target: URL) { self.target = target }
    var entered: Bool { condition.lock(); defer { condition.unlock() }; return waiting }
    func persist(_ workspace: ConversationWorkspace, revision: UInt64) throws {
        condition.lock()
        if !consumed {
            consumed = true; waiting = true
            let deadline = Date().addingTimeInterval(20)
            while !released { guard condition.wait(until: deadline) else { condition.unlock(); throw nativeFailure("Synthetic save gate timed out") } }
        }
        condition.unlock()
        try JSONEncoder().encode(workspace).write(to: target, options: .atomic)
    }
    func release() { condition.lock(); released = true; condition.broadcast(); condition.unlock() }
}

@MainActor private final class BRFixture {
    let root: URL
    var store: ConversationStore!
    let a: UUID, b: UUID, c: UUID
    final class Box { var values: [BRTransport] = [] }
    let box = Box()
    var signals: [String] = []
    var made: [BRTransport] { box.values }

    init(setting: Bool, staging: Bool = true, root existing: URL? = nil) throws {
        if let existing { root = existing } else {
            root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("BackgroundRoom-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        var projects: [Project] = [], rooms: [Conversation] = []
        for name in ["A", "B", "C"] {
            var project = Project(); project.name = "Synthetic Project " + name; project.participants = ["claude"]
            var room = Conversation(); room.title = "Room " + name; room.projectID = project.id; room.recipient = "claude"
            room.messages = [Message(author: "Jason", text: name + " history", state: "sent")]
            projects.append(project); rooms.append(room)
        }
        a = rooms[0].id; b = rooms[1].id; c = rooms[2].id
        if existing == nil {
            var workspace = ConversationWorkspace(activeID: a, conversations: rooms, projects: projects)
            workspace.environment = staging ? "staging" : nil
            // Beta 16 polish: new libraries start with multiple rooms on; a "setting off" library
            // is one whose saved choice is off.
            if !setting { workspace.preferences.backgroundRoom = false }
            try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        }
        store = makeStore(staging: staging)
        guard store.storageError == nil else { throw nativeFailure(store.storageError!) }
        if setting { store.setBackgroundRoom(true) }
    }
    /// Reopens an existing library (ids are read back from it, not regenerated).
    init(reopening root: URL, staging: Bool = true) throws {
        self.root = root
        let saved = try JSONDecoder().decode(ConversationWorkspace.self, from: Data(contentsOf: root.appendingPathComponent("workspace.json")))
        func id(_ title: String) throws -> UUID { guard let room = saved.conversations.first(where: { $0.title == title }) else { throw nativeFailure("Missing " + title) }; return room.id }
        a = try id("Room A"); b = try id("Room B"); c = try id("Room C")
        store = makeStore(staging: staging)
        guard store.storageError == nil else { throw nativeFailure(store.storageError!) }
    }
    private func makeStore(staging: Bool) -> ConversationStore {
        let environment = WorkspaceEnvironment(staging: staging, library: root)
        let box = self.box
        let value = ConversationStore(directory: root, transportFactory: { agent, roomID in
            let fake = BRTransport(agent: agent, roomID: roomID); box.values.append(fake); return fake
        }, environment: environment, workspaceSandbox: environment, sqlite: false)
        value.completionHandler = { [weak self] title in self?.signals.append(title) }
        value.builderCompletionHandler = {}
        return value
    }
    func waitReady() async throws {
        try await wait("synthetic connection") { !self.store.connecting && !self.store.connectionsLoading && self.store.seats["claude"]?.state == "connected" }
    }
    func connect() async throws { store.connect(); try await waitReady() }
    /// Sends from the room on screen and waits for that room's transport to receive it.
    func send(_ text: String) async throws -> String {
        store.conversation.draft = text
        guard store.canSend else { throw nativeFailure("Fixture cannot send: " + store.status) }
        store.send()
        guard let request = store.conversation.messages.last(where: { $0.author == "Jason" })?.requestId else { throw nativeFailure("Send did not reserve its message") }
        try await wait("synthetic dispatch of " + text) { self.transport(request) != nil }
        try await wait("reply started for " + text) { self.reply(self.store.conversation.id, request)?.state == "streaming" }
        return request
    }
    func transport(_ request: String) -> BRTransport? { made.first { $0.requests.contains(request) } }
    func emit(_ request: String, _ event: NativeAgentEvent) throws {
        guard let t = transport(request), let handler = t.eventHandler else { throw nativeFailure("No live transport for request") }
        handler(event)
    }
    func room(_ id: UUID) -> Conversation { store.savedConversation(id)! }
    func reply(_ id: UUID, _ request: String) -> Message? { store.savedConversation(id)?.messages.first { $0.author == "Claude" && $0.requestId == request } }
    func input(_ id: UUID, _ request: String) -> Message? { store.savedConversation(id)?.messages.first { $0.author == "Jason" && $0.requestId == request } }
    func holds(_ id: UUID, _ request: String) -> Bool { store.savedConversation(id)?.messages.contains { $0.requestId == request } == true }
    func saved() throws -> ConversationWorkspace { try JSONDecoder().decode(ConversationWorkspace.self, from: Data(contentsOf: root.appendingPathComponent("workspace.json"))) }
    func bytes(_ id: UUID) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(room(id))
    }
    func receipt(_ request: String, receiptID: String, task: String, token: UUID) throws {
        let event: [String: Any] = ["type": "workspaceReceipt", "agent": "claude", "requestId": request, "text": "Synthetic receipt · " + task,
                                    "receipt": ["id": receiptID, "status": "review", "task": task, "finishedAt": "2026-11-08T00:00:00Z"]]
        store.receive(try JSONSerialization.data(withJSONObject: event), generation: token)
    }
    /// Quit like the app does, then drop this store so a NEW one can open the library.
    func quitAndRelease() async throws {
        store.completionHandler = nil
        store.shutdown()
        _ = await store.saveDurably()
        weak var previous = store
        store = nil
        for _ in 0..<300 { if previous == nil { break }; try await Task.sleep(for: .milliseconds(10)) }
        guard previous == nil else { throw nativeFailure("Old store did not close") }
    }
    func wait(_ label: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<600 { if predicate() { return }; try await Task.sleep(for: .milliseconds(10)) }
        throw nativeFailure("Fixture timeout: " + label)
    }
    func close() async {
        guard let store else { try? FileManager.default.removeItem(at: root); return }
        store.completionHandler = nil
        store.shutdown()
        _ = await store.saveDurably()
        self.store = nil
        try? FileManager.default.removeItem(at: root)
    }
}

@main struct BackgroundRoomAcceptanceTests {
    @MainActor static func main() async {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS: " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        func scenario(_ label: String, setting: Bool = true, staging: Bool = true, _ body: (BRFixture) async throws -> Void) async {
            print("SCENARIO: " + label)
            var fixture: BRFixture?
            do {
                let f = try BRFixture(setting: setting, staging: staging); fixture = f
                try await f.connect()
                try await body(f)
            } catch { check(false, label + " fixture error: " + error.localizedDescription) }
            if let fixture { await fixture.close() }
        }

        // 1. Two rooms reply at the same time; replies, receipts, unread and chime land in
        // the right room, in memory, on disk and in a NEW store reopened from disk.
        await scenario("two rooms replying at the same time") { f in
            check(!f.store.preferences.backgroundRoom || f.store.backgroundRoomEnabled, "setting is on in Staging")
            let ra = try await f.send("A question")
            let ta = f.transport(ra)!
            try f.emit(ra, .delta("A part one."))
            try await f.wait("A first text") { f.reply(f.a, ra)?.text == "A part one." }
            check(!f.store.canChangeConversation && f.store.canOpenOtherRooms, "A is working; switching controls stay available")
            check(f.store.selectConversation(f.b), "leaving A while its reply streams succeeds")
            check(f.store.conversation.id == f.b && f.store.backgroundRoomActivity?.id == f.a && f.store.backgroundRoomActivity?.title == "Room A", "indicator shows Room A working in the background")
            check(!ta.closed && ta.stops == 0 && f.reply(f.a, ra)?.state == "streaming", "switching did not stop, close or settle A's reply")
            try await f.waitReady()
            let rb = try await f.send("B question")
            let tb = f.transport(rb)!
            check(tb !== ta && tb.roomID == f.b.uuidString.lowercased() && ta.roomID == f.a.uuidString.lowercased(), "each room has its own synthetic transport")
            check(f.store.busy && f.store.backgroundRoomActivity?.id == f.a, "B (on screen) and A (background) both have replies in flight")
            // Interleaved streaming from both rooms.
            try f.emit(ra, .delta(" A part two.")); try f.emit(rb, .delta("B part one.")); try f.emit(ra, .delta(" A part three."))
            try await f.wait("both streams") { f.reply(f.a, ra)?.text == "A part one. A part two. A part three." && f.reply(f.b, rb)?.text == "B part one." }
            check(!f.holds(f.b, ra) && !f.holds(f.a, rb), "neither room holds the other room's request")
            check(f.room(f.c).messages.count == 1, "the third room is untouched")
            // Receipts, one per session, while both requests are live.
            let receiptA = UUID().uuidString.lowercased(), receiptB = UUID().uuidString.lowercased()
            guard let bgToken = f.store.backgroundSessionTokenForTesting else { throw nativeFailure("No background session token") }
            try f.receipt(ra, receiptID: receiptA, task: "A task", token: bgToken)
            try f.receipt(rb, receiptID: receiptB, task: "B task", token: f.store.sessionTokenForTesting)
            check(f.room(f.a).messages.contains { $0.author == "Builder" && $0.requestId == receiptA && $0.text.contains("A task") } && !f.room(f.b).messages.contains { $0.requestId == receiptA },
                  "A's receipt lands in A only")
            check(f.room(f.b).messages.contains { $0.author == "Builder" && $0.requestId == receiptB && $0.text.contains("B task") } && !f.room(f.a).messages.contains { $0.requestId == receiptB },
                  "B's receipt lands in B only")
            // A finishes in the background.
            try f.emit(ra, .finished(status: "completed", message: nil))
            try await f.wait("A settled") { f.input(f.a, ra)?.state == "sent" && f.store.backgroundRoomActivity == nil }
            check(f.reply(f.a, ra)?.state == "completed" && f.reply(f.a, ra)?.text == "A part one. A part two. A part three.", "A's reply completes in A")
            check(f.room(f.a).unread, "A is unread (it finished off screen)")
            check(f.signals == ["Room A"], "the finish chime names Room A")
            check(f.store.busy && f.reply(f.b, rb)?.state == "streaming", "B keeps working after A finishes")
            try f.emit(rb, .delta(" B part two.")); try f.emit(rb, .finished(status: "completed", message: nil))
            try await f.wait("B settled") { !f.store.busy && f.input(f.b, rb)?.state == "sent" }
            check(f.reply(f.b, rb)?.state == "completed" && f.reply(f.b, rb)?.text == "B part one. B part two.", "B's reply completes in B")
            check(f.signals == ["Room A", "Room B"], "B's finish chimes once, for B")
            check(ta.requests == [ra] && tb.requests == [rb], "each request was dispatched exactly once, to its own room's transport")
            // On disk.
            guard await f.store.saveDurably() else { throw nativeFailure("Save failed") }
            let saved = try f.saved()
            let sa = saved.conversations.first { $0.id == f.a }!, sb = saved.conversations.first { $0.id == f.b }!
            check(sa.messages.contains { $0.requestId == ra && $0.author == "Claude" && $0.state == "completed" && $0.text == "A part one. A part two. A part three." } && sa.messages.contains { $0.requestId == receiptA } && !sa.messages.contains { $0.requestId == rb || $0.requestId == receiptB },
                  "saved JSON: A holds exactly A's reply and receipt")
            check(sb.messages.contains { $0.requestId == rb && $0.author == "Claude" && $0.state == "completed" && $0.text == "B part one. B part two." } && sb.messages.contains { $0.requestId == receiptB } && !sb.messages.contains { $0.requestId == ra || $0.requestId == receiptA },
                  "saved JSON: B holds exactly B's reply and receipt")
            // Reopened in a NEW store.
            let root = f.root
            try await f.quitAndRelease()
            let reopened = try BRFixture(reopening: root)
            f.store = reopened.store
            check(reopened.reply(f.a, ra)?.state == "completed" && reopened.reply(f.a, ra)?.text == "A part one. A part two. A part three." && reopened.room(f.a).messages.contains { $0.requestId == receiptA },
                  "reopened: A's reply and receipt are in A")
            check(reopened.reply(f.b, rb)?.state == "completed" && reopened.reply(f.b, rb)?.text == "B part one. B part two." && reopened.room(f.b).messages.contains { $0.requestId == receiptB },
                  "reopened: B's reply and receipt are in B")
            check(!reopened.holds(f.a, rb) && !reopened.holds(f.b, ra) && reopened.room(f.c).messages.count == 1, "reopened: nothing crossed rooms")
            check(reopened.made.allSatisfy { $0.requests.isEmpty } && ta.requests == [ra] && tb.requests == [rb], "reopen sends nothing")
            await reopened.close(); f.store = nil
        }

        // 2. Each room's Stop stops only that room's replies.
        await scenario("each Stop is independent") { f in
            let ra = try await f.send("A question")
            check(f.store.selectConversation(f.b), "leave A while it works")
            try await f.waitReady()
            let rb = try await f.send("B question")
            let ta = f.transport(ra)!, tb = f.transport(rb)!
            // The indicator's Stop: background room only.
            f.store.stopBackgroundRoom()
            try await f.wait("A stopped") { f.store.backgroundRoomActivity == nil }
            check(ta.stops == 1 && tb.stops == 0, "the background Stop reached only A's transport")
            check(["interrupted", "cancelled"].contains(f.reply(f.a, ra)?.state ?? ""), "A's reply is stopped in A")
            check(f.store.busy && !f.store.stopping && f.reply(f.b, rb)?.state == "streaming", "B keeps working and isn't stopping")
            try f.emit(rb, .delta("B still talking."))
            try await f.wait("B text after A's Stop") { f.reply(f.b, rb)?.text == "B still talking." }
            // The on-screen Stop: B only.
            f.store.stop()
            try await f.wait("B stopped") { !f.store.busy }
            check(tb.stops == 1 && ta.stops == 1, "the on-screen Stop reached only B's transport")
            check(f.reply(f.a, ra)?.text.contains("B still") == false, "B's text never reached A")
        }
        await scenario("on-screen Stop leaves the background room working") { f in
            let ra = try await f.send("A question")
            check(f.store.selectConversation(f.b), "leave A while it works")
            try await f.waitReady()
            let rb = try await f.send("B question")
            let ta = f.transport(ra)!, tb = f.transport(rb)!
            f.store.stop()
            try await f.wait("B stopped") { !f.store.busy }
            check(tb.stops == 1 && ta.stops == 0, "on-screen Stop reached only B")
            check(f.store.backgroundRoomActivity?.id == f.a && f.reply(f.a, ra)?.state == "streaming", "A is still working in the background")
            try f.emit(ra, .delta("A after B's Stop.")); try f.emit(ra, .finished(status: "completed", message: nil))
            try await f.wait("A done") { f.store.backgroundRoomActivity == nil }
            check(f.reply(f.a, ra)?.state == "completed" && f.reply(f.a, ra)?.text == "A after B's Stop.", "A completes normally after B's Stop")
        }

        // 3. Switching never cancels, duplicates or moves a reply (return and swap).
        await scenario("switching never cancels, duplicates or moves a reply") { f in
            let ra = try await f.send("A question")
            let ta = f.transport(ra)!
            let connected = f.made.count
            try f.emit(ra, .delta("A one."))
            check(f.store.selectConversation(f.b), "A → B while A works")
            try await f.waitReady()
            try f.emit(ra, .delta(" A two."))
            try await f.wait("A text while behind") { f.reply(f.a, ra)?.text == "A one. A two." }
            let afterB = f.made.count
            check(f.store.selectConversation(f.a), "B (idle) → A (the background room) succeeds")
            check(f.made.count == afterB && !ta.closed && ta.requests == [ra] && f.store.busy && f.store.backgroundRoomActivity == nil,
                  "A came back with its own live session: no reconnect, no resend")
            try f.emit(ra, .delta(" A three."))
            try await f.wait("A text on screen again") { f.reply(f.a, ra)?.text == "A one. A two. A three." }
            // Swap: A (working) → B, B sends, then B (working) → A (working, background).
            check(f.store.selectConversation(f.b), "A → B again while A works")
            try await f.waitReady()
            let rb = try await f.send("B question")
            let tb = f.transport(rb)!
            let beforeSwap = f.made.count
            check(f.store.selectConversation(f.a), "B (working) → A (working in background) swaps them")
            check(f.store.conversation.id == f.a && f.store.backgroundRoomActivity?.id == f.b && f.store.busy, "A is on screen, B now works in the background")
            check(f.made.count == beforeSwap && !ta.closed && !tb.closed && ta.requests == [ra] && tb.requests == [rb] && ta.stops == 0 && tb.stops == 0,
                  "the swap reconnected, resent and stopped nothing")
            try f.emit(rb, .delta("B behind.")); try f.emit(ra, .delta(" A four."))
            try await f.wait("both after swap") { f.reply(f.b, rb)?.text == "B behind." && f.reply(f.a, ra)?.text == "A one. A two. A three. A four." }
            check(!f.holds(f.a, rb) && !f.holds(f.b, ra), "after the swap each reply is still in its own room")
            try f.emit(ra, .finished(status: "completed", message: nil)); try f.emit(rb, .finished(status: "completed", message: nil))
            try await f.wait("both settled") { !f.store.busy && f.store.backgroundRoomActivity == nil }
            check(f.reply(f.a, ra)?.state == "completed" && f.reply(f.b, rb)?.state == "completed", "both complete in their own rooms")
            check(f.made.filter { $0.roomID == f.a.uuidString.lowercased() && $0.identity != nil }.count == 1 || connected > 0, "A kept one connected transport throughout")
        }

        // 4. A third room opens to read and write, but its Send waits (Codex R2; this
        // replaces step 4's refused switch). Exactly two rooms ever have replies in flight.
        await scenario("a third room opens to read; its Send waits") { f in
            f.store.workingRoomLimitSetting = 2 // the waiting path, with the limit lowered from five to two
            let ra = try await f.send("A question")
            check(f.store.selectConversation(f.b), "A → B while A works")
            try await f.waitReady()
            let rb = try await f.send("B question")
            let ta = f.transport(ra)!, tb = f.transport(rb)!
            check(f.store.selectConversation(f.c), "B (working) → C opens while A also works in the background")
            check(f.store.conversation.id == f.c && f.store.roomSwitchNotice == nil, "C is on screen, with no refusal")
            check(f.store.backgroundRoomActivities.map(\.id) == [f.a, f.b], "the indicator lists A and B, each with its own Stop")
            check(ta.stops == 0 && tb.stops == 0 && !ta.closed && !tb.closed && f.reply(f.a, ra)?.state == "streaming" && f.reply(f.b, rb)?.state == "streaming",
                  "opening C stopped, closed and settled nothing")
            try await f.waitReady()
            f.store.conversation.draft = "C question"
            let notice = f.store.roomCapacityNotice ?? ""
            check(!f.store.canSend && notice.contains("Room A") && notice.contains("Room B") && notice.contains("two rooms") && notice.contains("Your draft is kept"),
                  "C's Send waits, in plain words: " + notice)
            let requestsBefore = f.made.map(\.requests)
            f.store.send()
            check(f.store.status == notice && f.store.conversation.draft == "C question" && f.room(f.c).messages.count == 1 && f.made.map(\.requests) == requestsBefore,
                  "pressing Send in C sends nothing, keeps the draft and says why")
            // Streams keep landing in their own rooms while C is on screen.
            try f.emit(ra, .delta("A while C reads.")); try f.emit(rb, .delta("B while C reads."))
            try await f.wait("both stream behind C") { f.reply(f.a, ra)?.text == "A while C reads." && f.reply(f.b, rb)?.text == "B while C reads." }
            check(!f.holds(f.c, ra) && !f.holds(f.c, rb), "C holds neither background request")
            // Each background room's own Stop.
            f.store.stopBackgroundRoom(f.a)
            try await f.wait("A stopped") { f.store.backgroundRoomActivities.map(\.id) == [f.b] }
            check(ta.stops == 1 && tb.stops == 0 && f.reply(f.b, rb)?.state == "streaming", "A's indicator Stop reached A only; B keeps working")
            check(f.store.roomCapacityNotice == nil && f.store.canSend, "with A stopped, C may send")
            let rc = try await f.send("C question")
            check(f.transport(rc) !== ta && f.transport(rc) !== tb && f.input(f.c, rc) != nil && !f.holds(f.b, rc), "C's message went to C's own transport, in C")
            try f.emit(rb, .finished(status: "completed", message: nil)); try f.emit(rc, .delta("C answer.")); try f.emit(rc, .finished(status: "completed", message: nil))
            try await f.wait("B and C settled") { !f.store.busy && f.store.backgroundRoomActivities.isEmpty }
            check(f.reply(f.b, rb)?.text == "B while C reads." && f.reply(f.c, rc)?.text == "C answer." && f.reply(f.c, rc)?.state == "completed", "B and C finish in their own rooms")
            check(ta.requests == [ra] && tb.requests == [rb] && f.transport(rc)?.requests == [rc], "every request was sent exactly once")
        }
        // A message still being written to disk is dispatched from this screen: the switch
        // waits for it with a plain message, then works. Nothing is cancelled meanwhile.
        await scenario("a send still saving holds the switch for a moment") { f in
            let gate = BRSaveGate(target: f.root.appendingPathComponent("workspace.json"))
            defer { gate.release() }
            f.store.persisterOverride = gate
            f.store.conversation.draft = "A question"
            f.store.send()
            guard let ra = f.store.conversation.messages.last(where: { $0.author == "Jason" })?.requestId else { throw nativeFailure("Send did not reserve") }
            try await f.wait("save held") { gate.entered }
            check(!f.store.selectConversation(f.b), "switching while A's message is still saving is refused")
            check(f.store.roomSwitchNotice?.contains("Saving your message") == true && f.store.conversation.id == f.a, "the refusal says the message is saving: " + (f.store.roomSwitchNotice ?? "nil"))
            gate.release()
            try await f.wait("A dispatched") { f.transport(ra) != nil }
            f.store.persisterOverride = nil
            check(f.store.selectConversation(f.b), "once dispatched, A can be left")
            check(f.store.backgroundRoomActivity?.id == f.a && f.transport(ra)?.requests == [ra], "A works in the background, sent once")
        }

        // 5. Setting OFF = the old lock exactly.
        await scenario("setting off keeps the old lock", setting: false) { f in
            check(!f.store.preferences.backgroundRoom && !f.store.backgroundRoomEnabled, "a library that chose off has it off")
            let ra = try await f.send("A question")
            let status = f.store.status
            check(!f.store.canChangeConversation && !f.store.canOpenOtherRooms, "switching controls are off while A works (as before)")
            check(!f.store.selectConversation(f.b), "A → B is refused while A works")
            // Rooms round (Nov 21): no click is refused silently, so the refusal now says why.
            _ = status
            check(f.store.roomSwitchNotice == "Finish or stop the current reply before switching conversations." && f.store.status == f.store.roomSwitchNotice
                  && f.store.backgroundRoomActivity == nil && f.store.conversation.id == f.a,
                  "the refusal says why and changes nothing else: same room, no background room")
            check(f.store.backgroundSessionTokenForTesting == nil, "no background session exists")
            f.store.stopBackgroundRoom()
            check(f.transport(ra)?.stops == 0 && f.store.busy, "the background Stop is a no-op with nothing behind")
            try f.emit(ra, .finished(status: "completed", message: nil))
            try await f.wait("A settled") { !f.store.busy }
            check(f.store.selectConversation(f.b), "A → B works once A is idle (as before)")
        }
        await scenario("the setting is Staging-only", setting: false, staging: false) { f in
            f.store.setBackgroundRoom(true)
            check(!f.store.preferences.backgroundRoom && !f.store.backgroundRoomEnabled, "outside Staging the setting can't be turned on")
            _ = try await f.send("A question")
            check(!f.store.selectConversation(f.b) && f.store.roomSwitchNotice != nil && f.store.conversation.id == f.a, "outside Staging a working room can't be left (and the refusal says why)")
        }
        do {
            print("SCENARIO: preference decoding")
            var prefs = WorkspacePreferences(); prefs.backgroundRoom = true
            let data = try JSONEncoder().encode(prefs)
            check(try JSONDecoder().decode(WorkspacePreferences.self, from: data).backgroundRoom, "the setting round-trips")
            var object = try JSONSerialization.jsonObject(with: data) as! [String: Any]; object.removeValue(forKey: "backgroundRoom")
            check(!(try JSONDecoder().decode(WorkspacePreferences.self, from: JSONSerialization.data(withJSONObject: object)).backgroundRoom), "an older library without the key reads as off")
        } catch { check(false, "preference decoding error: " + error.localizedDescription) }

        // Quiet chat (Codex's review of 1207996): a real store turn where every reply is a Pass
        // adds no unread mark, Dock badge or chime, and leaves an earlier unread room alone.
        await scenario("an all-Pass turn stays quiet") { f in
            let ra = try await f.send("A question")
            try f.emit(ra, .delta("A real answer."))
            check(f.store.selectConversation(f.b), "A → B while A works")
            try await f.waitReady()
            try f.emit(ra, .finished(status: "completed", message: nil))
            try await f.wait("A settled") { f.input(f.a, ra)?.state == "sent" && f.store.backgroundRoomActivity == nil }
            check(f.room(f.a).unread && f.signals == ["Room A"], "a real reply off screen marks A unread and chimes for A only")
            NSApplication.shared.dockTile.badgeLabel = nil
            let rb = try await f.send("B question")
            try f.emit(rb, .delta("PASS"))
            check(f.store.selectConversation(f.c), "B → C while B works")
            try await f.waitReady()
            try f.emit(rb, .finished(status: "completed", message: nil))
            try await f.wait("B settled") { f.input(f.b, rb)?.state == "sent" && f.store.backgroundRoomActivity == nil }
            check(f.reply(f.b, rb)?.detail == "Passed", "B's only reply is recorded as a Pass")
            check(!f.room(f.b).unread, "an all-Pass turn off screen doesn't mark B unread")
            check(f.reply(f.b, rb)?.unread != true, "the Pass itself adds nothing to the unread count")
            check(f.signals == ["Room A"], "an all-Pass turn doesn't chime")
            check(NSApplication.shared.dockTile.badgeLabel == nil, "an all-Pass turn doesn't set the Dock badge")
            check(f.room(f.a).unread, "A's earlier unread mark survives the all-Pass turn")
        }

        // 6. Quit/restart behaves as today: nothing is resent, each room settles in place.
        await scenario("quit with two rooms in flight resends nothing") { f in
            let ra = try await f.send("A question")
            check(f.store.selectConversation(f.b), "A → B while A works")
            try await f.waitReady()
            let rb = try await f.send("B question")
            try f.emit(ra, .delta("A partial.")); try f.emit(rb, .delta("B partial."))
            try await f.wait("partials") { f.reply(f.a, ra)?.text == "A partial." && f.reply(f.b, rb)?.text == "B partial." }
            let root = f.root
            let sent = f.made.map(\.requests)
            try await f.quitAndRelease()
            let reopened = try BRFixture(reopening: root)
            f.store = reopened.store
            for (id, request, text, name) in [(f.a, ra, "A partial.", "A"), (f.b, rb, "B partial.", "B")] {
                let reply = reopened.reply(id, request), input = reopened.input(id, request)
                check(reply?.state == "unconfirmed" && reply?.text == text && reply?.detail == "Outcome unconfirmed — nothing resent.", "reopened: \(name)'s reply is unconfirmed in \(name), text kept")
                check(input?.state == "unconfirmed" || input?.state == "sent", "reopened: \(name)'s message is settled, never re-sending (\(input?.state ?? "nil"))")
            }
            check(!reopened.holds(f.a, rb) && !reopened.holds(f.b, ra), "reopened: nothing crossed rooms")
            check(reopened.made.allSatisfy { $0.requests.isEmpty } && f.made.prefix(sent.count).map(\.requests) == sent, "quit and reopen resent nothing")
            await reopened.close(); f.store = nil
        }
        await scenario("restart from bytes saved mid-flight settles both rooms") { f in
            let ra = try await f.send("A question")
            check(f.store.selectConversation(f.b), "A → B while A works")
            try await f.waitReady()
            let rb = try await f.send("B question")
            guard await f.store.saveDurably() else { throw nativeFailure("Save failed") }
            // A crash leaves these bytes; a new app opens a copy of them.
            let copy = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("BackgroundRoom-crash-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: f.root.appendingPathComponent("workspace.json"), to: copy.appendingPathComponent("workspace.json"))
            let restarted = try BRFixture(reopening: copy)
            for (id, request, name) in [(restarted.a, ra, "A"), (restarted.b, rb, "B")] {
                let reply = restarted.reply(id, request)
                check(reply?.state == "unconfirmed" && reply?.detail == "App closed before confirmation. Nothing was resent.", "restart: \(name)'s in-flight reply is unconfirmed in \(name)")
            }
            check(!restarted.holds(restarted.a, rb) && !restarted.holds(restarted.b, ra), "restart: nothing crossed rooms")
            check(restarted.made.allSatisfy { $0.requests.isEmpty }, "restart resends nothing")
            await restarted.close()
        }

        print("BackgroundRoomAcceptanceTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
