import AppKit
import SwiftUI
import Foundation

// Sidebar build, items 2–7: the store and the rules behind the sidebar. Synthetic libraries in
// the test's own temporary folder only (JSON and SQLite); nothing reaches a provider.

@MainActor private final class SidebarTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-sidebar-" + UUID().uuidString); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {}
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

@main struct SidebarBuildTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let files = FileManager.default
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("SidebarBuild-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        // MARK: 3. What a conversation was made as, on disk
        var session = Conversation(); session.focusedAgent = "claude"; session.markSession(with: "claude")
        var room = Conversation(); room.focusedAgent = "codex"; room.roomMembers = ["codex"]; room.markRoom()
        let legacy: Conversation = { var c = Conversation(); c.focusedAgent = "claude"; return c }()
        let coded = try JSONDecoder().decode([Conversation].self, from: JSONEncoder().encode([session, room, legacy]))
        check(coded[0].madeAs == .session && coded[0].sessionAgent == "claude" && coded[0].sidebarAgent == "claude", "3: a session keeps its kind and teammate through encoding")
        check(coded[1].madeAs == .room && coded[1].sidebarAgent == nil, "3: a room made with one teammate stays a room (listed under Collaboration Rooms)")
        check(coded[2].madeAs == nil && coded[2].sidebarAgent == "claude", "3: a conversation from before this build is listed as before (a one-on-one under its teammate)")
        let legacyJSON = String(data: try JSONEncoder().encode(legacy), encoding: .utf8) ?? ""
        check(!legacyJSON.contains("madeAs") && !legacyJSON.contains("sessionAgent"), "3: nothing new is written for a conversation that has no kind recorded")
        var future = try JSONSerialization.jsonObject(with: JSONEncoder().encode(session)) as! [String: Any]
        future["madeAs"] = "lounge"
        let unknown = try JSONDecoder().decode(Conversation.self, from: JSONSerialization.data(withJSONObject: future))
        check(unknown.madeAs == nil && unknown.id == session.id, "3: a kind from a later build reads as not recorded, and the conversation still opens")
        var grown = coded[0]; grown.roomMembers = ["claude", "codex"]; grown.focusedAgent = nil
        check(grown.sidebarAgent == "claude", "3: a session stays a session however many teammates are in it")

        // MARK: 2. Order: oldest on top, never moved by activity
        let base = Date(timeIntervalSinceNow: -10_000)
        func made(_ title: String, _ offset: Double, agent: String? = nil) -> Conversation {
            var c = Conversation(); c.title = title; c.createdAt = base.addingTimeInterval(offset); c.updatedAt = base.addingTimeInterval(9_000 - offset)
            if let agent { c.focusedAgent = agent; c.markSession(with: agent) } else { c.markRoom() }
            return c
        }
        var rows = [made("Third", 300), made("First", 100), made("Second", 200, agent: "codex"), made("Fourth", 400, agent: "claude"), made("Fifth", 500, agent: "codex")]
        check(SidebarOrder.byCreation(rows).map(\.title) == ["First", "Second", "Third", "Fourth", "Fifth"], "2: rows are in creation order, oldest on top (not by last activity)")
        rows[1].updatedAt = Date(); rows[1].draft = "a draft"; rows[1].messages.append(Message(author: "Claude", text: "a reply", state: "completed"))
        rows[2].updatedAt = Date().addingTimeInterval(5)
        check(SidebarOrder.byCreation(rows.reversed()).map(\.title) == ["First", "Second", "Third", "Fourth", "Fifth"], "2: replies, drafts, activity and input order never move a row")
        check(SidebarOrder.sessionAgents(rows) == ["codex", "claude"], "2: teammates are listed by their first session, oldest first")
        let tied = made("Tie A", 100), tiedB: Conversation = { var c = made("Tie B", 100); return c }()
        check(SidebarOrder.byCreation([tied, tiedB]).map(\.id) == SidebarOrder.byCreation([tiedB, tied]).map(\.id), "2: two rows made at the same moment keep one fixed order")

        // MARK: 3. Nested session labels
        check(SidebarSessionLabel.label(made("Codex · one on one", 1, agent: "codex"), name: "Codex", position: 2) == "Codex 2", "3: a nested session with Silkwire's own title is labeled “Codex 2”")
        check(SidebarSessionLabel.label(made("Research", 1, agent: "codex"), name: "Codex", position: 3) == "Research", "3: a renamed session shows its room name")
        check(SidebarSessionLabel.label(made("Codex 3", 1, agent: "codex"), name: "Codex", position: 3) == "Codex 3", "3: “New chat with Codex”'s own title is shown as is")
        check(!SidebarSessionLabel.label(made("Team conversation", 1, agent: "codex"), name: "Codex", position: 2).contains("Started") , "3: no “Started …” line")

        // MARK: 6. Project header name
        var placeholder = Project(); placeholder.name = "Silkwire"; placeholder.autoPlaceholder = true
        var named = Project(); named.name = "Silkwire"; named.autoPlaceholder = false
        var chats = Project(); chats.name = "Chats"; chats.folderFreeChats = true
        var renamed = Project(); renamed.name = "Launch"; renamed.folderFreeChats = true
        check(SidebarProjectName.shown(placeholder, unusedPlaceholder: true) == "My Project" && SidebarProjectName.shown(placeholder, unusedPlaceholder: false) == "My Project",
              "6: the Project Silkwire made reads “My Project”")
        check(SidebarProjectName.shown(chats, unusedPlaceholder: false) == "My Project", "6: setup's folder-free Project reads “My Project” too")
        check(SidebarProjectName.shown(named, unusedPlaceholder: false) == "Silkwire" && SidebarProjectName.shown(renamed, unusedPlaceholder: false) == "Launch",
              "6: a Project the person named shows its own name (“Silkwire” included)")

        // MARK: 3/4. The store: New chat, rooms, the one-teammate count, restart
        let library = root.appendingPathComponent("Library")
        try files.createDirectory(at: library, withIntermediateDirectories: true)
        var project = Project(); project.name = "Launch"; project.participants = ["claude", "codex"]; project.autoPlaceholder = false
        var solo = Project(); solo.name = "Solo"; solo.participants = ["codex"]; solo.autoPlaceholder = false
        var team = Conversation(); team.projectID = project.id; team.title = "Team conversation"; team.roomMembers = project.participants; team.recipient = "team"; team.createdAt = base
        var oldOne = Conversation(); oldOne.projectID = project.id; oldOne.title = "Claude · one on one"; oldOne.focusedAgent = "claude"; oldOne.recipient = "claude"; oldOne.createdAt = base.addingTimeInterval(60)
        var soloRoom = Conversation(); soloRoom.projectID = solo.id; soloRoom.title = "Codex · one on one"; soloRoom.focusedAgent = "codex"; soloRoom.recipient = "codex"; soloRoom.createdAt = base.addingTimeInterval(120)
        var preferences = WorkspacePreferences(); preferences.reduceMotion = true; preferences.completionChime = false; preferences.grok.created = false
        var workspace = ConversationWorkspace(activeID: team.id, conversations: [team, oldOne, soloRoom], projects: [project, solo], preferences: preferences)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: library)
        func open(_ sqlite: Bool, at directory: URL = library) -> ConversationStore {
            let environment = WorkspaceEnvironment(staging: true, library: directory)
            return ConversationStore(directory: directory, transportFactory: { _, _ in SidebarTransport() }, environment: environment, workspaceSandbox: environment, sqlite: sqlite)
        }
        _ = env
        func pump(_ seconds: Double = 0.2) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        func all(_ store: ConversationStore) -> [Conversation] { store.conversations.map { $0.id == store.conversation.id ? store.conversation : $0 } + (store.conversations.contains { $0.id == store.conversation.id } ? [] : [store.conversation]) }
        func find(_ store: ConversationStore, _ title: String) -> Conversation? { all(store).first { $0.title == title } }

        var holder: ConversationStore? = open(false)
        var store: ConversationStore { holder! }
        /// Quit: the store is let go, and its library lock with it, before the next one opens.
        func quit() {
            holder?.shutdown()
            weak var gone = holder
            holder = nil
            for _ in 0..<50 where gone != nil { pump(0.1) }
            check(gone == nil, "quit: the store is freed, so its library lock is released")
        }
        guard store.storageError == nil else { throw nativeFailure("fixture library did not open: \(store.storageError ?? "")") }
        check(store.projectTeammates(project.id) == ["claude", "codex"], "4: a Project with two teammates counts two (Collaboration Rooms' + opens New Room)")
        check(store.projectTeammates(solo.id) == ["codex"], "4: a Project with one teammate counts one (Collaboration Rooms' + offers the short choice)")

        check(store.newChat(with: "claude", in: project.id), "3: New chat with Claude starts a session")
        pump()
        let second = store.conversation
        check(second.title == "Claude 2" && second.madeAs == .session && second.sessionAgent == "claude" && second.projectID == project.id,
              "3: …named “Claude 2”, a session with Claude in this Project, and it is the open one (\(second.title))")
        check(store.newChat(with: "claude", in: project.id) && store.conversation.title == "Claude 3", "3: the next is “Claude 3” (\(store.conversation.title))")
        pump()
        let sessions = store.sessions(with: "claude", in: project.id).map(\.title)
        check(sessions == ["Claude · one on one", "Claude 2", "Claude 3"], "3: Claude's sessions nest in creation order, the old one-on-one first (\(sessions))")
        check(store.createRoom(in: project.id, name: "Codex only", members: ["codex"], reconnect: false), "3: a room made from Collaboration Rooms with one teammate")
        pump()
        check(store.conversation.madeAs == .room && store.conversation.sidebarAgent == nil, "3: …stays under Collaboration Rooms, though only Codex is in it")
        check(store.sessions(with: "codex", in: project.id).isEmpty && store.nextSessionTitle(with: "codex", in: project.id) == "Codex · one on one",
              "3: Codex has no session yet: New chat with Codex makes their first (“Codex · one on one”)")

        // Rename a session; put a second teammate in it.
        if let claude2 = find(store, "Claude 2") {
            store.renameConversation("Research", id: claude2.id); pump()
            check(find(store, "Research")?.madeAs == .session && find(store, "Research")?.sessionAgent == "claude", "3: a renamed session is still Claude's session")
        } else { check(false, "3: Claude 2 is saved") }
        if let research = find(store, "Research"), store.selectConversation(research.id, reconnect: false) {
            pump()
            store.conversation.roomMembers = ["claude", "codex"]; store.conversation.recipient = "team"; store.conversation.focusedAgent = nil
            check(store.save(), "3: Codex joins the Research session")
            check(store.conversation.sidebarAgent == "claude", "3: …and it is still listed under Claude")
        } else { check(false, "3: Research reopens") }
        // Reopen another room and come back.
        if let teamID = find(store, "Team conversation")?.id, store.selectConversation(teamID, reconnect: false), let codexOnly = find(store, "Codex only"), store.selectConversation(codexOnly.id, reconnect: false) {
            pump()
            check(store.conversation.madeAs == .room, "3: a room reopened is still a room")
        } else { check(false, "3: rooms reopen") }
        let beforeRestart = all(store).reduce(into: [UUID: String]()) { $0[$1.id] = "\($1.madeAs?.rawValue ?? "-")/\($1.sessionAgent ?? "-")/\($1.title)" }
        quit()

        // MARK: 3. Restart (JSON), then the same library in SQLite, then restart SQLite
        holder = open(false); pump()
        var afterJSON = all(store).reduce(into: [UUID: String]()) { $0[$1.id] = "\($1.madeAs?.rawValue ?? "-")/\($1.sessionAgent ?? "-")/\($1.title)" }
        check(afterJSON == beforeRestart, "3: after a restart every conversation is still what it was made as (\(afterJSON.count) conversations)")
        if afterJSON != beforeRestart { print("    before \(beforeRestart.values.sorted())\n    after \(afterJSON.values.sorted()) error \(store.storageError ?? "none")") }
        quit()
        let sqliteLibrary = root.appendingPathComponent("SQLiteLibrary")
        try files.copyItem(at: library, to: sqliteLibrary)
        holder = open(true, at: sqliteLibrary); pump()
        guard store.storageError == nil else { throw nativeFailure("SQLite copy did not open: \(store.storageError ?? "")") }
        afterJSON = all(store).reduce(into: [UUID: String]()) { $0[$1.id] = "\($1.madeAs?.rawValue ?? "-")/\($1.sessionAgent ?? "-")/\($1.title)" }
        check(afterJSON == beforeRestart, "3: the same library opened as SQLite keeps every kind")
        check(store.newChat(with: "codex", in: project.id), "3: New chat with Codex in the SQLite library")
        pump()
        let codexFirst = store.conversation.id
        check(store.conversation.title == "Codex · one on one" && store.conversation.sessionAgent == "codex", "3: …Codex's first session")
        store.renameConversation("Codex desk", id: codexFirst); pump()
        quit()
        holder = open(true, at: sqliteLibrary); pump()
        let reopened = all(store).first { $0.id == codexFirst }
        check(reopened?.madeAs == .session && reopened?.sessionAgent == "codex" && reopened?.title == "Codex desk", "3: SQLite restart: the renamed session is still Codex's session")
        check(all(store).first { $0.title == "Codex only" }?.madeAs == .room, "3: SQLite restart: the one-teammate room is still a room")
        quit()

        // MARK: Source checks for the view (items 3–7)
        let app = (try? String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)) ?? ""
        let status = (try? String(contentsOfFile: "Sources/Silkwire/SidebarRoomStatus.swift", encoding: .utf8)) ?? ""
        check(status.contains("Label(\"New chat with \\(name)\", systemImage: \"plus.bubble\")") && app.contains("newChat: { newChat(with: agent, project: project.id) }"),
              "3: “New chat with <agent>” is in the agent's ••• menu")
        check(app.contains("SidebarSectionTitle(title: \"Collaboration Rooms\")") && app.contains("Text(\"New room\").fixedSize()") && !app.contains("ViewThatFits(in: .horizontal) {\n                        HStack(spacing: 4) { SidebarSectionTitle(title: \"Collaboration Rooms\")"),
              "3/6: the heading stays “Collaboration Rooms” and “+ New room” keeps its words (no icon-only fallback)")
        check(!app.contains("SidebarChatLine") && !app.contains("SidebarRoomSubtitle(status:"), "5: no “Started …” or second status line in the sidebar's rows")
        check(app.contains(".frame(height: SidebarLayout.roomRowHeight)") && status.contains(".frame(height: SidebarLayout.agentRowHeight)") && status.contains(".frame(height: SidebarLayout.nestedRowHeight)"),
              "5: every row has one fixed height")
        check(SidebarOneTeammateSheet.title == "Another conversation or another teammate?" && SidebarOneTeammateSheet.anotherChat("Codex") == "Another chat with Codex"
              && SidebarOneTeammateSheet.addLine == "Add a teammate, then choose who joins each room." && SidebarOneTeammateSheet.addButton == "Add a teammate…",
              "4: the one-teammate choice's words")
        check(app.contains("let team = store.projectTeammates(project.id)\n        if team.count == 1"), "4: the choice counts the Project's teammates, not who is online")
        check(SidebarLayout.nestLimit == 3 && SidebarLayout.highlightInset > 0, "3/5: a nest folds past three; the highlight sits inside the card's border")

        print("SidebarBuildTests: \(checks) checks, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
