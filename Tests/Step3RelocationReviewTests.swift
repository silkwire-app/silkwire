import Foundation

@main struct Step3RelocationReviewTests {
    static var failures = 0
    static let encoder: JSONEncoder = { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; return e }()
    static func check(_ value: Bool, _ label: String) {
        print("\(value ? "PASS" : "FAIL"): \(label)")
        if !value { failures += 1 }
    }
    static func fixture() -> ConversationWorkspace {
        let project = Project()
        var rooms = [Conversation(), Conversation(), Conversation()]
        for i in rooms.indices {
            rooms[i].projectID = project.id
            rooms[i].title = "Room \(i)"
            rooms[i].messages = (0..<2).map { Message(author: "Claude", text: "\(i)-\($0)", state: "completed") }
        }
        rooms[0].messages[0].attachments = [Attachment(name: "proof.txt", mimeType: "text/plain", data: Data("bytes".utf8))]
        return ConversationWorkspace(activeID: rooms[0].id, conversations: rooms, projects: [project])
    }
    static func same(_ a: ConversationWorkspace, _ b: ConversationWorkspace) throws -> Bool { try encoder.encode(a) == encoder.encode(b) }
    static func moved(_ w: ConversationWorkspace, message: Message, to target: UUID, deleting source: UUID, at index: Int) -> ConversationWorkspace {
        var result = w
        for i in result.conversations.indices { result.conversations[i].messages.removeAll { $0.id == message.id } }
        result.conversations.removeAll { $0.id == source }
        let i = result.conversations.firstIndex { $0.id == target }!
        result.conversations[i].messages.insert(message, at: index)
        result.activeID = target
        return result
    }
    static func main() throws {
        setbuf(stdout, nil)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Step3RelocationReview-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let media = FolderMedia(directory: root.appendingPathComponent("Media"))
        let base = fixture()
        let a = base.conversations[0].id, b = base.conversations[1].id, c = base.conversations[2].id
        var latest = base
        latest.conversations[0].messages[0].text = "newest completed body"
        latest.conversations[0].messages[1].text = "newer sibling retained in source"
        let message = latest.conversations[0].messages[0], id = message.id.uuidString

        let db = try LibraryDatabase(url: root.appendingPathComponent("chain.sqlite"))
        let p = try SQLiteWorkspacePersister(database: db, media: media)
        try p.persist(base, revision: 1); try p.persist(latest, revision: 20)
        let firstMove = moved(latest, message: message, to: b, deleting: a, at: 0)
        try p.persist(firstMove, revision: 3)
        check(try db.savedConversation(ofMessage: id) == b.uuidString && db.savedRevision(of: id) == 20, "same-content refused move records actual destination while preserving revision")
        check(try db.rows("SELECT id FROM conversations WHERE id = ?", [a.uuidString]).count == 1, "source is kept for an omitted newer sibling")
        let refusals = p.refusedMessageIDs.count
        try p.persist(firstMove, revision: 4)
        check(p.refusedMessageIDs.count == refusals + 1, "unchanged relocated message is settled; only the omitted sibling is refused again")

        let secondMove = moved(firstMove, message: message, to: c, deleting: b, at: 1)
        try p.persist(secondMove, revision: 5)
        check(try db.savedConversation(ofMessage: id) == c.uuidString && db.savedRevision(of: id) == 20, "a second refused relocation follows the actual saved home")
        check(try db.rows("SELECT seq FROM messages WHERE id = ?", [id]).first?.first as? Int == 1, "the second relocation saves its real position")
        check(try db.search("newest").contains(id), "chained relocations preserve full-text search")
        let afterMoves = try db.messages(in: c.uuidString, media: media).first { $0["id"] as? String == id }
        check(afterMoves?["text"] as? String == message.text && (afterMoves?["attachments"] as? [[String: Any]])?.count == 1, "chained relocations preserve newer body and attachment")
        try p.persist(latest, revision: 21)
        let reader = try SQLiteWorkspacePersister(database: db, media: media)
        check(try same(reader.load()!, latest), "a newer snapshot restores exact room membership and order after chained relocations")
        try db.exec("CREATE TABLE audit(x); CREATE TRIGGER audit_update AFTER UPDATE ON messages BEGIN INSERT INTO audit VALUES (1); END;")
        try p.persist(latest, revision: 22)
        check(try db.rows("SELECT * FROM audit").isEmpty, "reconciled baseline makes a repeated newer snapshot a no-op")

        let reopenedDB = try LibraryDatabase(url: root.appendingPathComponent("relaunch.sqlite"))
        let beforeRelaunch = try SQLiteWorkspacePersister(database: reopenedDB, media: media)
        try beforeRelaunch.persist(base, revision: 1); try beforeRelaunch.persist(latest, revision: 20)
        try beforeRelaunch.persist(firstMove, revision: 3)
        let afterRelaunch = try SQLiteWorkspacePersister(database: reopenedDB, media: media)
        let loaded = try afterRelaunch.load()!
        try loaded.validate()
        check(loaded.conversations.first(where: { $0.id == b })?.messages.first?.id == message.id, "relaunch loads the actual relocated placement")
        try afterRelaunch.persist(latest, revision: 1)
        let relaunchedReader = try SQLiteWorkspacePersister(database: reopenedDB, media: media)
        check(try same(relaunchedReader.load()!, latest) && reopenedDB.savedRevision(of: id)! > 20, "restarted counter restores the original placement with a newer revision")

        let failureDB = try LibraryDatabase(url: root.appendingPathComponent("failure.sqlite"))
        let failureP = try SQLiteWorkspacePersister(database: failureDB, media: media)
        try failureP.persist(base, revision: 1); try failureP.persist(latest, revision: 20)
        try failureDB.exec("CREATE TRIGGER fail_order BEFORE UPDATE OF position ON conversations WHEN NEW.id = '\(c.uuidString)' BEGIN SELECT RAISE(ABORT, 'late injected failure'); END;")
        var threw = false
        do { try failureP.persist(firstMove, revision: 3) } catch { threw = true }
        check(threw, "failure after relocation and deletion decisions is propagated")
        check(try failureDB.savedConversation(ofMessage: id) == a.uuidString && failureDB.savedRevision(of: id) == 20, "late rollback restores saved home and revision")
        try failureDB.exec("DROP TRIGGER fail_order")
        try failureP.persist(latest, revision: 21)
        let failureReader = try SQLiteWorkspacePersister(database: failureDB, media: media)
        check(try same(failureReader.load()!, latest), "rollback leaves detector consistent with the original snapshot")
        try failureP.persist(firstMove, revision: 3)
        check(try failureDB.savedConversation(ofMessage: id) == b.uuidString, "same-content relocation retries correctly after a rolled-back transaction")
        try failureP.persist(latest, revision: 22)
        check(try same(failureReader.load()!, latest), "retry followed by a newer restore round-trips exactly")

        // Build rooms in C,B,A order and then reorder them to A,B,C. This creates
        // normal insertion history whose physical row order differs from room order.
        let orderDB = try LibraryDatabase(url: root.appendingPathComponent("kept-room-order.sqlite"))
        let orderP = try SQLiteWorkspacePersister(database: orderDB, media: media)
        let insertionOrder = [base.conversations[2], base.conversations[1], base.conversations[0]]
        for count in 1...3 {
            let growing = ConversationWorkspace(activeID: c, conversations: Array(insertionOrder.prefix(count)), projects: base.projects)
            try orderP.persist(growing, revision: UInt64(count))
        }
        try orderP.persist(base, revision: 4)
        try orderP.persist(latest, revision: 20)
        try orderP.persist(firstMove, revision: 5)
        let orderRelaunch = try SQLiteWorkspacePersister(database: orderDB, media: media)
        var orderLoaded = try orderRelaunch.load()!
        let loadedOrder = orderLoaded.conversations.map(\.id)
        print("EVIDENCE retained-room positions: \(try orderDB.rows("SELECT title, position, rowid FROM conversations ORDER BY position"))")
        check(Set(loadedOrder) == Set([a, b, c]), "relaunch keeps both snapshot rooms plus the protected source room")
        orderLoaded.conversations[orderLoaded.conversations.firstIndex { $0.id == a }!].draft = "draft-only edit after restart"
        try orderRelaunch.persist(orderLoaded, revision: 1)
        let orderReader = try SQLiteWorkspacePersister(database: orderDB, media: media)
        let afterDraft = try orderReader.load()!
        print("EVIDENCE loaded room order: \(orderLoaded.conversations.map(\.title)); after draft-only save: \(afterDraft.conversations.map(\.title))")
        check(afterDraft.conversations.map(\.id) == loadedOrder, "a draft-only save after protected room retention must preserve loaded room order")
        check(try same(afterDraft, orderLoaded), "a draft-only snapshot round-trips after retained-room restart")
        try orderRelaunch.persist(orderLoaded, revision: 2)
        check(try orderReader.load()!.conversations.map(\.id) == loadedOrder, "the detector must not treat an incorrect room order as already saved")

        print("Step3RelocationReviewTests: \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
