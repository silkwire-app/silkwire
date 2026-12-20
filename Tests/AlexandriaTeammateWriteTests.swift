import Foundation
import AppKit

// focused-update-1, part 4: teammates create and edit Alexandria pages. Through the real
// store and NativeRoom with a scripted teammate; synthetic library only. Jason's open draft is
// put where the drawer keeps it (this process's preferences, saved and restored). Only APIs
// that exist on ffecc9c are used, so the base run fails on behaviour.

@MainActor final class WriterTeammate: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var deliversCapabilities: Bool { true }
    var sent: [(text: String, capabilities: String)] = []
    var script: [(String) -> String] = []
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        sent.append((text, capabilities))
        let reply = script.isEmpty ? "Done." : script.removeFirst()(text)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(5))
            self?.eventHandler?(.delta(reply)); self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic transport") }
}

@main struct AlexandriaTeammateWriteTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        var failures = 0
        func check(_ ok: Bool, _ label: String) { print((ok ? "PASS " : "FAIL ") + label); if !ok { failures += 1 } }
        func wait(_ label: String, seconds: Double = 30, _ predicate: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !predicate() {
                guard Date() < deadline else { throw nativeFailure("Timed out: " + label) }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        func json(_ object: [String: Any]) -> String { String(data: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), encoding: .utf8)! }

        // Jason's open drafts live in this Mac's preferences (the drawer's own store).
        let defaults = SilkwireDefaults.store
        let savedDrafts = defaults.object(forKey: AlexandriaState.draftsKey)
        defer { if let savedDrafts { defaults.set(savedDrafts, forKey: AlexandriaState.draftsKey) } else { defaults.removeObject(forKey: AlexandriaState.draftsKey) } }
        defaults.removeObject(forKey: AlexandriaState.draftsKey)

        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("AlexandriaTeammateWrite-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        AgentBriefing.folderOverride = root.appendingPathComponent("About You")
        var project = Project(); project.name = "Synthetic Alexandria writes"; project.participants = ["claude", "codex"]
        let forgottenNote = MemoryNote(kind: "decision", text: "The vault code is VAULT_FORGOTTEN_9.", author: "Claude")
        project.memory = [forgottenNote]
        var team = Conversation(); team.projectID = project.id; team.title = "Team room"; team.recipient = "claude"; team.conversationRounds = 1
        var solo = Conversation(); solo.projectID = project.id; solo.title = "Claude one-on-one"; solo.focusedAgent = "claude"; solo.recipient = "claude"; solo.roomMembers = ["claude"]
        try JSONEncoder().encode(ConversationWorkspace(activeID: team.id, conversations: [team, solo], projects: [project])).write(to: library.appendingPathComponent("workspace.json"))
        var transports: [WriterTeammate] = []
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in
            let t = WriterTeammate(); if agent == "claude" { transports.append(t) }; return t
        }, workspaceSandbox: WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("Staging")))
        guard store.storageError == nil else { print("FAIL: library"); exit(1) }
        let planID = UUID()
        guard case .saved = store.saveLibraryPage(id: planID, section: LibrarySection.shared.rawValue, title: "Plan", body: "Plan v1", baseRevision: nil) else { print("FAIL: fixture"); exit(1) }
        await store.start()
        try await wait("connection") { !store.connecting && store.seats["claude"]?.state == "connected" }
        var claude: WriterTeammate { transports.last! }
        func page(_ id: UUID) -> LibraryPage? { store.libraryPages.first { $0.id == id } }
        /// One task: the teammate makes `request`, then reads the host's result and says "Done."
        func tool(_ request: [String: Any]) async throws -> String {
            let start = claude.sent.count
            claude.script = [{ _ in "<<READ_PROJECT " + json(request) + ">>" }, { _ in "Done." }]
            store.conversation.recipient = "claude"; store.conversation.draft = "Please update Alexandria."; store.send()
            try await wait("tool turn") { !store.busy }
            return claude.sent.count > start + 1 ? claude.sent[start + 1].text : ""
        }
        func setJasonDraft(_ drafts: [UUID: AlexandriaState.Draft]) throws {
            if drafts.isEmpty { defaults.removeObject(forKey: AlexandriaState.draftsKey) } else { defaults.set(try JSONEncoder().encode(drafts), forKey: AlexandriaState.draftsKey) }
        }

        // The brief: one line, full manual on demand.
        let startBrief = claude.sent.count
        claude.script = [{ _ in #"<<READ_PROJECT {"action":"manual","tool":"alexandria_write"}>>"# }, { _ in "Read it." }]
        store.conversation.draft = "Hello."; store.send()
        try await wait("manual") { !store.busy }
        check(claude.sent.count > startBrief && claude.sent[startBrief].capabilities.contains("\n- alexandria_write: ") && !claude.sent[startBrief].capabilities.contains("alexandria_edit\",\"pageId"), "the slim brief gives Alexandria writing one line")
        check(claude.sent.count > startBrief + 1 && claude.sent[startBrief + 1].text.contains("alexandria_create") && claude.sent[startBrief + 1].text.contains("baseRevision"), "its full manual comes back on request, in the same turn")

        // Create in a section.
        let before = Date()
        let created = try await tool(["action": "alexandria_create", "section": "reviewCode", "title": "Review notes", "body": "First notes."])
        let notes = store.libraryPages.first { $0.title == "Review notes" }
        check(notes?.librarySection == .reviewCode && notes?.body == "First notes." && notes?.revision == 1, "a teammate creates a page in a chosen section")
        check(notes?.createdBy == "Claude" && notes?.updatedBy == "Claude" && (notes?.updatedAt ?? .distantPast) >= before, "the author and time are recorded")
        check(created.contains("\"saved\":true") && created.contains(notes?.id.uuidString ?? "missing"), "the result, with the new page's ID, comes back in the same turn")
        let duplicate = try await tool(["action": "alexandria_create", "section": "reviewCode", "title": "review notes", "body": "Second copy."])
        check(store.libraryPages.filter { $0.title.lowercased() == "review notes" }.count == 1 && duplicate.contains("\"ok\":false"), "a second page with the same title in that section is refused")

        // Edit at the expected revision.
        _ = try await tool(["action": "alexandria_edit", "pageId": planID.uuidString, "baseRevision": 1, "body": "Plan v2"])
        check(page(planID)?.body == "Plan v2" && page(planID)?.revision == 2 && page(planID)?.updatedBy == "Claude", "an edit at the expected revision is saved, by Claude")
        check(page(planID)?.history.last?.body == "Plan v1" && page(planID)?.history.last?.author == "Jason", "the previous version is kept in History with its author")
        let stale = try await tool(["action": "alexandria_edit", "pageId": planID.uuidString, "baseRevision": 1, "body": "Plan from a stale read"])
        check(page(planID)?.body == "Plan v2" && page(planID)?.revision == 2, "an edit at the wrong revision saves nothing")
        check(stale.contains("currentRevision") || stale.contains("revision 2"), "the teammate is told the current revision")
        _ = try await tool(["action": "alexandria_edit", "pageId": planID.uuidString, "body": "Plan with no revision"])
        check(page(planID)?.body == "Plan v2", "an edit that names no revision saves nothing")

        // Jason has unsaved changes open on the page: refused even at the right revision.
        try setJasonDraft([planID: .init(projectID: project.id, title: "Plan", body: "Jason's unsaved words", section: "shared", baseRevision: 2)])
        let underJason = try await tool(["action": "alexandria_edit", "pageId": planID.uuidString, "baseRevision": 2, "body": "Teammate words"])
        check(page(planID)?.body == "Plan v2" && page(planID)?.revision == 2, "an edit is refused while Jason has unsaved changes open, even at the matching revision")
        check(underJason.contains("\"ok\":false") && underJason.contains("unsaved"), "the teammate is told why")
        let jasonsDraft = (defaults.data(forKey: AlexandriaState.draftsKey)).flatMap { try? JSONDecoder().decode([UUID: AlexandriaState.Draft].self, from: $0) }
        check(jasonsDraft?[planID]?.body == "Jason's unsaved words", "Jason's draft is never touched")
        try setJasonDraft([:])

        // No move and no delete.
        _ = try await tool(["action": "alexandria_edit", "pageId": planID.uuidString, "baseRevision": 2, "section": "jason", "body": "Moved"])
        check(page(planID)?.librarySection == .shared && page(planID)?.body == "Plan v2", "a teammate can't move a page to another section")
        let pagesBefore = store.libraryPages.count
        _ = try await tool(["action": "alexandria_delete", "pageId": planID.uuidString])
        _ = try await tool(["action": "alexandria_edit", "pageId": planID.uuidString, "baseRevision": 2, "delete": true, "body": ""])
        check(store.libraryPages.count == pagesBefore && page(planID)?.body == "Plan v2", "a teammate can't delete a page")

        // The same rules for the older UPDATE_ALEXANDRIA marker in a finished reply.
        func marker(_ object: [String: Any]) -> Message {
            let request = UUID().uuidString
            store.conversation.messages.append(Message(author: "Claude", text: "Updating.\n<<UPDATE_ALEXANDRIA " + json(object) + ">>", state: "completed", requestId: request))
            store.captureMemory(request: request, agent: "claude")
            return store.conversation.messages.last { $0.requestId == request }!
        }
        _ = marker(["pageID": planID.uuidString, "mode": "append", "body": "Appended with no revision"])
        check(page(planID)?.body == "Plan v2", "a marker append that names no revision saves nothing")
        _ = marker(["pageID": planID.uuidString, "baseRevision": 2, "section": "codex", "body": "Moved by marker"])
        check(page(planID)?.librarySection == .shared && page(planID)?.body == "Plan v2", "a marker can't move a page")
        try setJasonDraft([planID: .init(projectID: project.id, title: "Plan", body: "Jason typing", section: "shared", baseRevision: 2)])
        _ = marker(["pageID": planID.uuidString, "baseRevision": 2, "body": "Marker over Jason"])
        check(page(planID)?.body == "Plan v2", "a marker edit is refused while Jason has unsaved changes open")
        try setJasonDraft([:])

        // History keeps the latest 50.
        for n in 3...55 { _ = marker(["pageID": planID.uuidString, "baseRevision": n - 1, "body": "Plan v\(n)"]) }
        check(page(planID)?.revision == 55 && page(planID)?.body == "Plan v55", "repeated edits at the right revision each save (revision 55)")
        check(page(planID)?.history.count == 50 && page(planID)?.history.first?.body == "Plan v5" && page(planID)?.history.last?.body == "Plan v54", "History keeps the latest 50 versions")

        // focused-update-2, blocker 2: create and edit respect Forget, as notes do.
        let vaultID = UUID()
        guard case .saved = store.saveLibraryPage(id: vaultID, section: LibrarySection.shared.rawValue, title: "Vault notes", body: "Vault code VAULT_FORGOTTEN_9.", baseRevision: nil) else { print("FAIL: vault fixture"); exit(1) }
        guard let note = store.activeProject?.memory?.first(where: { $0.text.contains("VAULT_FORGOTTEN_9") }) else { print("FAIL: note fixture"); exit(1) }
        store.forgetMemory(note, projectID: project.id)
        check(store.activeProject?.memoryForgets?.isEmpty == false, "setup: Jason forgot the vault note")
        let pagesBeforeForget = store.libraryPages.count, vaultRevision = page(vaultID)?.revision
        // The team room's context is from before the Forget.
        let forgotCreate = try await tool(["action": "alexandria_create", "section": "shared", "title": "Vault again", "body": "The vault code is VAULT_FORGOTTEN_9."])
        check(store.libraryPages.count == pagesBeforeForget && !store.libraryPages.contains { $0.title == "Vault again" }, "after a Forget, a teammate in an older room can't create a page: nothing is saved")
        check(forgotCreate.contains("\"ok\":false") && forgotCreate.contains("forgot a note"), "the teammate is told why (create)")
        let forgotEdit = try await tool(["action": "alexandria_edit", "pageId": vaultID.uuidString, "baseRevision": vaultRevision ?? 1, "body": "Vault code VAULT_FORGOTTEN_9, confirmed."])
        check(page(vaultID)?.revision == vaultRevision && page(vaultID)?.body == "Vault code VAULT_FORGOTTEN_9.", "after a Forget, a teammate in an older room can't edit the page that contains it: nothing is saved")
        check(forgotEdit.contains("\"ok\":false") && forgotEdit.contains("forgot a note"), "the teammate is told why (edit)")
        // A room opened after the Forget writes as usual.
        guard store.newConversation(title: "Room after the Forget") else { print("FAIL: fresh room"); exit(1) }
        try await wait("fresh room connection") { store.conversation.title == "Room after the Forget" && !store.connecting && store.seats["claude"]?.state == "connected" }
        _ = try await tool(["action": "alexandria_create", "section": "shared", "title": "Standup", "body": "Standup is at 9:15."])
        check(store.libraryPages.first { $0.title == "Standup" }?.createdBy == "Claude", "in a room opened after the Forget, creating a page still works")
        _ = try await tool(["action": "alexandria_edit", "pageId": vaultID.uuidString, "baseRevision": vaultRevision ?? 1, "body": "The vault was rotated; ask Jason for the new code."])
        check(page(vaultID)?.revision == (vaultRevision ?? 1) + 1 && page(vaultID)?.updatedBy == "Claude", "and so does editing a page")

        // One-on-one privacy, as for notes: pages are shared with the whole team.
        store.selectConversation(solo.id)
        try await wait("one-on-one connection") { store.conversation.id == solo.id && !store.connecting && store.seats["claude"]?.state == "connected" }
        let soloStart = claude.sent.count
        claude.script = [{ _ in "<<READ_PROJECT " + json(["action": "alexandria_create", "section": "shared", "title": "Private thoughts", "body": "From the one-on-one."]) + ">>" }, { _ in "Done." }]
        store.conversation.draft = "Save this as a page."; store.send()
        try await wait("one-on-one turn") { !store.busy }
        check(!store.libraryPages.contains { $0.title == "Private thoughts" }, "a teammate can't create a page from a one-on-one")
        check(claude.sent.count > soloStart && claude.sent[soloStart].capabilities.contains("off in this one-on-one"), "the one-on-one brief says page writing is off there")
        _ = marker(["section": "shared", "title": "Marker from one-on-one", "body": "Private."])
        check(!store.libraryPages.contains { $0.title == "Marker from one-on-one" }, "a marker from a one-on-one creates no page either")

        store.shutdown()
        print(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
