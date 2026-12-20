import Foundation
import AppKit

// When access narrows, no teammate resumes a session that may hold what was removed,
// and nothing else disturbs a session. Synthetic library and transports only.
@MainActor final class NarrowingTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String
    init(_ agent: String) { self.agent = agent }
    func connect(_ previous: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        var value = previous ?? ProviderIdentity(id: "", started: false)
        if value.id.isEmpty { value.id = "fresh-" + agent + "-" + UUID().uuidString }
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {}
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

@main struct SessionNarrowingTests {
    static var failures = 0
    static func check(_ pass: Bool, _ label: String) {
        if !pass { failures += 1 }
        print((pass ? "PASS " : "FAIL ") + label)
    }
    static let agents = ["eve", "claude", "codex"]
    static func started(_ project: Project, _ tag: String) -> Conversation {
        var value = Conversation(); value.projectID = project.id; value.recipient = "eve,claude,codex"
        for agent in agents { value.identities[agent] = ProviderIdentity(id: tag + "-" + agent, started: true) }
        value.historyContext = ["claude": HistoryContextSnapshot(supplied: 1, total: 2, shortened: false, requestID: "fixture")]
        return value
    }
    static func rules() {
        var before = Project(); before.participants = agents; before.trustedStaging = true
        let a = ProjectFolder(name: "A", path: "/fixture/a", bookmark: Data([1])), b = ProjectFolder(name: "B", path: "/fixture/b", bookmark: Data([2]))
        before.folders = [a, b]
        func resets(_ change: (inout Project) -> Void) -> Set<String> {
            var after = before; change(&after); return SessionNarrowing.agentsToReset(before: before, after: after)
        }
        check(resets { _ in }.isEmpty, "no change resets nobody")
        check(resets { $0.folders = [b, a] }.isEmpty, "reordering folders resets nobody")
        check(resets { $0.folders?[0].name = "Renamed" }.isEmpty, "renaming a folder resets nobody")
        check(resets { $0.folders?[0].bookmark = Data([9]) }.isEmpty, "a refreshed bookmark for the same folder resets nobody")
        check(resets { $0.folders?.append(ProjectFolder(name: "C", path: "/fixture/c", bookmark: Data([3]))) }.isEmpty, "adding a folder resets nobody")
        check(resets { $0.brief = "Different" }.isEmpty, "editing the brief resets nobody")
        check(resets { $0.folders = [a] } == Set(agents), "removing a folder resets every teammate")
        check(resets { $0.folders?[0].path = "/fixture/elsewhere" } == Set(agents), "repointing a folder counts as removing it")
        check(resets { $0.trustedStaging = false } == Set(agents), "ending Trusted Staging resets every teammate")
        check(resets { $0.participants = ["eve", "claude"] } == ["codex"], "removing a teammate resets only that teammate")
        var late = before; late.trustedStaging = nil
        check(SessionNarrowing.agentsToReset(before: late, after: before).isEmpty, "gaining Trusted Staging resets nobody")

        var c = started(before, "saved")
        c.identities["eve"]?.sessionEpoch = 2
        SessionNarrowing.reset(&c, agents: Set(agents))
        check(c.identities["claude"] == nil && c.identities["codex"] == nil, "Claude and Codex keep no saved session")
        check(c.identities["eve"]?.id == "" && c.identities["eve"]?.started == false && c.identities["eve"]?.sessionEpoch == 3, "Eve moves to the next session number")
        check(c.historyContext?["claude"] == nil, "history counts for a dropped session are cleared")
        check(c.messages.filter { $0.text == SessionNarrowing.notice }.count == 1, "Jason sees one note about the fresh sessions")
        var quiet = Conversation(); quiet.identities["claude"] = ProviderIdentity(id: "unused", started: false)
        SessionNarrowing.reset(&quiet, agents: ["claude"])
        check(quiet.identities.isEmpty && quiet.messages.isEmpty, "a session that never started is dropped without a note")
    }
    @MainActor static func wait(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<800 { if condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        throw nativeFailure("Timed out: " + what)
    }
    @MainActor static func store() async throws {
        _ = NSApplication.shared
        let files = FileManager.default
        let root = URL(fileURLWithPath: files.currentDirectoryPath).appendingPathComponent("output/tests/narrowing-" + UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let library = root.appendingPathComponent("library"), sandbox = WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("Staging"))
        func folder(_ name: String) throws -> ProjectFolder {
            let url = sandbox.sources.appendingPathComponent(name)
            try files.createDirectory(at: url, withIntermediateDirectories: true)
            return ProjectFolder(name: name, path: url.resolvingSymlinksInPath().path, bookmark: try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil))
        }
        try files.createDirectory(at: library, withIntermediateDirectories: true)
        let keep = try folder("keep"), remove = try folder("remove")
        var project = Project(); project.name = "Synthetic narrowing"; project.participants = agents; project.folders = [keep, remove]; project.trustedStaging = true
        var other = Project(); other.name = "Synthetic other"; other.participants = agents
        let active = started(project, "active"), sibling = started(project, "sibling"), elsewhere = started(other, "elsewhere")
        try JSONEncoder().encode(ConversationWorkspace(activeID: active.id, conversations: [active, sibling, elsewhere], projects: [project, other])).write(to: library.appendingPathComponent("workspace.json"))
        func open() -> ConversationStore { ConversationStore(directory: library, transportFactory: { agent, _ in NarrowingTransport(agent) }, workspaceSandbox: sandbox) }
        let value = open()
        await value.start()
        let live = value
        try await wait("first connection") { !live.connecting && agents.allSatisfy { live.seats[$0]?.state == "connected" } }
        check(value.conversation.identities["claude"]?.id == "active-claude", "before narrowing the saved session is resumed")

        var renamed = value.activeProject!; renamed.brief = "A different brief"
        check(value.updateProject(renamed), "an edit that narrows nothing saves")
        try await wait("reconnect after brief") { !live.connecting && agents.allSatisfy { live.seats[$0]?.state == "connected" } }
        check(value.conversation.identities["claude"]?.id == "active-claude", "an edit that narrows nothing keeps the session")

        var narrowed = value.activeProject!; narrowed.folders = [keep]
        check(value.updateProject(narrowed), "removing a folder saves")
        try await wait("reconnect after narrowing") { !live.connecting && agents.allSatisfy { live.seats[$0]?.state == "connected" } }
        check(agents.allSatisfy { !(value.conversation.identities[$0]?.id ?? "").hasPrefix("active-") }, "the open conversation reconnects on fresh sessions")
        check(value.conversation.identities["eve"]?.sessionEpoch == 1, "Eve's new session number survives connecting")
        check(value.conversation.messages.contains { $0.text == SessionNarrowing.notice }, "the open conversation shows the note")
        check(value.conversations.first { $0.id == sibling.id }?.identities["claude"] == nil, "another conversation in the Project is reset too")
        check(value.conversations.first { $0.id == elsewhere.id }?.identities["claude"]?.id == "elsewhere-claude", "another Project keeps its sessions")
        let eveNow = value.conversation.identities["eve"]?.id

        let saved = try JSONDecoder().decode(ConversationWorkspace.self, from: Data(contentsOf: library.appendingPathComponent("workspace.json")))
        check(saved.conversations.first { $0.id == sibling.id }?.identities["eve"]?.sessionEpoch == 1, "the reset is on disk")
        check(saved.conversations.first { $0.id == sibling.id }?.identities["codex"] == nil, "a dropped session is gone from disk")
        await value.revokeStagingAccess(project.id)
        check(value.conversation.identities["eve"]?.sessionEpoch == 2 && value.conversation.identities["eve"]?.id != eveNow, "revoking Trusted Staging resets the open conversation")
        check(value.conversations.first { $0.id == sibling.id }?.identities["eve"]?.sessionEpoch == 2, "revoking Trusted Staging resets the rest of the Project")
        check(value.conversations.first { $0.id == elsewhere.id }?.identities["eve"]?.id == "elsewhere-eve", "revoking one Project leaves another alone")
        value.disconnect()
    }
    @MainActor static func main() async throws {
        rules()
        try await store()
        print(failures == 0 ? "SessionNarrowingTests: all passed" : "SessionNarrowingTests: \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
