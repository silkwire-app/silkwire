import Foundation
import AppKit

// Independent adversarial review of 0df1d01. Synthetic transports and libraries only.
// No live provider, account, desktop operation or original library is accessed.
@MainActor private final class ReviewBackgroundTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String
    let roomID: String
    var requests: [String] = []
    var stops = 0
    var closed = false
    init(_ agent: String, _ roomID: String) { self.agent = agent; self.roomID = roomID }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        identity = saved ?? ProviderIdentity(id: "synthetic-review-" + UUID().uuidString, started: false)
        return identity!
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { requests.append(requestID) }
    func stop() async throws { stops += 1; eventHandler?(.finished(status: "interrupted", message: "Synthetic Stop")) }
    func stopPrevious() async throws {}
    func close() { closed = true }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic inspection") }
}

@MainActor private final class ReviewBackgroundFixture {
    let root: URL
    let ids: [UUID]
    let projects: [Project]
    let sql: Bool
    var store: ConversationStore!
    final class Box { var transports: [ReviewBackgroundTransport] = [] }
    let box = Box()
    init(firstAgent: String = "claude", sql: Bool = true) throws {
        self.sql = sql
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("BackgroundIndependent-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var ps: [Project] = [], rooms: [Conversation] = []
        for i in 0..<3 {
            let agent = i == 0 ? firstAgent : "claude"
            var p = Project(); p.name = "Synthetic Project \(i)"; p.participants = [agent]; p.trustedStaging = true
            var r = Conversation(); r.title = "Review Room \(i)"; r.projectID = p.id; r.recipient = agent
            r.messages = [Message(author: "Jason", text: "History \(i)", state: "sent")]
            ps.append(p); rooms.append(r)
        }
        projects = ps; ids = rooms.map(\.id)
        var w = ConversationWorkspace(activeID: ids[0], conversations: rooms, projects: ps); w.environment = "staging"
        try JSONEncoder().encode(w).write(to: root.appendingPathComponent("workspace.json"))
        store = makeStore()
        guard store.storageError == nil else { throw nativeFailure(store.storageError!) }
        store.setBackgroundRoom(true)
    }
    func makeStore() -> ConversationStore {
        let env = WorkspaceEnvironment(staging: true, library: root), box = self.box
        let value = ConversationStore(directory: root, transportFactory: { agent, room in
            let t = ReviewBackgroundTransport(agent, room); box.transports.append(t); return t
        }, environment: env, workspaceSandbox: env, sqlite: sql)
        value.completionHandler = { _ in }; value.builderCompletionHandler = {}
        return value
    }
    func wait(_ label: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<1000 { if predicate() { return }; try await Task.sleep(for: .milliseconds(5)) }
        throw nativeFailure("Fixture timeout: " + label)
    }
    func ready() async throws {
        try await wait("ready") { !self.store.connecting && !self.store.connectionsLoading && self.store.roomParticipants.allSatisfy { self.store.seats[$0]?.state == "connected" } }
    }
    func connect() async throws { store.connect(); try await ready() }
    func open(_ i: Int) async throws {
        guard store.selectConversation(ids[i]) else { throw nativeFailure("Open refused: " + store.status) }
        try await ready()
    }
    func send(_ text: String) async throws -> String {
        store.conversation.draft = text
        guard store.canSend else { throw nativeFailure("Cannot send: " + store.status) }
        store.send()
        guard let request = store.conversation.messages.last(where: { $0.author == "Jason" })?.requestId else { throw nativeFailure("No request") }
        try await wait("dispatch") { self.transport(request) != nil && self.messages(request).contains { $0.state == "streaming" } }
        return request
    }
    func transport(_ request: String) -> ReviewBackgroundTransport? { box.transports.first { $0.requests.contains(request) } }
    func messages(_ request: String) -> [Message] { ids.compactMap { store.savedConversation($0) }.flatMap(\.messages).filter { $0.requestId == request } }
    func reply(_ request: String) -> Message? { messages(request).first { $0.author != "Jason" && $0.author != "Builder" } }
    func emit(_ request: String, _ event: NativeAgentEvent) throws {
        guard let t = transport(request), let handler = t.eventHandler else { throw nativeFailure("No transport") }
        handler(event)
    }
    func inject(_ event: [String: Any], token: UUID) throws { store.receive(try JSONSerialization.data(withJSONObject: event), generation: token) }
    func checkpoint() async throws { guard await store.saveDurably() else { throw nativeFailure("Synthetic save failed") } }
    func close() async {
        if let store { store.shutdown(); _ = await store.saveDurably() }
        store = nil
        try? FileManager.default.removeItem(at: root)
        LocalOpenClawSeat.activate(WorkspacePreferences())
    }
}

@main struct BackgroundRoomReviewTests {
    @MainActor static func main() async {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS: " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let only = ProcessInfo.processInfo.environment["SILKWIRE_BACKGROUND_REVIEW_ONLY"]
        func scenario(_ label: String, agent: String = "claude", sql: Bool = true, _ body: (ReviewBackgroundFixture) async throws -> Void) async {
            if let only, only != label { return }
            print("SCENARIO: " + label)
            var fixture: ReviewBackgroundFixture?
            do {
                let f = try ReviewBackgroundFixture(firstAgent: agent, sql: sql); fixture = f
                try await f.connect(); try await body(f)
            } catch { check(false, label + " fixture error: " + error.localizedDescription) }
            if let fixture { await fixture.close() }
        }

        await scenario("rename-during-background", agent: "eve") { f in
            let originalAuthor = names["eve"]!
            let a = try await f.send("Synthetic name-change request")
            check(!f.store.setLocalOpenClawDisplayName("Refused Foreground Rename"), "control: rename is refused while the same reply is on screen")
            try f.emit(a, .delta("Before rename."))
            try await f.wait("initial text") { f.reply(a)?.text == "Before rename." }
            try await f.open(1)
            check(f.store.savesToSQLite && f.store.backgroundRoomActivity?.id == f.ids[0], "rename fixture uses production SQLite with a real background request")
            let renamed = f.store.setLocalOpenClawDisplayName("Review Renamed Seat")
            print("DIAGNOSTIC rename accepted while background reply active: \(renamed)")
            try f.emit(a, .delta(" After rename."))
            try f.emit(a, .finished(status: "completed", message: nil))
            try await f.wait("background settled") { f.store.backgroundRoomActivity == nil }
            check(f.reply(a)?.author == originalAuthor, "a rename never rewrites the existing reply author")
            check(f.reply(a)?.text == "Before rename. After rename.", "REGRESSION: background reply retains every delta across a seat rename or rename is refused")
            check(f.reply(a)?.state == "completed", "REGRESSION: background reply reaches completed state across a seat rename or rename is refused")
            check(f.store.savedConversation(f.ids[1])?.messages.count == 1, "rename scenario does not append anything to the on-screen room")
            try await f.checkpoint()
            let request = a
            f.store.shutdown(); _ = await f.store.saveDurably(); f.store = nil
            f.store = f.makeStore()
            check(f.store.storageError == nil && f.store.savesToSQLite, "rename fixture reopens SQLite")
            check(f.reply(request)?.text == "Before rename. After rename." && f.reply(request)?.state == "completed", "REGRESSION: completed background text survives reopening after a rename")
        }

        await scenario("third-room-browsing") { f in
            let a = try await f.send("A held")
            try await f.open(1)
            let b = try await f.send("B held")
            let before = f.box.transports.count
            check(f.transport(a) !== f.transport(b), "same-provider requests use distinct room transports")
            let opened = f.store.selectConversation(f.ids[2], reconnect: false)
            check(opened, "PRODUCT GAP: an idle third room can be opened read-only while two rooms reply")
            check(f.transport(a)?.closed == false && f.transport(b)?.closed == false && f.transport(a)?.stops == 0 && f.transport(b)?.stops == 0, "third-room browsing never stops or closes either running request")
            check(f.box.transports.count == before, "read-only navigation does not start a third provider connection")
            // Bring an existing live room on screen; this must not be mistaken for a third send.
            check(f.store.selectConversation(f.ids[0]), "both live rooms remain mutually reachable at capacity")
            try f.emit(a, .finished(status: "completed", message: nil)); try f.emit(b, .finished(status: "completed", message: nil))
            try await f.wait("both ended") { !f.store.busy && f.store.backgroundRoomActivity == nil }
        }

        for sql in [false, true] {
            await scenario(sql ? "failure-isolation-sqlite" : "failure-isolation-json", sql: sql) { f in
                let a = try await f.send("A held")
                try f.emit(a, .delta("A partial."))
                try await f.wait("A initial text") { f.reply(a)?.text == "A partial." }
                try await f.open(1)
                let b = try await f.send("B held")
                let token = f.store.backgroundSessionTokenForTesting!
                let draftFile = Attachment(name: "B-draft.txt", mimeType: "text/plain", data: Data("B draft bytes".utf8))
                f.store.conversation.draft = "B unsent composer"; f.store.conversation.draftAttachments = [draftFile]
                try f.inject(["type": "connectFailed", "message": "Synthetic background disconnect"], token: token)
                check(f.reply(a)?.state == "unconfirmed" && f.reply(a)?.text == "A partial.", "background transport failure retains its partial reply and marks only it unconfirmed")
                check(f.store.busy && f.reply(b)?.state == "streaming", "foreground request continues after background transport failure")
                check(f.store.conversation.draft == "B unsent composer" && f.store.conversation.draftAttachments == [draftFile], "background failure preserves on-screen draft and exact file bytes")
                check(f.store.backgroundRoomActivity == nil, "failed background session releases its capacity")
                try f.emit(b, .delta("B completes.")); try f.emit(b, .finished(status: "completed", message: nil))
                try await f.wait("B ends") { !f.store.busy }
                check(f.reply(b)?.text == "B completes." && f.reply(b)?.state == "completed", "foreground completes through its original session")
                try f.inject(["type": "delta", "agent": "claude", "requestId": a, "text": "STALE"], token: token)
                check(f.reply(a)?.text == "A partial." && f.reply(b)?.text == "B completes.", "late failed-session callbacks cannot mutate either reply")
                check(f.transport(a)?.requests == [a] && f.transport(b)?.requests == [b], "transport failure never replays either request")
                try await f.checkpoint()
                f.store.shutdown(); _ = await f.store.saveDurably(); f.store = nil; f.store = f.makeStore()
                check(f.reply(a)?.text == "A partial." && f.reply(b)?.text == "B completes.", "both rooms retain their independent failure/success text after reopening")
            }
        }

        await scenario("revocation-isolation") { f in
            let a = try await f.send("A held")
            try await f.open(1)
            let b = try await f.send("B held")
            check(!f.store.archiveConversation(f.ids[0]) && !f.store.deleteConversation(f.ids[0]), "live background room cannot be archived or deleted")
            var proposal = f.projects[0]; proposal.brief = "Changed while working"
            check(!f.store.updateProject(proposal), "background Project cannot be edited during its live reply")
            await f.store.revokeStagingAccess(f.projects[0].id)
            check(f.transport(a)?.closed == true && f.store.backgroundRoomActivity == nil, "revoking background Project access immediately closes that session")
            check(f.transport(b)?.closed == false && f.store.busy && f.reply(b)?.state == "streaming", "revoking another Project never closes the foreground session")
            check(f.store.savedProject(f.projects[0].id)?.trustedStaging == false && f.store.savedProject(f.projects[1].id)?.trustedStaging == true, "revocation does not spread to the other Project")
            try f.emit(b, .delta("B retained.")); try f.emit(b, .finished(status: "completed", message: nil))
            try await f.wait("B ends") { !f.store.busy }
            check(f.reply(b)?.text == "B retained.", "foreground reply still finishes after unrelated revocation")
        }

        await scenario("setting-off-drains-existing") { f in
            let a = try await f.send("A held")
            try await f.open(1)
            let b = try await f.send("B held")
            f.store.setBackgroundRoom(false)
            check(!f.store.backgroundRoomEnabled && f.store.backgroundRoomActivity?.id == f.ids[0], "turning setting off retains visible control of already-running background work")
            check(!f.store.selectConversation(f.ids[2]), "setting off cannot admit a third active room")
            f.store.stopBackgroundRoom()
            try await f.wait("background stop") { f.store.backgroundRoomActivity == nil }
            check(f.reply(a)?.state == "interrupted" && f.reply(b)?.state == "streaming", "background Stop remains independently usable after disabling the setting")
            try f.emit(b, .finished(status: "completed", message: nil)); try await f.wait("B ends") { !f.store.busy }
            check(f.store.selectConversation(f.ids[2]), "old idle switching returns when existing replies finish")
        }
        print("BackgroundRoomReviewTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
