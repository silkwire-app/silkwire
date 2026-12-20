import Foundation
import AppKit

// Reviewer: Claude. Regression checks run through the real store and held transports.
// Covers deferred rounds as well as the original follow-up routing regressions.
// Setup failures are fatal; later rounds are held and finished one invitation at a time.
@MainActor private final class FollowTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var requests: [String] = []
    var prompts: [String] = []
    var closed = false
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        identity = saved ?? ProviderIdentity(id: "synthetic-follow-" + UUID().uuidString, started: false)
        return identity!
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        requests.append(requestID); prompts.append(text)
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() { closed = true }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic inspection") }
}
@MainActor private final class UnusedFollowDriver: ComputerDriving {
    var backendName = "synthetic-unused"
    var lastSyntheticEvent = Date.distantPast
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget(appName: "Synthetic", bundleID: nil, windowTitle: nil) }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot { throw nativeFailure("No desktop actions in this suite") }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] { throw nativeFailure("No desktop actions in this suite") }
}
@MainActor private final class FollowFixture {
    let root: URL, store: ConversationStore, center: ComputerControlCenter
    let a: UUID, b: UUID, pa: UUID, pb: UUID
    private final class Box { var transports: [FollowTransport] = [] }
    private let box: Box
    init(background: Bool = false) throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RoomFollowUpWiring-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var projectA = Project(); projectA.name = "Synthetic A"; projectA.participants = ["claude", "codex"]
        var projectB = Project(); projectB.name = "Synthetic B"; projectB.participants = ["claude", "codex"]
        projectA.memory = [MemoryNote(kind: "decision", text: "ALPHA_PRIVATE_MEMORY", author: "Jason")]
        projectB.memory = [MemoryNote(kind: "decision", text: "BRAVO_PRIVATE_MEMORY", author: "Jason")]
        var roomA = Conversation(); roomA.projectID = projectA.id; roomA.title = "Room A"
        var roomB = Conversation(); roomB.projectID = projectB.id; roomB.title = "Room B"; roomB.conversationRounds = 2
        a = roomA.id; b = roomB.id; pa = projectA.id; pb = projectB.id
        let box = Box(); self.box = box
        let environment = WorkspaceEnvironment(staging: background, library: root)
        center = ComputerControlCenter(root: root.appendingPathComponent("Control"), driver: UnusedFollowDriver(), live: false, initialIdle: 3600)
        var workspace = ConversationWorkspace(activeID: b, conversations: [roomA, roomB], projects: [projectA, projectB])
        workspace.environment = background ? "staging" : nil
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        store = ConversationStore(directory: root, transportFactory: { _, _ in
            let transport = FollowTransport(); box.transports.append(transport); return transport
        }, environment: environment, workspaceSandbox: environment, computer: center, sqlite: false)
        guard store.storageError == nil else { throw nativeFailure(store.storageError!) }
        if background { store.setBackgroundRoom(true) }
        store.setOpenFloor(true); store.setReadFirst(false)
        store.completionHandler = { _ in }
    }
    func room(_ id: UUID) -> Conversation { store.savedConversation(id)! }
    func transport(_ agent: String, room id: UUID) throws -> FollowTransport {
        guard let identity = room(id).identities[agent]?.id,
              let transport = box.transports.last(where: { $0.identity?.id == identity && !$0.closed }) else { throw nativeFailure("Missing held transport for " + agent) }
        return transport
    }
    func wait(_ label: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<500 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw nativeFailure("Fixture timed out: " + label)
    }
    func settle() async { for _ in 0..<25 { try? await Task.sleep(for: .milliseconds(10)) } }
    func connect() async throws {
        store.connect()
        try await wait("connection") { !self.store.connecting && !self.store.connectionsLoading && ["claude", "codex"].allSatisfy { self.store.seats[$0]?.state == "connected" } }
    }
    func send() async throws -> String {
        store.conversation.draft = "Two opinions?"
        guard store.canSend else { throw nativeFailure("Cannot send fixture message") }
        store.send()
        let request = room(b).messages.last(where: { $0.author == "Jason" })!.requestId!
        let claude = try transport("claude", room: b), codex = try transport("codex", room: b)
        try await wait("original dispatch") { claude.requests.contains(request) && codex.requests.contains(request) }
        return request
    }
    func finish(_ text: String = "A substantive answer") throws {
        for agent in ["claude", "codex"] {
            let t = try transport(agent, room: b)
            let other = agent == "claude" ? "Codex" : "Claude"
            let reply = text == "A substantive answer" ? text + " @" + other + ", your view?" : text
            t.eventHandler?(.replace(reply)); t.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    /// Later rounds invite one teammate at a time, unlike the former two-seat chime.
    /// Wait for each actual dispatch before finishing it; sending both transports a
    /// terminal event at once would lose the second invitation and leave B busy.
    func finishRounds() async throws {
        for _ in 0..<4 {
            guard store.busy else { return }
            guard let input = chimes.last, let request = input.requestId else { throw nativeFailure("Expected a pending conversation round") }
            let targets = room(b).messages.filter { $0.requestId == request && names.values.contains($0.author) }.compactMap { RoomFollowUps.agent(named: $0.author) }
            guard targets.count == 1 else { throw nativeFailure("Later rounds must invite exactly one teammate") }
            let t = try transport(targets[0], room: b)
            try await wait("round dispatch") { t.requests.contains(request) }
            t.eventHandler?(.replace("PASS")); t.eventHandler?(.finished(status: "completed", message: nil))
            await settle()
        }
        guard !store.busy else { throw nativeFailure("Rounds exceeded their two-round budget") }
    }
    func hide() throws {
        guard store.save() else { throw nativeFailure("Cannot snapshot original") }
        store.conversation = room(a) // Intentional acceptance hook, keeps sending session alive.
    }
    func returnViaSwitcher() async throws {
        // Restore the retained session's view, then exercise the product's real warm return.
        store.conversation = room(b)
        guard store.selectConversation(a, reconnect: false), store.selectConversation(b) else { throw nativeFailure("Cannot perform warm return") }
        try await wait("return ready") { !self.store.connecting && !self.store.connectionsLoading }
        await settle()
    }
    var chimes: [Message] { room(b).messages.filter { $0.detail == ConversationStore.chimeInDetail } }
    var passes: [Message] { room(b).messages.filter { $0.text.hasPrefix("Pass. ") || $0.detail == "Pass continuation" } }
    var jobs: [Message] { room(b).messages.filter { $0.detail == BackgroundJobText.followUpDetail } }
    var tasks: [Message] { room(b).messages.filter { $0.detail == ConversationStore.taskContinuation } }
    func card() -> BackgroundJobCard { BackgroundJobCard(id: UUID(), agent: "claude", title: "Synthetic finished job", originRequestID: "origin", work: "{}", workspaceID: UUID()) }
    /// The job's one line is saved in B: its teammate is owed its one turn.
    func report(_ card: BackgroundJobCard) {
        store.updateConversation(b) { room in
            guard room.backgroundJobs?.contains(where: { $0.id == card.id }) != true else { return }
            var saved = card; saved.phase = .completed; saved.reported = true; saved.turn = .owed; saved.endedAt = Date()
            room.backgroundJobs = (room.backgroundJobs ?? []) + [saved]
        }
        store.backgroundJobReported(in: b)
    }
    func task(room: UUID, agent: String) async throws {
        let request = try ComputerRequest.validate(["action": "task", "state": "start", "title": room == a ? "ALPHA task" : "BRAVO task"])
        let result = await center.perform(request, agent: agent, conversationID: room.uuidString.lowercased(), projectRoots: [], progress: { _ in }).result
        guard result["ok"] as? Bool == true else { throw nativeFailure("Cannot start synthetic durable task") }
    }
    func close() async {
        store.completionHandler = nil; store.disconnect(); center.shutdown()
        await settle(); _ = await store.saveDurably()
        try? FileManager.default.removeItem(at: root)
    }
}
@main struct RoomFollowUpWiringTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if !value { failures += 1 }
            print((value ? "PASS " : "FAIL: ") + "REGRESSION " + label)
        }
        func scenario(_ label: String, background: Bool = false, _ body: (FollowFixture) async throws -> Void) async throws {
            let f = try FollowFixture(background: background)
            do { try await f.connect(); try await body(f) }
            catch { await f.close(); throw nativeFailure(label + ": " + error.localizedDescription) }
            await f.close()
        }
        try await scenario("B behind A") { f in
            let request = try await f.send(); let before = f.room(f.a).messages
            try f.hide(); try f.finish(); await f.settle()
            let saved = try JSONDecoder().decode(ConversationWorkspace.self, from: Data(contentsOf: f.root.appendingPathComponent("workspace.json")))
            // Slice 1 already routes the finish itself correctly. These two-phase
            // checks also require the deferred chat to drain and save only on return.
            let finishedInB = f.room(f.a).messages == before && f.room(f.b).messages.filter { $0.requestId == request && names.values.contains($0.author) }.allSatisfy { $0.state == "completed" } && f.chimes.isEmpty
            let savedBeforeReturn = saved.conversations.first { $0.id == f.b }?.messages.contains { $0.requestId == request && $0.author == "Claude" && $0.state == "completed" } == true && saved.activeID == f.a
            try await f.returnViaSwitcher()
            let resumed = try JSONDecoder().decode(ConversationWorkspace.self, from: Data(contentsOf: f.root.appendingPathComponent("workspace.json")))
            check(finishedInB && f.chimes.count == 1 && f.room(f.a).messages == before,
                  "B finishes in B with A untouched, then its waiting chime drains only in B")
            check(savedBeforeReturn && resumed.activeID == f.b && resumed.conversations.first { $0.id == f.b }?.messages.contains { $0.detail == ConversationStore.chimeInDetail } == true,
                  "hidden finish saves before return; deferred chat saves only after B returns")
            check(f.chimes.count == 1 && f.chimes[0].author == "Silkwire" && f.room(f.a).messages == before && !f.store.selectConversation(f.a),
                  "deferred B chime runs once on warm return, only in B")
            if f.store.busy { try await f.finishRounds() }
            try await f.returnViaSwitcher()
            check(try f.chimes.count == 2 && ["claude", "codex"].allSatisfy { agent in
                let requests = try f.transport(agent, room: f.b).requests
                return requests.count == 2 && Set(requests).count == 2
            }, "both round-2 invitations run once; returning again never repeats either")
        }
        try await scenario("rounds behind A through real switcher", background: true) { f in
            let request = try await f.send()
            guard f.store.selectConversation(f.a) else { throw nativeFailure("Cannot park B behind A") }
            try await f.wait("A ready") { !f.store.connecting && !f.store.connectionsLoading }
            let before = f.room(f.a).messages
            try f.finish(); await f.settle()
            check(f.chimes.isEmpty && f.room(f.b).rounds?.used == 2 && f.room(f.a).messages == before,
                  "a real background finish reserves no round-2 turn before B returns")
            guard f.store.selectConversation(f.b) else { throw nativeFailure("Cannot return to parked B") }
            await f.settle()
            let firstInvitation = f.chimes.first?.requestId
            _ = f.store.roomShown(f.b); await f.settle()
            check(f.chimes.count == 1 && f.chimes.first?.requestId == firstInvitation && f.store.busy,
                  "B's waiting round starts once on return, even if roomShown repeats")
            try await f.finishRounds()
            let counts = try ["claude", "codex"].map { try f.transport($0, room: f.b).requests.count }
            guard f.store.selectConversation(f.a), f.store.selectConversation(f.b) else { throw nativeFailure("Cannot revisit rested B") }
            await f.settle()
            check(try counts == [2, 2] && f.chimes.count == 2 && !f.store.busy && f.room(f.a).messages == before && ["claude", "codex"].allSatisfy { agent in
                let t = try f.transport(agent, room: f.b)
                return t.requests.count == 2 && Set(t.requests).count == 2 && t.requests.first == request && t.prompts.last?.contains("BRAVO_PRIVATE_MEMORY") == true && t.prompts.last?.contains("ALPHA_PRIVATE_MEMORY") == false
            }, "revisiting B never replays a round; each dispatch uses only B's transport and memory")
        }
        for pass in [false, true] {
            try await scenario(pass ? "Pass save-resume" : "chime save-resume") { f in
                _ = try await f.send()
                if pass { f.store.pass() }
                f.store.storageError = "Synthetic saving pause"
                try f.finish(); await f.settle()
                f.store.storageError = nil
                await f.settle()
                let count = pass ? f.passes.count : f.chimes.count
                let started = f.store.busy
                if started {
                    if pass { try f.finish("PASS"); await f.settle() }
                    else { try await f.finishRounds() }
                }
                f.store.storageError = "Synthetic second pause"; f.store.storageError = nil
                await f.settle()
                check(try count == 1 && started && (pass ? f.passes.count == 1 : f.chimes.count == 2) && (f.transport("claude", room: f.b)).requests.count == 2,
                      "deferred \(pass ? "Pass" : "chime") runs exactly once on save-resume without leaving")
            }
        }
        try await scenario("Pass return") { f in
            _ = try await f.send(); f.store.pass(); try f.hide(); try f.finish(); await f.settle()
            try await f.returnViaSwitcher()
            let once = f.passes.count == 1 && f.store.busy && f.store.relayUsed == 2
            if f.store.busy { try f.finish("PASS"); await f.settle() }
            try await f.returnViaSwitcher()
            // A subsequent all-PASS turn may finish behind A. Ending Pass must
            // update B's session state too, so parking/return cannot revive it.
            _ = try await f.send(); f.store.pass(); try f.hide(); try f.finish("PASS"); await f.settle()
            try await f.returnViaSwitcher()
            check(try once && f.passes.count == 1 && !f.store.relayActive && (f.transport("claude", room: f.b)).requests.count == 3 && f.room(f.a).messages.isEmpty,
                  "deferred Pass returns once with its own room budget and transport")

        }
        try await scenario("removed teammate") { f in
            _ = try await f.send()
            f.store.updateProject(f.pb) { $0.participants = ["claude"] }
            try f.finish(); await f.settle()
            if f.store.busy { try await f.finishRounds() }
            check(try !f.store.busy && (f.transport("codex", room: f.b)).requests.count == 1 && f.chimes.allSatisfy { input in
                f.room(f.b).messages.filter { $0.requestId == input.requestId && names.values.contains($0.author) }.allSatisfy { $0.author == "Claude" }
            },
                  "a removed teammate never chimes from a cached connected seat")
        }
        try await scenario("job duplicate") { f in
            let card = f.card()
            f.report(card)
            await f.settle()
            let t = try f.transport("claude", room: f.b)
            guard t.requests.count == 1 else { throw nativeFailure("Initial job explanation did not dispatch") }
            f.report(card)
            t.eventHandler?(.replace("Explained")); t.eventHandler?(.finished(status: "completed", message: nil)); await f.settle()
            f.report(card); await f.settle()
            check(f.jobs.count == 1 && t.requests.count == 1 && !f.store.busy,
                  "repeat job notification while explaining or explained starts nothing")
        }
        try await scenario("job waits for B") { f in
            guard f.store.selectConversation(f.a) else { throw nativeFailure("Cannot select A") }
            try await f.wait("A ready") { !f.store.connecting && !f.store.connectionsLoading }
            let before = f.room(f.a).messages
            f.report(f.card())
            await f.settle()
            guard f.store.selectConversation(f.b) else { throw nativeFailure("Cannot return to B") }
            await f.settle()
            let t = try f.transport("claude", room: f.b)
            check(f.jobs.count == 1 && t.requests.count == 1 && f.room(f.a).messages == before && t.prompts.last?.contains("BRAVO_PRIVATE_MEMORY") == true && t.prompts.last?.contains("ALPHA_PRIVATE_MEMORY") == false,
                  "B's queued job returns only to B with B's Project memory")
        }
        try await scenario("tasks wait for B") { f in
            _ = try await f.send()
            try await f.task(room: f.a, agent: "claude"); try await f.task(room: f.b, agent: "codex")
            try f.hide(); try f.finish(); await f.settle()
            // Baseline starts A's task through B's transport, which also holds the
            // switch lock. That is the regression itself, not a fixture setup error.
            if f.room(f.a).messages.contains(where: { $0.detail == ConversationStore.taskContinuation }) {
                check(false, "only B's durable task resumes on return; A's task and room wait")
                return
            }
            try await f.returnViaSwitcher()
            check(try f.tasks.count == 1 && f.tasks[0].text.contains("BRAVO task") && !f.tasks[0].text.contains("ALPHA task") && f.center.tasks.first { $0.conversationID == f.a.uuidString.lowercased() }?.continuations == 0 && (f.transport("codex", room: f.b)).requests.count == 2 && (f.transport("claude", room: f.b)).requests.count == 1 && f.room(f.a).messages.isEmpty,
                  "only B's durable task resumes on return; A's task and room wait")
        }
        print("RoomFollowUpWiringTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
