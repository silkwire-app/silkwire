import Foundation

// A saved note stays until Jason forgets it, and forgetting really stops delivery.
// Synthetic library only; no provider is contacted.
@main struct MemoryRetentionTests {
    static var checks = 0, failures = 0
    static func check(_ pass: Bool, _ label: String) {
        checks += 1
        if !pass { failures += 1 }
        print((pass ? "PASS " : "FAIL ") + label)
    }

    @MainActor static func open(_ project: Project, under root: URL, name: String) throws -> ConversationStore {
        let library = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        var conversation = Conversation(); conversation.projectID = project.id; conversation.recipient = "eve"
        try JSONEncoder().encode(ConversationWorkspace(activeID: conversation.id, conversations: [conversation], projects: [project])).write(to: library.appendingPathComponent("workspace.json"))
        let stage = WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("Staging-" + name))
        let store = ConversationStore(directory: library, transportFactory: { _, _ in fatalError("No provider in this suite") }, workspaceSandbox: stage)
        precondition(store.storageError == nil, "Synthetic library must open")
        return store
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("silkwire-memory-retention-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        func notes(_ count: Int, kind: (Int) -> String) -> [MemoryNote] {
            (0..<count).map { MemoryNote(kind: kind($0), text: "Filler note \($0)", author: "Eve", createdAt: start.addingTimeInterval(Double($0))) }
        }

        // Past the old limit: every kind stays, on the list and in Alexandria.
        var large = Project(); large.name = "Past the old limit"
        let oldest = MemoryNote(kind: "done", text: "Finished the zebrafish migration", author: "Claude", createdAt: start.addingTimeInterval(-100))
        let kinds = ["done", "build", "decision", "preference", "unfinished"]
        large.memory = [oldest] + notes(349) { kinds[$0 % kinds.count] }
        let store = try open(large, under: root, name: "large")
        check(store.refreshProjectMemory(), "the saved list refreshes")
        check(store.activeProject?.memory?.count == 350, "350 notes all stay on the list")
        let merged = TeamMemory.merge(store.activeProject?.memory ?? [], adding: [MemoryNote(kind: "done", text: "One more", author: "Eve")])
        check(merged.count == 351 && merged.first?.id == oldest.id, "saving another note drops nothing")
        let saved = Set(store.libraryPages.filter(ProjectMemory.isRecord).map(\.id))
        check((store.activeProject?.memory ?? []).allSatisfy { saved.contains($0.id) }, "every note has its Alexandria record")
        check(store.memoryCapsule(query: "zebrafish").contains("zebrafish migration"), "the oldest finished note can still be recalled")
        let capsule = store.memoryCapsule(query: "")
        check(capsule.utf16.count <= TeamMemory.deliveredLimit, "the delivered capsule stays within its limit; \(capsule.utf16.count) characters")
        check(capsule.contains("not shown here for length"), "notes that did not fit are counted")
        store.disconnect()

        // Forget stops delivery everywhere a note could travel.
        var forgetting = Project(); forgetting.name = "Forget"
        let secret = MemoryNote(kind: "decision", text: "Use the zeppelin supplier", author: "Jason")
        let keep = MemoryNote(kind: "decision", text: "Keep the zucchini recipe", author: "Jason")
        forgetting.memory = [secret, keep]
        let forget = try open(forgetting, under: root, name: "forget")
        check(forget.refreshProjectMemory(), "the forget fixture refreshes")
        check(forget.memoryCapsule(query: "zeppelin").contains("zeppelin"), "before forgetting, the note is delivered")
        forget.forgetMemory(secret, projectID: forget.activeProject!.id)
        check(forget.activeProject?.memory?.map(\.id) == [keep.id], "Forget removes only that note from the list")
        check(!forget.libraryPages.contains { $0.id == secret.id }, "Forget removes its Alexandria record")
        check(!forget.memoryCapsule(query: "zeppelin").contains("zeppelin"), "a forgotten note cannot be recalled")
        check(!forget.libraryPages.filter { $0.title == ProjectMemory.recentTitle || $0.title == ProjectMemory.indexTitle }.contains { $0.body.contains("zeppelin") }, "the briefing pages no longer mention it")
        check(forget.refreshProjectMemory() && !forget.libraryPages.contains { $0.id == secret.id }, "a later refresh does not bring it back")
        check(forget.memoryCapsule(query: "zucchini").contains("zucchini"), "other notes are untouched")
        forget.disconnect()

        // A failed Forget changes nothing and says so.
        var broken = Project(); broken.name = "Failed forget"
        let held = MemoryNote(kind: "decision", text: "Stay on the list", author: "Jason")
        broken.memory = [held]
        var pages: [LibraryPage] = []
        for _ in 0..<2 { _ = Alexandria.save(&pages, id: UUID(), section: LibrarySection.shared.rawValue, title: ProjectMemory.recentTitle, body: "Duplicate briefing", author: "Silkwire", baseRevision: nil) }
        _ = Alexandria.save(&pages, id: held.id, section: LibrarySection.shared.rawValue, title: ProjectMemory.knowledgePrefix + "2026-11 / " + held.id.uuidString, body: "# [decision] Stay on the list", author: "Jason", baseRevision: nil)
        broken.library = pages
        let failed = try open(broken, under: root, name: "failed")
        let recordsBefore = failed.libraryPages.count
        if recordsBefore == 3 {
            failed.forgetMemory(held, projectID: failed.activeProject!.id)
            check(failed.activeProject?.memory?.count == 1 && failed.libraryPages.count == recordsBefore, "a failed Forget leaves the note and its record")
            check(failed.status.contains("could not be forgotten"), "a failed Forget tells Jason")
        } else { check(false, "the failure fixture needs both duplicate pages; saw \(recordsBefore)") }
        failed.disconnect()

        // Measured, not gated: the cost once the list no longer shrinks.
        var heavy = Project(); heavy.name = "Long-lived Project"
        heavy.memory = notes(5_000) { _ in "done" }
        let timed = try open(heavy, under: root, name: "heavy")
        let first = Date(); _ = timed.refreshProjectMemory(persist: false); let backfill = Date().timeIntervalSince(first)
        let second = Date(); _ = timed.refreshProjectMemory(persist: false); let repeated = Date().timeIntervalSince(second)
        print("MEASURE | 5,000 notes | first refresh \(String(format: "%.3f", backfill))s | later refresh \(String(format: "%.3f", repeated))s")
        timed.disconnect()

        print("MemoryRetentionTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
