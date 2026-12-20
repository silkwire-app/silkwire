import Foundation

@MainActor private final class SignedInPickerTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String
    init(_ agent: String) { self.agent = agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-picker-" + agent)
        identity = value
        return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {}
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic picker; no account read.") }
}

@main struct SignedInPickerTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let files = FileManager.default
        let base = SilkwireTemporary.directory.appendingPathComponent("SignedInPicker-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        var count = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            count += 1
            print((value ? "PASS " : "FAIL ") + label)
            if !value { failures += 1 }
        }
        check(base.deletingLastPathComponent().path == SilkwireTemporary.directory.path, "the fixture is created under SilkwireTemporary, not the shared temporary folder")
        let priorBrief = AgentBriefing.folderOverride, priorSetup = SetupModel.folderOverride
        let priorCatalog = RemoteOpenClawCatalog.records
        let priorGrok = GrokSeat.current
        AgentBriefing.folderOverride = base.appendingPathComponent("About")
        SetupModel.folderOverride = base.appendingPathComponent("Setup")
        defer {
            AgentBriefing.folderOverride = priorBrief
            SetupModel.folderOverride = priorSetup
            RemoteOpenClawCatalog.records = priorCatalog
            GrokSeat.activate(priorGrok)
        }
        let hedy = RemoteOpenClawConnection(name: "Hedy", host: "10.23.42.3", user: "synthetic", localPort: 28791, privateKeyPath: "/private/synthetic/key", knownHostsPath: "/private/synthetic/hosts")
        func signedIn(_ agent: String) -> ConnectionDetail {
            ConnectionDetail(agent: agent, installed: true, signedIn: true, account: "Synthetic signed-in fixture", model: "Synthetic", effort: "Synthetic", speed: "Synthetic", permissions: "Synthetic", usage: [], models: [])
        }
        let root = base.appendingPathComponent("library")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let environment = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { agent, _ in SignedInPickerTransport(agent) }, environment: environment, workspaceSandbox: environment, sqlite: false)
        check(store.storageError == nil, "synthetic library opens")
        RemoteOpenClawCatalog.records = [hedy]
        guard let placeholder = store.projects.first(where: { $0.autoPlaceholder == true }) else {
            check(false, "fresh library has a placeholder project")
            print("SignedInPickerTests: \(count) checks, \(failures) failures")
            exit(1)
        }
        let roomBefore = store.availableRoomTeammates(in: placeholder.id)
        check(roomBefore == [hedy.agent], "New Room on a placeholder lists the fake remote and does not wake Eve, Claude, or Codex (\(roomBefore))")
        let emptyDraft = store.newProjectDraft()
        check(emptyDraft.participants == [hedy.agent], "before any local account is added, only the saved gateway appears (\(emptyDraft.participants))")
        check(store.projectEditorTeammates(emptyDraft, isNew: true) == emptyDraft.participants, "New Project's dialog lists the same teammates it checks")

        check(store.createGrokTeammate(name: "Grok"), "Grok teammate exists")
        store.connectionDetails = [signedIn("claude"), signedIn(hedy.agent)]
        let listed = store.newProjectTeammates
        check(listed == ["claude", "grok", hedy.agent], "once Claude is signed in, New Project lists Claude, Grok, and Hedy (\(listed))")
        check(!listed.contains("eve") && !listed.contains("codex"), "unsigned Eve and Codex are not on that New Project list")
        let draft = store.newProjectDraft()
        check(draft.participants == listed, "a new project starts with every listed teammate checked, including Grok and Hedy (\(draft.participants))")
        check(store.projectEditorTeammates(draft, isNew: true).contains(hedy.agent), "the fake remote is selectable in New Project")
        var eveOnly = Project(); eveOnly.name = "Eve only"; eveOnly.participants = ["eve"]
        check(store.createProject(eveOnly, conversationTitle: "Eve room", reconnect: false), "fixture project with only Eve")
        let roomChoices = store.availableRoomTeammates(in: eveOnly.id)
        check(roomChoices.contains(hedy.agent) && roomChoices.contains("claude") && roomChoices.contains("grok"), "New Room lists the signed-in teammate, Grok, and the fake remote (\(roomChoices))")
        check(store.createRoom(in: eveOnly.id, name: "With Hedy", members: ["claude", hedy.agent], reconnect: false), "New Room accepts Claude and the fake remote")
        check(store.conversation.roomMembers == ["claude", hedy.agent] && store.conversation.remoteParticipants == [hedy.agent], "the new room keeps Claude and Hedy (\(String(describing: store.conversation.roomMembers)) remote \(String(describing: store.conversation.remoteParticipants)))")
        check(store.participants.contains(hedy.agent) && store.participants.contains("claude"), "the room roster includes the fake remote (\(store.participants))")
        check(store.projects.first { $0.id == eveOnly.id }?.participants.contains("claude") == true, "choosing a signed-in local in New Room adds them to the project")
        var created = draft
        created.name = "Signed-in team"
        check(store.createProject(created, conversationTitle: "First room", reconnect: false), "create the signed-in project")
        check(store.projects.first { $0.id == created.id }?.participants == ["claude", "grok", hedy.agent], "the saved project keeps every checked teammate")
        check(store.conversation.remoteParticipants == [hedy.agent] && store.participants.contains(hedy.agent) && store.participants.contains("grok") && store.participants.contains("claude"), "the project's first room includes Hedy, Grok, and Claude (\(store.participants))")

        var withoutHedy = store.newProjectDraft()
        withoutHedy.name = "Without Hedy"
        withoutHedy.autoPlaceholder = nil
        withoutHedy.participants = ConversationStore.liveTeam(withoutHedy).filter { $0 != hedy.agent }
        check(store.createProject(withoutHedy, conversationTitle: "First room", reconnect: false), "create the new project with Hedy unchecked")
        let savedWithout = store.projects.first { $0.id == withoutHedy.id }
        check(savedWithout?.participants.contains(hedy.agent) != true, "unchecking Hedy leaves her off the project (\(savedWithout?.participants ?? []))")
        check(store.conversation.projectID == withoutHedy.id && store.conversation.remoteParticipants?.contains(hedy.agent) != true && !store.participants.contains(hedy.agent), "Hedy is not in that project's first room (\(store.participants) remote \(String(describing: store.conversation.remoteParticipants)))")
        let laterRoom = store.availableRoomTeammates(in: withoutHedy.id)
        check(laterRoom.contains(hedy.agent), "Hedy still appears in New Room after she was unchecked (\(laterRoom))")

        let panels = try String(contentsOfFile: "Sources/Silkwire/WorkspacePanels.swift", encoding: .utf8)
        let rooms = try String(contentsOfFile: "Sources/Silkwire/RoomCreation.swift", encoding: .utf8)
        let app = try String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)
        check(panels.contains("projectEditorTeammates(project, isNew: isNew)") && panels.contains("store.newProjectTeammates") && app.contains("editingProject = store.newProjectDraft()"), "New Project dialog lists and checks that teammate set (not visual proof)")
        check(rooms.contains("private var available: [String] { store.availableRoomTeammates(in: projectID) }"), "New Room dialog lists availableRoomTeammates (not visual proof)")
        print("SignedInPickerTests: \(count) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
