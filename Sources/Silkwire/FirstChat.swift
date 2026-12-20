import Foundation

// Setup's last step (onboarding-picker-1, Dec 13 2026). "Start chatting" opens the first room
// with every teammate who finished connecting: no Project to name, no folder to pick, no file
// grant. The room lives in the library's own folder-free container (the automatic "Silkwire"
// Project a new library starts with: no folders, no destination), so it saves and reopens like
// any room and nothing ever asks for folder access. Opening it sends nothing.

/// The Connect step's bottom button, from the provider layer's states. Pure, so tests check it.
struct SetupConnectPlan: Equatable {
    let seats: [ProviderSeat]
    let total: Int
    var title: String { "Continue" }
    var enabled: Bool { !seats.isEmpty }
    var reason: String {
        guard enabled else { return "Connect at least one teammate to continue." }
        let count = "\(seats.count) of \(total) connected."
        return seats.count < total ? count + " You can connect the others later." : count
    }
}

enum SetupFlow {
    /// Seats that finished connecting, from the picked providers, in picker order.
    static func readySeats(selected: [SetupProvider], states: [SetupProvider: ProviderSetupState]) -> [ProviderSeat] {
        var seen = Set<String>()
        return selected.flatMap { states[$0]?.readySeats ?? [] }.filter { seen.insert($0.agent).inserted }
    }

    static func connectPlan(selected: [SetupProvider], states: [SetupProvider: ProviderSetupState], routerCount: Int = 0) -> SetupConnectPlan {
        let seats = readySeats(selected: selected, states: states)
        // A single OpenRouter card can represent several named teammates.
        let total = selected.reduce(0) { count, provider in
            count + (provider == .openRouter ? max(1, routerCount, states[provider]?.seats.count ?? 0) : 1)
        }
        return SetupConnectPlan(seats: seats, total: total)
    }

    /// A teammate that worked here before and was signed out is reconnected; one whose app is on this
    /// Mac (found, or still here after a sign-in that didn't finish) is connected (Dec 13: "Set up"
    /// read as if it still had to be installed); everyone else is set up.
    static func actionTitle(_ provider: SetupProvider, _ state: ProviderSetupState, appHere: Bool = false) -> String {
        if case .reconnectNeeded = state { return "Reconnect \(state.seats.first?.name ?? provider.familiarName)" }
        if state.isFound || (appHere && provider != .openRouter) { return "Connect \(provider.familiarName)" }
        return "Set up \(provider.familiarName)"
    }

    /// The first room's title: a one-on-one, or a group.
    static func roomTitle(_ seats: [ProviderSeat]) -> String {
        seats.count == 1 ? seats[0].name + " · one on one" : "Group chat"
    }
}

