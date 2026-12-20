import Foundation
import AppKit

// Reviewer: Claude. TARGET acceptance gate for wiring Room* into ConversationStore.
// Run: swift Scripts/test.swift RoomWiringAcceptanceTests
// Fake transports, two synthetic rooms and two distinct Projects; no provider, installer,
// live library, Builder process, desktop action or audio is used.
//
// The public one-live-room lock MUST remain. Hidden active-room cases therefore use
// the store's own published `conversation` and updateConversation/save hooks to change
// only the on-screen model, keeping the sending session alive. This is intentionally
// NOT selectConversation (which parks/clears outgoing today), and is not a product flow.
// We test the STORE event path, never manually wire RoomWriteRouter/RoomCaptures to it.
// `receive(_:generation:)` injects room-level events not exposed by NativeAgentEvent
// (receipt, pre-dispatch rejection, and separated finished/settled). Its private token
// is read, never changed, through the store's test-only `sessionTokenForTesting` seam.
// Do not weaken these assertions to today's misrouting.

@MainActor private final class WiringTransport: NativeAgentTransport {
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

@MainActor private final class WiringFixture {
    let root: URL
    let store: ConversationStore
    let a: UUID, b: UUID
    let sender: UUID, other: UUID
    var made: [WiringTransport] { transports.values }
    private let transports: TransportBox
    private final class TransportBox { var values: [WiringTransport] = [] }
    private var sessionRoom: UUID?
    var live: WiringTransport {
        let id = store.savedConversation(sessionRoom ?? sender)?.identities["claude"]?.id
        return transports.values.last(where: { $0.identity?.id == id && !$0.closed }) ?? transports.values.last!
    }
    var signals: [String] = []

