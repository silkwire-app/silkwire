import Foundation

// A note Jason forgets while a turn is running must not reach the teammates who have
// not spoken yet, nor be claimed in their delivery record. Synthetic library only.
@MainActor final class HeldTransport: NativeAgentTransport {
    static var held: HeldTransport?
    static var sends: [(text: String, request: String)] = []
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [String] = []
    let agent: String
    init(_ agent: String) { self.agent = agent }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text)
        Self.sends.append((text, requestID))
        if Self.held == nil { Self.held = self; return }
        release()
    }
    func release() {
        let target = ["eve": "claude", "claude": "codex", "codex": "eve"][agent].flatMap { names[$0] }
        let handoff = prompts.count == 1 ? target.map { " @\($0), please add your view." } ?? "" : ""
        eventHandler?(.delta("Fixture answer" + handoff))
        eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

@main struct MemoryForgetInFlightTests {
    static var failures = 0
    static func check(_ pass: Bool, _ label: String) {
        if !pass { failures += 1 }
        print((pass ? "PASS " : "FAIL ") + label)
    }
    @MainActor static func wait(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<800 { if condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        fatalError("Timed out: " + what)
    }
    /// One send per step: the first asks for a Project read, so the room sends a follow-up.
    @MainActor final class FollowUpTransport: NativeAgentTransport {
        var eventHandler: ((NativeAgentEvent) -> Void)?
        var identity: ProviderIdentity?
        var sends = 0
        let failFollowUp: Bool
        init(failFollowUp: Bool) { self.failFollowUp = failFollowUp }
        func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
            let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
        }
        func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
            sends += 1
            if sends == 1 { eventHandler?(.delta("<<READ_PROJECT {\"action\":\"list\",\"folderId\":\"source\",\"path\":\"\"}>>")); eventHandler?(.finished(status: "completed", message: nil)); return }
            if failFollowUp { throw nativeFailure("Fixture follow-up failure") }
            eventHandler?(.delta("Fixture answer")); eventHandler?(.finished(status: "completed", message: nil))
        }
        func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
        func stopPrevious() async throws {}
        func close() {}
        func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
    }
    @MainActor static func outcomes(_ stage: WorkspaceEnvironment, failFollowUp: Bool) async -> (records: [String], sends: Int) {
        let source = stage.sources.appendingPathComponent("fixture")
        try? FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        var events: [[String: Any]] = []
        var transport: FollowUpTransport?
        let room = NativeRoom(emit: { events.append($0) }, factory: { _, _ in let value = FollowUpTransport(failFollowUp: failFollowUp); transport = value; return value }, trustedStorage: stage.library.appendingPathComponent("Team Workspaces"), trustedSandbox: stage)
        await room.dispatch(["action": "connect", "conversationID": UUID().uuidString.lowercased(), "participants": ["codex"], "projectBrief": "Synthetic Project.", "projectFolders": [["id": "source", "name": "Staging source", "root": source.path]]])
        let request = UUID().uuidString
        await room.dispatch(["action": "send", "requestId": request, "text": "Look around", "targets": ["codex"], "projectMemory": "- [decision] Fixture note", "projectMemoryManifest": MemoryManifest(notes: [UUID()]).json])
        for _ in 0..<800 {
            if events.contains(where: { $0["type"] as? String == "settled" && $0["requestId"] as? String == request }) { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        room.close()
        return (events.filter { $0["type"] as? String == "memoryDelivery" }.compactMap { $0["outcome"] as? String }, transport?.sends ?? 0)
    }
    @MainActor static func followUps(_ stage: WorkspaceEnvironment) async {
        let failed = await outcomes(stage, failFollowUp: true)
        check(failed.sends == 2 && failed.records == ["accepted", "failed"], "a failed tool follow-up is recorded (\(failed.records))")
        let fine = await outcomes(stage, failFollowUp: false)
        check(fine.sends == 2 && fine.records == ["accepted"], "an identical accepted follow-up does not flood the record (\(fine.records))")
    }

    @MainActor static func main() async throws {
        try await run(oversized: false)
        try await run(oversized: true)
        print("MemoryForgetInFlightTests: \(failures) failures")
        if failures > 0 { exit(1) }
    }
    @MainActor static func run(oversized: Bool) async throws {
        setbuf(stdout, nil)
        HeldTransport.held = nil; HeldTransport.sends = []
        print("FORGET WITH FUTURE: " + (oversized ? "oversized" : "complete"))
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("silkwire-forget-in-flight-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        var project = Project(); project.name = "Forget"
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let forget = MemoryNote(kind: "decision", text: "Use zircon blue", author: "Jason", createdAt: start)
        let keep = MemoryNote(kind: "decision", text: "Use zircon blue for links", author: "Jason", createdAt: start.addingTimeInterval(1))
        project.memory = [forget, keep]
        project.library = try ProjectMemory.updatedPages([], notes: [forget, keep], roomID: nil, requestID: nil)
        _ = Alexandria.save(&project.library!, id: UUID(), section: LibrarySection.shared.rawValue, title: FutureStore.pageTitle,
                            body: "# Future\n\nPriority is not permission to begin work.\nFUTURE-FORGET-CONTROL Keep the agreed direction.\n" + (oversized ? String(repeating: "Large plan detail.\n", count: 1000) : ""), author: "Jason", baseRevision: nil)
        var conversation = Conversation(); conversation.conversationRounds = 2; conversation.projectID = project.id; conversation.recipient = "eve,claude,codex"
        try JSONEncoder().encode(ConversationWorkspace(activeID: conversation.id, conversations: [conversation], projects: [project])).write(to: library.appendingPathComponent("workspace.json"))
        let stage = WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("Staging"))
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in HeldTransport(agent) }, workspaceSandbox: stage)
        precondition(store.storageError == nil, "Synthetic library must open")
        await store.start()
        store.setOpenFloor(false)
        try await wait("connection") { !store.connecting && agents.allSatisfy { store.seats[$0]?.state == "connected" } }
        store.conversation.recipient = "eve,claude,codex"; store.conversation.draft = "What is the zircon plan?"
        store.send()
        try await wait("the first teammate is speaking") { HeldTransport.held != nil }
        let first = HeldTransport.held!.prompts[0]
        let futureMarker = oversized ? "Future is incomplete" : "FUTURE-FORGET-CONTROL"
        check(first.contains(futureMarker), "Future or its incomplete warning reaches the held turn alongside forgettable notes")
        func withoutKept(_ text: String) -> String { text.replacingOccurrences(of: keep.text, with: "") }
        check(first.contains(keep.text) && withoutKept(first).contains(forget.text), "the first teammate received both notes before the Forget")
        store.forgetMemory(forget, projectID: store.activeProject!.id)
        check(store.activeProject?.memory?.contains { $0.id == forget.id } == false, "the note is forgotten")
        try await Task.sleep(for: .milliseconds(300))
        HeldTransport.held!.release()
        try await wait("the turn finishes") { !store.busy }
        let laterSends = Array(HeldTransport.sends.dropFirst())
        let later = laterSends.map(\.text)
        let initialRequest = HeldTransport.sends[0].request
        let roundTwo = laterSends.filter { $0.request != initialRequest }
        check(laterSends.filter { $0.request == initialRequest }.count == 2, "the other two teammates spoke after the Forget in round 1")
        check(roundTwo.count == 3 && store.conversation.rounds?.used == 6,
              "three explicit handoffs after Forget use the allowance (started: \(roundTwo.count), total turns: \(store.conversation.rounds?.used ?? -1))")
        check(later.allSatisfy { !withoutKept($0).contains(forget.text) }, "no post-Forget prompt contains the forgotten note, including round 2")
        check(later.allSatisfy { $0.contains(keep.text) }, "a different note with overlapping words still arrives")
        check(later.allSatisfy { $0.contains(futureMarker) }, "Future or its incomplete warning remains present after Forget in both rounds")
        let records = store.conversation.memoryDeliveries ?? []
        check(records.count == HeldTransport.sends.count, "every send in both rounds is recorded")
        check(records.filter { $0.manifest.notes.contains(forget.id) }.count == 1 && records.first?.manifest.notes.contains(forget.id) == true && records.allSatisfy { $0.manifest.notes.contains(keep.id) }, "only the pre-Forget delivery claims the forgotten note; both rounds still deliver the overlapping note")
        check(roundTwo.allSatisfy { send in records.contains { $0.requestID == send.request && !$0.manifest.notes.contains(forget.id) } }, "round-2 delivery records exclude the forgotten note")
        if !oversized { await followUps(stage) }
    }
}
