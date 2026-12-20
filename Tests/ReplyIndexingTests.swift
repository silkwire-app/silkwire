import Foundation

/// Search equivalence and a write-count regression: no second message UPDATE and
/// no FTS shadow writes when only the revision/state changes.
@main struct ReplyIndexingTests {
    static func check(_ condition: Bool, _ name: String) throws {
        guard condition else { throw nativeFailure("FAIL: " + name) }; print("PASS " + name)
    }
    static func total(_ db: LibraryDatabase) throws -> Int { try db.rows("SELECT total_changes()").first!.first as! Int }
    static func message(_ text: String, state: String = "completed") -> [String: Any] {
        ["id":"M", "author":"Claude", "text":text, "state":state]
    }
    static func main() throws {
        let root = try NativeTemporaryDirectory.createWorkspace(); defer { try? FileManager.default.removeItem(at:root) }
        let media = FolderMedia(directory:root.appendingPathComponent("Media"))
        let url = root.appendingPathComponent("Library.sqlite")
        do {
            let db = try LibraryDatabase(url:url)
            try db.saveConversation(["id":"A","title":"A"],position:0)
            try db.saveConversation(["id":"B","title":"B"],position:1)
            _ = try db.saveMessage(message("violet comet",state:"streaming"),conversationID:"A",projectID:"",seq:0,revision:1,media:media)
            try check(try db.search("violet") == ["M"],"new text appears in search")
            try db.exec("CREATE TABLE message_updates(revision INTEGER); CREATE TRIGGER count_message_updates AFTER UPDATE ON messages BEGIN INSERT INTO message_updates VALUES(new.revision); END;")
            _ = try db.saveMessage(message("violet nebula"),conversationID:"A",projectID:"",seq:0,revision:2,media:media)
            try check(try db.rows("SELECT revision FROM message_updates").count == 1,"one message UPDATE per versioned upsert")
            try check(try db.rows("SELECT revision FROM message_updates").first?.first as? Int == 2,"the single UPDATE already carries its revision")
            try check(try db.search("comet").isEmpty && db.search("nebula") == ["M"],"text edits remove old terms and publish new terms")
            try db.exec("DROP TRIGGER count_message_updates; DROP TABLE message_updates;")
            let before = try total(db)
            try db.exec("UPDATE messages SET revision = 3 WHERE id = 'M'")
            try check(try total(db)-before == 1,"revision-only UPDATE writes no FTS shadow rows")
            let beforeState = try total(db)
            _ = try db.saveMessage(message("violet nebula",state:"unconfirmed"),conversationID:"A",projectID:"",seq:0,revision:4,media:media)
            try check(try total(db)-beforeState == 1,"same-text state/revision upsert writes only the message row")
            let beforeRetry = try total(db)
            _ = try db.saveMessage(message("violet nebula",state:"unconfirmed"),conversationID:"A",projectID:"",seq:0,revision:4,media:media)
            try check(try total(db)-beforeRetry == 1,"equal-revision retry does not reindex unchanged text")
            try check(try !db.saveMessage(message("stale token"),conversationID:"A",projectID:"",seq:0,revision:2,media:media),"stale revisions remain refused")
            try check(try db.search("stale").isEmpty && db.search("nebula") == ["M"],"stale saves leave search unchanged")
            try db.relocateMessage("M",to:"B",seq:0)
            try check(try db.search("nebula") == ["M"] && db.messages(in:"B",media:media).count == 1,"moving a message preserves its search entry")
            try db.exec("INSERT INTO message_search(message_search, rank) VALUES('integrity-check', 1)")
            // Emulate a persisted format-2 database, including its old trigger. Existing
            // search contents must survive the real migration, without a rebuild.
            try db.exec("""
            DROP TRIGGER messages_au;
            CREATE TRIGGER messages_au AFTER UPDATE ON messages BEGIN
                INSERT INTO message_search(message_search,rowid,text) VALUES('delete',old.rowid,old.text);
                INSERT INTO message_search(rowid,text) VALUES(new.rowid,new.text); END;
            PRAGMA user_version=2;
            """)
        }
        let db = try LibraryDatabase(url:url)
        try check(try db.search("nebula") == ["M"],"format-2 migration preserves existing search results")
        let beforeMigrationUpdate = try total(db)
        try db.exec("UPDATE messages SET revision = 8 WHERE id='M'")
        try check(try total(db)-beforeMigrationUpdate == 1,"migrated revision-only UPDATE avoids FTS writes")
        _ = try db.saveMessage(message("copper orbit"),conversationID:"B",projectID:"",seq:0,revision:9,media:media)
        try check(try db.search("nebula").isEmpty && db.search("copper") == ["M"],"changed text still reindexes after migration")
        try db.exec("INSERT INTO message_search(message_search, rank) VALUES('integrity-check', 1)")
        try db.exec("UPDATE messages SET rowid=rowid+100 WHERE id='M'")
        try check(try db.search("copper") == ["M"],"row-id changes keep the external-content index consistent")
        try db.deleteMessage("M")
        try check(try db.search("copper").isEmpty,"deleting a message removes its search entry")
        print("PASS ReplyIndexingTests")
    }
}
