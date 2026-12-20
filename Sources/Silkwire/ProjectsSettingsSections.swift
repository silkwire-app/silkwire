import SwiftUI

extension ProjectLocation {
    static let noAccess = "Configured · access not granted"
}

/// Settings › Projects › Participants: who is in the current Project, and adding a teammate to
/// it. Moved from each teammate's Connections page (redesign 4); same store calls as before.
struct ProjectParticipantsSection: View {
    @ObservedObject var store: ConversationStore
    @State private var problem = ""
    var body: some View {
        SettingsGroup("Participants") {
            if let project = store.activeProject {
                let team = ConversationStore.liveTeam(project)
                // providers-1: only teammates the person added.
                ForEach(store.addedTeammates.filter { !RemoteTeammatePolicy.isRemote($0) }, id: \.self) { agent in
                    HStack {
                        Text(names[agent] ?? agent).font(SettingsPageMetrics.rowTitle)
                        Spacer()
                        if team.contains(agent) { Text("In this Project").foregroundStyle(.secondary) }
                        else {
                            Button("Add teammate to Project…") { add(agent, project: project) }
                                .disabled(store.storageError != nil || (agent == "grok" ? !store.everyRoomIdle : !store.canChangeConversation))
                        }
                    }
                }
                if !problem.isEmpty { Text(problem).font(.callout).foregroundStyle(.orange) }
                Text("Adding a teammate to the Project creates no provider session and sends nothing. Add them to a room from that room's Team panel.").font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Create or select a Project in the room to manage its participants.")
            }
        }
    }
    private func add(_ agent: String, project: Project) {
        let ok = agent == "grok" ? store.addGrokToProject(project.id) : store.addTeammateFromConnections(agent)
        problem = ok ? "" : "\(names[agent] ?? agent) couldn't be added right now. Try again when every room is idle."
    }
}

/// Settings › Projects › Folder access: what a teammate can read in the Project's folders, and
/// Verify access. Moved from each teammate's Connections page; same checks as before.
struct ProjectFolderAccessSection: View {
    @ObservedObject var store: ConversationStore
    @State private var agent = ""
    var body: some View {
        SettingsGroup("Folder access") {
            let team = store.activeProject.map(ConversationStore.liveTeam) ?? []
            if team.isEmpty {
                Text("No teammates in this Project yet.").foregroundStyle(.secondary)
            } else {
                SettingsControlRow(title: "Teammate") {
                    Picker("Teammate", selection: Binding(get: { team.contains(agent) ? agent : team[0] }, set: { agent = $0 })) {
                        ForEach(team, id: \.self) { Text(names[$0] ?? $0).tag($0) }
                    }.labelsHidden().fixedSize()
                }
                let who = team.contains(agent) ? agent : team[0]
                Text("Reading is shared across this Project's agents. Editing and building are granted separately.").font(.caption).foregroundStyle(.secondary)
                ForEach(store.activeProject?.connectedFolders ?? []) { folder in
                    HStack(alignment: .top) {
                        Image(systemName: "folder").foregroundStyle(SilkwireTheme.accent)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(folder.name).fontWeight(.medium)
                            Text(folder.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            if let issue = store.folderIssues[folder.id] { Text(issue).font(.caption).foregroundStyle(.orange).textSelection(.enabled) }
                            Text("Reading: " + store.accessDescription(folder, agent: who)).font(.caption).foregroundStyle(.secondary)
                            Text(store.builderDescription(folder, agent: who)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Verify access") { store.verifyAccess(folder, agent: who) }
                            .disabled(store.busy || store.connecting || !store.participants.contains(who) || store.seats[who]?.state != "connected" || store.folderIssues[folder.id] != nil)
                            .help("Checks reading in the open room, where \(names[who] ?? who) must be connected.")
                    }
                }
                if let project = store.activeProject, project.connectedFolders.isEmpty {
                    if let destination = project.destination, destination.available {
                        Text(destination.name + " · " + ProjectLocation.noAccess).font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("No folders connected. Add them with Edit Project….").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}
