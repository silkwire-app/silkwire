import Foundation

// Rooms work for every saved teammate (Jason, Dec 11, build 6). A disposable library only:
// no Keychain, no live provider, no installed app. Marie is an OpenRouter teammate. Hedy is
// a saved remote gateway. Nothing here reads Jason's library.

@MainActor private final class RoomsForEveryoneTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    static var sends = 0
    static var made: [RoomsForEveryoneTransport] = []
    let agent: String
    var requests: [String] = []
    init(_ agent: String) { self.agent = agent; Self.made.append(self) }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-rooms-" + agent)
        identity = value
        return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        Self.sends += 1
        requests.append(requestID)
    }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic rooms check, no account read.") }
}

@main struct RoomsForEveryoneTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let files = FileManager.default
        let base = SilkwireTemporary.directory.appendingPathComponent("RoomsForEveryone-" + UUID().uuidString, isDirectory: true)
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
            OpenRouterSeats.activate(nil)
        }
        let hedy = RemoteOpenClawConnection(name: "Hedy", host: "10.23.42.3", user: "synthetic", localPort: 28791, privateKeyPath: "/private/synthetic/key", knownHostsPath: "/private/synthetic/hosts")
        RemoteOpenClawCatalog.records = [hedy]
        let root = base.appendingPathComponent("library")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let environment = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { agent, _ in RoomsForEveryoneTransport(agent) }, environment: environment, workspaceSandbox: environment, sqlite: false)
        check(store.storageError == nil, "synthetic library opens")
        // Opening the library loads the saved remote list and replaces anything set before that.
        RemoteOpenClawCatalog.records = [hedy]
        let marieSeat = OpenRouterSeat(name: "Marie", job: "Research", model: "moonshotai/kimi-k2.5")
        let adaSeat = OpenRouterSeat(name: "Ada", job: "Notes", model: "moonshotai/kimi-k2.5")
        // No key is written. Drawing the list must not need the Keychain.
        try store.saveOpenRouterSeat(adaSeat, createRoom: false)
        try store.saveOpenRouterSeat(marieSeat, createRoom: false)
        let marie = marieSeat.agent, ada = adaSeat.agent
        check(names[marie] == "Marie" && names[ada] == "Ada", "saved OpenRouter teammates keep their names without a key")

        guard let placeholder = store.projects.first(where: { $0.autoPlaceholder == true }) else {
            check(false, "fresh library has a placeholder project")
            print("RoomsForEveryoneTests: \(count) checks, \(failures) failures")
            exit(1)
        }
        let placeholderRoom = store.availableRoomTeammates(in: placeholder.id)
        check(placeholderRoom == [hedy.agent, ada, marie], "a placeholder New Room lists the saved remote and OpenRouter teammates, and does not wake Eve, Claude, or Codex (\(placeholderRoom))")
        check(store.openRouterSidebarSeats(placeholder.id).map(\.agent) == [ada, marie], "the sidebar lists every saved OpenRouter teammate, in the order they were saved, even with no room")
        check(store.availableRoomTeammates(in: placeholder.id).filter(OpenRouterSeat.owns) == store.openRouterSidebarSeats(placeholder.id).map(\.agent), "New Room and the sidebar use the same OpenRouter names and order")
        check(store.openRouterSidebarSeats(placeholder.id).map(\.name) == ["Ada", "Marie"], "the sidebar shows Ada and Marie, not their seat ids")

        var project = Project()
        project.name = "Build 6"
        project.autoPlaceholder = nil
        project.participants = ["eve", "claude", "codex"]
        check(store.createProject(project, conversationTitle: "Collaboration", reconnect: false), "build-6 project opens")
        let projectID = store.conversation.projectID!
        store.conversation.remoteParticipants = [hedy.agent]
        store.conversation.roomMembers = ["eve", "claude", "codex", hedy.agent]
        store.conversation.messages = [Message(author: "Hedy", text: "still replying", state: "streaming")]
        check(store.save(), "Hedy's open room is saved with her reply still in it, and she is not a project participant")
        check(store.projects.first { $0.id == projectID }?.participants.contains(hedy.agent) != true, "the saved project still has Hedy unticked")
        let listed = store.projectEditorTeammates(store.projects.first { $0.id == projectID }!, isNew: false)
        check(listed.contains(marie) && listed.contains(ada) && listed.contains(hedy.agent) && listed.contains("eve") && listed.contains("claude") && listed.contains("codex"), "Participants lists every saved teammate, including Marie and Hedy (\(listed))")
        let shown = store.projects.first { $0.id == projectID }!
        check(!ConversationStore.liveTeam(shown).contains(hedy.agent) && store.projectTeammateTicked(hedy.agent, in: shown), "Hedy is ticked because she is in an open room, even though the saved team omitted her")
        check(!store.projectTeammateTicked(marie, in: shown), "Marie with no room is listed and unticked")

        // The saved library, read back from disk the way a later launch would.
        let workspace = try JSONDecoder().decode(ConversationWorkspace.self, from: Data(contentsOf: root.appendingPathComponent("workspace.json")))
        let again = workspace.projects.first { $0.id == projectID }
        let savedRoom = workspace.conversations.first { $0.projectID == projectID && $0.messages.contains { $0.text == "still replying" } }
        check(again?.participants.contains(hedy.agent) != true && savedRoom?.messages.first { $0.text == "still replying" }?.state == "streaming" && workspace.preferences.openRouterSeats?.contains { $0.name == "Marie" } == true, "the saved library keeps Hedy unticked, her reply, and Marie")
        check(store.projectEditorTeammates(again!, isNew: false).contains(marie) && store.projectTeammateTicked(hedy.agent, in: again!) && !again!.participants.contains(hedy.agent), "after reading that library back, Participants still lists Marie and still ticks Hedy")

        func fingerprint(_ store: ConversationStore) -> String {
            store.conversations.map { room in
                let live = room.id == store.conversation.id ? store.conversation : room
                let lines = live.messages.map { $0.text + "/" + $0.state }.joined(separator: "|")
                return [live.id.uuidString, live.title, String(live.archived), lines, (live.remoteParticipants ?? []).joined(separator: ","), (live.roomMembers ?? []).joined(separator: ","), live.focusedAgent ?? ""].joined(separator: "#")
            }.sorted().joined(separator: "\n")
        }
        let beforeTick = fingerprint(store)
        var ticked = again!
        ticked.participants.append("kept-not-shown")
        store.setProjectTeammate(hedy.agent, included: true, on: &ticked)
        check(ticked.participants == ["eve", "claude", "codex", "kept-not-shown", hedy.agent], "ticking Hedy appends her and leaves every other participant, including one the list might not show (\(ticked.participants))")
        check(fingerprint(store) == beforeTick, "ticking Hedy does not change any room")
        ticked.participants.removeAll { $0 == "kept-not-shown" }
        check(store.updateProject(ticked, reconnect: false), "the ticked team saves")
        check(store.projects.first { $0.id == projectID }?.participants == ["eve", "claude", "codex", hedy.agent], "the saved team is the old team plus Hedy")
        check(fingerprint(store) == beforeTick, "saving that tick leaves every room exactly as it was")

        var quiet = store.projects.first { $0.id == projectID }!
        store.setProjectTeammate(hedy.agent, included: false, on: &quiet)
        check(quiet.silenced == [hedy.agent] && !quiet.participants.contains(hedy.agent), "unticking Hedy takes her off the team and remembers it")
        check(store.updateProject(quiet, reconnect: false), "the untick saves")
        let reply = store.conversation.messages.first { $0.text == "still replying" }
        check(reply?.state == "streaming" && reply?.author == "Hedy", "unticking Hedy while she is replying keeps that reply in the room")
        check(store.conversation.remoteParticipants == [hedy.agent] && store.conversation.roomMembers?.contains(hedy.agent) == true, "her room and her place in it stay")
        let openRooms = store.openRoomTeammateIDs(projectID)
        let savedTeam = store.projects.first { $0.id == projectID }!
        check(!ProjectMessageGate.ticked(hedy.agent, project: savedTeam, openRooms: openRooms), "Hedy stays unticked even though her room is still open")
        check(ProjectMessageGate.recipients(["eve", "claude", hedy.agent], project: savedTeam, openRooms: openRooms) == ["eve", "claude"], "the next send leaves her off and keeps everyone else")

        // New Room. The older room's text must not travel with Marie, and nothing is sent.
        RoomsForEveryoneTransport.sends = 0
        let older = store.conversation.id
        let olderText = store.conversation.messages.map(\.text)
        check(store.createListedRoom(in: projectID, name: "Marie alone", members: [marie], reconnect: false), "choosing only Marie creates a room")
        check(store.conversation.focusedAgent == marie && store.conversation.roomMembers == [marie] && store.conversation.openRouterMembers == nil, "that room is her one-on-one, not a shared membership")
        check(store.conversation.messages.isEmpty, "her new room is empty")
        check(store.projects.first { $0.id == projectID }?.participants.contains(marie) != true, "a one-on-one does not put an OpenRouter teammate on the host team")
        check(store.savedConversation(older)?.messages.map(\.text) == olderText, "the older room still has Hedy's reply")
        check(store.createListedRoom(in: projectID, name: "With Marie", members: ["claude", marie], reconnect: false), "choosing Marie with Claude creates a shared room")
        check(store.conversation.focusedAgent == nil && store.conversation.openRouterMembers?.map(\.agent) == [marie], "Marie is a member of the shared room")
        check(store.conversation.messages.isEmpty && store.conversation.openRouterMembers?.first?.approved?.isEmpty != false, "the new room shares nothing that was already written")
        check(store.savedConversation(older)?.messages.map(\.text) == olderText, "the older room is still intact after the shared room")
        check(RoomsForEveryoneTransport.sends == 0, "creating the rooms sends nothing")
        let sharedID = store.conversation.id

        // Her menu: open the room she has, bring an archived one back, and make one only when she has none.
        let adaRoom = store.conversations.filter { $0.focusedAgent == ada }.count
        check(adaRoom == 0 && store.openOneOnOne(with: ada), "Chat with Ada one on one makes her room when she has none")
        let adaID = store.conversation.id
        check(store.conversation.focusedAgent == ada && store.conversation.messages.isEmpty && store.conversation.roomMembers == [ada], "Ada's new room is an empty one-on-one")
        check(store.openOneOnOne(with: ada) && store.conversation.id == adaID && store.conversations.filter { $0.focusedAgent == ada }.count == 1, "asking again opens the same room and never makes a second")
        check(store.archiveConversation(adaID, archived: true) && store.conversation.archived, "Ada's room can be archived")
        check(store.openOneOnOne(with: ada) && store.conversation.id == adaID && !store.conversation.archived && store.conversations.filter { $0.focusedAgent == ada }.count == 1, "an archived one-on-one comes back, and a new one is not made")
        check(store.selectConversation(sharedID, reconnect: false), "the shared room is still there to add Marie the existing way")

        // Claude is replying in the shared room. Marie's existing room still opens, his reply
        // finishes in the shared room, and opening her again is that same room.
        // Sidebar build (item 3): a room made from New Room stays a room, however many are in it, so
        // "Marie alone" is a Collaboration room, not her one-on-one. Her one-on-one is her session:
        // Chat with Marie one on one makes it (once), and it is what the rest of this checks.
        let marieAlone = store.conversations.first { $0.title == "Marie alone" }
        check(marieAlone?.madeAs == .room && marieAlone?.sidebarAgent == nil, "the room made from New Room with only Marie stays a room (Collaboration Rooms)")
        check(store.sessions(with: marie, in: projectID).isEmpty && store.openOneOnOne(with: marie) && store.conversation.sidebarAgent == marie,
              "Chat with Marie one on one makes her session, apart from that room")
        check(store.selectConversation(sharedID, reconnect: false), "back in the shared room")
        let marieID = store.sessions(with: marie, in: projectID).first { !$0.archived }?.id
        check(marieID != nil && store.sessions(with: marie, in: projectID).count == 1, "Marie has one open one-on-one before Claude replies")
        if let marieID {
        check(store.selectConversation(marieID, reconnect: false), "her room can be given a line of history")
        store.conversation.messages = [Message(author: "Marie", text: "earlier note", state: "completed")]
        check(store.save() && store.selectConversation(sharedID, reconnect: false), "back in the shared room, with her history saved")
        store.setBackgroundRoom(true)
        store.conversation.recipient = "claude"
        check(store.save(), "the shared room's next message is for Claude")
        store.connect()
        func wait(_ label: String, _ ready: () -> Bool) async -> Bool {
            for _ in 0..<400 { if ready() { return true }; try? await Task.sleep(for: .milliseconds(25)) }
            print("WAIT \(label): status=\(store.status) busy=\(store.busy) connecting=\(store.connecting) claude=\(store.seats["claude"]?.state ?? "nil") \(store.seats["claude"]?.message ?? "")")
            return false
        }
        check(await wait("Claude connected") { !store.connecting && store.seats["claude"]?.state == "connected" }, "Claude is connected in the shared room")
        store.conversation.draft = "Claude, keep going in this room."
        let sendsBefore = RoomsForEveryoneTransport.sends
        store.send()
        check(await wait("Claude replying") { store.busy && store.conversation.messages.contains { $0.author == "Claude" && $0.state == "streaming" } }, "Claude is replying in the shared room")
        let whileReplying = store.oneOnOneOffer(for: marie)
        check(whileReplying.enabled && whileReplying.help.contains("keeps going"), "her existing room stays available while Claude is replying, and the help says the reply keeps going")
        check(store.openOneOnOne(with: marie) && store.conversation.id == marieID, "opening her existing room works while Claude is replying")
        check(store.conversation.messages.map(\.text) == ["earlier note"], "opening her room does not bring the shared room's reply with it")
        let request = store.savedConversation(sharedID)?.messages.last { $0.author == "Jason" }?.requestId
        let claude = RoomsForEveryoneTransport.made.first { $0.requests.contains(request ?? "") }
        if let handler = claude?.eventHandler {
            handler(.replace("in the shared room"))
            handler(.finished(status: "completed", message: nil))
        }
        let finished = await wait("Claude finished") { store.savedConversation(sharedID)?.messages.contains { $0.author == "Claude" && $0.state == "completed" && $0.text.contains("in the shared room") } == true }
        check(claude?.eventHandler != nil && finished, "Claude's reply finishes in the shared room")
        check(store.conversation.id == marieID && store.conversation.messages.map(\.text) == ["earlier note"], "Marie's room is unchanged when his reply finishes")
        check(store.selectConversation(sharedID, reconnect: false), "back to the shared room after his reply")
        check(store.openOneOnOne(with: marie) && store.conversation.id == marieID && store.conversation.messages.map(\.text) == ["earlier note"], "opening her again is the same room, with its history")
        check(store.sessions(with: marie, in: projectID).count == 1, "she still has only one one-on-one")
        check(RoomsForEveryoneTransport.sends == sendsBefore + 1, "opening her room did not send another message")
        }

        check(store.selectConversation(sharedID, reconnect: false), "the wait is checked from the shared room, not from inside her room")
        store.setBackgroundRoom(false)
        store.busy = true
        let held = store.oneOnOneOffer(for: marie)
        check(!held.enabled && held.help.contains("Finish or stop the current reply before opening"), "when this room can't be left, her existing room waits and the help says why")
        let making = store.oneOnOneOffer(for: hedy.agent)
        check(!making.enabled && making.help.contains("before making"), "a room that still has to be made waits, and the help says why")
        store.busy = false
        check(store.archiveConversation(adaID, archived: true), "Ada's room is archived again")
        store.busy = true
        let bringing = store.oneOnOneOffer(for: ada)
        check(!bringing.enabled && bringing.help.contains("before bringing"), "an archived room waits, and the help says why")
        store.busy = false

        let roomsFile = (try? String(contentsOfFile: "Sources/Silkwire/RoomCreation.swift", encoding: .utf8)) ?? ""
        let appFile = (try? String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)) ?? ""
        let teamFile = (try? String(contentsOfFile: "Sources/Silkwire/TeamPanel.swift", encoding: .utf8)) ?? ""
        check(roomsFile.contains("private var available: [String] { store.availableRoomTeammates(in: projectID) }"), "New Room still draws availableRoomTeammates")
        check(!roomsFile.contains("readSecret") && !roomsFile.contains("openRouterKeyStatus"), "drawing the room list does not read a key")
        // Beta 16: a click on her name opens the one-on-one (made when she has none), instead of a menu item.
        check(appFile.contains("openOneOnOneFromSidebar") && appFile.contains("store.openOneOnOne(with: agent, in: project)") && !appFile.contains("openRouterRooms(agent).first"),
              "her name always opens the one-on-one, instead of only when the room already exists")
        check(roomsFile.contains("canOpenOtherRooms") && roomsFile.contains("oneOnOneOffer"), "an existing open room uses the same switch as the sidebar")
        check(teamFile.contains("OpenRouterAddSheet"), "adding Marie to an existing shared room still uses the sheet that says what she will see")

        print("RoomsForEveryoneTests: \(count) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
