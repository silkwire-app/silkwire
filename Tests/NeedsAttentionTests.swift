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

private final class RoundSaveGate: WorkspacePersister, @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    let base: WorkspacePersister
    var held = false
    let fail: Bool
    init(_ base: WorkspacePersister, fail: Bool) { self.base = base; self.fail = fail }
    func persist(_ workspace: ConversationWorkspace, revision: UInt64) throws {
        if !held && workspace.conversations.contains(where: { $0.messages.contains(where: { $0.detail == "Chime-in" && $0.state == "sending" }) }) {
            held = true; entered.signal()
            guard release.wait(timeout: .now() + 10) == .success else { throw nativeFailure("Gate timed out") }

        }
        if fail && held { throw nativeFailure("Synthetic dispatch save failure") }
        try base.persist(workspace, revision: revision)
    }
}
@main struct NeedsAttentionTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        var failures = 0
        for fail in [false, true] {
            let f = try FollowFixture(); try await f.connect()
            _ = try await f.send()
            let gate = RoundSaveGate(JSONWorkspacePersister(target: f.root.appendingPathComponent("workspace.json"), writer: { try $0.write(to: $1, options: .atomic) }), fail: fail)
            f.store.persisterOverride = gate
            try f.finish()
            try await f.wait("round reserved") { !f.chimes.isEmpty }
            let request = f.chimes.last!.requestId!
            try await f.wait("save entered") { gate.entered.wait(timeout: .now()) == .success }
            if !fail {
                f.store.conversation.draft = "Newer question from Jason"
                guard f.store.canSend else { throw nativeFailure("New send unavailable") }
                f.store.send()
            }
            gate.release.signal()
            try await f.wait("round terminal") { !["sending", "queued"].contains(f.room(f.b).messages.first { $0.requestId == request }!.state) }
            let messages = f.room(f.b).messages.filter { $0.requestId == request }
            let sent = try ["claude", "codex"].contains { try f.transport($0, room: f.b).requests.contains(request) }
            print("EVIDENCE failure=\(fail) sent=\(sent) " + messages.map { "\($0.author):\($0.state):\($0.detail ?? "")" }.joined(separator: " | "))
            let ok = !sent && (fail ? messages.first?.state == "failed" : messages.allSatisfy { $0.state == "skipped" && $0.detail == "Skipped – you sent a new message" })
            print((ok ? "PASS " : "FAIL ") + (fail ? "real dispatch save failure remains alert" : "superseded invitation is a calm skipped note"))
            if !ok { failures += 1 }
            f.store.persisterOverride = nil
            await f.close()
        }
        if failures > 0 { exit(1) }
    }
}
