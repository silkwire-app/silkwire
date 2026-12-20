import Foundation
import AppKit

// Reviewer: Claude. TARGET regression checks for the leftover ConversationStore paths.
// Run: swift Scripts/test.swift RoomWiringLeftoverTests
// Same two-room/fake-transport fixture style as RoomWiringAcceptanceTests.
// The one-live-room product lock stays intact. showOtherThroughHooks deliberately
// bypasses ONLY the published view model, keeping the sending session alive.
// Inject the real store receive path through its read-only test generation seam;
// never manually route events through RoomWriteRouter or modify Sources.
// On-screen controls and BOTH hidden-room directions must satisfy identical targets.
// Checks accumulate rather than abort: a red routing check never skips the rest.
// No real providers, web browsing, workspaces, owner libraries or audio are used.

@MainActor private final class LeftoverTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var requests: [String] = []
    var stops = 0
    var closed = false
    let id = UUID().uuidString
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        identity = saved ?? ProviderIdentity(id: "two-rooms-" + id, started: false)
        return identity!
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        requests.append(requestID) // Held until the test explicitly emits an event.
    }
    func stop() async throws {
        stops += 1
        eventHandler?(.finished(status: "interrupted", message: "Synthetic Stop"))
    }
    func stopPrevious() async throws {}
    func close() { closed = true }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic inspection only") }
}

@MainActor private final class LeftoverFixture {
    let root: URL
    let store: ConversationStore
    let a: UUID, b: UUID
    let sender: UUID, other: UUID
    var made: [LeftoverTransport] { transports.values }
    private let transports: TransportBox
    private final class TransportBox { var values: [LeftoverTransport] = [] }
    private var sessionRoom: UUID?
    var live: LeftoverTransport {
        let id = store.savedConversation(sessionRoom ?? sender)?.identities["claude"]?.id
        return transports.values.last(where: { $0.identity?.id == id && !$0.closed }) ?? transports.values.last!
    }
    var signals: [String] = []

    init(senderIsA: Bool = true) throws {
        root = SilkwireTemporary.directory.resolvingSymlinksInPath()
            .appendingPathComponent("RoomWiringLeftover-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var pa = Project(); pa.name = "Synthetic Project A"; pa.participants = ["claude"]
        var pb = Project(); pb.name = "Synthetic Project B"; pb.participants = ["claude"]
        var ra = Conversation(); ra.title = "Room A"; ra.projectID = pa.id; ra.recipient = "claude"
        var rb = Conversation(); rb.title = "Room B"; rb.projectID = pb.id; rb.recipient = "claude"
        ra.draft = "A's private draft"; rb.draft = "B's private draft"
        ra.draftAttachments = [Attachment(name: "A.txt", mimeType: "text/plain", data: Data("A file".utf8))]
        rb.draftAttachments = [Attachment(name: "B.txt", mimeType: "text/plain", data: Data("B file".utf8))]
        ra.messages = [Message(author: "Jason", text: "A history", state: "sent")]
        rb.messages = [Message(author: "Jason", text: "B history", state: "sent")]
        a = ra.id; b = rb.id; sender = senderIsA ? ra.id : rb.id; other = senderIsA ? rb.id : ra.id
        try JSONEncoder().encode(ConversationWorkspace(activeID: sender, conversations: [ra, rb], projects: [pa, pb]))
            .write(to: root.appendingPathComponent("workspace.json"))
        let box = TransportBox(); transports = box
        // Both environment and private-workspace sandbox point inside this fixture.
        let environment = WorkspaceEnvironment(staging: false, library: root)
        store = ConversationStore(directory: root, transportFactory: { _, _ in
            let fake = LeftoverTransport(); box.values.append(fake); return fake
        }, environment: environment, workspaceSandbox: environment, sqlite: false)
        guard store.storageError == nil else { throw nativeFailure(store.storageError!) }
        store.completionHandler = { [weak self] title in self?.signals.append(title) }
        store.builderCompletionHandler = {} // Never play audio from a synthetic receipt.
    }
    func connect() async throws {
        sessionRoom = store.conversation.id
        store.connect()
        try await wait("synthetic connection") {
            !self.store.connecting && !self.store.connectionsLoading && self.store.seats["claude"]?.state == "connected"
        }
    }
    @discardableResult func select(_ id: UUID) -> Bool {
        let changed = store.selectConversation(id)
        if changed { sessionRoom = id }
        return changed
    }
    func send() async throws -> String {
        guard store.canSend else { throw nativeFailure("Fixture cannot send: " + store.status) }
        store.send()
        guard let request = store.conversation.messages.last(where: { $0.author == "Jason" })?.requestId else {
            throw nativeFailure("Fixture failed to reserve a send")
        }
        try await wait("synthetic dispatch") { self.live.requests.contains(request) }
        return request
    }
    // Keeps the owning session and its outgoing request alive while a different room
    // is on screen. This is the deliberate lock bypass for wiring tests ONLY.
    func showOtherThroughHooks() throws {
        guard store.save(), let next = store.savedConversation(other) else { throw nativeFailure("Fixture snapshot failed") }
        store.conversation = next
        print("SETUP: published conversation hook shows \(next.title); sender session retained (lock bypass)")
    }
    func token() throws -> UUID { store.sessionTokenForTesting }
    func inject(_ type: String, request: String = "", extra: [String: Any] = [:], token: UUID? = nil) throws {
        var event = extra.merging(["type": type, "agent": "claude", "requestId": request]) { _, new in new }
        if request.isEmpty { event.removeValue(forKey: "requestId") } // Match native session-owned event shape.
        store.receive(try JSONSerialization.data(withJSONObject: event), generation: try token ?? self.token())
    }
    func room(_ id: UUID) -> Conversation { store.savedConversation(id)! }
    func reply(_ request: String) -> Message? { room(sender).messages.first { $0.author == "Claude" && $0.requestId == request } }
    func input(_ request: String) -> Message? { room(sender).messages.first { $0.author == "Jason" && $0.requestId == request } }
    func bytes(_ id: UUID) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(room(id))
    }
    func close() async {
        store.completionHandler = nil
        store.disconnect()
        // Let any save-before-dispatch task observe cancellation, then drain the writer.
        await Task.yield()
        _ = await store.saveDurably()
        try? FileManager.default.removeItem(at: root)
    }
    func wait(_ label: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<500 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw nativeFailure("Fixture timeout: " + label)
    }
}


