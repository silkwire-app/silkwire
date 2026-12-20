import Foundation
import SQLite3

// Saving step 2: an older copy of a message can never overwrite a newer one, and a
// library saved in format 1 upgrades to the current format without losing anything.
/// Test double: refuses every attachment, like a full disk.
struct RefusingMedia: LibraryMedia {
    let inner: LibraryMedia
    func store(_ data: Data) throws -> String { throw LibraryDatabase.Failure("Simulated full disk.") }
    func load(_ sha256: String) throws -> Data { try inner.load(sha256) }
}

@main struct MessageRevisionTests {
    static var failures = 0, passes = 0
    static func check(_ condition: Bool, _ name: String) {
        if condition { passes += 1; print("PASS: " + name) } else { failures += 1; print("FAIL: " + name) }
    }
    static func message(_ text: String, state: String, attachment: String? = nil) -> [String: Any] {
        var m: [String: Any] = ["id": "M1", "author": "Claude", "text": text, "state": state]
        if let attachment { m["attachments"] = [["id": "A1", "name": "a.txt", "mimeType": "text/plain", "data": Data(attachment.utf8).base64EncodedString()]] }
        return m
    }
    static func saved(_ db: LibraryDatabase, _ media: LibraryMedia) throws -> [String: Any]? {
        try db.messages(in: "C1", media: media).first { $0["id"] as? String == "M1" }
    }

