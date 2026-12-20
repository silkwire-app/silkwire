import Foundation

@main struct Step3FixReviewTests {
    static var failures = 0
    static let encoder: JSONEncoder = { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; return e }()
    static func check(_ value: Bool, _ label: String) {
        print("\(value ? "PASS" : "FAIL"): \(label)")
        if !value { failures += 1 }
    }
    static func fixture() -> ConversationWorkspace {
        let project = Project()
        var a = Conversation(), b = Conversation(), c = Conversation()
        a.projectID = project.id; b.projectID = project.id; c.projectID = project.id
        a.title = "A"; b.title = "B"; c.title = "C"
        a.messages = [Message(author: "Claude", text: "initial", state: "streaming")]
        a.messages[0].attachments = [Attachment(name: "a.txt", mimeType: "text/plain", data: Data("attachment".utf8))]
        b.messages = [Message(author: "Jason", text: "B original", state: "completed")]
        return ConversationWorkspace(activeID: a.id, conversations: [a, b, c], projects: [project])
    }
    static func same(_ a: ConversationWorkspace, _ b: ConversationWorkspace) throws -> Bool { try encoder.encode(a) == encoder.encode(b) }
    static func main() throws {
        setbuf(stdout, nil)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Step3FixReview-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let media = FolderMedia(directory: root.appendingPathComponent("Media"))

        let db = try LibraryDatabase(url: root.appendingPathComponent("relocation.sqlite"))
        let p = try SQLiteWorkspacePersister(database: db, media: media)
        let initial = fixture(), a = initial.conversations[0].id, b = initial.conversations[1].id
        let messageID = initial.conversations[0].messages[0].id.uuidString
        try p.persist(initial, revision: 1)
        var latest = initial
        latest.conversations[0].messages[0].text = "finished newer reply"
        latest.conversations[0].messages[0].state = "completed"
        try p.persist(latest, revision: 10)
        var staleMove = initial
        staleMove.conversations[1].messages.append(staleMove.conversations[0].messages[0])
        staleMove.conversations.remove(at: 0); staleMove.activeID = b
        try p.persist(staleMove, revision: 5)
        check(try db.savedConversation(ofMessage: messageID) == b.uuidString, "stale relocation was exercised")
        check(try db.savedRevision(of: messageID) == 10, "relocation retains revision 10")
        let moved = try db.messages(in: b.uuidString, media: media).first { $0["id"] as? String == messageID }
        check(moved?["text"] as? String == "finished newer reply" && (moved?["attachments"] as? [[String: Any]])?.count == 1, "relocation preserves newer text and attachment")
        check(try db.search("finished").contains(messageID), "relocation preserves full-text search")

        // Do not load through p: that would repair its baseline and hide the defect.
        try p.persist(latest, revision: 11)
        let homeAfterRestore = try db.savedConversation(ofMessage: messageID)
        print("EVIDENCE after revision 11: expected home A=\(a), actual home=\(homeAfterRestore ?? "missing")")
        check(homeAfterRestore == a.uuidString, "a newer snapshot restoring A must restore the message to A")
        let reader = try SQLiteWorkspacePersister(database: db, media: media)
        check(try same(reader.load()!, latest), "the newer snapshot round-trips exactly after refused relocation")

        var deleteDestination = latest
        deleteDestination.conversations.remove(at: 1)
        try p.persist(deleteDestination, revision: 12)
        let homeAfterDelete = try db.savedConversation(ofMessage: messageID)
        print("EVIDENCE after revision 12 deletes B: expected home A=\(a), actual home=\(homeAfterDelete ?? "missing")")
        check(homeAfterDelete == a.uuidString, "deleting B must not cascade away a message the newer snapshot retains in A")
        try p.persist(deleteDestination, revision: 13)
        check(try db.savedConversation(ofMessage: messageID) == a.uuidString, "an unchanged save cannot keep treating a missing message as written")

        // A refused deletion must remain pending until a newer save, including room deletion.
        let keepDB = try LibraryDatabase(url: root.appendingPathComponent("keep.sqlite"))
        let keepP = try SQLiteWorkspacePersister(database: keepDB, media: media)
        try keepP.persist(initial, revision: 1); try keepP.persist(latest, revision: 10)
        var removed = initial
        removed.conversations.remove(at: 0); removed.activeID = b
        try keepP.persist(removed, revision: 5)
        check(try keepDB.savedRevision(of: messageID) == 10, "stale removal preserves the newer message")
        check(try keepDB.rows("SELECT id FROM conversations WHERE id = ?", [a.uuidString]).count == 1, "stale room removal keeps the room containing newer content")
        try keepP.persist(removed, revision: 11)
        check(try keepDB.savedRevision(of: messageID) == nil && keepDB.rows("SELECT id FROM conversations WHERE id = ?", [a.uuidString]).isEmpty, "a newer save retries and completes refused message and room deletions")

        // A failure after relocation/deletion must roll back and leave the baseline unchanged.
        let failureDB = try LibraryDatabase(url: root.appendingPathComponent("failure.sqlite"))
        let failureP = try SQLiteWorkspacePersister(database: failureDB, media: media)
        try failureP.persist(initial, revision: 1); try failureP.persist(latest, revision: 10)
        try failureDB.exec("CREATE TRIGGER refuse_delete BEFORE DELETE ON conversations WHEN OLD.id = '\(a.uuidString)' BEGIN SELECT RAISE(ABORT, 'injected'); END;")
        var threw = false
        do { try failureP.persist(staleMove, revision: 5) } catch { threw = true }
        check(threw, "injected failure after relocation propagates")
        check(try failureDB.savedConversation(ofMessage: messageID) == a.uuidString && failureDB.savedRevision(of: messageID) == 10, "failed transaction rolls back the relocation and preserves the revision")
        let observer = try SQLiteWorkspacePersister(database: failureDB, media: media)
        check(try same(observer.load()!, latest), "failed transaction restores exact workspace, message and attachment state")
        check(failureP.refusedMessageIDs.isEmpty, "failed transaction does not publish refused-message bookkeeping")
        try failureDB.exec("DROP TRIGGER refuse_delete")
        try failureP.persist(staleMove, revision: 5)
        check(try failureDB.savedConversation(ofMessage: messageID) == b.uuidString, "same persister retries relocation after rollback; baseline did not advance")

        print("Step3FixReviewTests: \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
