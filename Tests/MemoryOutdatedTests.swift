import Foundation

// A note marked outdated stays as history, stops travelling with requests, points to what
// replaced it, and can be put back exactly. Synthetic library only.
@main struct MemoryOutdatedTests {
    static var failures = 0
    static func check(_ pass: Bool, _ label: String) {
        if !pass { failures += 1 }
        print((pass ? "PASS " : "FAIL ") + label)
    }
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("silkwire-outdated-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let start = Date().addingTimeInterval(-3_600)
        let old = MemoryNote(kind: "decision", text: "The pilot city is OLDCITY.", author: "Eve", createdAt: start)
        let newer = MemoryNote(kind: "decision", text: "The pilot city is NEWCITY.", author: "Jason", createdAt: start.addingTimeInterval(60))
        var project = Project(); project.name = "Synthetic"; project.participants = ["claude"]; project.memory = [old, newer]
        project.library = try ProjectMemory.updatedPages([], notes: [old, newer], roomID: nil, requestID: nil)
        var room = Conversation(); room.projectID = project.id; room.recipient = "claude"; room.focusedAgent = "claude"
        let file = root.appendingPathComponent("workspace.json")
        try JSONEncoder().encode(ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project])).write(to: file)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in preconditionFailure("No provider in this test") }, workspaceSandbox: WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("Staging")))
        precondition(store.storageError == nil)
        let question = "Which pilot city did we choose?"
        func page() -> LibraryPage? { store.libraryPages.first { $0.id == old.id } }
        let original = page()?.body ?? ""
        check(store.memorySelection(query: question).text.contains("OLDCITY"), "a current note is delivered")

        check(!store.setOutdated(old, outdated: true, replacedBy: old, projectID: project.id), "a note cannot replace itself")
        check(store.setOutdated(old, outdated: true, replacedBy: newer, projectID: project.id), "a note can be marked outdated")
        let selection = store.memorySelection(query: question)
        check(!selection.text.contains("OLDCITY"), "an outdated note is not delivered, in any section")
        check(!selection.manifest.notes.contains(old.id) && !selection.manifest.pages.contains { $0.id == old.id }, "the delivery record does not claim it")
        check(selection.text.contains("NEWCITY"), "its replacement is delivered")
        check(!ProjectMemory.recall(store.libraryPages, query: question).contains("OLDCITY"), "topic recall skips it")
        let stored = store.activeProject?.memory?.first { $0.id == old.id }
        check(stored?.isOutdated == true && stored?.replacedBy == newer.id && stored?.text == old.text, "the note stays, with a pointer to what replaced it")
        check(page()?.body.contains("OLDCITY") == true && page()?.body.contains("Outdated: replaced by The pilot city is NEWCITY.") == true, "its page stays as history and names the replacement")
        check(page().map(ProjectMemory.isOutdated) == true, "its page reads as outdated")

        var saved = false
        for _ in 0..<100 {
            if let data = try? Data(contentsOf: file), let workspace = try? JSONDecoder().decode(ConversationWorkspace.self, from: data),
               workspace.projects.first?.memory?.first(where: { $0.id == old.id })?.replacedBy == newer.id { saved = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        check(saved, "outdated and its pointer survive saving")

        let again = MemoryNote(kind: "decision", text: old.text, author: "Codex")
        check(TeamMemory.merge(store.activeProject?.memory ?? [], adding: [again]).count == 3, "the same words saved again are a new, current note")

        check(store.setOutdated(old, outdated: false, projectID: project.id), "a note can be put back")
        check(page()?.body == original, "its page returns exactly as it was")
        check(store.activeProject?.memory?.first { $0.id == old.id }?.isOutdated == false && store.activeProject?.memory?.first { $0.id == old.id }?.replacedBy == nil, "the pointer clears")
        check(store.memorySelection(query: question).text.contains("OLDCITY"), "it is delivered again")

        let legacy = try JSONDecoder().decode(MemoryNote.self, from: Data(#"{"id":"E621E1F8-C36C-495A-93FC-0C247A3E6E5F","kind":"build","text":"Old","author":"Eve","createdAt":0}"#.utf8))
        check(!legacy.isOutdated, "notes saved before this change still load as current")
        store.disconnect()

        // Put back restores the exact page, whatever the page happens to contain.
        let root2 = root.appendingPathComponent("exact")
        try FileManager.default.createDirectory(at: root2, withIntermediateDirectories: true)
        let shapes: [(String, String)] = [
            ("a line of its own starting Outdated:", "# [decision] Title\n\nOutdated: these are Jason's own words.\nMore text.\n"),
            ("several blank lines", "# [decision] Title\n\n\n\nThree blank lines above.\n\n\nTwo more.\n"),
            ("a single line", "One line with no ending"),
            ("trailing blank lines", "# [decision] Title\nBody\n\n\n"),
            ("a look-alike notice and status", "# [decision] Title\n\nOutdated: replaced by something older\nResolution: resolved\n"),
        ]
        var notes: [MemoryNote] = []
        for shape in shapes { notes.append(MemoryNote(kind: "decision", text: "Shape " + shape.0, author: "Eve", createdAt: start)) }
        let stand = MemoryNote(kind: "decision", text: "The replacement.", author: "Jason", createdAt: start)
        let other = MemoryNote(kind: "decision", text: "A second replacement.", author: "Jason", createdAt: start)
        var project2 = Project(); project2.name = "Exact"; project2.participants = ["claude"]; project2.memory = notes + [stand, other]
        var pages2 = try ProjectMemory.updatedPages([], notes: notes + [stand, other], roomID: nil, requestID: nil)
        for (i, shape) in shapes.enumerated() {
            guard let at = pages2.firstIndex(where: { $0.id == notes[i].id }) else { check(false, "fixture page for " + shape.0); continue }
            pages2[at].body = shape.1
        }
        project2.library = pages2
        var room2 = Conversation(); room2.projectID = project2.id; room2.recipient = "claude"; room2.focusedAgent = "claude"
        try JSONEncoder().encode(ConversationWorkspace(activeID: room2.id, conversations: [room2], projects: [project2])).write(to: root2.appendingPathComponent("workspace.json"))
        let store2 = ConversationStore(directory: root2, transportFactory: { _, _ in preconditionFailure("No provider in this test") }, workspaceSandbox: WorkspaceEnvironment(staging: true, library: root2.appendingPathComponent("Staging")))
        for (i, shape) in shapes.enumerated() {
            let note = notes[i]
            func body() -> String? { store2.libraryPages.first { $0.id == note.id }?.body }
            check(store2.setOutdated(note, outdated: true, replacedBy: stand, projectID: project2.id), "marked outdated: " + shape.0)
            check(store2.libraryPages.first { $0.id == note.id }.map(ProjectMemory.isOutdated) == true, "the page reads as outdated: " + shape.0)
            check(store2.setOutdated(note, outdated: true, replacedBy: other, projectID: project2.id), "the replacement can change: " + shape.0)
            check(body()?.contains("A second replacement.") == true && body()?.contains("Outdated: replaced by The replacement.") == false, "only the current replacement is named: " + shape.0)
            check(store2.setOutdated(note, outdated: false, projectID: project2.id), "put back: " + shape.0)
            check(body() == shape.1, "the page is exactly as it was: " + shape.0)
            check(store2.libraryPages.first { $0.id == note.id }.map(ProjectMemory.isOutdated) == false, "the page reads as current: " + shape.0)
        }
        store2.disconnect()
        let block = ProjectMemory.outdatedBlock(replacement: "Two\nlines")
        check(block.hasSuffix("\nOutdated: replaced by Two lines\n" + ProjectMemory.outdatedMarker), "a replacement never breaks the status line")
        check(ProjectMemory.removingOutdatedBlock(block, from: "# Title\nSomeone rewrote this page\n") == nil, "a page edited since is refused, not guessed at")
        var marked = MemoryNote(kind: "build", text: "x", author: "Eve"); marked.outdatedBlock = block
        check(try JSONDecoder().decode(MemoryNote.self, from: JSONEncoder().encode(marked)).outdatedBlock == block, "what was added survives saving")
        print(failures == 0 ? "PASS outdated notes" : "FAIL \(failures) checks")
        exit(failures == 0 ? 0 : 1)
    }
}
