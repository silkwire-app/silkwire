import Foundation

@main struct Step3CompletedDeletionOrderReviewTests {
    static func main() throws {
        let parent = ProcessInfo.processInfo.environment["SILKWIRE_SQLITE_REVIEW_ROOT"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
        let root = parent.appendingPathComponent("completed-kept-deletion-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let project = Project()
        var rooms = [Conversation(), Conversation(), Conversation()]
        for i in rooms.indices {
            rooms[i].title = ["A", "B", "C"][i]
            rooms[i].projectID = project.id
            rooms[i].messages = [Message(author: "Claude", text: "initial", state: "completed")]
        }
        let a = rooms[0].id, b = rooms[1].id, c = rooms[2].id
        let db = try LibraryDatabase(url: root.appendingPathComponent("Library.sqlite"))
        let media = FolderMedia(directory: root.appendingPathComponent("Media"))
        let p = try SQLiteWorkspacePersister(database: db, media: media)
        let insertion = [rooms[2], rooms[1], rooms[0]]
        for count in 1...3 {
            try p.persist(ConversationWorkspace(activeID: c, conversations: Array(insertion.prefix(count)), projects: [project]), revision: UInt64(count))
        }
        var latest = ConversationWorkspace(activeID: a, conversations: rooms, projects: [project])
        try p.persist(latest, revision: 4)
        latest.conversations[0].messages[0].text = "newer protected message"
        try p.persist(latest, revision: 20)
        var removed = latest
        removed.conversations.remove(at: 0); removed.activeID = b
        try p.persist(removed, revision: 5)
        print("After stale deletion:", try db.rows("SELECT title,position,rowid FROM conversations ORDER BY position,rowid"))
        try p.persist(removed, revision: 21)
        print("After newer completed deletion:", try db.rows("SELECT title,position,rowid FROM conversations ORDER BY position,rowid"))
        var draftOnly = removed
        draftOnly.conversations[1].draft = "draft-only edit of C"
        try p.persist(draftOnly, revision: 22)
        print("After draft-only C save:", try db.rows("SELECT title,position,rowid FROM conversations ORDER BY position,rowid"))
        let loaded = try SQLiteWorkspacePersister(database: db, media: media).load()!
        let expected = [b,c]
        print("Expected: B,C; actual:", loaded.conversations.map(\.title))
        guard loaded.conversations.map(\.id) == expected else {
            print("FAIL: completing a formerly refused room deletion leaves positions that collide on the next draft-only save")
            exit(1)
        }
        print("PASS: completed-deletion order remains stable")
    }
}
