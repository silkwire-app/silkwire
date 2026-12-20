import Foundation

@MainActor private final class NewRoomTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    static var connected: [String] = []
    static var sends = 0
    let agent: String
    init(_ agent: String) { self.agent = agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        Self.connected.append(agent)
        let value = saved ?? ProviderIdentity(id: "synthetic-room-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { Self.sends += 1 }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic only") }
}

@main struct NewRoomTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let files = FileManager.default
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("NewRoom-" + UUID().uuidString)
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
        let priorCatalog = RemoteOpenClawCatalog.records
        let remote = RemoteOpenClawConnection(name: "Synthetic Remote", host: "10.23.42.3", user: "synthetic", localPort: 28790, privateKeyPath: "/private/synthetic/key", knownHostsPath: "/private/synthetic/hosts")
        RemoteOpenClawCatalog.records = [remote]
        defer { RemoteOpenClawCatalog.records = priorCatalog }
        let available = ["eve", "claude", "codex"]
        check(!RoomMembership.valid(name: " ", members: ["codex"], available: available), "blank name refused")
        check(!RoomMembership.valid(name: "Room", members: [], available: available), "empty selection refused")
        check(!RoomMembership.valid(name: "Room", members: ["codex", "codex"], available: available), "duplicate selection refused")
        check(!RoomMembership.valid(name: "Room", members: ["foreign"], available: available), "unknown teammate refused")
        check(!RoomMembership.valid(name: String(repeating: "x", count: 101), members: ["codex"], available: available), "overlong name refused")
        var legacy = Conversation(); legacy.title = "Existing custom title"
        let decodedLegacy = try JSONDecoder().decode(Conversation.self, from: JSONEncoder().encode(legacy))
        check(decodedLegacy.roomMembers == nil && RoomMembership.roster(available, room: decodedLegacy) == available, "legacy rooms keep their roster and do not gain a membership override")
        var explicit = legacy; explicit.roomMembers = []
        check(RoomMembership.roster(available, room: explicit).isEmpty, "explicit empty membership never falls back to everyone")
        explicit.roomMembers = ["foreign"]
        check(RoomMembership.roster(available, room: explicit).isEmpty, "unavailable membership never falls back to everyone")
        explicit.roomMembers = ["claude", "codex"]; explicit.title = "Custom · one on one"; explicit.recipient = "codex"
        var repairs = [explicit]
        check(ConversationStore.restoreOneOnOneFlags(&repairs) == 0 && repairs[0].focusedAgent == nil, "a group's chosen name and recipients cannot trigger legacy one-on-one repair")

        for sql in [false, true] {
            let root = base.appendingPathComponent(sql ? "SQLite" : "JSON")
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            let environment = WorkspaceEnvironment(staging: true, library: root)
            var store: ConversationStore! = ConversationStore(directory: root, transportFactory: { agent, _ in NewRoomTransport(agent) }, environment: environment, workspaceSandbox: environment, sqlite: sql)
            check(store.createGrokTeammate(name: "Grok"), "add a teammate before setup finishes")
            check(store.createRoom(in: store.activeProject?.id, name: "First real room", members: ["grok"], reconnect: false)
                  && store.conversations.count == 1 && store.conversation.title == "First real room"
                  && store.conversation.messages.isEmpty, "creating the first room leaves no visible or blank starter behind")
            var project = Project(); project.name = "Synthetic Rooms"; project.participants = available
            check(store.createProject(project, conversationTitle: "Existing custom title", reconnect: false), "existing room fixture created")
            store.conversation.messages = [Message(author: "Jason", text: "Private prior history", state: "sent")]
            store.conversation.draft = "Private prior draft"
            store.conversation.identities["codex"] = ProviderIdentity(id: "private-prior-session")
            let oldID = store.conversation.id
            check(store.save(), "existing history saved")
            let before = store.conversations.count
            check(!store.createRoom(in: project.id, name: "Wrong", members: ["unknown"], reconnect: false) && store.conversation.id == oldID && store.conversations.count == before, "invalid creation neither creates nor switches a room")
            check(!store.createRoom(in: UUID(), name: "Wrong", members: ["codex"], reconnect: false), "foreign Project cannot use the current roster")
            NewRoomTransport.connected = []
            check(store.createRoom(in: project.id, name: "  Design review  ", members: ["codex", "claude"]), "create named two-of-three room")
            for _ in 0..<200 { if !store.connecting { break }; try await Task.sleep(for: .milliseconds(10)) }
            let groupID = store.conversation.id
            check(store.conversation.title == "Design review" && store.conversation.roomMembers == ["claude", "codex"], "name trimmed and explicit membership saved in Project order")
            check(store.participants == ["claude", "codex"] && store.targets == ["claude", "codex"] && store.recipientPills == ["claude", "codex"], "routing and visible pills use only room members")
            check(!NewRoomTransport.connected.contains("eve") && Set(NewRoomTransport.connected) == Set(["claude", "codex"]), "only chosen transports connect")
            check(store.conversation.messages.isEmpty && store.conversation.draft.isEmpty && !store.conversation.identities.values.contains(where: { $0.id == "private-prior-session" }), "new room never copies transcript, draft or provider identity")
            store.toggleRecipient("eve")
            check(store.targets == ["claude", "codex"], "recipient toggle cannot admit a nonmember")
            check(store.columnState(oldID)?.pills == available, "resting legacy column keeps its prior team")
            check(store.createRoom(in: project.id, name: "Just Claude", members: ["claude"], reconnect: false), "one selected teammate creates a named one-on-one")
            let soloID = store.conversation.id
            check(store.conversation.focusedAgent == "claude" && store.targets == ["claude"] && store.recipientPills == ["claude"], "one-on-one routing and chips agree")
            check(store.columnState(groupID)?.pills == ["claude", "codex"], "resting new group column keeps explicit membership")
            check(store.selectConversation(oldID, reconnect: false), "original room remains selectable")
            check(store.conversation.title == "Existing custom title" && store.conversation.roomMembers == nil && store.conversation.messages.first?.text == "Private prior history" && store.conversation.draft == "Private prior draft" && store.conversation.identities["codex"]?.id == "private-prior-session", "existing name, members, history, draft and sessions unchanged")
            check(store.selectConversation(groupID, reconnect: false), "new group remains selectable")
            store.conversation.messages = (0..<160).map { Message(author: $0 % 2 == 0 ? "Jason" : "Codex", text: "Synthetic \($0)", state: "completed") }
            store.capRoomHistoryIfIdle()
            let archiveID = store.conversation.archiveRoomID
            check(archiveID != nil && store.savedConversation(archiveID!)?.roomMembers == ["claude", "codex"], "history cap archives preserve membership")
            check(store.save(), "room membership saved before reopening")
            // Cancelled connector tasks release their owner on their next actor turn.
            // Wait for real deallocation; never bypass or remove the library lock.
            weak var previousOwner = store
            store.disconnect(); store = nil
            for _ in 0..<100 {
                if previousOwner == nil { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            check(previousOwner == nil, "fixture connector tasks release the original library owner before reopening")
            let reopened = ConversationStore(directory: root, transportFactory: { agent, _ in NewRoomTransport(agent) }, environment: environment, workspaceSandbox: environment, sqlite: sql)
            print("Reopen diagnostic: error=\(reopened.storageError ?? "none"), title=\(reopened.conversation.title), members=\(String(describing: reopened.conversation.roomMembers))")
            check(reopened.storageError == nil && reopened.conversation.id == groupID && reopened.participants == ["claude", "codex"], "membership survives real library reopening (SQLite: \(sql))")
            check(reopened.savedConversation(soloID)?.roomMembers == ["claude"] && reopened.savedConversation(oldID)?.roomMembers == nil, "reopening preserves new one-on-one and legacy membership semantics")
            let historyBeforeRemote = reopened.conversation.messages.map(\.id)
            // Opening a fixture library reloads its empty catalog; install only this
            // synthetic in-memory record after bootstrap, never a real connection.
            RemoteOpenClawCatalog.records = [remote]
            try reopened.setRemoteRoomMember(remote.agent, included: true)
            check(reopened.participants == ["claude", "codex", remote.agent] && reopened.conversation.roomMembers == ["claude", "codex", remote.agent], "existing explicit remote Add action updates new room membership without admitting Eve")
            try reopened.setRemoteRoomMember(remote.agent, included: false)
            check(reopened.participants == ["claude", "codex"] && reopened.conversation.roomMembers == ["claude", "codex"] && reopened.conversation.messages.map(\.id) == historyBeforeRemote, "remote Remove restores chosen local membership and preserves history")
            var removed = project; removed.participants = ["eve"]
            check(reopened.participants(in: reopened.conversation, project: removed).isEmpty, "removing members from Project cannot replace them with unchosen teammates")
            reopened.disconnect()
        }
        check(NewRoomTransport.sends == 0, "creation, connection, switching and reopening send no model turns")
        let app = try String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)
        check(app.contains("NewRoomSheet(store: store") && app.contains("New Room…") && !app.contains("ConversationNameSheet"), "menu and keyboard shortcut are wired to the member picker (not visual proof)")
        print("NewRoomTests: \(count) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
