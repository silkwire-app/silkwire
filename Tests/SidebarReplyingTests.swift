import Foundation
import AppKit

// Five active replies exercise the sidebar's room-local progress in the selected room,
// two panes and two hidden rooms. A healthy reply needs no subtitle until it stalls.
// Synthetic transports and fixture libraries under TMPDIR only. Nothing is sent.

@MainActor private final class SRTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String, roomID: String
    var requests: [String] = []
    var closed = false
    init(agent: String, roomID: String) { self.agent = agent; self.roomID = roomID }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        identity = saved ?? ProviderIdentity(id: "synthetic-sidebar-" + UUID().uuidString.prefix(8), started: false); return identity!
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { requests.append(requestID) }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: "Synthetic Stop")) }
    func stopPrevious() async throws {}
    func close() { closed = true }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic inspection only") }
}

@MainActor private final class SRFixture {
    let root: URL
    var store: ConversationStore!
    let team: UUID, eve: UUID, claude: UUID, codex: UUID, claude2: UUID, spare: UUID
    var five: [UUID] { [team, eve, claude, codex, claude2] }
    final class Box { var made: [SRTransport] = [] }
    let box = Box()

    init(sql: Bool) throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("SidebarReplying-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var project = Project(); project.name = "Synthetic Project"; project.participants = ["eve", "claude", "codex"]
        func room(_ title: String, recipient: String, focused: String? = nil) -> Conversation {
            var value = Conversation(); value.title = title; value.projectID = project.id; value.recipient = recipient; value.focusedAgent = focused
            value.messages = [Message(author: "Jason", text: title + " earlier line.", state: "sent")]
            return value
        }
        let rooms = [room("Team", recipient: "eve,claude,codex"), room("Eve · one on one", recipient: "eve", focused: "eve"),
                     room("Claude · one on one", recipient: "claude", focused: "claude"), room("Codex · one on one", recipient: "codex", focused: "codex"),
                     room("Claude · second room", recipient: "claude", focused: "claude"), room("Spare", recipient: "eve", focused: "eve")]
        team = rooms[0].id; eve = rooms[1].id; claude = rooms[2].id; codex = rooms[3].id; claude2 = rooms[4].id; spare = rooms[5].id
        var workspace = ConversationWorkspace(activeID: team, conversations: rooms, projects: [project]); workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let environment = WorkspaceEnvironment(staging: true, library: root), box = self.box
        store = ConversationStore(directory: root, transportFactory: { agent, roomID in
            let fake = SRTransport(agent: agent, roomID: roomID); box.made.append(fake); return fake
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
    func activity(_ id: UUID) -> SidebarRoomActivity { store.sidebarRoomActivity(room(id)) }
    func state(_ id: UUID) -> ConversationStore.RoomPaneState? { store.columnState(id) }
    func key(_ id: UUID) -> String { id.uuidString.lowercased() }
    func open(_ id: UUID) async throws {
        if store.conversation.id != id { guard store.selectConversation(id) else { throw nativeFailure("could not open " + room(id).title + ": " + store.status) } }
        if store.openRoomState.needsConnection { store.connect() }
        try await wait("ready in " + room(id).title) { !self.store.connecting && !self.store.openRoomState.needsConnection }
        await settle()
    }
    func setDraft(_ text: String, in id: UUID) { if id == store.conversation.id { store.conversation.draft = text } else { store.setDraft(text, for: id) } }
    func lastRequest(_ id: UUID) -> String? { room(id).messages.last { $0.author == "Jason" }?.requestId }
    func transports(_ request: String) -> [SRTransport] { box.made.filter { $0.requests.contains(request) } }
    func streaming(_ id: UUID, _ request: String) -> Bool { room(id).messages.contains { $0.requestId == request && $0.author != "Jason" && $0.state == "streaming" } }
    func send(_ text: String, in id: UUID) async throws -> String {
        setDraft(text, in: id)
        try await wait("can send in " + room(id).title) { self.state(id)?.canSend == true }
        store.send(in: id)
        guard let request = lastRequest(id) else { throw nativeFailure("Send reserved nothing in " + room(id).title) }
        try await wait("dispatched in " + room(id).title) { !self.transports(request).isEmpty && self.streaming(id, request) }
        return request
    }
    func emit(_ request: String, _ event: NativeAgentEvent) throws {
        let handlers = transports(request).compactMap(\.eventHandler)
        guard !handlers.isEmpty else { throw nativeFailure("No live transport for request") }
        for handler in handlers { handler(event) }
    }
    /// Every teammate in the room answers whatever it is sent until the room rests.
    func finish(_ id: UUID) async throws {
        var done = Set<String>()
        for _ in 0..<1500 {
            if room(id).messages.allSatisfy({ $0.state != "streaming" && $0.state != "queued" }) && state(id)?.busy != true { return }
            for transport in box.made where transport.roomID == key(id) && !transport.closed {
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

@main struct SidebarReplyingTests {
    @MainActor static func main() async {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS: " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        for sql in [false, true] {
            let kind = sql ? "SQLite" : "JSON"
            var fixture: SRFixture?
            do {
                let f = try SRFixture(sql: sql); fixture = f
                try await f.open(f.claude2)
                let r5 = try await f.send("second Claude room question", in: f.claude2)
                try await f.open(f.codex)
                let r4 = try await f.send("Codex room question", in: f.codex)
                try await f.open(f.team)
                f.store.showPanes([f.eve, f.claude])
                try await f.wait("columns ready") { !f.store.connecting && [f.eve, f.claude].allSatisfy { f.store.paneStates[$0].map { !$0.connecting && !$0.needsConnection } == true } }
                await f.settle()
                check([f.eve, f.claude].allSatisfy { f.activity($0).steady == SidebarRoomStatus(light: .ready) },
                      kind + ": connected columns have no routine subtitle")
                check([f.codex, f.claude2].allSatisfy { f.activity($0).firstStall != nil },
                      kind + ": hidden replies have their own stall deadlines")

                let r1 = try await f.send("team question", in: f.team)
                let r2 = try await f.send("Eve room question", in: f.eve)
                let r3 = try await f.send("Claude room question", in: f.claude)
                let requests = [f.team: r1, f.eve: r2, f.claude: r3, f.codex: r4, f.claude2: r5]
                check(f.five.allSatisfy { f.streaming($0, requests[$0]!) }, kind + ": all five rooms are replying")
                await f.settle()
                check(f.five.allSatisfy { f.activity($0).status(at: Date()).light == .working && f.activity($0).status(at: Date()).detail == "Teammate is writing" },
                      kind + ": all five active replies show working with the writing detail")
                check(f.activity(f.spare).steady == SidebarRoomStatus(light: .inactive),
                      kind + ": the sixth room is unchecked")
                check(f.five.allSatisfy { f.activity($0).status(at: Date().addingTimeInterval(360)).light == .stalled },
                      kind + ": all five replies can stall independently")

                let previousClaude = f.activity(f.claude).firstStall
                let previousEve = f.activity(f.eve).firstStall
                try f.emit(r3, .activity("Running swift build"))
                try await f.wait("Claude progress advanced") { f.activity(f.claude).firstStall != previousClaude }
                check(f.activity(f.eve).firstStall == previousEve, kind + ": Claude's progress doesn't change Eve's deadline")

                f.store.stop(in: f.claude)
                try await f.wait("Claude column stopped") { !f.streaming(f.claude, r3) && f.state(f.claude)?.busy == false }
                await f.settle()
                check(f.activity(f.claude).firstStall == nil, kind + ": Stop drops Claude's stall deadline")
                check([f.eve, f.team, f.codex].allSatisfy { f.activity($0).firstStall != nil },
                      kind + ": other rooms keep their own deadlines")

                try await f.finish(f.team)
                try await f.finish(f.eve)
                try f.emit(r4, .finished(status: "completed", message: nil))
                try f.emit(r5, .finished(status: "completed", message: nil))
                try await f.wait("all rest") { f.store.backgroundRoomActivities.isEmpty && !f.store.busy && f.state(f.eve)?.busy == false }
                await f.settle()
                check((f.five + [f.spare]).allSatisfy { f.activity($0).firstStall == nil },
                      kind + ": completed replies have no stall deadline")
            } catch { check(false, kind + " fixture error: " + error.localizedDescription) }
            if let fixture { await fixture.close() }
        }
        let app = (try? String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)) ?? ""
        check(app.contains("store.sidebarRoomActivity(room)"), "the sidebar uses the room's own activity")
        print("SidebarReplyingTests: \(checks) checks, \(failures) failures; synthetic transports and fixture libraries only")
        exit(failures == 0 && checks > 0 ? 0 : 1)
    }
}
