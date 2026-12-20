import Foundation
import AppKit
import Combine

// Settings › Memory with a large library (Nov 17 freeze): the screen shows a page of the
// newest notes with a search over all of them, and redraws only when its own notes change,
// not on every streamed reply or typing pause. Synthetic library only; no provider.
@main struct MemorySettingsScaleTests {
    @MainActor static func main() async throws {
        var checks = 0, failures = 0
        func check(_ value: Bool, _ message: String) {
            checks += 1
            if value { print("PASS: " + message) } else { failures += 1; print("FAIL: " + message) }
        }
        func turn() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }

        // The page: newest first, a page at a time, search in any order, nothing changed.
        let base = Date(timeIntervalSince1970: 1_000_000)
        let room = UUID()
        var notes: [MemoryNote] = []
        for index in 0..<1_000 {
            let kind = index % 3 == 0 ? "decision" : "done"
            let topic = index % 2 == 0 ? "wordmark" : "installer"
            let author = index % 4 == 0 ? ReplyScroll.userAuthor : "Codex"
            let created = base.addingTimeInterval(Double(index) * 60)
            notes.append(MemoryNote(kind: kind, text: "Synthetic note \(index) about the \(topic).", author: author, createdAt: created))
        }
        notes[10].privateRoom = room
        notes[20].text = "Café opening hours stay in the Résumé page."
        let original = notes
        let sorted = MemoryNoteList.newestFirst(notes.shuffled())
        check(sorted.map { $0.id } == notes.reversed().map { $0.id }, "notes are listed newest first, as before")
        let label = { (author: String) in MemoryNames.label(author, userName: "Synthetic User") }
        let first = MemoryNoteList.page(sorted, query: "", limit: MemoryNoteList.pageSize, author: label, roomTitle: { _ in nil })
        check(first.shown.count == 20 && first.total == 1_000 && first.matching == 1_000 && first.hasMore, "a short recent page: 20 of 1,000, more available")
        check(first.shown.map { $0.id } == Array(sorted.prefix(20)).map { $0.id }, "the page is the 20 newest notes")
        let more = MemoryNoteList.page(sorted, query: "", limit: 40, author: label, roomTitle: { _ in nil })
        check(more.shown.count == 40 && Array(more.shown.prefix(20)).map { $0.id } == first.shown.map { $0.id }, "Show more appends the next 20 after the same first 20")
        let all = MemoryNoteList.page(sorted, query: "", limit: 5_000, author: label, roomTitle: { _ in nil })
        check(all.shown.count == 1_000 && !all.hasMore, "every note is still reachable by loading more")
        let words = MemoryNoteList.page(sorted, query: "installer 99", limit: 20, author: label, roomTitle: { _ in nil })
        check(words.matching > 0 && words.shown.allSatisfy { $0.text.contains("installer") && $0.text.contains("99") }, "search needs every word, in any order")
        check(MemoryNoteList.page(sorted, query: "cafe resume", limit: 20, author: label, roomTitle: { _ in nil }).shown.map { $0.id } == [notes[20].id], "search ignores case and accents")
        check(MemoryNoteList.page(sorted, query: "synthetic user", limit: 5_000, author: label, roomTitle: { _ in nil }).matching == 250, "search matches the author's shown name")
        check(MemoryNoteList.page(sorted, query: "DECISION", limit: 5_000, author: label, roomTitle: { _ in nil }).matching == 334, "search matches the note's kind")
        check(MemoryNoteList.page(sorted, query: "Strategy room", limit: 20, author: label, roomTitle: { $0 == room ? "Strategy room" : nil }).shown.map { $0.id } == [notes[10].id], "search matches a private note's room title")
        check(MemoryNoteList.page(sorted, query: "zzzz-nothing", limit: 20, author: label, roomTitle: { _ in nil }).matching == 0, "a search with no match says so instead of listing notes")
        check(notes == original, "listing and searching never change a saved note")
        check(MemoryNames.label(ReplyScroll.userAuthor, userName: "Synthetic User") == "Synthetic User" && MemoryNames.label("OpenClaw", userName: "x") == MemoryNames.unnamedTeammate && MemoryNames.label("Codex", userName: "x") == "Codex", "author labels are the same as MemoryNames.label")

