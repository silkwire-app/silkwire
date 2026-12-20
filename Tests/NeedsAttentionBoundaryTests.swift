import Foundation
import AppKit

// Real store, room sessions, persistence queue and NativeRoom; fake provider boundary only.
@MainActor private final class BoundaryTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var requests: [String] = []
    var failNext = false
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "boundary-fake-" + UUID().uuidString, started: false)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        requests.append(requestID)
        if failNext { failNext = false; throw nativeFailure("Synthetic provider error") }
        eventHandler?(.delta("Synthetic held reply"))
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: "Synthetic Stop")) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fake provider only") }
    func finish(_ text: String = "A fresh idea") {
        eventHandler?(.replace(text)); eventHandler?(.finished(status: "completed", message: nil))
    }
}

private final class BoundarySaveGate: WorkspacePersister, @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    let base: WorkspacePersister, roomID: UUID
    let fails: Bool
    private var held = false
    private let lock = NSLock()
    private var failed: [UInt64] = []
    var failedRevisions: [UInt64] { lock.lock(); defer { lock.unlock() }; return failed }
    init(base: WorkspacePersister, room: UUID, fails: Bool) { self.base = base; roomID = room; self.fails = fails }
    func persist(_ workspace: ConversationWorkspace, revision: UInt64) throws {
        let room = workspace.conversations.first { $0.id == roomID }
        let invitation = room?.messages.lastIndex { $0.author == "Silkwire" && $0.detail == "Chime-in" && $0.state == "sending" }
        if let invitation {
            if !held {
                held = true; entered.signal()
                guard release.wait(timeout: .now() + 15) == .success else { throw nativeFailure("Fixture save gate timed out") }
            }
            // Every old-only snapshot fails, including the dispatch's awaited save. A newer
            // snapshot may persist, so this also tests preservation across an overlapping Send.
            if fails, room!.messages.dropFirst(invitation + 1).allSatisfy({ $0.author != "Jason" }) {
                lock.lock(); failed.append(revision); lock.unlock()
                throw nativeFailure("Synthetic invitation storage failure")
            }
        }
        try base.persist(workspace, revision: revision)
    }
}

@MainActor private final class BoundaryFixture {
    let root: URL, store: ConversationStore
    let a: UUID, b: UUID
    final class Box { var transports: [String: BoundaryTransport] = [:] }
    let box: Box
    var gate: BoundarySaveGate?
    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("NeedsAttentionBoundary-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var project = Project(); project.name = "Synthetic shared Project"; project.participants = ["claude", "codex"]
        var roomA = Conversation(); roomA.title = "Primary A"; roomA.projectID = project.id; roomA.conversationRounds = 2
        var roomB = Conversation(); roomB.title = "Other column B"; roomB.projectID = project.id; roomB.conversationRounds = 2
        a = roomA.id; b = roomB.id
        var workspace = ConversationWorkspace(activeID: a, conversations: [roomA, roomB], projects: [project]); workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let box = Box(); self.box = box
        let environment = WorkspaceEnvironment(staging: true, library: root)
        store = ConversationStore(directory: root, transportFactory: { agent, room in
            let t = BoundaryTransport(); box.transports[room + "/" + agent] = t; return t
        }, environment: environment, workspaceSandbox: environment, sqlite: false)
        guard store.storageError == nil else { throw nativeFailure(store.storageError!) }
        store.completionHandler = { _ in }; store.setBackgroundRoom(true)
        store.setOpenFloor(true); store.setReadFirst(false)
    }
    func wait(_ label: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<600 { if predicate() { return }; try await Task.sleep(for: .milliseconds(10)) }
        throw nativeFailure("Fixture timed out: " + label)
    }
    func settle() async { try? await Task.sleep(for: .milliseconds(150)) }
    func open() async throws {
        store.connect(); try await wait("A ready") { !self.store.connecting }
        store.showPanes([b])
        try await wait("B ready") { self.store.paneStates[self.b].map { !$0.connecting && self.room(self.b).identities.count == 2 } == true }
    }
    func room(_ id: UUID) -> Conversation { store.savedConversation(id)! }
    func transport(_ agent: String, _ id: UUID) throws -> BoundaryTransport {
        guard let t = box.transports[id.uuidString.lowercased() + "/" + agent] else { throw nativeFailure("Missing fake transport") }
        return t
    }
    @discardableResult func send(_ id: UUID, _ text: String) throws -> String {
        guard store.inRoom(id, { store.conversation.draft = text; return store.canSend }) == true else { throw nativeFailure("Send unavailable") }
        store.send(in: id)
        guard let request = room(id).messages.last(where: { $0.author == "Jason" && $0.text == text })?.requestId else { throw nativeFailure("Send did not reserve a real input") }
        return request
    }
    func firstRound() async throws -> String {
        let request = try send(b, "Original B question")
        try await wait("both original sends") { try! ["claude", "codex"].allSatisfy { try self.transport($0, self.b).requests.contains(request) } }
        return request
    }
    func holdInvitation(fails: Bool = false, ask: Bool = false) async throws -> String {
        let g = BoundarySaveGate(base: JSONWorkspacePersister(target: root.appendingPathComponent("workspace.json"), writer: { try $0.write(to: $1, options: .atomic) }), room: b, fails: fails)
        gate = g; store.persisterOverride = g
        try transport("claude", b).finish(ask ? "A point. <<ASK_TEAMMATE {\"to\":\"codex\",\"question\":\"Can you check this?\"}>>" : "Claude's idea. @Codex, please comment.")
        if ask {
            await settle()
            guard room(b).rounds?.unanswered.contains(where: { $0.to == "codex" }) == true,
                  !room(b).messages.contains(where: { $0.state == "skipped" }) else { throw nativeFailure("Peer question not recorded during running round") }
        }
        try transport("codex", b).finish("Codex's new point")
        try await wait("invitation save entered") { g.entered.wait(timeout: .now()) == .success }
        guard let request = room(b).messages.last(where: { $0.author == "Silkwire" && $0.detail == ConversationStore.chimeInDetail && $0.state == "sending" })?.requestId else { throw nativeFailure("Missing held invitation") }
        return request
    }
    func messages(_ request: String) -> [Message] { room(b).messages.filter { $0.requestId == request } }
    func wasSent(_ request: String) -> Bool { box.transports.values.contains { $0.requests.contains(request) } }
    func hasSkip(_ id: UUID) -> Bool { room(id).messages.contains { $0.state == "skipped" || ($0.detail ?? "").contains("you sent a new message") } }
    func release() { gate?.release.signal() }
    func terminal(_ request: String) async throws {
        try await wait("invitation terminal") { self.messages(request).contains { $0.author == "Silkwire" && !["sending", "sent"].contains($0.state) } || self.messages(request).contains { $0.author != "Silkwire" && ["streaming", "failed", "interrupted"].contains($0.state) } }
        await settle()
    }
    func evidence(_ label: String, _ request: String) {
        print("EVIDENCE " + label + " primary=" + store.conversation.id.uuidString + " invitationDispatched=\(wasSent(request)) " + messages(request).map { "\($0.author):\($0.state):\($0.detail ?? "")" }.joined(separator: " | "))
    }
    func close() async {
        release(); store.persisterOverride = nil
        store.completionHandler = nil; store.shutdown(); _ = await store.saveDurably()
    }
}

