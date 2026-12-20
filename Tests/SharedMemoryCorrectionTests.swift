import Foundation

private final class RefuseCorrectionSave: WorkspacePersister, @unchecked Sendable {
    func persist(_ workspace: ConversationWorkspace, revision: UInt64) throws { throw nativeFailure("Synthetic correction persistence failure") }
}
@MainActor private final class CorrectionTransport: NativeAgentTransport {
    static var heldSeat: CorrectionTransport?
    static var prompts: [(String, String)] = []
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let room: String
    var held = false
    init(room: String) { self.room = room }
    func connect(_ old: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let id = old ?? ProviderIdentity(id: UUID().uuidString, started: false); identity = id; return id
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        Self.prompts.append((room, text))
        if Self.prompts.count == 1 { held = true; Self.heldSeat = self; return }; release()
    }
    func release() { held = false; eventHandler?(.delta("Synthetic answer.")); eventHandler?(.finished(status: "completed", message: nil)) }
    func stop() async throws { held = false; eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fake provider only") }
}
@main struct SharedMemoryCorrectionTests {
    static var checks = 0
    static func check(_ value: Bool, _ name: String) throws {
        checks += 1; guard value else { print("FAIL " + name); throw nativeFailure(name) }; print("PASS " + name)
    }
    static func bytes<T: Encodable>(_ value: T) throws -> Data {
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; return try e.encode(value)
    }
    @MainActor static func wait(_ label: String, _ condition: () -> Bool) async throws {
        for _ in 0..<800 { if condition() { return }; try await Task.sleep(for: .milliseconds(10)) }; throw nativeFailure("Timed out: " + label)
    }
    @MainActor static func persistence(_ root: URL, sqlite: Bool) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let env = WorkspaceEnvironment(staging: true, library: root), sourceRoom = UUID()
        let old = MemoryNote(kind: "decision", text: "Pilot city OLDQUARTZ.", author: "Codex", createdAt: Date().addingTimeInterval(-3600))
        let unrelated = MemoryNote(kind: "preference", text: "UNRELATED_BLUE Keep the quiet palette.", author: "Eve")
        let proposal = MemoryNote(kind: "proposal", text: "An agent proposes a wider pilot.", author: "Codex")
        let estimate = MemoryNote(kind: "estimate", text: "Estimated duration is two weeks.", author: "Claude")
        var a = Project(); a.name = "Synthetic correction A"; a.participants = ["codex"]; a.trustedStaging = false; a.memory = [old, unrelated, proposal, estimate]
        a.library = try ProjectMemory.updatedPages([], notes: a.memory!, roomID: sourceRoom, requestID: "ORIGINAL_SOURCE_REQUEST")
        let originalPage = a.library!.first { $0.id == old.id }!
        var b = Project(); b.name = "Synthetic correction B"; b.participants = ["codex"]
        let foreign = MemoryNote(kind: "decision", text: "FOREIGN_NOTE stays in B.", author: "Codex")
        b.memory = [foreign]; b.library = try ProjectMemory.updatedPages([], notes: [foreign], roomID: UUID(), requestID: "B_SOURCE")
        var ra = Conversation(); ra.projectID = a.id; ra.focusedAgent = "codex"; ra.recipient = "codex"
        var rb = Conversation(); rb.projectID = b.id; rb.focusedAgent = "codex"; rb.recipient = "codex"
        var workspace = ConversationWorkspace(activeID: rb.id, conversations: [ra, rb], projects: [a, b]); workspace.environment = "staging"
        try bytes(workspace).write(to: root.appendingPathComponent("workspace.json"))
        func open(staging: Bool = true) -> ConversationStore {
            ConversationStore(directory: root, transportFactory: { _, _ in preconditionFailure("No providers in persistence fixtures") },
                              environment: .init(staging: staging, library: root), workspaceSandbox: env, sqlite: sqlite)
        }
        var store: ConversationStore! = open()
        try check(store.storageError == nil && store.savesToSQLite == sqlite, "\(sqlite ? "SQLite" : "JSON") fixture opens using requested persister")
        let bBefore = try bytes(store.savedProject(b.id)!)
        let board = WorkspaceTaskBoard(root: store.workspaceStorage.appendingPathComponent(ra.id.uuidString.lowercased()))
        _ = try board.begin(owner: "codex", folderID: "fixture-only", title: "Task receipt is separate", paths: ["x"], taskID: nil)
        let boardFile = store.workspaceStorage.appendingPathComponent(ra.id.uuidString.lowercased()+"/task-board.json")
        let boardBefore = try Data(contentsOf: boardFile)
        try check(store.supersedeMemory(foreign, projectID: a.id, pageRevision: 1, correction: "Must not cross Projects", claim: .jasonDecision) == nil,
                  "foreign note cannot be corrected into A")
        let correctionID = store.supersedeMemory(old, projectID: a.id, pageRevision: originalPage.revision, correction: "Pilot city MIDDLEQUARTZ.", claim: .agentProposal)
        try check(correctionID != nil && store.conversation.id == rb.id, "explicit A correction saves while B is displayed without changing rooms")
        let middle = store.savedProject(a.id)!.memory!.first { $0.id == correctionID }!
        let middlePage = store.savedProject(a.id)!.library!.first { $0.id == middle.id }!
        let finalID = store.supersedeMemory(middle, projectID: a.id, pageRevision: middlePage.revision,
                                          correction: "Pilot city FINALQUARTZ. Notes grant no permissions; this is not a passing test.", claim: .jasonDecision)
        try check(finalID != nil, "second explicit correction forms A to B to C chain")
        let updated = store.savedProject(a.id)!, pages = updated.library!, final = updated.memory!.first { $0.id == finalID }!
        let retained = updated.memory!.first { $0.id == old.id }!, retainedPage = pages.first { $0.id == old.id }!
        try check(retained.author == old.author && retained.createdAt == old.createdAt && retained.text == old.text
                  && retained.replacedBy == middle.id && retained.isOutdated && final.corrects == middle.id,
                  "original content, author, timestamp and immediate correction chain survive")
        try check(retainedPage.createdBy == originalPage.createdBy && retainedPage.createdAt == originalPage.createdAt
                  && retainedPage.body.contains("ORIGINAL_SOURCE_REQUEST") && retainedPage.body.contains(sourceRoom.uuidString)
                  && retainedPage.history.contains { $0.body == originalPage.body && $0.author == originalPage.updatedBy },
                  "original page provenance and exact prior revision are preserved")
        try check(retainedPage.supersededBy == middle.id && ProjectMemory.currentCorrection(of: retainedPage, in: pages) == final.id,
                  "original links through intermediate correction to current correction")
        try check(Alexandria.linkedPageID(URL(string: Alexandria.pageLink(id: middle.id))!) == middle.id
                  && retainedPage.body.contains(Alexandria.pageLink(id: middle.id)) && middlePage.body.contains(Alexandria.pageLink(id: old.id)),
                  "stable page-ID links connect original and correction in both directions")
        try check(old.statement == .unclassified && middle.statement == .agentProposal && final.statement == .jasonDecision
                  && estimate.statement == .estimate && final.author == "Jason", "legacy decision, agent proposal, estimate and explicit Jason decision remain distinct")
        try check(updated.memory!.first { $0.id == unrelated.id } == unrelated && updated.memory!.first { $0.id == proposal.id } == proposal
                  && pages.first { $0.id == unrelated.id } == a.library!.first { $0.id == unrelated.id }, "unrelated notes and source pages are unchanged")
        try check(try bytes(store.savedProject(b.id)!) == bBefore, "Project B is byte-for-byte unchanged by A correction chain")
        try check(store.savedProject(a.id)?.trustedStaging == false && store.savedProject(a.id)?.connectedFolders.isEmpty == true
                  && (try Data(contentsOf: boardFile)) == boardBefore && store.savedConversation(ra.id)?.backgroundJobs == nil,
                  "notes change no grant, task ownership, job receipt or test evidence")
        try check(store.selectConversation(ra.id, reconnect: false), "open A without provider connection")
        let capsule = store.memorySelection(query: "pilot city")
        try check(capsule.text.contains("FINALQUARTZ") && capsule.text.contains(MemoryClaim.jasonDecision.label)
                  && !capsule.text.contains("OLDQUARTZ") && !capsule.text.contains("MIDDLEQUARTZ")
                  && !capsule.manifest.notes.contains(old.id) && !capsule.manifest.notes.contains(middle.id), "default briefing and delivery manifest carry only current correction")
        try check(!TeamMemory.render(updated.memory!).contains("OLDQUARTZ")
                  && !MemoryCapsule.compose(notes: updated.memory!, pinned: pages, recalled: pages).contains("OLDQUARTZ"), "low-level briefing selectors also exclude superseded notes/pages")
        for word in ["OLDQUARTZ", "MIDDLEQUARTZ"] {
            let search = try AlexandriaReader.perform(.init(action: AlexandriaReader.searchAction, query: word), pages: pages)
            try check(search["state"] as? String == "noMatch" && Alexandria.search(pages, query: word).isEmpty,
                      "default agent and user search exclude superseded " + word)
        }
        let currentSearch = try AlexandriaReader.perform(.init(action: AlexandriaReader.searchAction, query: "FINALQUARTZ"), pages: pages)
        let currentResults = currentSearch["results"] as? [[String: Any]] ?? []
        try check(currentResults.first?["statement"] as? String == MemoryClaim.jasonDecision.label
                  && Alexandria.search(pages, query: "FINALQUARTZ").first?.excerpt.contains(MemoryClaim.jasonDecision.label) == true,
                  "search results label the current statement instead of implying verification")
        let historical = try AlexandriaReader.perform(.init(action: AlexandriaReader.readAction, startLine: 1, lineCount: 100, pageID: old.id.uuidString), pages: pages)
        try check(historical["state"] as? String == "read" && historical["memoryStatus"] as? String == "superseded"
                  && historical["correctionPageId"] as? String == middle.id.uuidString && historical["currentCorrectionPageId"] as? String == final.id.uuidString
                  && (historical["text"] as? String)?.contains("OLDQUARTZ") == true, "explicit original read returns labeled history with correction links, never an unmarked current fact")
        let laterPage = try AlexandriaReader.perform(.init(action: AlexandriaReader.readAction, startLine: 999, pageID: old.id.uuidString), pages: pages)
        try check(laterPage["memoryStatus"] as? String == "superseded", "history status survives any requested line offset")
        let foreignRead = try AlexandriaReader.perform(.init(action: AlexandriaReader.readAction, pageID: final.id.uuidString), pages: store.savedProject(b.id)!.library)
        try check(foreignRead["state"] as? String == "missing", "B reader cannot retrieve A correction by known ID")
        let unchanged = try bytes(updated)
        try check(store.supersedeMemory(old, projectID: a.id, pageRevision: originalPage.revision, correction: "Stale overwrite", claim: .estimate) == nil
                  && (try bytes(store.savedProject(a.id)!)) == unchanged, "stale original cannot fork or overwrite a correction chain")
        try check(!store.setOutdated(retained, outdated: false, projectID: a.id), "Put back cannot resurrect a superseded correction-chain source")
        // Memory track (Nov 15): Forget removes the whole chain instead of refusing; MemoryRecallTrackTests
        // covers that end to end. Here, check the chain it would remove is exactly A, B and C.
        try check(Set(SharedMemoryCorrection.chain(of: retained, in: updated.memory!).map(\.id)) == [old.id, middle.id, final.id]
                  && SharedMemoryCorrection.chain(of: updated.memory!.first { $0.id == unrelated.id }!, in: updated.memory!).count == 1,
                  "Forget's chain is exactly the explicit correction chain")
        // A manual wiki edit cannot make a superseded note current merely by removing prose.
        guard case .saved = store.saveLibraryPage(id: retained.id, section: "shared", title: "Decisions",
                                                 body: "OLDQUARTZ edited historical prose", baseRevision: retainedPage.revision) else {
            throw nativeFailure("Fixture historical page edit failed")
        }
        try check(!store.memoryCapsule(query: "OLDQUARTZ").contains("OLDQUARTZ")
                  && !store.alexandriaWriteContext.contains("OLDQUARTZ") && !store.alexandriaRecall(query: "OLDQUARTZ").contains("OLDQUARTZ"),
                  "renaming history to a pinned title or deleting its marker cannot bypass structured supersession")
        // An ordinary page edit while the form is open must refuse the stale form.
        let staleRevision = pages.first { $0.id == unrelated.id }!.revision
        _ = store.saveLibraryPage(id: unrelated.id, section: "shared", title: pages.first { $0.id == unrelated.id }!.title,
                                  body: "Edited source while correction form is open.", baseRevision: staleRevision)
        let afterEdit = try bytes(store.savedProject(a.id)!)
        try check(store.supersedeMemory(unrelated, projectID: a.id, pageRevision: staleRevision, correction: "Must preserve concurrent edit", claim: .unclassified) == nil
                  && (try bytes(store.savedProject(a.id)!)) == afterEdit, "stale source-page revision rejects correction without partial mutation")
        try check(await store.saveDurably(), "correction chain saves durably")
        store.shutdown(); _ = await store.saveDurably(); weak var previous = store; store = nil
        try await wait("old store releases lock") { previous == nil }
        store = open(); try check(store.storageError == nil, "fresh store reopens corrected library")
        let reopened = store.savedProject(a.id)!
        try check(try bytes(reopened) == afterEdit && bytes(store.savedProject(b.id)!) == bBefore, "full correction chain, source history, classification and Project boundaries persist after reopening")
        try check(store.selectConversation(ra.id, reconnect: false) || store.conversation.id == ra.id, "inspect A after reopen")
        try check(!store.memoryCapsule(query: "pilot").contains("OLDQUARTZ") && store.memoryCapsule(query: "pilot").contains("FINALQUARTZ"), "reopened default briefing keeps superseded history out")
        let safe = try bytes(store.savedProject(a.id)!), beforeFailure = store.savedProject(a.id)!.memory!.first { $0.id == unrelated.id }!
        let revision = store.savedProject(a.id)!.library!.first { $0.id == unrelated.id }!.revision
        store.persisterOverride = RefuseCorrectionSave()
        try check(store.supersedeMemory(beforeFailure, projectID: a.id, pageRevision: revision, correction: "Injected save failure", claim: .estimate) == nil
                  && (try bytes(store.savedProject(a.id)!)) == safe && store.storageError != nil, "failed durable save rolls back both note and page graph")
        store.shutdown(); store = nil
        store = open(); try check(store.storageError == nil && (try bytes(store.savedProject(a.id)!)) == safe, "reopening after failed save finds previous durable correction graph")
        store.shutdown(); store = nil
    }
    @MainActor static func busyProject(_ root: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let old = MemoryNote(kind: "decision", text: "BUSY_OLD_NOTE", author: "Codex")
        var a = Project(); a.participants = ["codex"]; a.memory = [old]; a.library = try ProjectMemory.updatedPages([], notes: [old], roomID: nil, requestID: nil)
        _ = Alexandria.save(&a.library!, id: UUID(), section: LibrarySection.shared.rawValue, title: FutureStore.pageTitle,
                            body: "# Future\n\nFUTURE-CORRECTION-CONTROL Keep teammates oriented.\n", author: "Jason", baseRevision: nil)
        var b = Project(); b.participants = ["codex"]
        var ra = Conversation(); ra.projectID = a.id; ra.recipient = "codex"; ra.focusedAgent = "codex"; ra.conversationRounds = 1
        var rb = Conversation(); rb.projectID = b.id; rb.recipient = "codex"; rb.focusedAgent = "codex"; rb.conversationRounds = 1
        var w = ConversationWorkspace(activeID: ra.id, conversations: [ra, rb], projects: [a, b]); w.environment = "staging"; w.preferences.backgroundRoom = true; w.preferences.conversationRounds = 1
        try bytes(w).write(to: root.appendingPathComponent("workspace.json"))
        CorrectionTransport.heldSeat = nil; CorrectionTransport.prompts = []
        let env = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, id in CorrectionTransport(room: id) }, environment: env, workspaceSandbox: env, sqlite: false)
        store.completionHandler = { _ in }; store.builderCompletionHandler = {}
        store.connect(); try await wait("A fake seat connects") { !store.connecting && store.seats["codex"]?.state == "connected" }
        store.conversation.draft = "Neutral fixture request."
        try check(store.canSend, "busy-room fixture has a healthy connected send path")
        store.send()
        try await wait("A held turn") { CorrectionTransport.heldSeat?.held == true }
        try check(store.selectConversation(rb.id), "switch to B while A has a live memory capsule")
        try await wait("B ready") { !store.connecting }
        let bBefore = try bytes(store.savedProject(b.id)!)
        try check(!store.canCorrectMemory(projectID: a.id) && store.supersedeMemory(old, projectID: a.id, pageRevision: 1, correction: "BUSY_NEW_NOTE", claim: .jasonDecision) == nil
                  && store.savedProject(a.id)!.memory! == [old], "correction is refused while a hidden Project turn could reuse its old capsule")
        CorrectionTransport.heldSeat!.release()
        try await wait("A completes") { store.savedConversation(ra.id)?.messages.last(where: { $0.author == "Codex" })?.state == "completed" }
        try check(store.canCorrectMemory(projectID: a.id), "Project becomes correctable after its reply finishes")
        let id = store.supersedeMemory(old, projectID: a.id, pageRevision: 1, correction: "BUSY_NEW_NOTE", claim: .jasonDecision)
        try check(id != nil && (try bytes(store.savedProject(b.id)!)) == bBefore && CorrectionTransport.prompts.count == 1,
                  "saving correction changes only A and dispatches no model turn")
        try check(store.selectConversation(ra.id), "return to corrected Project")
        try await wait("A ready again") { !store.connecting && store.seats["codex"]?.state == "connected" }
        store.conversation.draft = "Neutral follow-up."; store.send()
        try await wait("fresh briefing reaches fake transport") { CorrectionTransport.prompts.count == 2 && !store.busy }
        try check(CorrectionTransport.prompts[0].1.contains("BUSY_OLD_NOTE") && !CorrectionTransport.prompts[1].1.contains("BUSY_OLD_NOTE")
                  && CorrectionTransport.prompts[1].1.contains("BUSY_NEW_NOTE"), "actual next transport prompt carries correction; previously delivered prompt remains historical")
        try check(CorrectionTransport.prompts.allSatisfy { $0.1.contains("FUTURE-CORRECTION-CONTROL") }, "Future accompanies actual prompts before and after explicit correction")
        store.shutdown(); _ = await store.saveDurably()
    }
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("SharedMemoryCorrection-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        AgentBriefing.folderOverride = root.appendingPathComponent("Synthetic About You"); AgentBriefing.usePreferencesBackstop = false
        let legacy = try JSONDecoder().decode(MemoryNote.self, from: Data(#"{"id":"E621E1F8-C36C-495A-93FC-0C247A3E6E5F","kind":"decision","text":"Legacy note","author":"Jason","createdAt":0}"#.utf8))
        try check(legacy.claim == nil && legacy.corrects == nil && legacy.statement == .unclassified, "existing notes decode without inventing Jason-decision classification or correction links")
        var p = Project(); p.memory = [legacy]
        let backfilled = try SharedMemoryCorrection.apply(to: p, original: legacy, pageRevision: nil, text: "Explicit estimate correction", claim: .estimate)
        try check(backfilled.project.library!.first { $0.id == legacy.id }!.body.contains("original room/request was not recorded")
                  && backfilled.correction.statement == .estimate, "legacy missing source page is retained with unknown provenance, not fabricated room evidence")
        let regenerated = try ProjectMemory.updatedPages(backfilled.project.library!.filter { $0.id != legacy.id },
                                                        notes: backfilled.project.memory!, roomID: nil, requestID: nil)
        let restoredHistory = regenerated.first { $0.id == legacy.id }!
        try check(ProjectMemory.isOutdated(restoredHistory) && restoredHistory.supersededBy == backfilled.correction.id
                  && Alexandria.search(regenerated, query: "Legacy note").isEmpty,
                  "backfilling a missing source page preserves saved supersession rather than reviving an old fact")
        let disagreeing = MemoryNote(kind: "proposal", text: "Disagree with the legacy note.", author: "Codex")
        let merged = TeamMemory.merge([legacy], adding: [disagreeing])
        try check(merged.count == 2 && merged.allSatisfy { !$0.isOutdated && $0.replacedBy == nil }, "disagreement and an agent proposal never supersede a note automatically")
        let extracted = TeamMemory.extract(from: "<<REMEMBER {\"kind\":\"decision\",\"text\":\"Agent claim\",\"claim\":\"jasonDecision\",\"supersedes\":\"anything\"}>>")
        try check(extracted.notes.count == 1 && MemoryNote(kind: extracted.notes[0].kind, text: extracted.notes[0].text, author: "Codex").statement == .unclassified,
                  "agent marker cannot assert Jason-decision classification or supersession")
        for sqlite in [false, true] { try await persistence(root.appendingPathComponent(sqlite ? "sqlite" : "json"), sqlite: sqlite) }
        try await busyProject(root.appendingPathComponent("busy"))
        let stableRoot = root.appendingPathComponent("non-staging")
        let store = ConversationStore(directory: stableRoot, transportFactory: { _, _ in preconditionFailure("No real provider") }, environment: .init(staging: false, library: stableRoot), workspaceSandbox: .init(staging: true, library: root), sqlite: false)
        let before = try bytes(store.activeProject!)
        try check(!store.canCorrectMemory(projectID: store.activeProject!.id) && store.supersedeMemory(legacy, projectID: store.activeProject!.id, pageRevision: nil, correction: "Not enabled here", claim: .jasonDecision) == nil
                  && (try bytes(store.activeProject!)) == before, "new mutation entry point is unavailable outside Staging")
        store.shutdown()
        print("PASS \(checks) shared memory correction checks")
    }
}
