import Foundation
import AppKit

// Room wiring slice 2: the store events left on the on-screen room after slice 1
// (workspace receipt sound, transportFailed, webInspection, context, memoryDelivery
// and the identity inside a connection event) belong to the room that owns them.
// Run: swift Scripts/test.swift RoomRouteRestTests
// Same fixture shape as RoomWiringAcceptanceTests: two synthetic rooms in two Projects,
// fake transports only, the published `conversation` hook shows the other room while the
// sending session stays live (the one-live-room lock itself is unchanged). No provider,
// installer, live library, Builder process or audio is used.

@MainActor private final class RestTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var requests: [String] = []
    var closed = false
    let id = UUID().uuidString
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        identity = saved ?? ProviderIdentity(id: "route-rest-" + id, started: false)
        return identity!
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { requests.append(requestID) }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: "Synthetic Stop")) }
    func stopPrevious() async throws {}
    func close() { closed = true }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic inspection only") }
}

@MainActor private final class RestFixture {
    let root: URL
    let store: ConversationStore
    let sender: UUID, other: UUID
    private final class Box { var values: [RestTransport] = [] }
    private let box = Box()
    var live: RestTransport { box.values.last(where: { !$0.closed }) ?? box.values.last! }
    var builderSignals = 0

    init(senderIsA: Bool) throws {
        root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("RoomRouteRest-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var pa = Project(); pa.name = "Synthetic Project A"; pa.participants = ["claude"]
        var pb = Project(); pb.name = "Synthetic Project B"; pb.participants = ["claude"]
        var ra = Conversation(); ra.title = "Room A"; ra.projectID = pa.id; ra.recipient = "claude"
        var rb = Conversation(); rb.title = "Room B"; rb.projectID = pb.id; rb.recipient = "claude"
        ra.messages = [Message(author: "Jason", text: "A history", state: "sent")]
        rb.messages = [Message(author: "Jason", text: "B history", state: "sent")]
        sender = senderIsA ? ra.id : rb.id; other = senderIsA ? rb.id : ra.id
        try JSONEncoder().encode(ConversationWorkspace(activeID: sender, conversations: [ra, rb], projects: [pa, pb]))
            .write(to: root.appendingPathComponent("workspace.json"))
        let environment = WorkspaceEnvironment(staging: false, library: root), box = self.box
        store = ConversationStore(directory: root, transportFactory: { _, _ in
            let fake = RestTransport(); box.values.append(fake); return fake
        }, environment: environment, workspaceSandbox: environment, sqlite: false)
        guard store.storageError == nil else { throw nativeFailure(store.storageError!) }
        store.completionHandler = { _ in }
        store.builderCompletionHandler = { [weak self] in self?.builderSignals += 1 }
    }
    func connect() async throws {
        store.connect()
        try await wait("connection") { !self.store.connecting && !self.store.connectionsLoading && self.store.seats["claude"]?.state == "connected" }
    }
    func send() async throws -> String {
        store.conversation.draft = "Synthetic question"
        guard store.canSend else { throw nativeFailure("Fixture cannot send: " + store.status) }
        store.send()
        guard let request = store.conversation.messages.last(where: { $0.author == "Jason" })?.requestId else { throw nativeFailure("No request") }
        try await wait("dispatch") { self.live.requests.contains(request) }
        return request
    }
    /// The deliberate lock bypass used by the acceptance gate: only the on-screen model changes.
    func showOther() throws {
        guard store.save(), let next = store.savedConversation(other) else { throw nativeFailure("Fixture snapshot failed") }
        store.conversation = next
    }
    func inject(_ type: String, request: String = "", extra: [String: Any] = [:]) throws {
        let event = extra.merging(["type": type, "agent": "claude", "requestId": request]) { _, new in new }
        store.receive(try JSONSerialization.data(withJSONObject: event), generation: store.sessionTokenForTesting)
    }
    func room(_ id: UUID) -> Conversation { store.savedConversation(id)! }
    func bytes(_ id: UUID) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(room(id))
    }
    func close() async {
        store.completionHandler = nil; store.builderCompletionHandler = nil
        store.disconnect(); await Task.yield(); _ = await store.saveDurably()
        try? FileManager.default.removeItem(at: root)
    }
    func wait(_ label: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<500 { if predicate() { return }; try await Task.sleep(for: .milliseconds(10)) }
        throw nativeFailure("Fixture timeout: " + label)
    }
}