        // The model: watches a narrow copy of the store, never the whole store.
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("memory-scale-" + UUID().uuidString)
        let library = root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        var project = Project(); project.name = "Synthetic large memory"; project.memory = notes
        var conversation = Conversation(); conversation.projectID = project.id; conversation.recipient = "claude"
        try JSONEncoder().encode(ConversationWorkspace(activeID: conversation.id, conversations: [conversation], projects: [project])).write(to: library.appendingPathComponent("workspace.json"))
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in MemoryScaleTransport() },
                                      workspaceSandbox: WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("Staging")))
        check(store.storageError == nil, "synthetic library opens")
        guard store.storageError == nil else { exit(1) }
        let model = TeamMemorySettingsModel(store: store)
        var published = 0
        let watch = model.objectWillChange.sink { _ in published += 1 }
        check(model.snapshot.projects.first?.notes.count == 1_000 && model.snapshot.projects.first?.notes.first?.id == notes.last?.id, "the screen sees all 1,000 notes, newest first")
        for index in 0..<30 { store.conversation.draft = "typing \(index)"; turn() }
        check(published == 0, "30 typing pauses in the room do not redraw the Memory screen")
        for index in 0..<30 { _ = store.updateConversation(store.conversation.id) { $0.messages.append(Message(author: "Claude", text: "streamed \(index)", state: "streaming")) }; turn() }
        check(published == 0, "30 streamed reply updates do not redraw the Memory screen")
        check(store.projects.first?.memory == notes, "watching the store leaves all 1,000 saved notes exactly as they were")
        let target = model.snapshot.projects[0].notes[5]
        store.forgetMemory(target, projectID: project.id)
        turn()
        check(published >= 1 && model.snapshot.projects[0].notes.count == 999 && !model.snapshot.projects[0].notes.contains { $0.id == target.id }, "Forget still updates the screen right away")
        let afterForget = published
        store.setOutdated(model.snapshot.projects[0].notes[0], outdated: true, projectID: project.id)
        turn()
        check(published > afterForget && model.snapshot.projects[0].notes[0].isOutdated, "Mark as outdated still updates the screen right away")
        check(model.snapshot.projects[0].byID.count == 999 && model.snapshot.projects[0].notes.allSatisfy { model.snapshot.projects[0].byID[$0.id] == $0 }, "replacement and correction lookups cover every note, shown or not")
        withExtendedLifetime(watch) {}

        // Wiring: the view draws from the model and keeps every existing action.
        let source = try String(contentsOf: URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Sources/Silkwire/TeamMemoryView.swift"), encoding: .utf8)
        let view = source.components(separatedBy: "struct TeamMemorySettingsView: View {").last?.components(separatedBy: "struct MemoryCorrectionSelection").first ?? ""
        check(!view.contains("@ObservedObject"), "the Memory screen does not observe the whole store")
        check(view.contains("@StateObject private var model: TeamMemorySettingsModel"), "the Memory screen draws from its own snapshot")
        for action in ["Button(\"Correct…\")", "Button(\"Mark as outdated\")", "Button(\"Put back\")", "Button(\"Forget\")", "Button(\"View correction\")", "Button(\"View original\")", "Button(\"Read saved note\")", "store.forgetMemory(", "store.setOutdated(", "MemoryCorrectionSheet(", "MemoryHistorySheet("] {
            check(view.contains(action), "kept: \(action)")
        }
        check(!view.contains("store.updateProject(") && !view.contains("memory = "), "the screen never rewrites a Project's notes")

        print("MemorySettingsScaleTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}

@MainActor final class MemoryScaleTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { ProviderIdentity(id: UUID().uuidString, started: false) }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { eventHandler?(.finished(status: "completed", message: nil)) }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic transport: no account inspection") }
}
