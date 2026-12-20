import SwiftUI

/// Room membership is distinct from the recipients of one message. Missing data
/// preserves old rooms; an explicit empty or unavailable membership never widens.
enum RoomMembership {
    static func roster(_ available: [String], room: Conversation) -> [String] {
        guard let members = room.roomMembers else { return available }
        let selected = Set(members)
        return available.filter(selected.contains)
    }
    static func valid(name: String, members: [String], available: [String]) -> Bool {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !title.isEmpty && title.utf16.count <= 100 && !members.isEmpty
            && members.count == Set(members).count && members.allSatisfy(available.contains)
    }
}

extension ConversationStore {
    func availableRoomTeammates(in projectID: UUID?) -> [String] {
        guard let project = projects.first(where: { $0.id == projectID }) else { return [] }
        let local = Self.liveTeam(project).filter { agents.contains($0) && !RemoteTeammatePolicy.isRemote($0) }
        let base = local + signedInPickerTeammates.filter { !local.contains($0) }
        // Saved OpenRouter teammates, in the order they were saved: the same order and names
        // as the sidebar. No key is read to draw this list.
        return base + (preferences.openRouterSeats ?? []).map(\.agent).filter { !base.contains($0) }
    }

    /// Saved remote OpenClaw connections, such as Hedy. Her sign-in lives on her gateway.
    /// The account marker says Signed in only while this Mac's socket to that gateway is
    /// ready, so New Room and Web access use the saved connection instead of that marker.
    /// A placeholder project still contributes no local teammates.
    var remoteTeammatesForNewRoom: [String] {
        guard environment.remoteConnectionsEnabled, !environment.remoteTest else { return [] }
        return RemoteOpenClawCatalog.records.map(\.agent).filter { agents.contains($0) }
    }

    /// Signed-in accounts, Grok once that teammate exists, and each saved remote gateway.
    /// A placeholder's New Room uses this list and does not wake Eve, Claude, and Codex
    /// merely because nobody has been checked yet.
    var signedInPickerTeammates: [String] {
        let remote = remoteTeammatesForNewRoom
        var locals = agents.filter { !RemoteTeammatePolicy.isRemote($0) && accountMarker($0) == .signedIn }
        if preferences.grok.created, agents.contains("grok"), !locals.contains("grok") { locals.append("grok") }
        let chosen = Set(locals)
        return agents.filter { chosen.contains($0) || remote.contains($0) }
    }

    /// With no local sign-in yet, offer only teammates already added to this library.
    var newProjectTeammates: [String] {
        let signed = signedInPickerTeammates
        if agents.contains(where: { !RemoteTeammatePolicy.isRemote($0) && accountMarker($0) == .signedIn }) {
            return signed
        }
        return addedTeammates.filter { !RemoteTeammatePolicy.isRemote($0) } + remoteTeammatesForNewRoom
    }

    /// Edit Project keeps anyone already on the team visible, plus every saved teammate and
    /// anyone already in an open room. New Project lists `newProjectTeammates` and saved
    /// OpenRouter teammates. People already saved stay on the end if the catalog would skip them,
    /// so a later tick cannot drop them by rebuilding the list from the names on screen.
    func projectEditorTeammates(_ project: Project, isNew: Bool) -> [String] {
        let routers = (preferences.openRouterSeats ?? []).map(\.agent)
        if isNew {
            let base = newProjectTeammates
            return base + routers.filter { !base.contains($0) }
        }
        let inRooms = openRoomTeammateIDs(project.id)
        let offered = Set(newProjectTeammates).union(project.participants).union(inRooms).union(routers)
        let listed = agents.filter(offered.contains) + routers.filter { offered.contains($0) && !agents.contains($0) }
        let kept = project.participants.filter { !listed.contains($0) }
        let roomOnly = inRooms.filter { !listed.contains($0) && !kept.contains($0) }.sorted()
        return listed + kept + roomOnly
    }

    /// A new project starts with every listed teammate checked.
    func newProjectDraft() -> Project {
        var project = Project()
        project.participants = newProjectTeammates
        return project
    }
}

