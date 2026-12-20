import Foundation

// Trace's independent checks: query the actual production connection, not a
// second connection whose PRAGMA defaults may differ. Synthetic private files only.
@main struct SQLiteDurabilityReviewTests {
    static func main() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("Trace-SQLite-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let url = root.appendingPathComponent("Library.sqlite")
        let media = FolderMedia(directory: root.appendingPathComponent("Media", isDirectory: true))
        var count = 0
        func check(_ condition: Bool, _ name: String) {
            precondition(condition, name)
            count += 1
            print("PASS: \(name)")
        }
        func settings(_ database: LibraryDatabase, _ label: String) throws {
            check(database.journalMode.lowercased() == "wal", label + ": WAL is active")
            for (key, expected) in [("synchronous", 2), ("fullfsync", 1), ("checkpoint_fullfsync", 1), ("foreign_keys", 1)] {
                let value = try database.rows("PRAGMA " + key).first?.first as? Int
                check(value == expected, label + ": actual connection " + key + "=" + String(expected))
            }
        }
        func attachment(_ text: String) -> [String: Any] {
            ["id": text, "data": Data(text.utf8).base64EncodedString(), "name": text + ".txt"]
        }
        let database = try LibraryDatabase(url: url)
        try settings(database, "initial")
        try database.setMeta("owner", "P1")
        try database.saveConversation(["id": "C1", "projectID": "P1", "title": "Private fixture"], position: 0)
        let old: [String: Any] = ["id": "M1", "author": "Jason", "text": "seedreview", "attachments": [attachment("old")]]
        let replacement: [String: Any] = ["id": "M1", "author": "Jason", "text": "replacementreview", "attachments": [attachment("new-a"), attachment("new-b")]]
        try database.saveMessage(old, conversationID: "C1", projectID: "P1", seq: 0, media: media)
        let expected = try database.messages(in: "C1", media: media) as NSArray
        // Fail only on the second attachment row: message update, old-reference
        // deletion, first new reference and FTS trigger have already executed.
        try database.exec("CREATE TRIGGER trace_abort BEFORE INSERT ON attachments WHEN new.position = 1 BEGIN SELECT RAISE(ABORT, 'trace injected reference failure'); END;")
        var refused = false
        do { try database.saveMessage(replacement, conversationID: "C1", projectID: "P1", seq: 0, media: media) }
        catch { refused = true }
        check(refused, "injected failure after database writes is reported")
        check(expected.isEqual(to: try database.messages(in: "C1", media: media)), "message and old attachment references survive rollback exactly")
        check(try database.search("seedreview") == ["M1"], "rollback restores old search entry")
        check(try database.search("replacementreview").isEmpty, "rollback leaves no replacement search entry")
        // The same failure inside an outer transaction must roll back only the
        // savepoint, leaving unrelated successful outer work available to commit.
        var nestedRefused = false
        try database.transaction {
            try database.setMeta("outer-before", "kept")
            do { try database.saveMessage(replacement, conversationID: "C1", projectID: "P1", seq: 0, media: media) }
            catch { nestedRefused = true }
            try database.setMeta("outer-after", "kept")
        }
        check(nestedRefused, "nested savepoint reports the injected failure")
        check(try database.meta("outer-before") as? String == "kept" && database.meta("outer-after") as? String == "kept", "outer transaction remains usable after nested failure")
        check(expected.isEqual(to: try database.messages(in: "C1", media: media)), "nested rollback preserves original message and references")
        try database.exec("DROP TRIGGER trace_abort")
        let reader = try LibraryDatabase(url: url)
        try settings(reader, "reopened")
        try database.transaction {
            try database.saveMessage(replacement, conversationID: "C1", projectID: "P1", seq: 0, media: media)
            check(expected.isEqual(to: try reader.messages(in: "C1", media: media)), "independent reader sees committed old message during replacement")
            check(try reader.search("replacementreview").isEmpty, "independent reader cannot search an uncommitted replacement")
        }
        let saved = try reader.messages(in: "C1", media: media)
        check(saved.first?["text"] as? String == "replacementreview", "reader sees replacement after commit")
        check((saved.first?["attachments"] as? [[String: Any]])?.count == 2, "both replacement attachments appear together after commit")
        check(try reader.search("seedreview").isEmpty && reader.search("replacementreview") == ["M1"], "committed search changes agree with committed message")
        check(try reader.rows("PRAGMA integrity_check").first?.first as? String == "ok", "database integrity check passes")
        check(try reader.rows("PRAGMA foreign_key_check").isEmpty, "no orphaned attachment or message references")
        print("PASS: \(count) independent durability-setting, rollback and reader-isolation checks")
        print("LIMIT: configured FULL/fullfsync is not physical power-loss proof; no live library, app launch migration or installation tested")
    }
}