@main struct RoomRouteRestTests {
    @MainActor static func main() async {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS: " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        func scenario(_ label: String, senderIsA: Bool, _ body: (RestFixture) async throws -> Void) async {
            print("SCENARIO: " + label)
            var fixture: RestFixture?
            do { let f = try RestFixture(senderIsA: senderIsA); fixture = f; try await f.connect(); try await body(f) }
            catch { check(false, label + " fixture error: " + error.localizedDescription) }
            if let fixture { await fixture.close() }
        }
        for senderIsA in [true, false] {
            let label = senderIsA ? "A behind B" : "B behind A"

            await scenario("web inspection " + label, senderIsA: senderIsA) { f in
                let request = try await f.send()
                try f.showOther()
                let before = try f.bytes(f.other)
                try f.inject("webInspection", request: request, extra: ["inspectionId": "inspection-" + label, "result": ["ok": false, "error": "synthetic: not inspected"]])
                check((f.room(f.sender).messages.first { $0.author == "Claude" && $0.requestId == request }?.replyDetails?.notes ?? []).contains { $0.text.contains("synthetic: not inspected") } && !f.room(f.sender).messages.contains { $0.author == "Web inspection" },
                      label + ": a failed web inspection lands in the sending room's reply (Beta 17: no card)")
                check(try f.bytes(f.other) == before, label + ": web inspection never appends to the on-screen room")
            }

            await scenario("context and memory delivery " + label, senderIsA: senderIsA) { f in
                let request = try await f.send()
                try f.showOther()
                let before = try f.bytes(f.other)
                try f.inject("context", request: request, extra: ["supplied": 3, "total": 7, "shortened": true])
                let snapshot = f.room(f.sender).historyContext?["claude"]
                check(snapshot?.supplied == 3 && snapshot?.total == 7 && snapshot?.requestID == request,
                      label + ": context snapshot belongs to the sending room")
                try f.inject("memoryDelivery", request: request, extra: ["outcome": "delivered", "manifest": MemoryManifest(omittedNotes: 2).json])
                let delivery = f.room(f.sender).memoryDeliveries?.last
                check(delivery?.requestID == request && delivery?.outcome == "delivered" && delivery?.manifest.omittedNotes == 2,
                      label + ": memory delivery belongs to the sending room")
                check(try f.bytes(f.other) == before, label + ": context and memory delivery leave the on-screen room unchanged")
            }

            await scenario("connection identity " + label, senderIsA: senderIsA) { f in
                try f.showOther()
                let before = try f.bytes(f.other)
                try f.inject("connection", extra: ["state": "connected", "message": "Connected", "identity": ["id": "connection-rotated", "started": true, "model": "synthetic-model"]])
                check(f.room(f.sender).identities["claude"]?.id == "connection-rotated", label + ": connection identity belongs to the session's room")
                check(try f.bytes(f.other) == before, label + ": connection identity never contaminates the on-screen room")
                check(f.store.seats["claude"]?.model == "synthetic-model", label + ": connection still updates the seat's model")
            }

            await scenario("transport failure " + label, senderIsA: senderIsA) { f in
                let request = try await f.send()
                f.live.eventHandler?(.replace("partial"))
                // A message in the on-screen room that only looks in flight: not this session's.
                _ = f.store.updateConversation(f.other) { $0.messages.append(Message(author: "Claude", text: "other room's own", state: "streaming", requestId: "other-room-only")) }
                try f.showOther()
                let before = try f.bytes(f.other)
                try f.inject("disconnected", request: request)
                let reply = f.room(f.sender).messages.first { $0.author == "Claude" && $0.requestId == request }
                check(reply?.state == "unconfirmed" && reply?.text == "partial" && reply?.detail == "Outcome unconfirmed — nothing resent.",
                      label + ": transport failure marks the sending room's reply unconfirmed")
                check(try f.bytes(f.other) == before, label + ": transport failure leaves the on-screen room's messages alone")
                check(!f.store.busy && f.store.seats["claude"]?.state == "disconnected", label + ": transport failure still ends the session")
            }

            await scenario("disconnect " + label, senderIsA: senderIsA) { f in
                let request = try await f.send()
                try f.showOther()
                let before = try f.bytes(f.other)
                f.store.disconnect()
                let reply = f.room(f.sender).messages.first { $0.author == "Claude" && $0.requestId == request }
                check(reply.map { ["cancelled", "unconfirmed"].contains($0.state) } == true,
                      label + ": disconnect marks the sending room's in-flight reply")
                check(try f.bytes(f.other) == before, label + ": disconnect leaves the on-screen room unchanged")
            }

            await scenario("receipt sound " + label, senderIsA: senderIsA) { f in
                f.store.setChime(true)
                let request = try await f.send(), receipt = UUID().uuidString.lowercased()
                try f.showOther()
                try f.inject("workspaceReceipt", request: request, extra: ["receipt": ["id": receipt, "status": "running"], "text": "Synthetic running"])
                try f.inject("workspaceReceipt", request: request, extra: ["receipt": ["id": receipt, "status": "review", "finishedAt": "2026-11-08T00:00:00Z",
                                                                                       "checks": ["failed": 0, "unconfirmed": 0, "passed": 2]], "text": "Synthetic final"])
                try await f.wait("Builder sound") { f.builderSignals > 0 }
                check(f.builderSignals == 1, label + ": a hidden room's live final receipt signals Builder completion once")
                check(f.room(f.sender).messages.first { $0.requestId == receipt }?.state == "completed", label + ": the final receipt is saved in the sending room")
            }
        }
        print("RoomRouteRestTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
