import Foundation
import AppKit
import Darwin

/// Fake built-in teammate that replies at once, so the room can prove existing
/// teammates still answer after Grok joins.
@MainActor private final class ReplyingTeammate: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    static var prompts: [String: [String]] = [:]
    let agent: String
    init(_ agent: String) { self.agent = agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-join-" + agent); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        Self.prompts[agent, default: []].append(text)
        Task { @MainActor in
            self.eventHandler?(.delta("Reply from " + self.agent))
            self.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic only") }
}

/// Nov 19 review (Codex, Eve): exercise Grok itself joining an existing long room,
/// capture what Grok actually receives, keep an existing draft's recipients, and
/// prove the original teammates still reply after the room reconnects.
@main struct GrokRoomJoinTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let old = GrokSeat.current, oldBrief = AgentBriefing.folderOverride
        defer { GrokSeat.activate(old); AgentBriefing.folderOverride = oldBrief }
        let root = try NativeTemporaryDirectory.createWorkspace()
        AgentBriefing.folderOverride = root.appendingPathComponent("AboutYou")
        let peer = root.appendingPathComponent("peer"), library = root.appendingPathComponent("library")
        for dir in [peer, library] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let helper = peer.appendingPathComponent("grok")
        let python = ProviderPaths.firstExecutable(["/opt/homebrew/bin/python3", "/usr/bin/python3"])!
        try String(contentsOfFile: "Tests/Fixtures/grok_helper.py", encoding: .utf8).replacingOccurrences(of: "#!PYTHON_FIXTURE", with: "#!" + python).write(to: helper, atomically: true, encoding: .utf8)
        chmod(helper.path, 0o700)
        let config = try GrokHelperConfiguration.fixture(executable: helper.path, root: peer)
        try "good".write(to: peer.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
        func grokPrompts() -> [String] {
            ((try? String(contentsOf: peer.appendingPathComponent("prompts.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap { try? JSONDecoder().decode(String.self, from: Data($0.utf8)) }
        }

        var preferences = WorkspacePreferences(); preferences.grok.created = true; preferences.grok.name = "Grok"
        var project = Project(); project.name = "Synthetic Join Project"; project.participants = ["claude", "codex", "grok"]
        var room = Conversation(); room.projectID = project.id; room.title = "Collaboration"
        room.roomMembers = ["claude", "codex"]; room.recipient = "team"
        room.messages = (0..<250).map { Message(author: $0 % 2 == 0 ? "Jason" : "Claude", text: "HISTORY-MARKER-\($0)", state: $0 % 2 == 0 ? "sent" : "completed") }
        room.draft = "DRAFT STARTED BEFORE GROK JOINED"
        try JSONEncoder().encode(ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: preferences)).write(to: library.appendingPathComponent("workspace.json"))
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in
            if agent == "grok" { return NativeGrokTransport(configuration: config) }
            return ReplyingTeammate(agent)
        }, sqlite: false)
        var checks = 0
        func check(_ value: Bool, _ label: String) throws { guard value else { throw nativeFailure("FAIL " + label) }; checks += 1; print("PASS " + label) }
        func wait(_ label: String, _ predicate: () -> Bool) async throws {
            let end = Date().addingTimeInterval(20)
            while !predicate() { guard Date() < end else { throw nativeFailure("Timed out: " + label + "; status " + store.status) }; try await Task.sleep(for: .milliseconds(10)) }
        }
        await store.start()
        try await wait("room connects") { !store.connecting && store.seats["claude"]?.state == "connected" && store.seats["codex"]?.state == "connected" }
        try check(store.participants == ["claude", "codex"] && store.isProjectTeammateOutsideRoom("grok"), "Grok is in the Project but not the room, and is offered")
        try check(store.seats["grok"]?.message == "Not in this room", "Grok's seat says 'Not in this room'")
        try check(grokPrompts().isEmpty, "nothing is sent to Grok before joining")

        try store.setLocalRoomMember("grok", included: true)
        try check(store.conversation.roomMembers == ["claude", "codex", "grok"] && store.conversation.messages.count == 250, "Grok joins the same room; its 250 messages are kept")
        try check(store.conversation.recipient == "claude,codex" && store.conversation.draft == "DRAFT STARTED BEFORE GROK JOINED", "the draft already being written keeps its recipients (Grok not silently added)")
        try check(grokPrompts().isEmpty, "joining alone sends Grok nothing")

        store.connect()
        try await wait("reconnect with Grok") { !store.connecting && ["claude", "codex", "grok"].allSatisfy { store.seats[$0]?.state == "connected" } }
        try check(store.targets == ["claude", "codex"], "after reconnecting, the pending draft still targets only Claude and Codex")
        ReplyingTeammate.prompts = [:]
        store.send()
        try await wait("existing teammates reply") { !store.busy && store.status == "All replies received." }
        print("INFO prompt counts: \(ReplyingTeammate.prompts.mapValues(\.count))")
        for m in store.conversation.messages.suffix(4) { print("INFO message: \(m.author) | \(m.state) | \(m.text.prefix(60))") }
        try check(store.conversation.messages.suffix(3).filter { ["Claude", "Codex"].contains($0.author) && $0.state == "completed" && $0.text.contains("Reply from") }.count == 2, "Claude's and Codex's replies are completed in the room")
        try check(["claude", "codex"].allSatisfy { ReplyingTeammate.prompts[$0]?.first?.contains("DRAFT STARTED BEFORE GROK JOINED") == true }, "Claude and Codex each received the pending message and replied (a conversation round may follow)")
        try check(grokPrompts().isEmpty, "Grok did not receive the message drafted before he joined")

        store.toggleRecipient("grok")
        try check(store.targets == ["claude", "codex", "grok"], "Jason can include Grok explicitly")
        store.conversation.recipient = "grok"
        store.conversation.draft = "Hello Grok, welcome to the room"
        store.send()
        try await wait("Grok's first message") { !store.busy && grokPrompts().count == 1 }
        let first = grokPrompts()[0]
        try check(first.contains("Hello Grok, welcome to the room"), "Grok's first prompt carries Jason's message")
        try check(first.contains("HISTORY-MARKER-249") && first.contains("Reply from claude"), "Grok's first prompt includes this room's earlier conversation, as the disclosure says")
        let earliest = (0..<250).first { first.contains("HISTORY-MARKER-\($0)\u{0022}") || first.contains("HISTORY-MARKER-\($0)\n") || first.hasSuffix("HISTORY-MARKER-\($0)") }
        print("INFO earliest verbatim history marker seen by Grok: " + (earliest.map(String.init) ?? "none"))
        try check(!ConversationStore.roomJoinDisclosure.contains("200") && ConversationStore.roomJoinDisclosure.contains("saved notes"), "disclosure makes no unenforced numeric promise and names saved notes")
        try check(store.conversation.messages.contains { $0.author == "Grok" && $0.state == "completed" }, "Grok's reply is attributed in the room")
        store.disconnect()
        print("PASS: \(checks) Grok room-join checks")
    }
}
