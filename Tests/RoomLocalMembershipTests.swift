import Foundation

@MainActor private final class RoomAddTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    static var connected: [String] = []
    let agent: String
    init(_ agent: String) { self.agent = agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        Self.connected.append(agent)
        let value = saved ?? ProviderIdentity(id: "synthetic-room-add-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {}
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic only") }
}

/// Nov 19: a built-in teammate added to the Project after a room was created could
/// never join that room. These checks cover the new Add/Remove path and its message.
@main struct RoomLocalMembershipTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let files = FileManager.default
        let base = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RoomLocalMembership-" + UUID().uuidString)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        var count = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            count += 1; print((value ? "PASS " : "FAIL ") + label); if !value { failures += 1 }
        }
        let priorBrief = AgentBriefing.folderOverride, priorSetup = SetupModel.folderOverride
        AgentBriefing.folderOverride = base.appendingPathComponent("About")
        SetupModel.folderOverride = base.appendingPathComponent("Setup")
        defer { AgentBriefing.folderOverride = priorBrief; SetupModel.folderOverride = priorSetup }

        for sql in [false, true] {
            let tag = sql ? " (SQLite)" : " (JSON)"
            let root = base.appendingPathComponent(sql ? "SQLite" : "JSON")
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            let environment = WorkspaceEnvironment(staging: true, library: root)
            var store: ConversationStore! = ConversationStore(directory: root, transportFactory: { agent, _ in RoomAddTransport(agent) }, environment: environment, workspaceSandbox: environment, sqlite: sql)
            var project = Project(); project.name = "Synthetic Rooms"; project.participants = ["claude", "codex"]
            check(store.createProject(project, conversationTitle: "Legacy room", reconnect: false), "project created" + tag)
            let legacyID = store.conversation.id
            check(store.conversation.roomMembers == nil && store.addableLocalRoomTeammates.isEmpty, "legacy room already includes the whole Project" + tag)
            check(store.createRoom(in: project.id, name: "Collaboration", members: ["claude", "codex"], reconnect: false), "team room created before the new teammate" + tag)
            let roomID = store.conversation.id
            store.conversation.messages = [Message(author: "Jason", text: "Earlier room history", state: "sent")]
            check(store.save(), "history saved" + tag)

            // The Project gains a teammate after the room exists (Grok's situation).
            guard var current = store.projects.first(where: { $0.id == project.id }) else { check(false, "project found" + tag); continue }
            current.participants = ["eve", "claude", "codex"]
            check(store.updateProject(current, reconnect: false), "teammate added to the Project" + tag)
            check(!store.participants.contains("eve"), "Project membership alone does not change the room" + tag)
            check(store.addableLocalRoomTeammates == ["eve"] && store.isProjectTeammateOutsideRoom("eve"), "the new teammate is offered for this room" + tag)

            RoomAddTransport.connected = []
            store.connect()
            for _ in 0..<200 { if !store.connecting { break }; try await Task.sleep(for: .milliseconds(10)) }
            check(store.seats["eve"]?.message == "Not in this room", "seat says 'Not in this room', not 'Not in this Project'" + tag)

            try store.setLocalRoomMember("eve", included: true)
            check(store.conversation.id == roomID && store.conversation.roomMembers == ["eve", "claude", "codex"], "added in Project order to the same room" + tag)
            check(store.participants == ["eve", "claude", "codex"] && store.addableLocalRoomTeammates.isEmpty, "room roster now includes the new teammate" + tag)
            check(store.conversation.messages.map(\.text) == ["Earlier room history"], "room history is kept, not reset" + tag)
            check(ConversationStore.roomJoinDisclosure.contains("earlier conversation") && !ConversationStore.roomJoinDisclosure.contains("200") && ConversationStore.roomJoinDisclosure.contains("saved notes"), "disclosure states that earlier history and saved notes are shared" + tag)

            // Persisted across a fresh store.
            store = nil
            store = ConversationStore(directory: root, transportFactory: { agent, _ in RoomAddTransport(agent) }, environment: environment, workspaceSandbox: environment, sqlite: sql)
            store.selectConversation(roomID, reconnect: false)
            check(store.conversation.roomMembers == ["eve", "claude", "codex"], "membership persists after reopening" + tag)

            try store.setLocalRoomMember("eve", included: false)
            check(store.conversation.roomMembers == ["claude", "codex"], "removal works" + tag)
            var refused = false
            do { try store.setLocalRoomMember("stranger", included: true) } catch { refused = true }
            check(refused && store.conversation.roomMembers == ["claude", "codex"], "a teammate outside the Project is refused" + tag)
            try store.setLocalRoomMember("codex", included: false)
            refused = false
            do { try store.setLocalRoomMember("claude", included: false) } catch { refused = true }
            check(refused && store.conversation.roomMembers == ["claude"], "the last teammate cannot be removed" + tag)
            check(store.createRoom(in: project.id, name: "Codex", members: ["codex"], reconnect: false), "one-on-one created" + tag)
            refused = false
            do { try store.setLocalRoomMember("eve", included: true) } catch { refused = true }
            check(refused && store.conversation.roomMembers == ["codex"], "one-on-ones never gain members" + tag)
            store.selectConversation(legacyID, reconnect: false)
            try store.setLocalRoomMember("eve", included: true)
            check(store.conversation.roomMembers == nil, "adding to a legacy whole-team room is a no-op" + tag)
            store = nil
        }
        print("\(count - failures)/\(count) passed")
        if failures > 0 { exit(1) }
    }
}