    static func main() throws {
        setbuf(stdout, nil)
        let files = FileManager.default
        let base = files.temporaryDirectory.appendingPathComponent("MessageRevisionTests-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        let media = FolderMedia(directory: base.appendingPathComponent("Media", isDirectory: true))

        let db = try LibraryDatabase(url: base.appendingPathComponent("Library.sqlite"))
        check((try db.rows("PRAGMA user_version").first?.first as? Int) == LibraryDatabase.schemaVersion, "a new library uses the current format")
        try db.saveConversation(["id": "C1", "title": "Room", "projectID": "P1"], position: 0)

        // In order.
        check(try db.saveMessage(message("Hel", state: "streaming"), conversationID: "C1", projectID: "P1", seq: 0, revision: 1, media: media), "first checkpoint is saved")
        check(try db.saveMessage(message("Hello, done.", state: "completed"), conversationID: "C1", projectID: "P1", seq: 0, revision: 5, media: media), "the finished reply is saved")
        check(try db.savedRevision(of: "M1") == 5, "the saved revision is the finished one")

        // Out of order: a late streaming checkpoint arrives after the final reply.
        let late = try db.saveMessage(message("Hello, d", state: "streaming", attachment: "stale"), conversationID: "C1", projectID: "P1", seq: 0, revision: 3, media: media)
        check(!late, "a late, older checkpoint is refused")
        let afterLate = try saved(db, media)
        check(afterLate?["text"] as? String == "Hello, done." && afterLate?["state"] as? String == "completed", "the finished reply is untouched by the stale copy")
        check(afterLate?["attachments"] == nil, "a refused copy adds no attachments")
        check(try db.savedRevision(of: "M1") == 5, "the refused copy leaves the revision alone")
        check(try db.search("done").contains("M1") && !(try db.search("stale")).contains("M1"), "search still sees the finished text")

        // Same revision retried (a write that may or may not have landed).
        check(try db.saveMessage(message("Hello, done.", state: "completed"), conversationID: "C1", projectID: "P1", seq: 0, revision: 5, media: media), "the same revision retried is accepted")

        // A newer edit still wins, attachments included.
        check(try db.saveMessage(message("Hello, done. Edited.", state: "completed", attachment: "fresh"), conversationID: "C1", projectID: "P1", seq: 0, revision: 9, media: media), "a newer edit is saved")
        let edited = try saved(db, media)
        check(edited?["text"] as? String == "Hello, done. Edited." && (edited?["attachments"] as? [[String: Any]])?.count == 1, "the newer edit and its attachment are what is stored")

        // The guard holds across closing and reopening the library.
        let reopened = try LibraryDatabase(url: base.appendingPathComponent("Library.sqlite"))
        check(try reopened.savedRevision(of: "M1") == 9, "the revision survives reopening")
        check(!(try reopened.saveMessage(message("old", state: "streaming"), conversationID: "C1", projectID: "P1", seq: 0, revision: 8, media: media)), "after reopening an older copy is still refused")

        // Bad input.
        var refused = false
        do { _ = try db.saveMessage(message("x", state: "sent"), conversationID: "C1", projectID: "P1", seq: 0, revision: -1, media: media) } catch { refused = true }
        check(refused, "a negative revision is refused")
        try db.setMeta("owner", "P1")
        refused = false
        do { _ = try db.saveMessage(message("x", state: "sent"), conversationID: "C1", projectID: "P2", seq: 0, revision: 99, media: media) } catch { refused = true }
        let afterOtherProject = try db.savedRevision(of: "M1")
        check(refused && afterOtherProject == 9, "another Project's message is still refused and changes nothing")

        // A failed newer save rolls back completely and does not raise the revision.
        let failing = RefusingMedia(inner: media)
        refused = false
        do { _ = try db.saveMessage(message("newest", state: "completed", attachment: "boom"), conversationID: "C1", projectID: "P1", seq: 0, revision: 20, media: failing) } catch { refused = true }
        let afterFailure = try db.savedRevision(of: "M1")
        let textAfterFailure = try saved(db, media)?["text"] as? String
        check(refused && afterFailure == 9 && textAfterFailure == "Hello, done. Edited.", "a failed save leaves the previous revision and text")

        // Outside Codex's finding: no unversioned path may overwrite a versioned message.
        let staleBody = message("stale streaming", state: "streaming")
        var bypassed = false
        do { try db.saveMessage(staleBody, conversationID: "C1", seq: 0, media: media); bypassed = true } catch {}
        let afterPlain = try saved(db, media)?["text"] as? String
        let revAfterPlain = try db.savedRevision(of: "M1")
        check(!bypassed && afterPlain == "Hello, done. Edited." && revAfterPlain == 9, "the plain unversioned save cannot overwrite a versioned message")
        bypassed = false
        do { try db.saveMessage(staleBody, conversationID: "C1", projectID: "P1", seq: 0, media: media); bypassed = true } catch {}
        let afterProject = try saved(db, media)?["text"] as? String
        check(!bypassed && afterProject == "Hello, done. Edited.", "the Project-checked unversioned save cannot overwrite a versioned message")
        bypassed = false
        let importing: [String: Any] = ["conversations": [["id": "C1", "title": "Room", "projectID": "P1", "messages": [staleBody]]]]
        do { _ = try db.importObject(importing, media: media); bypassed = true } catch {}
        let afterImport = try saved(db, media)?["text"] as? String
        let revAfterImport = try db.savedRevision(of: "M1")
        check(!bypassed && afterImport == "Hello, done. Edited." && revAfterImport == 9, "an import cannot overwrite a versioned message, and rolls back")
        refused = false
        do { _ = try db.saveMessage(message("x", state: "sent"), conversationID: "C1", projectID: "P1", seq: 0, revision: 0, media: media) } catch { refused = true }
        check(refused, "revision 0 is reserved for never-versioned messages")
        var fresh = message("a fresh unversioned message", state: "completed"); fresh["id"] = "M2"
        try db.saveMessage(fresh, conversationID: "C1", seq: 1, media: media)
        let freshRev = try db.savedRevision(of: "M2")
        check(freshRev == 0, "a fresh unversioned message is still saved, at revision 0")
        try db.saveMessage(fresh, conversationID: "C1", seq: 1, media: media)
        check(true, "a never-versioned message can still be re-saved unversioned")
        check(try db.saveMessage(fresh, conversationID: "C1", projectID: "P1", seq: 1, revision: 1, media: media), "a never-versioned message can move to revisions")
        bypassed = false
        do { try db.saveMessage(fresh, conversationID: "C1", seq: 1, media: media); bypassed = true } catch {}
        check(!bypassed, "once versioned, it cannot go back to unversioned saves")

        // Upgrade: a format-1 library (as approved at 16e9e70) opens in the current format with its data intact.
        let oldPath = base.appendingPathComponent("Format1.sqlite").path
        var handle: OpaquePointer?
        check(sqlite3_open(oldPath, &handle) == SQLITE_OK, "format-1 fixture opened")
        let format1 = """
        CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE conversations(id TEXT PRIMARY KEY, position INTEGER NOT NULL, title TEXT NOT NULL DEFAULT '', body TEXT NOT NULL);
        CREATE TABLE messages(id TEXT PRIMARY KEY, conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
            seq INTEGER NOT NULL, author TEXT NOT NULL DEFAULT '', text TEXT NOT NULL DEFAULT '', body TEXT NOT NULL);
        CREATE INDEX messages_in_order ON messages(conversation_id, seq);
        CREATE TABLE attachments(message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
            position INTEGER NOT NULL, body TEXT NOT NULL, sha256 TEXT NOT NULL, byte_count INTEGER NOT NULL, PRIMARY KEY(message_id, position));
        CREATE VIRTUAL TABLE message_search USING fts5(text, content='messages', content_rowid='rowid');
        CREATE TRIGGER messages_ai AFTER INSERT ON messages BEGIN INSERT INTO message_search(rowid, text) VALUES (new.rowid, new.text); END;
        CREATE TRIGGER messages_ad AFTER DELETE ON messages BEGIN INSERT INTO message_search(message_search, rowid, text) VALUES ('delete', old.rowid, old.text); END;
        CREATE TRIGGER messages_au AFTER UPDATE ON messages BEGIN
            INSERT INTO message_search(message_search, rowid, text) VALUES ('delete', old.rowid, old.text);
            INSERT INTO message_search(rowid, text) VALUES (new.rowid, new.text); END;
        INSERT INTO conversations VALUES ('C1', 0, 'Old room', '{"id":"C1","title":"Old room"}');
        INSERT INTO messages VALUES ('M1', 'C1', 0, 'Eve', 'kept from format one', '{"id":"M1","author":"Eve","text":"kept from format one","state":"completed"}');
        PRAGMA user_version = 1;
        """
        check(sqlite3_exec(handle, format1, nil, nil, nil) == SQLITE_OK, "format-1 fixture written")
        sqlite3_close(handle)
        let upgraded = try LibraryDatabase(url: URL(fileURLWithPath: oldPath))
        check((try upgraded.rows("PRAGMA user_version").first?.first as? Int) == LibraryDatabase.schemaVersion, "a format-1 library upgrades to the current format")
        check((try upgraded.messages(in: "C1", media: media)).first?["text"] as? String == "kept from format one", "upgrading keeps every message")
        check(try upgraded.savedRevision(of: "M1") == 0, "existing messages start at revision 0")
        check(try upgraded.search("format").contains("M1"), "search still works after upgrading")
        check(try upgraded.saveMessage(message("newer after upgrade", state: "completed"), conversationID: "C1", projectID: "P1", seq: 0, revision: 1, media: media), "the first new save after upgrading is accepted")

        print("MessageRevisionTests: \(passes) passed, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