struct NewRoomSheet: View {
    @ObservedObject var store: ConversationStore
    let projectID: UUID?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var selected: Set<String> = []
    @State private var problem: String?
    @FocusState private var focused: Bool
    private var available: [String] { store.availableRoomTeammates(in: projectID) }
    private var members: [String] { available.filter(selected.contains) }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("New Room").font(.title2.weight(.semibold))
            TextField("Room name", text: $name).textFieldStyle(.roundedBorder).focused($focused)
                .onChange(of: name) { _, value in name = limitedUTF16(value, to: 100) }
            Text("Teammates").font(.headline)
            Text("Choose who belongs in this room. Message recipients can only be chosen from these teammates.").font(.callout).foregroundStyle(.secondary)
            if available.isEmpty {
                Text("Add a teammate to this Project in Teammates first.").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(available, id: \.self) { agent in
                            Toggle(names[agent] ?? agent, isOn: Binding(get: { selected.contains(agent) }, set: { included in
                                if included { selected.insert(agent) } else { selected.remove(agent) }
                            })).toggleStyle(.checkbox)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
                }.frame(height: min(180, CGFloat(available.count * 34)))
            }
            Text("A new, empty room. No existing history is copied, and nothing is sent until you press Send.").font(.caption).foregroundStyle(.secondary)
            if let problem { Text(problem).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create Room") {
                    if store.createListedRoom(in: projectID, name: name, members: members) { dismiss() }
                    else { problem = "Couldn't create the room. Check its name and teammates, or finish the current reply, then try again." }
                }.buttonStyle(.borderedProminent).filledControl().keyboardShortcut(.defaultAction)
                    .disabled(!store.canChangeConversation || !RoomMembership.valid(name: name, members: members, available: available))
            }
        }.padding(28).frame(width: 460).accentTint()
            .onAppear { focused = true }
            .onChange(of: available) { _, value in selected.formIntersection(value) }
    }
}

/// Who is ticked in Participants, and who a new message may reach. A tick is not a room:
/// unticking leaves the rooms and their history, and the next send leaves that teammate off.
enum ProjectMessageGate {
    /// The same rule as `ConversationStore.liveTeam`: a placeholder has nobody until someone chooses.
    static func onLiveTeam(_ agent: String, project: Project) -> Bool {
        project.autoPlaceholder == true ? false : project.participants.contains(agent)
    }
    static func ticked(_ agent: String, project: Project, openRooms: Set<String>) -> Bool {
        if project.silenced?.contains(agent) == true { return false }
        if project.guestParticipants?.contains(agent) == true { return true }
        if onLiveTeam(agent, project: project) { return true }
        return openRooms.contains(agent)
    }
    static func recipients(_ proposed: [String], project: Project, openRooms: Set<String>) -> [String] {
        proposed.filter { ticked($0, project: project, openRooms: openRooms) }
    }
}

extension ConversationStore {
    /// Teammates in this Project's open rooms: a one-on-one, an explicit member, a remote
    /// member, or an OpenRouter member. Archived rooms do not count.
    func openRoomTeammateIDs(_ projectID: UUID) -> Set<String> {
        var rooms = conversations.filter { $0.projectID == projectID && !$0.archived }
        if conversation.projectID == projectID, !conversation.archived {
            if let index = rooms.firstIndex(where: { $0.id == conversation.id }) { rooms[index] = conversation }
            else { rooms.append(conversation) }
        }
        var ids = Set<String>()
        for room in rooms {
            if let focused = room.focusedAgent { ids.insert(focused) }
            room.roomMembers?.forEach { ids.insert($0) }
            room.remoteParticipants?.forEach { ids.insert($0) }
            room.openRouterMembers?.forEach { ids.insert($0.agent) }
        }
        return ids
    }

    /// Ticked in Participants beyond the live host team: already in an open room, or an
    /// OpenRouter teammate who was ticked, unless they were unticked.
    func projectTeammateTicked(_ agent: String, in project: Project) -> Bool {
        ProjectMessageGate.ticked(agent, project: project, openRooms: openRoomTeammateIDs(project.id))
            && !ConversationStore.liveTeam(project).contains(agent)
    }