    init(senderIsA: Bool = true) throws {
        root = SilkwireTemporary.directory.resolvingSymlinksInPath()
            .appendingPathComponent("RoomWiringAcceptance-" + UUID().uuidString)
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
            let fake = WiringTransport(); box.values.append(fake); return fake
        }, environment: environment, workspaceSandbox: environment, sqlite: false)
        guard store.storageError == nil else { throw nativeFailure(store.storageError!) }
        store.completionHandler = { [weak self] title in self?.signals.append(title) }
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
        let event = extra.merging(["type": type, "agent": "claude", "requestId": request]) { _, new in new }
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

@main struct RoomWiringAcceptanceTests {
    @MainActor static func main() async {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS: " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        // Each scenario gets a fresh store. A failed target check never prevents later
        // events/checks from running; setup errors count as failures, never as skips.
        func scenario(_ label: String, senderIsA: Bool = true, _ body: (WiringFixture) async throws -> Void) async {
            print("SCENARIO: " + label)
            var fixture: WiringFixture?
            do {
                let f = try WiringFixture(senderIsA: senderIsA); fixture = f
                try await f.connect()
                try await body(f)
            } catch { check(false, label + " fixture error: " + error.localizedDescription) }
            if let fixture { await fixture.close() }
        }

        // Stage 0: ordinary idle switch, warm resume, and the unchanged product lock.
        await scenario("Stage 0 idle switch and resume") { f in
            let original = f.live, identity = f.room(f.sender).identities["claude"]?.id
            let originalBytes = try f.bytes(f.sender)
            check(f.select(f.other), "idle switch A → B succeeds")
            try await f.wait("B ready") { !f.store.connecting && !f.store.connectionsLoading }
            let second = f.live
            check(second !== original && !original.closed, "idle A remains warm; B has its own fake transport")
            check(f.room(f.other).identities["claude"]?.id != identity, "A and B have independent provider identities")
            // Account inspection may construct extra, non-connected fakes. Compare
            // against the count at return, not an assumed total of two constructions.
            let beforeResume = f.made.count
            check(f.select(f.sender), "idle return B → A succeeds")
            check(f.made.count == beforeResume && !original.closed && f.live === original && f.room(f.sender).identities["claude"]?.id == identity,
                  "warm resume reuses A's session without reconnect or replay")
            check(try f.bytes(f.sender) == originalBytes && f.made.allSatisfy { $0.requests.isEmpty },
                  "idle switch/resume preserves A and sends nothing")
            for flag in ["connecting", "builder"] {
                if flag == "connecting" { f.store.connecting = true } else { f.store.builderRunning = true }
                check(!f.store.canChangeConversation && !f.select(f.other) && !f.store.newConversation(reconnect: false),
                      "one-live-room lock holds while " + flag)
                f.store.connecting = false; f.store.builderRunning = false
            }
            _ = try await f.send()
            let before = f.made.count
            check(!f.store.canChangeConversation && !f.select(f.other) && !f.store.newConversation(reconnect: false),
                  "one-live-room lock holds during a real held request")
            check(f.store.conversation.id == f.sender && f.made.count == before && f.made.dropFirst().allSatisfy { $0.requests.isEmpty },
                  "blocked switch cannot dispatch or reconnect B")
            let bBeforeStop = try f.bytes(f.other)
            f.store.stop()
            try await f.wait("on-screen Stop") { original.stops == 1 && !f.store.busy }
            check(original.stops == 1 && second.stops == 0 && !second.closed && f.store.conversation.messages.last(where: { $0.author == "Claude" })?.state == "interrupted",
                  "on-screen control: Stop ends A only, leaving warm B transport alone")
            check(try f.bytes(f.other) == bBeforeStop && f.signals.isEmpty,
                  "on-screen control: Stop leaves B's saved room unchanged and never chimes")
        }

        // Same-room control proves the fake and each store event seam work before
        // exercising both A→B and B→A. Neither direction may be special-cased.
        for hidden in [false, true] {
            for senderIsA in (hidden ? [true, false] : [true]) {
                let label = hidden ? (senderIsA ? "A behind B" : "B behind A") : "on-screen control"
                await scenario("reply lifecycle " + label, senderIsA: senderIsA) { f in
                    let request = try await f.send()
                    check(f.input(request)?.state == "sent", label + ": acceptance records sender's input")
                    if hidden { try f.showOtherThroughHooks() }
                    let otherBefore = try f.bytes(f.other)
                    f.live.eventHandler?(.delta("first")) // NativeRoom emits initial replace.
                    f.live.eventHandler?(.delta(" + delta")) // Then a real delta.
                    try await Task.sleep(for: .milliseconds(350))
                    check(f.reply(request)?.text == "first + delta", label + ": delta flush writes sender's reply")
                    check(try f.bytes(f.other) == otherBefore, label + ": deltas leave other room unchanged")
                    f.live.eventHandler?(.replace("replacement"))
                    check(f.reply(request)?.text == "replacement", label + ": replace writes sender's reply")
                    f.live.eventHandler?(.delta(" + tail"))
                    try f.inject("finished", request: request, extra: ["status": "completed"])
                    check(f.reply(request)?.text == "replacement + tail" && f.reply(request)?.state == "completed",
                          label + ": finished drains tail and completes sender's reply")
                    try f.inject("settled", request: request)
                    check(!f.store.busy && f.input(request)?.state == "sent" && f.reply(request)?.state == "completed",
                          label + ": settled retires sender's accepted request")
                    check(f.signals == [f.room(f.sender).title], label + ": chime callback names sender exactly once")
                    check(f.room(f.sender).unread == (hidden || !NSApplication.shared.isActive),
                          label + ": unread belongs to sender (hidden is unread even if app active)")
                    check(try f.bytes(f.other) == otherBefore, label + ": lifecycle and finish signals leave other room unchanged")
                    try f.inject("settled", request: request)
                    check(f.signals.count == 1, label + ": duplicate settle never chimes twice")
                }
            }
        }

        await scenario("on-screen capture, receipt, recovery and rejection controls") { f in
            let project = f.room(f.sender).projectID!
            let request = try await f.send()
            f.live.eventHandler?(.replace("Control answer.\n<<REMEMBER {\"kind\":\"decision\",\"text\":\"Control note\"}>>\n<<ASK_JASON {\"question\":\"Control question?\",\"choices\":[\"Yes\",\"No\"]}>>"))
            f.live.eventHandler?(.finished(status: "completed", message: nil))
            check(f.reply(request)?.text == "Control answer." && f.reply(request)?.ask?.question == "Control question?" &&
                  f.store.savedProject(project)?.memory?.contains { $0.text == "Control note" } == true,
                  "on-screen control: native finish captures valid ask and memory")
            let receipt = UUID().uuidString
            try f.inject("workspaceReceipt", extra: ["receipt": ["id": receipt, "status": "running"], "text": "control running"])
            try f.inject("workspaceReceipt", extra: ["receipt": ["id": receipt, "status": "review", "finishedAt": "synthetic"], "text": "control final"])
            check(f.room(f.sender).messages.first { $0.requestId == receipt }?.text == "control final" && f.room(f.sender).messages.first { $0.requestId == receipt }?.state == "completed",
                  "on-screen control: receipt progress and final update one entry")
            _ = f.store.updateConversation(f.sender) { $0.messages.append(Message(author: "Claude", text: "partial", state: "unconfirmed", requestId: "control-recovery")) }
            f.live.eventHandler?(.recovery(requestID: "control-recovery", status: "completed", text: "Recovered control"))
            check(f.reply("control-recovery")?.state == "completed" && f.reply("control-recovery")?.text == "Recovered control",
                  "on-screen control: recovery updates original without resending")
            f.store.conversation.draft = "control rejected"
            f.store.conversation.draftAttachments = [Attachment(name: "control.txt", mimeType: "text/plain", data: Data("control file".utf8))]
            let attachments = f.store.conversation.draftAttachments
            f.store.send()
            guard let rejected = f.store.conversation.messages.last(where: { $0.author == "Jason" })?.requestId else { throw nativeFailure("Control rejection missing") }
            try f.inject("rejected", request: rejected, extra: ["message": "synthetic control rejection"])
            check(f.input(rejected)?.state == "failed" && f.reply(rejected)?.state == "cancelled" && f.room(f.sender).draft == "control rejected" && f.room(f.sender).draftAttachments == attachments,
                  "on-screen control: rejection restores its own draft and files")
        }

        for senderIsA in [true, false] {
            let label = senderIsA ? "A behind B" : "B behind A"
            await scenario("acceptance " + label, senderIsA: senderIsA) { f in
                // Split acceptance from dispatch with the same room-level receive hook
                // used for rejection, before the save task gets actor time.
                f.store.send()
                guard let request = f.store.conversation.messages.last(where: { $0.author == "Jason" })?.requestId else { throw nativeFailure("No acceptance request") }
                f.store.conversation.draft = "new sender draft"
                try f.showOtherThroughHooks()
                let before = try f.bytes(f.other)
                try f.inject("accepted", request: request)
                check(f.input(request)?.state == "sent", label + ": late acceptance writes sender's input")
                check(f.room(f.sender).draft == "new sender draft" && f.room(f.sender).draftAttachments.isEmpty,
                      label + ": acceptance preserves sender's newer composer revision")
                check(try f.bytes(f.other) == before, label + ": acceptance leaves other room and composer unchanged")
            }
            await scenario("provider identity " + label, senderIsA: senderIsA) { f in
                try f.showOtherThroughHooks()
                let before = try f.bytes(f.other)
                f.live.eventHandler?(.identity(ProviderIdentity(id: "sender-session-rotated", started: true)))
                check(f.room(f.sender).identities["claude"]?.id == "sender-session-rotated", label + ": provider identity belongs to emitting session's room")
                check(try f.bytes(f.other) == before, label + ": provider identity never contaminates on-screen room")
            }
            await scenario("receipt " + label, senderIsA: senderIsA) { f in
                let request = try await f.send(), receipt = UUID().uuidString.lowercased()
                try f.showOtherThroughHooks()
                let before = try f.bytes(f.other)
                try f.inject("workspaceReceipt", request: request, extra: ["receipt": ["id": receipt, "status": "running"], "text": "Synthetic running receipt"])
                check(f.room(f.sender).messages.contains { $0.author == "Builder" && $0.requestId == receipt && $0.state == "streaming" },
                      label + ": running receipt lands in sender")
                try f.inject("workspaceReceipt", request: request, extra: ["receipt": ["id": receipt, "status": "review", "finishedAt": "2026-11-08T00:00:00Z"], "text": "Synthetic final receipt"])
                check(f.room(f.sender).messages.filter { $0.requestId == receipt }.count == 1 && f.room(f.sender).messages.first { $0.requestId == receipt }?.text == "Synthetic final receipt" && f.room(f.sender).messages.first { $0.requestId == receipt }?.state == "completed",
                      label + ": final receipt updates sender's existing entry once")
                check(try f.bytes(f.other) == before, label + ": receipts never append to on-screen room")
            }
            await scenario("recovery and captures " + label, senderIsA: senderIsA) { f in
                let request = "synthetic-recovery"
                _ = f.store.updateConversation(f.sender) { room in
                    room.messages.append(Message(author: "Claude", text: "partial", state: "unconfirmed", requestId: request))
                }
                let project = f.room(f.sender).projectID!, otherProject = f.room(f.other).projectID!
                try f.showOtherThroughHooks()
                let before = try f.bytes(f.other), otherMemory = f.store.savedProject(otherProject)?.memory ?? []
                let text = "Recovered original.\n<<REMEMBER {\"kind\":\"decision\",\"text\":\"Recovery belongs to sender\"}>>\n<<ASK_JASON {\"question\":\"Recover sender?\",\"choices\":[\"Yes\",\"No\"]}>>"
                f.live.eventHandler?(.recovery(requestID: request, status: "completed", text: text))
                check(f.reply(request)?.state == "completed" && f.reply(request)?.text == "Recovered original.", label + ": recovery updates sender and extracts controls")
                check(f.reply(request)?.ask?.question == "Recover sender?", label + ": recovery captures ask in sender")
                check(f.store.savedProject(project)?.memory?.contains { $0.text == "Recovery belongs to sender" } == true,
                      label + ": recovery captures memory in sender's Project")
                check(try f.bytes(f.other) == before && (f.store.savedProject(otherProject)?.memory ?? []) == otherMemory,
                      label + ": recovery leaves other room and Project unchanged")
                check(f.made.allSatisfy { $0.requests.isEmpty }, label + ": recovery never resends")
            }
            await scenario("finished captures " + label, senderIsA: senderIsA) { f in
                let request = try await f.send(), project = f.room(f.sender).projectID!
                try f.showOtherThroughHooks()
                let before = try f.bytes(f.other)
                f.live.eventHandler?(.replace("Sender answer.\n<<REMEMBER {\"kind\":\"decision\",\"text\":\"Finished belongs to sender\"}>>\n<<ASK_JASON {\"question\":\"Ship sender?\",\"choices\":[\"Yes\",\"No\"]}>>"))
                f.live.eventHandler?(.finished(status: "completed", message: nil))
                check(f.reply(request)?.state == "completed" && f.reply(request)?.text == "Sender answer.", label + ": native finish captures sender's clean reply")
                check(f.reply(request)?.ask?.question == "Ship sender?", label + ": finished ask belongs to sender")
                check(f.store.savedProject(project)?.memory?.contains { $0.text == "Finished belongs to sender" } == true,
                      label + ": finished memory belongs to sender's Project")
                check(try f.bytes(f.other) == before && (f.store.savedProject(f.room(f.other).projectID!)?.memory ?? []).isEmpty,
                      label + ": finished captures leave other room and Project unchanged")
            }
            await scenario("pre-dispatch rejection " + label, senderIsA: senderIsA) { f in
                let draft = f.room(f.sender).draft, attachments = f.room(f.sender).draftAttachments
                // No await after send: its asynchronous durable-save task cannot dispatch
                // before this synthetic room-level rejection. NativeAgentEvent has no rejected.
                f.store.send()
                guard let request = f.store.conversation.messages.last(where: { $0.author == "Jason" })?.requestId else { throw nativeFailure("No rejection fixture request") }
                f.store.conversation.draft = "new sender draft"
                try f.showOtherThroughHooks()
                let before = try f.bytes(f.other)
                try f.inject("rejected", request: request, extra: ["message": "Synthetic pre-dispatch rejection"])
                check(f.input(request)?.state == "failed" && f.reply(request)?.state == "cancelled", label + ": rejection marks sender's input/reply only")
                check(f.room(f.sender).draft == draft + "\n\nnew sender draft" && f.room(f.sender).draftAttachments == attachments,
                      label + ": rejection restores text and attachments ahead of sender's newer draft")
                check(try f.bytes(f.other) == before, label + ": rejection never restores into on-screen composer")
                await Task.yield()
                check(!f.store.busy && f.made.allSatisfy { $0.requests.isEmpty }, label + ": rejected request retires without dispatch or retry")
            }
            await scenario("Stop " + label, senderIsA: senderIsA) { f in
                let request = try await f.send()
                f.live.eventHandler?(.replace("partial before Stop"))
                try f.showOtherThroughHooks()
                let before = try f.bytes(f.other)
                // Existing stop() addresses the retained sending session. The screen is
                // changed only via the published hook above; no per-room Stop API exists yet.
                f.store.stop()
                try await f.wait("fake Stop") { f.live.stops == 1 && !f.store.busy }
                check(f.reply(request)?.state == "interrupted" && f.reply(request)?.text == "partial before Stop",
                      label + ": Stop finalizes sender and preserves pre-Stop text")
                check(f.live.stops == 1 && f.made.filter { $0 !== f.live }.allSatisfy { $0.stops == 0 },
                      label + ": Stop reaches only sending transport")
                check(try f.bytes(f.other) == before && f.signals.isEmpty, label + ": Stop leaves other room unchanged and never chimes")
            }
        }

        await scenario("old session fences, B still live") { f in
            let oldToken = try f.token()
            let oldHandler = f.live.eventHandler
            f.store.disconnect()
            check(f.select(f.other), "old-session fixture switches to B")
            try await f.wait("B connected") { !f.store.connecting && !f.store.connectionsLoading }
            let request = try await f.send()
            f.live.eventHandler?(.replace("B live reply"))
            let aBefore = try f.bytes(f.sender), bBefore = try f.bytes(f.other)
            let identity = f.room(f.other).identities["claude"]?.id
            let status = f.store.status, revision = f.store.transcriptRevision
            let seatState = f.store.seats["claude"]?.state, activity = f.store.seats["claude"]?.activity
            let stale: [(String, [String: Any])] = [
                ("delta", ["text": "OLD"]), ("replace", ["text": "OLD"]),
                ("started", [:]), ("activity", ["message": "OLD"]), ("waiting", [:]),
                ("finished", ["status": "completed"]), ("settled", [:]), ("accepted", [:]),
                ("rejected", ["message": "OLD"]), ("recovery", ["status": "completed", "text": "OLD"]),
                ("identity", ["identity": ["id": "OLD", "started": true]]),
                ("connection", ["state": "disconnected"]), ("disconnected", [:]), ("ready", [:]),
                // Unknown receipt IDs from retired sessions must never append. Existing
                // final receipts have a deliberate settleRetiredReceipt exception in store.
                ("workspaceReceipt", ["receipt": ["id": UUID().uuidString, "status": "review", "finishedAt": "synthetic"], "text": "OLD"])
            ]
            for (type, extra) in stale {
                // Deliberately name B's current request to prove generation fencing wins
                // even when a stale event happens to name a valid new request.
                try f.inject(type, request: request, extra: extra, token: oldToken)
                check(try f.bytes(f.sender) == aBefore && f.bytes(f.other) == bBefore && f.store.busy && f.signals.isEmpty &&
                      f.store.status == status && f.store.transcriptRevision == revision && !f.store.connecting && !f.store.stopping &&
                      f.store.seats["claude"]?.state == seatState && f.store.seats["claude"]?.activity == activity && !f.live.closed,
                      "old session " + type + " is dropped without touching A or live B")
            }
            oldHandler?(.identity(ProviderIdentity(id: "LATE CALLBACK", started: true)))
            check(f.room(f.other).identities["claude"]?.id == identity && !f.live.closed,
                  "retained old transport callback cannot change B's identity or close its session")
            f.live.eventHandler?(.delta(" + healthy"))
            f.live.eventHandler?(.finished(status: "completed", message: nil))
            check(f.room(f.other).messages.first { $0.requestId == request && $0.author == "Claude" }?.text == "B live reply + healthy" && !f.store.busy,
                  "B still completes normally after stale events")
            check(f.signals == [f.room(f.other).title], "only B's real finish chimes after stale events")
        }
        print("RoomWiringAcceptanceTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
