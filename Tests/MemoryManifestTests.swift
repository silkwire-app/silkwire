import Foundation

// Each send records exactly which memories it carried and what the transport did.
// Synthetic library only; no provider is contacted.
@MainActor final class ManifestTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [String] = []
    var failing = false
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        if failing { throw nativeFailure("Fixture send failure") }
        prompts.append(text)
        eventHandler?(.delta("Fixture answer")); eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

@main struct MemoryManifestTests {
    static var checks = 0, failures = 0
    static func check(_ pass: Bool, _ label: String) {
        checks += 1
        if !pass { failures += 1 }
        print((pass ? "PASS " : "FAIL ") + label)
    }
    @MainActor static func wait(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<800 { if condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        fatalError("Timed out: " + what)
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        // The manifest matches the text exactly, including what did not fit.
        let crowd = (0..<60).map { MemoryNote(kind: "build", text: "Entry-\($0)-END " + String(repeating: "detail ", count: 30), author: "Eve", createdAt: start.addingTimeInterval(Double($0))) }
        var pages: [LibraryPage] = []
        let pinnedID = UUID()
        _ = Alexandria.save(&pages, id: pinnedID, section: LibrarySection.shared.rawValue, title: "Decisions", body: "First body", author: "Jason", baseRevision: nil)
        _ = Alexandria.save(&pages, id: pinnedID, section: LibrarySection.shared.rawValue, title: "Decisions", body: "Second body", author: "Jason", baseRevision: 1)
        let selected = MemoryCapsule.select(notes: crowd, pinned: pages, recalled: [])
        let sent = Set(selected.manifest.notes)
        check(!sent.isEmpty && selected.manifest.omittedNotes == crowd.count - sent.count && selected.manifest.omittedNotes > 0, "sent and omitted notes add up")
        check(crowd.allSatisfy { selected.text.contains("Entry-" + String($0.text.dropFirst(6).prefix { $0 != "-" }) + "-END") == sent.contains($0.id) }, "the manifest names exactly the notes in the text")
        check(selected.manifest.pages == [MemoryManifest.Page(id: pinnedID, revision: 2)] && selected.text.contains("Second body"), "pages are recorded with the revision actually sent")
        check(MemoryCapsule.compose(notes: crowd, pinned: pages, recalled: []) == selected.text, "selecting and composing produce the same text")
        let withExtra = MemoryCapsule.select(notes: [], pinned: [], recalled: [], extras: ["A small extra", String(repeating: "x", count: 9_000)])
        check(withExtra.manifest.extras == 1 && withExtra.manifest.notes.isEmpty, "only extras that fit are counted")
        let tinyLimit = MemoryCapsule.select(notes: crowd, pinned: [], recalled: [], limit: 1)
        check(tinyLimit.manifest.notes.isEmpty && tinyLimit.manifest.omittedNotes == crowd.count, "nothing is claimed when nothing fits")

        // End to end: what the provider accepted, what it refused, and a restart.
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("silkwire-memory-manifest-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        var project = Project(); project.name = "Manifest"
        let decision = MemoryNote(kind: "decision", text: "Keep the manifest honest", author: "Jason", createdAt: start)
        project.memory = [decision]
        project.library = pages
        var conversation = Conversation(); conversation.projectID = project.id; conversation.recipient = "eve"
        try JSONEncoder().encode(ConversationWorkspace(activeID: conversation.id, conversations: [conversation], projects: [project])).write(to: library.appendingPathComponent("workspace.json"))
        let stage = WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("Staging"))
        var transports: [String: ManifestTransport] = [:]
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in let t = ManifestTransport(); transports[agent] = t; return t }, workspaceSandbox: stage)
        precondition(store.storageError == nil, "Synthetic library must open")
        await store.start()
        try await wait("connection") { !store.connecting && store.seats["eve"]?.state == "connected" }
        store.conversation.recipient = "eve"; store.conversation.draft = "What did we decide?"
        store.send()
        try await wait("accepted send") { store.conversation.memoryDeliveries?.count == 1 && !store.busy }
        let accepted = store.conversation.memoryDeliveries?.last
        check(accepted?.agent == "eve" && accepted?.outcome == "accepted" && accepted?.manifest.notes == [decision.id], "an accepted send records the note it carried")
        check(accepted?.manifest.pages.first == MemoryManifest.Page(id: pinnedID, revision: 2), "it records the page revision too")
        check(transports["eve"]?.prompts.last?.contains("Keep the manifest honest") == true, "the recorded note really reached the transport")
        transports["eve"]?.failing = true
        store.conversation.recipient = "eve"; store.conversation.draft = "Second question"
        store.send()
        try await wait("failed send") { store.conversation.memoryDeliveries?.count == 2 && !store.busy }
        check(store.conversation.memoryDeliveries?.last?.outcome == "failed", "a refused send is recorded as failed, not delivered")
        store.disconnect()
        let restarted = root.appendingPathComponent("restarted")
        try FileManager.default.createDirectory(at: restarted, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: library.appendingPathComponent("workspace.json"), to: restarted.appendingPathComponent("workspace.json"))
        let reopened = ConversationStore(directory: restarted, transportFactory: { agent, _ in ManifestTransport() }, workspaceSandbox: stage)
        check(reopened.conversation.memoryDeliveries?.map(\.outcome) == ["accepted", "failed"], "the record survives a restart")
        reopened.disconnect()

        print("MemoryManifestTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
