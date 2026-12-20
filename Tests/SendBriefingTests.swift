import Foundation

@MainActor private final class BriefingTransport: NativeAgentTransport {
    static var prompts: [String] = []
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: UUID().uuidString, started: false)
        identity = value
        return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        Self.prompts.append(text)
        eventHandler?(.delta("Synthetic response"))
        eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic only") }
}

@main struct SendBriefingTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        func check(_ condition: Bool, _ label: String) throws {
            guard condition else { throw nativeFailure("FAIL " + label) }
            print("PASS " + label)
        }
        func wait(_ done: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(20)
            while !done() {
                guard Date() < deadline else { throw nativeFailure("Timed out") }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let files = FileManager.default
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        var project = Project()
        project.name = "Send fixture"
        project.autoPlaceholder = false
        var room = Conversation()
        room.projectID = project.id
        room.recipient = "codex"
        room.conversationRounds = 1
        let old = MemoryNote(kind: "decision", text: "Survey city OLDQUARTZ.", author: "Codex")
        let hidden = MemoryNote(kind: "decision", text: "PRIVATEIVORY", author: "Codex", privateRoom: UUID())
        project.memory = [old, hidden]
        project.library = try ProjectMemory.updatedPages([], notes: [old, hidden], roomID: room.id, requestID: nil)
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project])
        let env = WorkspaceEnvironment(staging: true, library: root)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let store = ConversationStore(directory: root, transportFactory: { _, _ in BriefingTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        defer { store.shutdown() }
        var record = store.libraryPages.first { $0.id == old.id }!
        record.body = "# [unfinished] Résumé\n\u{0} embedded\n  ReSoLuTiOn: SuPeRsEdEd  "
        try check(ProjectMemory.isOutdated(record) && !ProjectMemory.isUnresolved(record), "status after Unicode and embedded NUL still applies")
        record.body += " in quoted prose"
        try check(!ProjectMemory.isOutdated(record) && ProjectMemory.isUnresolved(record), "status must occupy the whole line")
        let recovery = root.appendingPathComponent("Alexandria Recovery").appendingPathComponent(project.id.uuidString)
        func copy(_ page: LibraryPage) -> URL {
            recovery.appendingPathComponent(page.id.uuidString).appendingPathComponent("revision-\(page.revision).json")
        }
        for title in [ProjectMemory.recentTitle, ProjectMemory.indexTitle] {
            func current() -> LibraryPage { store.libraryPages.first { $0.title == title }! }
            var suspect = current()
            try check(ProjectMemory.generated(suspect), "generator stamp survives storage for " + title)
            suspect.body += " edited"
            try check(!ProjectMemory.generated(suspect), "stale stamp is uncertain")
            suspect = current()
            suspect.id = UUID()
            try check(!ProjectMemory.generated(suspect), "stamp cannot be copied to another page")
            for author in ["Jason", "Codex", "Silkwire"] {
                let before = current()
                let body = "Independent edit by " + author
                guard case .saved(let edit) = store.saveLibraryPage(id: before.id, section: before.section, title: title, body: body, baseRevision: before.revision, author: author) else { throw nativeFailure("editing " + title) }
                try check(!ProjectMemory.generated(edit), "ordinary save clears stamp for " + author)
                if ProjectMemory.generated(before) {
                    try check(!files.fileExists(atPath: copy(before).path), "generated version made no recovery copy")
                }
                try check(store.refreshProjectMemory(), "refresh after " + author)
                let recovered = try JSONDecoder().decode(LibraryPage.self, from: Data(contentsOf: copy(edit)))
                try check(recovered == edit, "recovery file contains exact prior page and history for " + author)
                let version = current().history.first { $0.revision == edit.revision }!
                guard case .saved(let restored) = store.restoreLibraryRevision(pageID: edit.id, revisionID: version.id) else { throw nativeFailure("restore") }
                try check(restored.body == recovered.body && restored.revision == edit.revision + 2 && !ProjectMemory.generated(restored), "restore is a new unmarked revision")
                try check(store.refreshProjectMemory(), "refresh after restore")
            }
        }
        // Force both generated pages to change through the reply capture path.
        let copies = files.enumerator(atPath: recovery.path)!.allObjects.count
        let request = UUID().uuidString
        store.conversation.messages.append(Message(author: "Codex", text: #"<<REMEMBER {"kind":"decision","text":"Survey dates are flexible."}>>"#, state: "completed", requestId: request))
        let before = store.libraryPages.filter(ProjectMemory.isBriefing)
        store.captureMemory(request: request, agent: "codex")
        try check(before.allSatisfy { page in store.libraryPages.contains { $0.id == page.id && $0.revision > page.revision } }
                  && files.enumerator(atPath: recovery.path)!.allObjects.count == copies, "capture changes both generated pages without new backups")

        var pages = store.libraryPages
        let start = pages.filter(ProjectMemory.isBriefing)
        for i in 1...60 {
            let note = MemoryNote(kind: "handoff", text: "Entry \(i)", author: "Codex")
            pages = try ProjectMemory.updatedPages(pages, notes: [note], roomID: room.id, requestID: nil)
        }
        for first in start {
            let last = pages.first { $0.id == first.id }!
            let manual = first.history.filter { !ProjectMemory.generated($0, pageID: first.id) }
            try check(last.revision == first.revision + 60 && last.history.count == manual.count + ProjectMemory.generatedHistoryLimit
                      && last.history.starts(with: manual), "60 refreshes preserve all independent edits in " + last.title)
        }
        let shared = LibrarySection.shared.rawValue
        let other = UUID()
        for i in 0...55 {
            _ = Alexandria.save(&pages, id: other, section: shared, title: "Ordinary", body: String(i), author: "Silkwire", baseRevision: i == 0 ? nil : i)
        }
        try check(pages.last?.history.count == Alexandria.historyLimit, "ordinary page history remains bounded as before")
        store.completionHandler = { _ in }
        store.connect()
        try await wait { !store.connecting && store.seats["codex"]?.state == "connected" }
        let revision = store.libraryPages.first { $0.id == old.id }!.revision
        guard let replacement = store.supersedeMemory(old, projectID: project.id, pageRevision: revision, correction: "Survey city FRESHJASPER.", claim: .jasonDecision) else { throw nativeFailure(store.status) }
        store.conversation.draft = "Which city for the survey?"
        store.send()
        store.send()
        try await wait { !store.busy && !BriefingTransport.prompts.isEmpty }
        let prompt = BriefingTransport.prompts[0]
        try check(BriefingTransport.prompts.count == 1 && prompt.contains("FRESHJASPER") && !prompt.contains("OLDQUARTZ") && !prompt.contains("PRIVATEIVORY"), "immediate double Send uses correction once and excludes other rooms")
        store.forgetMemory(store.activeProject!.memory!.first { $0.id == replacement }!, projectID: project.id)
        store.conversation.draft = "Check the survey city again."
        store.send()
        try await wait { !store.busy && BriefingTransport.prompts.count > 1 }
        let next = BriefingTransport.prompts[1]
        try check(BriefingTransport.prompts.count == 2 && !next.contains("FRESHJASPER") && !next.contains("PRIVATEIVORY"), "immediate Send respects Forget and room privacy")
    }
}