@main struct NeedsAttentionBoundaryTests {
    @MainActor static func main() async {
        setbuf(stdout, nil); _ = NSApplication.shared // No window is created, ordered or activated.
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1; if !value { failures += 1 }; print((value ? "PASS " : "FAIL ") + label)
        }
        func scenario(_ label: String, _ run: (BoundaryFixture) async throws -> Void) async {
            do {
                let f = try BoundaryFixture()
                do { try await f.open(); try await run(f) }
                catch { check(false, label + ": " + error.localizedDescription) }
                await f.close()
            } catch { check(false, label + " setup: " + error.localizedDescription) }
        }
        await scenario("same-room other-column Send") { f in
            let original = try await f.firstRound(); let invitation = try await f.holdInvitation()
            let newer = try f.send(f.b, "Newer B message from other column")
            f.release(); try await f.terminal(invitation); f.evidence("same-room Send", invitation)
            check(f.store.conversation.id == f.a && f.store.paneRooms.contains(f.b), "Send exercised B's column while A remained primary")
            check(f.room(f.b).rounds?.messageID == newer && newer != original && !f.wasSent(invitation), "same-room newer input replaces budget; old invitation never dispatched")
            check(f.messages(invitation).allSatisfy { $0.state == "skipped" && $0.detail == "Skipped – you sent a new message" }, "only superseded same-room invitation receives grey note")
        }
        await scenario("different-room Send") { f in
            let original = try await f.firstRound(); let invitation = try await f.holdInvitation()
            let other = try f.send(f.a, "Newer A message, same Project")
            f.release(); try await f.terminal(invitation); f.evidence("different-room Send", invitation)
            check(f.wasSent(invitation) && f.room(f.b).rounds?.messageID == original, "newer Send in A does not replace B's invitation or budget")
            check(!f.hasSkip(f.b) && !f.hasSkip(f.a) && f.room(f.a).messages.contains { $0.requestId == other }, "different-room Send has no skipped label in either room")
        }
        await scenario("Max rounds change while saving") { f in
            _ = try await f.firstRound(); let invitation = try await f.holdInvitation()
            let rounds = f.room(f.b).rounds; let inputs = f.room(f.b).messages.filter { $0.author == "Jason" }.count
            f.store.setConversationRounds(1, room: f.b)
            check(f.room(f.b).rounds == rounds, "Max rounds changes do not alter the saving invitation")
            f.release(); try await f.terminal(invitation); f.evidence("Max rounds saving", invitation)
            check(f.wasSent(invitation) && !f.hasSkip(f.b) && f.room(f.b).messages.filter { $0.author == "Jason" }.count == inputs, "Changing Max rounds does not impersonate a newer Send")
        }
        await scenario("Max rounds change while running") { f in
            _ = try await f.firstRound(); let invitation = try await f.holdInvitation(); f.release(); try await f.terminal(invitation)
            let rounds = f.room(f.b).rounds; let messages = f.room(f.b).messages
            f.store.setConversationRounds(1, room: f.b); await f.settle(); f.evidence("Max rounds running", invitation)
            check(f.room(f.b).rounds == rounds && f.room(f.b).messages == messages && !f.hasSkip(f.b), "Max rounds changes apply to the next message")
        }
        await scenario("peer asks peer mid-round") { f in
            let original = try await f.firstRound(); let invitation = try await f.holdInvitation(ask: true)
            f.release(); try await f.terminal(invitation); f.evidence("peer ask", invitation)
            check(f.wasSent(invitation) && f.room(f.b).rounds?.messageID == original && !f.hasSkip(f.b), "peer question preserves the original round, dispatches invitation, never says Jason sent newer")
            check(f.room(f.b).messages.filter { $0.author == "Jason" }.count == 1 && f.room(f.b).messages.contains { $0.text.contains("asked Codex: “Can you check this?”") }, "real ASK_TEAMMATE marker was captured without fabricating human input")
        }
        await scenario("Stop while saving") { f in
            _ = try await f.firstRound(); let invitation = try await f.holdInvitation()
            f.store.inRoom(f.b) { f.store.stop() }; f.release(); try await f.terminal(invitation); f.evidence("Stop saving", invitation)
            check(!f.wasSent(invitation) && !f.hasSkip(f.b) && f.messages(invitation).first?.state == "failed" && f.messages(invitation).contains { $0.state == "cancelled" }, "saving Stop retains failed/cancelled labels, not newer-message note")
        }
        await scenario("Stop while running") { f in
            _ = try await f.firstRound(); let invitation = try await f.holdInvitation(); f.release(); try await f.terminal(invitation)
            f.store.inRoom(f.b) { f.store.stop() }
            try await f.wait("running Stop settled") { f.messages(invitation).contains { $0.state == "interrupted" } }; f.evidence("Stop running", invitation)
            check(!f.hasSkip(f.b) && f.messages(invitation).contains { $0.state == "interrupted" }, "running Stop retains Stopped/interrupted label")
        }
        await scenario("provider error") { f in
            _ = try await f.firstRound(); let invitation = try await f.holdInvitation()
            for t in f.box.transports.values { t.failNext = true }
            f.release(); try await f.wait("provider failed") { f.messages(invitation).contains { $0.author != "Silkwire" && $0.state == "failed" } }; f.evidence("provider error", invitation)
            check(f.wasSent(invitation) && !f.hasSkip(f.b) && f.messages(invitation).contains { $0.state == "failed" && ($0.detail ?? "").contains("Synthetic provider error") }, "actual fake-provider throw retains Needs attention/failed")
        }
        for newer in [false, true] {
            await scenario(newer ? "newer Send plus storage failure" : "storage failure") { f in
                _ = try await f.firstRound(); let invitation = try await f.holdInvitation(fails: true)
                let newerText = "Newer B message overlapping failed invitation save"
                let newerRequest = newer ? try f.send(f.b, newerText) : nil
                f.release(); try await f.wait("old invitation failed") { f.messages(invitation).first?.state == "failed" }
                if let newerRequest { try await f.wait("newer input settled") { f.room(f.b).messages.contains { $0.requestId == newerRequest && $0.author == "Jason" && $0.state != "sending" } } }
                await f.settle(); f.evidence(newer ? "newer+storage failure" : "storage failure", invitation)
                check(!f.wasSent(invitation) && !f.hasSkip(f.b) && f.messages(invitation).first?.state == "failed" && f.messages(invitation).first?.detail?.contains("could not be saved") == true && f.store.storageError != nil && !(f.gate?.failedRevisions.isEmpty ?? true), "storage failure remains visible and obsolete invitation never dispatches, newer=\(newer)")
                if let newerRequest {
                    check(f.room(f.b).messages.contains { $0.author == "Jason" && $0.requestId == newerRequest && $0.text == newerText }, "overlapping newer input remains in its original room")
                    // The storage fence may stop the newer dispatch. Recovery must preserve its
                    // words durably, not require success through a deliberately failing disk.
                    f.store.persisterOverride = nil; f.store.storageError = nil
                    check(await f.store.saveDurably(), "recovered fixture persists newer message and visible old failure")
                    let disk = try JSONDecoder().decode(ConversationWorkspace.self, from: Data(contentsOf: f.root.appendingPathComponent("workspace.json")))
                    let b = disk.conversations.first { $0.id == f.b }!
                    check(b.messages.contains { $0.requestId == newerRequest && $0.text == newerText } && b.messages.contains { $0.requestId == invitation && $0.state == "failed" } && !f.wasSent(invitation), "disk round-trip preserves newer input and old failure; no obsolete replay")
                }
            }
        }
        print("NeedsAttentionBoundaryTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