@MainActor extension ConversationStore {
    /// Setup's Start chatting. `seats` are the teammates who finished connecting; `recipients` is who
    /// the first message is for (required when there are several; a one-on-one is its own recipient).
    /// With `project` nil the room is folder-free: a brand-new library's untouched starter becomes the
    /// room (so no empty "Get started" room is left behind); otherwise a new room in the open container.
    /// Nothing is sent. Returns false, changing nothing it can avoid, if it can't be saved.
    @discardableResult func startFirstChat(seats: [ProviderSeat], recipients: [String], project chosen: UUID? = nil) -> Bool {
        var seen = Set<String>()
        let members = seats.map(\.agent).filter { seen.insert($0).inserted }
        guard !members.isEmpty, canChangeConversation, storageError == nil else { return false }
        let one = members.count == 1
        guard one || (!recipients.isEmpty && Set(recipients).isSubset(of: members)) else { return false }
        let routers = members.filter(OpenRouterSeat.owns), hosts = members.filter { !OpenRouterSeat.owns($0) }
        let title = SetupFlow.roomTitle(seats)

        if chosen == nil, isBootstrapRoom(conversation), let projectID = conversation.projectID,
           let project = projects.first(where: { $0.id == projectID }) {
            // The untouched starter of the automatic container becomes the first room.
            var team = project
            team.folderFreeChats = true
            team.name = "Chats"
            if !hosts.isEmpty { team.participants = hosts; team.autoPlaceholder = nil }
            guard updateProject(team, reconnect: false) else { return false }
            conversation.title = title
            if one {
                conversation.focusedAgent = members[0]; conversation.recipient = members[0]
                conversation.roomMembers = members
            } else {
                conversation.roomMembers = hosts
            }
            guard save() else { return false }
        } else {
            // Never inherit a previously opened project's folder grants when setup is resumed.
            if chosen == nil {
                var container = Project()
                container.name = "Chats"
                container.folderFreeChats = true
                if hosts.isEmpty { container.autoPlaceholder = true } else { container.participants = hosts }
                guard createProject(container, conversationTitle: title, reconnect: false) else { return false }
                conversation.roomMembers = one ? members : hosts
                if one { conversation.focusedAgent = members[0]; conversation.recipient = members[0] }
                guard save() else { return false }
            } else {
                guard createRoom(in: chosen, name: title, members: one ? members : hosts.isEmpty ? routers : hosts, reconnect: false) else { return false }
            }
            // One host plus OpenRouter teammates is still a group, not a one-on-one.
            if !one, conversation.focusedAgent != nil {
                conversation.focusedAgent = nil; conversation.recipient = "team"
                guard save() else { return false }
            }
        }
        // Sidebar build: setup's first chat is a private session with its one teammate, or a room.
        if one { conversation.markSession(with: members[0]) } else { conversation.markRoom() }
        guard save() else { return false }
        if !one {
            for router in routers where !(conversation.openRouterMembers ?? []).contains(where: { $0.agent == router }) {
                do { try setOpenRouterRoomMember(router, included: true, sharing: .fromNow) } catch { return false }
            }
            let picked = Set(recipients)
            conversation.recipient = participants.filter(picked.contains).joined(separator: ",")
            guard !conversation.recipient.isEmpty, save() else { return false }
        }
        status = "Room ready. Nothing has been sent."
        connect()
        return true
    }
}

@MainActor extension ConversationStore {
    /// Continue setup's ending: the person named a Project. Its own folder is made inside Projects
    /// home when one was chosen; no read grant is made (that stays in Permissions). The first room
    /// is the same as Start chatting's: every ready teammate, chosen recipients, nothing sent.
    /// Returns nil on success, or what went wrong in plain words.
    func startFirstProject(name raw: String, brief: String?, home: ProjectLocation?, seats: [ProviderSeat], recipients: [String]) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen = Set<String>()
        let members = seats.map(\.agent).filter { seen.insert($0).inserted }
        let hosts = members.filter { !OpenRouterSeat.owns($0) }, routers = members.filter(OpenRouterSeat.owns)
        guard !name.isEmpty else { return "Give the project a name, or leave it blank to start chatting without one." }
        guard !hosts.isEmpty else { return "A project needs a teammate who runs on this Mac. Clear the name to start chatting without a project." }
        let one = members.count == 1
        guard one || (!recipients.isEmpty && Set(recipients).isSubset(of: members)) else { return "The room needs a valid recipient." }
        guard canChangeConversation else { return "Finish or stop the current reply first." }
        var project = Project()
        project.name = name
        project.brief = brief
        project.participants = hosts
        if let home {
            guard home.available else { return "Projects home is unavailable at \(home.path). Choose it again, or clear the location." }
            do { project.destination = try registerProjectFolder(.create(home: home, name: name), for: project.id) }
            catch { return error.localizedDescription }
        }
        guard createProject(project, conversationTitle: SetupFlow.roomTitle(seats), reconnect: false, focusedAgent: one ? hosts[0] : nil) else {
            return "Couldn't create your project right now. Your answers are saved. Try again."
        }
        retireUnusedPlaceholder(keeping: project.id)
        if !one {
            for router in routers {
                do { try setOpenRouterRoomMember(router, included: true, sharing: .fromNow) } catch { return error.localizedDescription }
            }
            let picked = Set(recipients)
            conversation.recipient = participants.filter(picked.contains).joined(separator: ",")
            guard !conversation.recipient.isEmpty, save() else { return "Your project is ready, but who gets the first message couldn't be saved. Choose them in the room." }
        }
        status = "Project ready. Nothing has been sent."
        connect()
        return nil
    }
}
