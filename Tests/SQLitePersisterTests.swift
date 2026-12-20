import Foundation

// Step 3b: the SQLite persister writes only what changed, reloads exactly what was saved,
// survives a relaunch (revision counter restarting) and never lets an older copy win.
@main struct SQLitePersisterTests {
    static var failures = 0, passes = 0
    static func check(_ condition: Bool, _ name: String) {
        if condition { passes += 1; print("PASS: " + name) } else { failures += 1; print("FAIL: " + name) }
    }
    static let encoder: JSONEncoder = { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; return e }()
    static func same(_ a: ConversationWorkspace?, _ b: ConversationWorkspace) -> Bool {
        guard let a, let x = try? encoder.encode(a), let y = try? encoder.encode(b) else { return false }
        return x == y
    }
    static let project: Project = { var p = Project(); p.name = "Persister fixture"; p.participants = ["eve", "codex"]; return p }()
    static func room(_ title: String, _ count: Int) -> Conversation {
        var c = Conversation(); c.title = title; c.projectID = project.id
        c.messages = (0..<count).map { Message(author: $0 % 2 == 0 ? "Jason" : "Claude", text: "\(title) message \($0)", state: "completed") }
        return c
    }

    static func main() throws {
        setbuf(stdout, nil)
        let files = FileManager.default
        let base = SilkwireTemporary.directory.appendingPathComponent("SQLitePersisterTests-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        let dbURL = base.appendingPathComponent("Library.sqlite")
        let media = FolderMedia(directory: base.appendingPathComponent("Media", isDirectory: true))

        var first = room("Main", 4)
        first.draft = "half typed"
        first.messages[1].attachments = [Attachment(name: "shot.png", mimeType: "image/png", data: Data(repeating: 7, count: 4096))]
        first.messages[2].ask = JasonAsk(question: "Ship it?", choices: ["Yes", "No"])
        let second = room("One on one", 2)
        var workspace = ConversationWorkspace(activeID: first.id, conversations: [first, second], projects: [project])

        var persister = try SQLiteWorkspacePersister(database: LibraryDatabase(url: dbURL), media: media)
        check(try persister.load() == nil, "an empty library has nothing to load")
        try persister.persist(workspace, revision: 1)
        var reopened = try SQLiteWorkspacePersister(database: LibraryDatabase(url: dbURL), media: media)
        check(same(try reopened.load(), workspace), "the whole workspace reloads exactly, attachments, drafts and questions included")

        // Streaming edits and the finished reply.
        workspace.conversations[0].messages[3].text = "partial"; workspace.conversations[0].messages[3].state = "streaming"
        try persister.persist(workspace, revision: 2)
        workspace.conversations[0].messages[3].text = "the finished reply"; workspace.conversations[0].messages[3].state = "completed"
        try persister.persist(workspace, revision: 3)
        reopened = try SQLiteWorkspacePersister(database: LibraryDatabase(url: dbURL), media: media)
        check(same(try reopened.load(), workspace), "the finished reply is what reloads")

        // Room details, order, removal and the active room.
        workspace.conversations[1].draft = "draft in the other room"
        workspace.conversations.swapAt(0, 1)
        workspace.activeID = workspace.conversations[0].id
        try persister.persist(workspace, revision: 4)
        reopened = try SQLiteWorkspacePersister(database: LibraryDatabase(url: dbURL), media: media)
        check(same(try reopened.load(), workspace), "drafts, room order and the active room reload")
        workspace.conversations[1].messages.remove(at: 0)
        workspace.conversations.append(room("New room", 1))
        try persister.persist(workspace, revision: 5)
        let gone = workspace.conversations.remove(at: 0)
        workspace.activeID = workspace.conversations[0].id
        try persister.persist(workspace, revision: 6)
        reopened = try SQLiteWorkspacePersister(database: LibraryDatabase(url: dbURL), media: media)
        let afterRemoval = try reopened.load()
        check(same(afterRemoval, workspace), "removed messages and rooms stay removed; a new room is kept")
        check(afterRemoval?.conversations.contains { $0.id == gone.id } == false, "the removed room is really gone")

        // Relaunch: the store's counter restarts at 1, but saves still land.
        persister = reopened
        workspace.conversations[0].messages[0].text = "edited after relaunch"
        try persister.persist(workspace, revision: 1)
        check(persister.refusedMessageIDs.isEmpty, "after a relaunch nothing is refused as older")
        reopened = try SQLiteWorkspacePersister(database: LibraryDatabase(url: dbURL), media: media)
        check(same(try reopened.load(), workspace), "an edit made after relaunch is saved")

        // An older copy from another writer cannot win.
        let db = try LibraryDatabase(url: dbURL)
        let messageID = workspace.conversations[0].messages[0].id.uuidString
        let current = try db.savedRevision(of: messageID) ?? 0
        let stale: [String: Any] = ["id": messageID, "author": "Jason", "text": "stale copy", "state": "streaming"]
        let accepted = try db.saveMessage(stale, conversationID: workspace.conversations[0].id.uuidString, projectID: "", seq: 0, revision: max(1, current - 1), media: media)
        reopened = try SQLiteWorkspacePersister(database: LibraryDatabase(url: dbURL), media: media)
        let afterStale = try reopened.load()
        check(!accepted && same(afterStale, workspace), "a stale copy is refused and the saved text is unchanged")

        // Only what changed is written.
        let bigRooms = (0..<60).map { room("Room \($0)", 200) }
        let big = ConversationWorkspace(activeID: bigRooms[0].id, conversations: bigRooms, projects: [project])
        let bigURL = base.appendingPathComponent("Big.sqlite")
        let bigPersister = try SQLiteWorkspacePersister(database: LibraryDatabase(url: bigURL), media: media)
        var clock = Date()
        try bigPersister.persist(big, revision: 1)
        let firstSave = Date().timeIntervalSince(clock)
        var edited = big
        edited.conversations[30].messages[199].text += " more streamed words"
        clock = Date()
        try bigPersister.persist(edited, revision: 2)
        let editSave = Date().timeIntervalSince(clock)
        print(String(format: "TIME first save of 12,000 messages: %.3f s; one streamed edit: %.4f s", firstSave, editSave))
        check(editSave < 0.25, "one streamed edit in a 12,000-message library saves quickly")
        let bigReopened = try SQLiteWorkspacePersister(database: LibraryDatabase(url: bigURL), media: media)
        check(same(try bigReopened.load(), edited), "the big library reloads exactly")

        print("SQLitePersisterTests: \(passes) passed, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
