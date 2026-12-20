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


@main struct ClaudeInterruptionDiagnosticTests {
 @MainActor static func main() async throws {
  setbuf(stdout,nil)
  for sql in [false,true] {
   let f=try LPFixture(sql:sql); try await f.open()
   let delivered=try await f.sendA("SYNTHETIC_DELIVERED_ONCE")
   try f.emit(delivered,.replace("Delivered answer"));try f.emit(delivered,.finished(status:"completed",message:nil))
   try await f.wait("delivered settled") { !f.store.busy }
   let ra=try await f.sendA("SYNTHETIC_FAILURE_ONCE"), rb=try await f.sendB("SYNTHETIC_STILL_RUNNING")
   let ta=f.transport(ra)!, tb=f.transport(rb)!, oldHandler=ta.eventHandler
   f.store.setDraft("A preserved draft",for:f.a);f.store.setDraft("B preserved draft",for:f.b)
   try f.emit(ra,.delta("A partial"));try f.emit(rb,.delta("B partial"))
   try f.emit(ra,.disconnected(message:"Claude ended without a confirmed reply. Nothing resent.", uncertain:true))
   try await f.wait("A failed") { !f.store.busy && f.store.seats["claude"]?.state == "disconnected" }
   let before=f.made.count
   f.store.recoverAgent("claude")
   try await f.wait("A reconnected") { !f.store.connecting && f.store.seats["claude"]?.state == "connected" && f.made.count == before+1 }
   guard f.pane(f.b)?.busy == true, !tb.closed, tb.stops == 0, tb.requests == [rb] else { throw nativeFailure("reconnect interrupted B") }
   guard f.room(f.a).draft == "A preserved draft",f.room(f.b).draft == "B preserved draft" else { throw nativeFailure("draft loss") }
   guard ta.requests == [delivered,ra], f.made.last!.requests.isEmpty else { throw nativeFailure("replayed message") }
   oldHandler?(.replace("STALE_OVERWRITE"));oldHandler?(.finished(status:"completed",message:nil))
   try f.emit(rb,.delta(" continued"));try f.emit(rb,.finished(status:"completed",message:nil))
   try await f.wait("B completes") { f.pane(f.b)?.busy == false }
   guard f.reply(f.a,delivered)?.text == "Delivered answer",f.reply(f.a,delivered)?.state == "completed",f.reply(f.b,rb)?.text == "B partial continued",f.reply(f.a,ra)?.text == "A partial" else { throw nativeFailure("cross-room or stale output") }
   guard f.room(f.a).messages.filter({ $0.author == "Jason" && $0.text == "SYNTHETIC_DELIVERED_ONCE" }).count == 1 else { throw nativeFailure("duplicate delivered input") }
   _=await f.store.saveDurably()
   print("PASS recovery sql=\(sql): B remained live, drafts preserved, delivered message not resent, retired callbacks refused")
   try await f.quitAndReopen()
   guard f.room(f.a).draft == "A preserved draft",f.room(f.b).draft == "B preserved draft",f.room(f.a).messages.filter({ $0.author == "Jason" && $0.text == "SYNTHETIC_DELIVERED_ONCE" }).count == 1 else { throw nativeFailure("reopen changed drafts or delivered input") }
   print("PASS reopen sql=\(sql): drafts and single delivered input persist")
   await f.close()
  }
 }
}