@main struct RoomWiringLeftoverTests {
    private struct Result: Codable {
        var scenario: String
        var check: String
        var passed: Bool
    }
    private static func bytes<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
    @MainActor static func main() async {
        setbuf(stdout, nil)
        var results: [Result] = [], currentScenario = ""
        func check(_ value: Bool, _ label: String) {
            results.append(Result(scenario: currentScenario, check: label, passed: value))
            print((value ? "PASS: " : "FAIL: ") + label)
        }
        func persisted(_ f: LeftoverFixture, _ id: UUID) throws -> Conversation {
            let workspace = try JSONWorkspacePersister.load(from: f.root.appendingPathComponent("workspace.json"))
            guard let room = workspace.conversations.first(where: { $0.id == id }) else { throw nativeFailure("Saved fixture room missing") }
            return room
        }
        // Assert TARGET both before saving and by re-reading the synthetic workspace.
        // A failure in either phase is recorded; target failures do not throw/skip.
        func expect(_ label: String, _ f: LeftoverFixture, _ predicate: (Conversation) -> Bool) async throws {
            check(predicate(f.room(f.sender)), label + " [model]")
            guard await f.store.saveDurably() else { throw nativeFailure("Synthetic durable save failed") }
            check(predicate(try persisted(f, f.sender)), label + " [disk]")
        }
        func scenario(_ category: String, hidden: Bool, senderIsA: Bool = true,
                      _ body: (LeftoverFixture, String) async throws -> Void) async {
            let direction = hidden ? (senderIsA ? "A behind B" : "B behind A") : "on-screen A control"
            currentScenario = category + " / " + direction
            print("SCENARIO: " + currentScenario)
            var fixture: LeftoverFixture?
            var setupComplete = false
            do {
                let f = try LeftoverFixture(senderIsA: senderIsA); fixture = f
                try await f.connect()
                let request = try await f.send()
                // Give the other room nonempty, distinguishable values in every field
                // at risk. Replacing/clearing a prior report is contamination too.
                _ = f.store.updateConversation(f.other) { room in
                    room.identities["claude"] = ProviderIdentity(id: "other-kept-" + room.id.uuidString, started: true, model: "Other model")
                    room.historyContext = ["claude": HistoryContextSnapshot(supplied: 2, total: 5, shortened: false, requestID: "other-report", capabilityHash: "other-capability", folderCount: 9)]
                    room.memoryDeliveries = [MemoryDelivery(requestID: "other-delivery", agent: "claude", outcome: "accepted", at: Date(timeIntervalSince1970: 1), manifest: MemoryManifest(extras: 99))]
                    // These are inert saved-message sentinels, not real live work in B.
                    // Transport failure must never finalize another room's entries.
                    room.messages.append(Message(author: "Claude", text: "Other queued sentinel", state: "queued", requestId: "other-queued"))
                    room.messages.append(Message(author: "Claude", text: "Other streaming sentinel", state: "streaming", requestId: "other-streaming"))
                }
                f.store.conversation.draft = "Sender's newer unsent draft"
                let senderComposer = f.store.conversation.draftAttachments
                if hidden { try f.showOtherThroughHooks() }
                else if !f.store.save() { throw nativeFailure("Control snapshot failed") }
                let visible = hidden ? f.other : f.sender
                check(f.store.conversation.id == visible && f.store.busy && !f.store.canChangeConversation && f.live.requests == [request],
                      "fixture retains exactly one held sender request and the unchanged product lock")
                let otherBefore = try f.bytes(f.other)
                let senderProject = f.room(f.sender).projectID!, otherProject = f.room(f.other).projectID!
                let projectsBefore = try bytes([f.store.savedProject(senderProject)!, f.store.savedProject(otherProject)!])
                setupComplete = true
                try await body(f, request)
                check(try f.bytes(f.other) == otherBefore, "other room is byte-for-byte unchanged [model]")
                check(f.store.conversation.id == visible, "event never changes which room is on screen")
                check(f.room(f.sender).draft == "Sender's newer unsent draft" && f.room(f.sender).draftAttachments == senderComposer,
                      "sender's unrelated composer text and files remain unchanged")
                guard await f.store.saveDurably() else { throw nativeFailure("Final fixture save failed") }
                check(try bytes(persisted(f, f.other)) == otherBefore, "other room is byte-for-byte unchanged [disk]")
                check(try bytes([f.store.savedProject(senderProject)!, f.store.savedProject(otherProject)!]) == projectsBefore,
                      "neither Project was changed by a room event")
                check(f.made.reduce(0) { $0 + $1.requests.count } == 1, "no extra send, retry or replay")
            } catch {
                check(false, (setupComplete ? "scenario error: " : "fixture setup error: ") + error.localizedDescription)
            }
            if let fixture { await fixture.close() }
        }
        for (hidden, senderIsA) in [(false, true), (true, true), (true, false)] {
            await scenario("transport failure", hidden: hidden, senderIsA: senderIsA) { f, request in
                f.live.eventHandler?(.replace("Sender partial reply"))
                // Additional sending/queued records make every branch observable.
                _ = f.store.updateConversation(f.sender) { room in
                    room.messages.append(Message(author: "Claude", text: "Sender queued", state: "queued", requestId: "sender-queued"))
                    room.messages.append(Message(author: "Jason", text: "Sender sending", state: "sending", requestId: "sender-sending"))
                }
                // NativeAgentEvent.disconnected ends one seat, not the room transport.
                // This room-level event exercises ConversationStore.transportFailed.
                try f.inject("disconnected")
                try await expect("only sender's pending messages get failure states and retain partial text", f) { room in
                    room.messages.first { $0.author == "Claude" && $0.requestId == request }?.state == "unconfirmed"
                    && room.messages.first { $0.author == "Claude" && $0.requestId == request }?.text == "Sender partial reply"
                    && room.messages.first { $0.requestId == "sender-queued" }?.state == "cancelled"
                    && room.messages.first { $0.requestId == "sender-sending" }?.state == "unconfirmed"
                    && room.messages.first { $0.author == "Jason" && $0.requestId == request }?.state == "sent"
                }
                check(!f.store.busy && !f.store.connecting, "room transport failure retires the held request")
            }
            await scenario("web inspection", hidden: hidden, senderIsA: senderIsA) { f, request in
                let successID = UUID().uuidString, failureID = UUID().uuidString
                // Synthetic payload bytes are only carried as an attachment, not rendered.
                let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jhV0AAAAASUVORK5CYII=")!
                try f.inject("webInspection", request: request, extra: ["inspectionId": successID, "screenshot": png.base64EncodedString(), "result": ["ok": true, "requestedURL": "https://synthetic.invalid/requested", "finalURL": "https://synthetic.invalid/final", "title": "Owning room synthetic page", "httpStatus": 200, "viewport": "desktop", "steps": [["step": 1, "ok": true, "matches": 1]], "blocked": ["Synthetic form not submitted"]]])
                try await expect("successful web result and screenshot land exactly once in sender", f) { room in
                    let messages = room.messages.filter { $0.requestId == successID && $0.author == "Web inspection" }
                    return messages.count == 1 && messages[0].state == "completed"
                        && messages[0].text.contains("Owning room synthetic page")
                        && messages[0].text.contains("Synthetic form not submitted")
                        && messages[0].attachments?.first?.data == png
                }
                try f.inject("webInspection", request: request, extra: ["inspectionId": failureID, "result": ["ok": false, "error": "Synthetic inspection refused"]])
                try await expect("failed web result also belongs to sender, without a screenshot", f) { room in
                    // Beta 17: a failed check has no card; its error is in the reply's Details.
                    let notes = room.messages.flatMap { $0.replyDetails?.notes ?? [] }.filter { $0.text.contains("Synthetic inspection refused") }
                    return notes.count == 1 && !room.messages.contains { $0.requestId == failureID }
                }
            }
            await scenario("context report", hidden: hidden, senderIsA: senderIsA) { f, request in
                try f.inject("context", request: request, extra: ["supplied": 7, "total": 19, "shortened": true, "capabilityHash": "sender-capability", "folderCount": 3, "components": ["history": 123, "memory": 45], "promptCharacters": 321, "imageAttachmentBytes": 17])
                try await expect("context metrics, request and capability metadata belong to sender", f) { room in
                    guard let report = room.historyContext?["claude"] else { return false }
                    return report.requestID == request && report.supplied == 7 && report.total == 19 && report.shortened
                        && report.capabilityHash == "sender-capability" && report.folderCount == 3
                        && report.components == ["history": 123, "memory": 45] && report.promptCharacters == 321 && report.imageAttachmentBytes == 17
                }
                try f.inject("context", request: request, extra: ["supplied": 8, "total": 20, "shortened": false, "capabilityHash": "sender-updated", "folderCount": 1])
                try await expect("later context replaces only sender's teammate report", f) { room in
                    let report = room.historyContext?["claude"]
                    return report?.requestID == request && report?.supplied == 8 && report?.total == 20 && report?.shortened == false && report?.capabilityHash == "sender-updated" && report?.folderCount == 1
                }
            }
            await scenario("memory delivery", hidden: hidden, senderIsA: senderIsA) { f, request in
                let manifest = MemoryManifest(notes: [UUID()], pages: [.init(id: UUID(), revision: 4)], omittedNotes: 2, extras: 3)
                for outcome in ["accepted", "failed"] {
                    try f.inject("memoryDelivery", request: request, extra: ["outcome": outcome, "manifest": manifest.json])
                }
                try await expect("accepted and failed memory-delivery records preserve sender's exact manifest", f) { room in
                    let deliveries = (room.memoryDeliveries ?? []).filter { $0.requestID == request && $0.manifest == manifest }
                    return deliveries.count == 2 && deliveries.map(\.outcome) == ["accepted", "failed"] && deliveries.allSatisfy { $0.agent == "claude" }
                }
            }
            await scenario("workspace receipt", hidden: hidden, senderIsA: senderIsA) { f, request in
                // The native workspaceReceipt emitter commonly omits requestId. Test
                // both that session-owned shape and an explicitly request-owned shape.
                for receiptRequest in ["", request] {
                    let id = UUID().uuidString.lowercased()
                    try f.inject("workspaceReceipt", request: receiptRequest, extra: ["receipt": ["id": id, "owner": "claude", "status": "running"], "text": "Synthetic sender workspace running"])
                    try await expect("running workspace receipt belongs to sender (requestId " + (receiptRequest.isEmpty ? "absent" : "present") + ")", f) { room in
                        let messages = room.messages.filter { $0.author == "Builder" && $0.requestId == id }
                        return messages.count == 1 && messages[0].state == "streaming" && messages[0].text == "Synthetic sender workspace running"
                    }
                    try f.inject("workspaceReceipt", request: receiptRequest, extra: ["receipt": ["id": id, "owner": "claude", "status": "review", "finishedAt": "2026-11-08T00:00:00Z"], "text": "Synthetic sender workspace final"])
                    try await expect("final workspace receipt updates sender's single entry (requestId " + (receiptRequest.isEmpty ? "absent" : "present") + ")", f) { room in
                        let messages = room.messages.filter { $0.author == "Builder" && $0.requestId == id }
                        return messages.count == 1 && messages[0].state == "completed" && messages[0].text == "Synthetic sender workspace final"
                    }
                }
            }
            await scenario("connection-event identity", hidden: hidden, senderIsA: senderIsA) { f, request in
                let identity = ProviderIdentity(id: "connection-owner-" + UUID().uuidString, started: true, model: "Synthetic owner model")
                // Intentionally NOT a standalone identity event: that path is already
                // wired. The identity nested inside connection is a distinct leftover.
                try f.inject("connection", extra: ["state": "connected", "message": "Synthetic connected identity", "identity": try nativeEncoded(identity)])
                try await expect("identity nested inside connection is saved in emitting session's room", f) { room in
                    let saved = room.identities["claude"]
                    return saved?.id == identity.id && saved?.started == true && saved?.model == identity.model
                }
                check(f.store.seats["claude"]?.state == "connected" && f.store.seats["claude"]?.model == identity.model,
                      "retained session seat accepts the connection metadata")
            }
        }
        let failures = results.filter { !$0.passed }.count
        print("RESULTS_JSON: " + String(decoding: try! JSONEncoder().encode(results), as: UTF8.self))
        print("RoomWiringLeftoverTests: \(results.count) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