    /// Tick or untick one teammate. The rest of the saved team is kept, in its saved order,
    /// including someone this window does not show. Rooms are not touched.
    func setProjectTeammate(_ agent: String, included: Bool, on project: inout Project) {
        // A placeholder's stored names are not a chosen team. Ticking one host teammate
        // makes exactly that teammate live. An OpenRouter tick does not wake the others.
        if project.autoPlaceholder == true && !OpenRouterSeat.owns(agent) {
            guard included else { return }
            project.autoPlaceholder = nil
            project.participants = [agent]
            project.silenced = nil
            project.guestParticipants = nil
            return
        }
        var quiet = project.silenced ?? []
        var guests = project.guestParticipants ?? []
        if included {
            quiet.removeAll { $0 == agent }
            if OpenRouterSeat.owns(agent) {
                if !guests.contains(agent) { guests.append(agent) }
            } else if !project.participants.contains(agent) {
                project.participants.append(agent)
            }
        } else {
            if !quiet.contains(agent) { quiet.append(agent) }
            project.participants.removeAll { $0 == agent }
            guests.removeAll { $0 == agent }
        }
        project.silenced = quiet.isEmpty ? nil : quiet
        project.guestParticipants = guests.isEmpty ? nil : guests
    }

    /// The New Room button. One OpenRouter teammate is her one-on-one. Marie with others is
    /// added to that new room. The room starts empty, so nothing already written is shared
    /// with her, and nothing is sent. Adding her to an existing shared room is still the sheet.
    @discardableResult func createListedRoom(in projectID: UUID?, name: String, members: [String], reconnect: Bool = true) -> Bool {
        let routers = members.filter(OpenRouterSeat.owns)
        let onlyRouter = !routers.isEmpty && routers.count == members.count
        guard createRoom(in: projectID, name: name, members: members, reconnect: reconnect && !onlyRouter) else { return false }
        if conversation.focusedAgent != nil {
            guard routers.count == 1 else { return true }
            conversation.roomMembers = [routers[0]]
            conversation.recipient = routers[0]
            conversation.openRouterMembers = nil
            return save()
        }
        for agent in routers {
            do { try setOpenRouterRoomMember(agent, included: true, sharing: .fromNow) }
            catch { return false }
        }
        return true
    }

    /// The one-on-one a click on `agent`'s name in `project` goes to (Beta 16 fix 1): that Project's
    /// open room with them, else that Project's archived one, else a new one there. Only rooms whose
    /// `projectID` is `project` count, so a click under Project B never opens, offers or restores
    /// Project A's room. `project` nil means the open room's Project. The offer and the click both
    /// read this one answer, so the menu and the click always agree.
    func oneOnOneTarget(for agent: String, in project: UUID? = nil) -> OneOnOneOffer.Target {
        let projectID = project ?? conversation.projectID
        // Every saved room, the open one read live (and counted even if it isn't in the list yet).
        let saved = conversations.map { $0.id == conversation.id ? conversation : $0 }
        // Sidebar build: their sessions only (a room made from a room's + with just them stays a
        // room), oldest first: the one their row in the sidebar stands for.
        let rooms = (saved.contains { $0.id == conversation.id } ? saved : [conversation] + saved)
            .filter { $0.projectID == projectID && $0.sidebarAgent == agent }
            .sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
        if let open = rooms.first(where: { !$0.archived }) { return .open(open.id) }
        if let archived = rooms.first { return .restore(archived.id) }
        return .create
    }

    /// Whether a click on `agent`'s name in `project` can open their one-on-one right now, what it
    /// will do, and the help that says so or says why not. An existing open room uses the same switch
    /// as the sidebar (`canOpenOtherRooms`), so it opens while a reply is still coming in. Bringing an
    /// archived room back, or making the first one, still waits until this room is idle.
    func oneOnOneOffer(for agent: String, in project: UUID? = nil) -> OneOnOneOffer {
        let target = oneOnOneTarget(for: agent, in: project)
        let name = names[agent] ?? "this teammate"
        switch target {
        case .open(let id):
            if id == conversation.id || canOpenOtherRooms {
                return OneOnOneOffer(enabled: true, help: "Opens your room with just \(name). A reply already running in this room keeps going.", target: target)
            }
            return OneOnOneOffer(enabled: false, help: "Finish or stop the current reply before opening \(name)'s room.", target: target)
        case .restore:
            guard canChangeConversation else {
                return OneOnOneOffer(enabled: false, help: "Finish or stop the current reply before bringing \(name)'s room back.", target: target)
            }
            return OneOnOneOffer(enabled: true, help: "Brings back your archived room with \(name) in this Project.", target: target)
        case .create:
            guard canChangeConversation else {
                return OneOnOneOffer(enabled: false, help: "Finish or stop the current reply before making \(name)'s room.", target: target)
            }
            return OneOnOneOffer(enabled: true, help: "Makes a room with just \(name) in this Project. Nothing is sent.", target: target)
        }
    }

