import Foundation

@main struct Step3ReviewTests {
    static var failures = 0
    static let encoder: JSONEncoder = { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; return e }()
    static func check(_ value: Bool, _ label: String) {
        print("\(value ? "PASS" : "FAIL"): \(label)")
        if !value { failures += 1 }
    }
    static func same(_ a: ConversationWorkspace, _ b: ConversationWorkspace) throws -> Bool {
        try encoder.encode(a) == encoder.encode(b)
    }
    static func fixture() -> ConversationWorkspace {
        let project = Project()
        var a = Conversation(), b = Conversation(), c = Conversation()
        a.projectID = project.id; b.projectID = project.id; c.projectID = project.id
        a.messages = [Message(author: "Claude", text: "initial", state: "streaming"), Message(author: "Jason", text: "remove", state: "completed")]
        b.messages = [Message(author: "Jason", text: "keep", state: "completed")]
        a.messages[0].attachments = [Attachment(name: "a.txt", mimeType: "text/plain", data: Data("attachment".utf8))]
        return ConversationWorkspace(activeID: a.id, conversations: [a, b, c], projects: [project])
    }
    static func main() throws {
        setbuf(stdout, nil)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Step3Review-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let media = FolderMedia(directory: root.appendingPathComponent("Media"))

        // Moves out of a deleted room, message reorder, room reorder, meta and attachments.
        let db = try LibraryDatabase(url: root.appendingPathComponent("mapping.sqlite"))
        let p = try SQLiteWorkspacePersister(database: db, media: media)
        var w = fixture()
        try p.persist(w, revision: 1)
        let moved = w.conversations[0].messages[0]
        w.conversations[1].messages.insert(moved, at: 0)
        w.conversations.remove(at: 0)
        w.conversations.swapAt(0, 1)
        w.activeID = w.conversations[1].id
        w.projects[0].name = "Changed project"; w.preferences.reduceMotion = true; w.environment = "synthetic"
        try p.persist(w, revision: 2)
        check(try same(p.load()!, w), "move with attachment out of a deleted room; room order and workspace meta round-trip")
        check(try db.search("initial").contains(moved.id.uuidString), "moved message remains searchable")

        try db.exec("CREATE TABLE audit(x TEXT); CREATE TRIGGER audit_messages AFTER UPDATE ON messages BEGIN INSERT INTO audit VALUES ('message'); END; CREATE TRIGGER audit_rooms AFTER UPDATE ON conversations BEGIN INSERT INTO audit VALUES ('room'); END; CREATE TRIGGER audit_meta AFTER UPDATE ON meta BEGIN INSERT INTO audit VALUES ('meta'); END;")
        let relaunched = try SQLiteWorkspacePersister(database: db, media: media)
        check(try same(relaunched.load()!, w), "load round-trips")
        try relaunched.persist(w, revision: 1)
        check(try db.rows("SELECT * FROM audit").isEmpty, "load primes all baselines: first unchanged save writes nothing")
        w.projects[0].brief = "meta only"; w.preferences.completionChime.toggle()
        try relaunched.persist(w, revision: 2)
        check(try db.rows("SELECT x FROM audit").count == 1 && db.rows("SELECT x FROM audit").first?.first as? String == "meta", "project/preferences-only save updates only workspace meta")
        check(try same(relaunched.load()!, w), "project/preferences-only edits round-trip")
        let beforeRevision = try db.savedRevision(of: moved.id.uuidString)!
        w.conversations[1].messages[0].text = "after relaunch"
        try relaunched.persist(w, revision: 3)
        check(try db.savedRevision(of: moved.id.uuidString)! > beforeRevision, "relaunch with a restarted counter increases saved revisions")

        // Fail after deletes, room rewrites, workspace meta and at least one message write.
        let failedDB = try LibraryDatabase(url: root.appendingPathComponent("rollback.sqlite"))
        let failedP = try SQLiteWorkspacePersister(database: failedDB, media: media)
        let initial = fixture()
        try failedP.persist(initial, revision: 1)
        var next = initial
        next.conversations[1].messages.insert(next.conversations[0].messages[0], at: 0)
        next.conversations.remove(at: 0); next.activeID = next.conversations[0].id
        next.conversations[0].draft = "new draft"; next.projects[0].name = "new name"
        next.conversations[0].messages.append(Message(author: "Claude", text: "fail here", state: "completed"))
        let doomed = next.conversations[0].messages.last!.id.uuidString
        try failedDB.exec("CREATE TRIGGER reject_insert BEFORE INSERT ON messages WHEN NEW.id = '\(doomed)' BEGIN SELECT RAISE(ABORT, 'injected'); END;")
        var threw = false
        do { try failedP.persist(next, revision: 2) } catch { threw = true }
        check(threw, "injected late transaction failure is propagated")
        let observer = try SQLiteWorkspacePersister(database: failedDB, media: media)
        check(try same(observer.load()!, initial), "failed transaction rolls back meta, room deletions/moves and earlier writes")
        try failedDB.exec("DROP TRIGGER reject_insert")
        try failedP.persist(next, revision: 2)
        check(try same(observer.load()!, next), "same persister retries all changes after failure: baseline was not advanced")

        // Refusal must not become the comparison baseline.
        let staleDB = try LibraryDatabase(url: root.appendingPathComponent("stale.sqlite"))
        let staleP = try SQLiteWorkspacePersister(database: staleDB, media: media)
        var stale = fixture()
        try staleP.persist(stale, revision: 1)
        var newer = stale
        newer.conversations[0].messages[0].text = "finished newer reply"
        newer.conversations[0].messages[0].state = "completed"
        try staleP.persist(newer, revision: 10)
        stale.conversations[0].messages[0].text = "late checkpoint"
        try staleP.persist(stale, revision: 5)
        check(staleP.refusedMessageIDs.contains(stale.conversations[0].messages[0].id), "ordinary late checkpoint is refused")
        let staleObserver = try SQLiteWorkspacePersister(database: staleDB, media: media)
        check(try same(staleObserver.load()!, newer), "ordinary refusal preserves newer content")
        try staleP.persist(stale, revision: 11)
        check(try same(staleObserver.load()!, stale), "refused content is retried with a newer revision rather than skipped")

        // An older moved copy must not bypass the existing row's revision via cascade.
        let cascadeDB = try LibraryDatabase(url: root.appendingPathComponent("cascade.sqlite"))
        let cascadeP = try SQLiteWorkspacePersister(database: cascadeDB, media: media)
        let old = fixture()
        try cascadeP.persist(old, revision: 1)
        var latest = old
        latest.conversations[0].messages[0].text = "finished latest reply"
        latest.conversations[0].messages[0].state = "completed"
        try cascadeP.persist(latest, revision: 10)
        var lateMove = old
        let lateMessage = lateMove.conversations[0].messages[0]
        lateMove.conversations[1].messages.append(lateMessage)
        lateMove.conversations.remove(at: 0); lateMove.activeID = lateMove.conversations[0].id
        try cascadeP.persist(lateMove, revision: 5)
        let rows = try cascadeDB.messages(in: lateMove.activeID.uuidString, media: media)
        let saved = rows.first { $0["id"] as? String == lateMessage.id.uuidString }
        print("EVIDENCE cascade: saved text=\(saved?["text"] ?? "missing"), saved revision=\(try cascadeDB.savedRevision(of: lateMessage.id.uuidString) ?? -1), refused=\(cascadeP.refusedMessageIDs)")
        check(saved?["text"] as? String == "finished latest reply", "deleting source room must not allow a moved older copy to replace a newer saved message")
        print("Step3ReviewTests: \(failures) failed")
        if failures != 0 { exit(1) }
    }
}