    /// A click on a teammate's name (Beta 16), formerly "Chat with … one on one". Goes where
    /// `oneOnOneTarget` says, in `project` only (the sidebar card clicked; the open room's when nil):
    /// that Project's room with them, its archived one brought back, or a new one made there. It
    /// never sends anything: the new room starts empty and the room left keeps its draft.
    @discardableResult func openOneOnOne(with agent: String, in project: UUID? = nil) -> Bool {
        composerFlush?() // typing not yet committed belongs to the room being left
        let projectID = project ?? conversation.projectID
        switch oneOnOneTarget(for: agent, in: projectID) {
        case .open(let id):
            if id == conversation.id { return true }
            return selectConversation(id)
        case .restore(let id):
            guard archiveConversation(id, archived: false) else { return false }
            if id == conversation.id { return true }
            return selectConversation(id)
        case .create:
            guard let name = names[agent] else { return false }
            if OpenRouterSeat.owns(agent) {
                guard createListedRoom(in: projectID, name: name + " · one on one", members: [agent], reconnect: false) else { return false }
                conversation.markSession(with: agent)
                return save()
            }
            return newFocusedChat(with: agent, in: projectID)
        }
    }

    /// Sidebar build: every session with `agent` in `project` (archived ones too), oldest first.
    func sessions(with agent: String, in project: UUID?) -> [Conversation] {
        let saved = conversations.map { $0.id == conversation.id ? conversation : $0 }
        return (saved.contains { $0.id == conversation.id } ? saved : [conversation] + saved)
            .filter { $0.projectID == project && $0.sidebarAgent == agent && !isBootstrapRoom($0) }
            .sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
    }
    /// Sidebar build: the Project's teammates, as its sidebar card lists them (whoever is online):
    /// its team, teammates with a session here, remote teammates in its rooms and saved
    /// OpenRouter teammates. Collaboration Rooms' + offers the one-teammate choice when this is one.
    func projectTeammates(_ projectID: UUID) -> [String] {
        guard let project = projects.first(where: { $0.id == projectID }) else { return [] }
        let saved = conversations.map { $0.id == conversation.id ? conversation : $0 }
        let rooms = (saved.contains { $0.id == conversation.id } ? saved : [conversation] + saved)
            .filter { $0.projectID == projectID && !$0.archived && !isBootstrapRoom($0) }
        var out: [String] = []
        func add(_ agent: String) { if !out.contains(agent) { out.append(agent) } }
        sidebarTeam(project).forEach(add)
        SidebarOrder.sessionAgents(rooms).forEach(add)
        rooms.flatMap { $0.remoteParticipants ?? [] }.forEach(add)
        openRouterSidebarSeats(projectID).map(\.agent).forEach(add)
        return out
    }
    /// What "New chat with …" names its session: "Codex 2", "Codex 3"… (the first stays the
    /// teammate's own one-on-one). Never a name one of their sessions here already has.
    func nextSessionTitle(with agent: String, in project: UUID?) -> String? {
        guard let name = names[agent] else { return nil }
        let existing = sessions(with: agent, in: project)
        guard !existing.isEmpty else { return name + " · one on one" }
        let titles = Set(existing.map(\.title))
        var number = existing.count + 1
        while titles.contains("\(name) \(number)") { number += 1 }
        return "\(name) \(number)"
    }
    /// Sidebar build: "New chat with <agent>" in their •••. Always a new private session with just
    /// them in `project`, listed under their row. Nothing is sent; the room left keeps its draft.
    @discardableResult func newChat(with agent: String, in project: UUID? = nil) -> Bool {
        composerFlush?() // typing not yet committed belongs to the room being left
        let projectID = project ?? conversation.projectID
        guard let title = nextSessionTitle(with: agent, in: projectID) else { return false }
        if OpenRouterSeat.owns(agent) {
            guard createListedRoom(in: projectID, name: title, members: [agent], reconnect: false) else { return false }
            conversation.markSession(with: agent)
            return save()
        }
        guard newFocusedChat(with: agent, in: projectID) else { return false }
        guard conversation.title != title else { return true }
        conversation.title = title
        return save()
    }
}

/// Help and availability for "Chat with … one on one".
struct OneOnOneOffer: Equatable {
    /// Where the click goes, in the clicked row's Project only.
    enum Target: Equatable { case open(UUID), restore(UUID), create }
    var enabled: Bool
    var help: String
    var target: Target = .create
}

