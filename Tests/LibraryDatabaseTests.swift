import Foundation

// Storage foundation: the SQLite library must reproduce workspace.json exactly, save one
// message at a time, store each attachment once, search, and survive interrupted writes.
// Optional: SILKWIRE_LIBRARY_SAMPLE=/path/to/a/private/copy/workspace.json also imports a
// real library and reports timings. The sample is only read.
/// Test double: stores the first `failAfter` attachments, then fails like a full disk.
final class FailingMedia: LibraryMedia {
    let inner: LibraryMedia; let failAfter: Int; var stored = 0
    init(inner: LibraryMedia, failAfter: Int) { self.inner = inner; self.failAfter = failAfter }
    func store(_ data: Data) throws -> String {
        guard stored < failAfter else { throw LibraryDatabase.Failure("Simulated full disk.") }
        stored += 1; return try inner.store(data)
    }
    func load(_ sha256: String) throws -> Data { try inner.load(sha256) }
}

/// Test double: stores bytes but reports a made-up name, like a buggy media store would.
struct WrongNameMedia: LibraryMedia {
    let inner: LibraryMedia
    func store(_ data: Data) throws -> String { _ = try inner.store(data); return String(repeating: "0", count: 64) }
    func load(_ sha256: String) throws -> Data { try inner.load(sha256) }
}

@main struct LibraryDatabaseTests {
    static var failures = 0
    static func check(_ condition: Bool, _ name: String) {
        if condition { print("PASS: " + name) } else { failures += 1; print("FAIL: " + name) }
    }
    static func fixture() throws -> Data {
        let image = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31) }).base64EncodedString()
        let note = Data("plain text attachment\n".utf8).base64EncodedString()
        let workspace: [String: Any] = [
            "version": 3, "activeID": "C1", "environment": "staging",
            "preferences": ["reduceMotion": false, "chime": true, "zoom": 1.25],
            "projects": [["id": "P1", "name": "Silkwire", "roots": ["/tmp/a", "/tmp/b"]]],
            "conversations": [
                ["id": "C1", "title": "Main Collab", "projectID": "P1", "participants": ["eve", "claude", "codex"],
                 "draftAttachments": [], "messages": [
                    ["id": "M1", "author": "Jason", "text": "Hello team 💜 — smooth as silk", "state": "sent", "createdAt": 783_000_000.123456],
                    ["id": "M2", "author": "Claude", "text": "Here's the screenshot", "state": "completed",
                     "attachments": [["id": "A1", "name": "shot.png", "mimeType": "image/png", "data": image]]],
                    ["id": "M3", "author": "Eve", "text": "Same screenshot again, plus a note", "state": "completed", "unread": true,
                     "attachments": [["id": "A2", "name": "shot copy.png", "mimeType": "image/png", "data": image],
                                     ["id": "A3", "name": "note.txt", "mimeType": "text/plain", "data": note]]],
                    ["id": "M4", "author": "Codex", "text": "", "state": "failed", "attachments": [], "detail": NSNull()]
                 ]],
                ["id": "C2", "title": "Claude · one on one", "messages": []]
            ]
        ]
        return try JSONSerialization.data(withJSONObject: workspace)
    }
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LibraryDatabaseTests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let media = FolderMedia(directory: root.appendingPathComponent("Media"))
        let dbURL = root.appendingPathComponent("Library.sqlite")
        let original = try fixture()

        var report = LibraryDatabase.ImportReport()
        do {
            let db = try LibraryDatabase(url: dbURL)
            check(db.journalMode.lowercased() == "wal", "write-ahead log is on (crash-safe saves)")
            report = try db.importWorkspace(original, media: media)
            check(report == LibraryDatabase.ImportReport(conversations: 2, messages: 4, attachments: 3, uniqueMedia: 2), "import counts conversations, messages and attachments")
            check(try db.matches(original: original, media: media), "database reproduces the original library exactly")
        }
        let stored = (try? FileManager.default.subpathsOfDirectory(atPath: media.directory.path).filter { !$0.contains("/") == false }) ?? []
        check(stored.count == 2, "identical screenshots are stored once (2 files for 3 attachments)")

        // Reopen: everything persisted.
        let db = try LibraryDatabase(url: dbURL)
        check(try db.matches(original: original, media: media), "library survives closing and reopening")

        // Incremental save: one message changes, nothing else is rewritten.
        let before = try db.messages(in: "C1", media: media)
        var edited = before[0]; edited["text"] = "Hello team, edited"
        try db.saveMessage(edited, conversationID: "C1", seq: 0, media: media)
        let after = try db.messages(in: "C1", media: media)
        check((after[0]["text"] as? String) == "Hello team, edited" && after.count == 4, "one message saves on its own")
        check((after[1] as NSDictionary).isEqual(to: before[1]), "other messages are untouched by a single save")
        try db.saveMessage(["id": "M5", "author": "Jason", "text": "A brand new burst message", "state": "sent"], conversationID: "C1", seq: 4, media: media)
        check(try db.messages(in: "C1", media: media).count == 5, "a new message is appended without rewriting the room")

        // Search.
        check(try db.search("screenshot").sorted() == ["M2", "M3"], "full-text search finds matching messages")
        check(try db.search("edited") == ["M1"], "search follows edits")
        check(try db.search("silk").isEmpty, "old text no longer matches after an edit")
        check(try db.search("burst") == ["M5"], "search finds newly saved messages")

        // Interrupted write: an uncommitted change disappears after reopening.
        do {
            let crashing = try LibraryDatabase(url: dbURL)
            try crashing.beginUncommitted()
            try crashing.run("UPDATE messages SET text = 'HALF WRITTEN' WHERE id = 'M2'")
            // The process 'dies' here: the connection closes without COMMIT.
        }
        let recovered = try LibraryDatabase(url: dbURL)
        check((try recovered.messages(in: "C1", media: media)[1]["text"] as? String) == "Here's the screenshot", "an interrupted save leaves no trace")

        // Damaged media is detected, never silently returned.
        let sha = FolderMedia.digest(Data("plain text attachment\n".utf8))
        try Data("tampered".utf8).write(to: media.url(for: sha))
        check((try? recovered.messages(in: "C1", media: media)) == nil, "a damaged attachment file is reported, not returned")

        // Deleting a conversation removes its messages and search entries.
        try recovered.deleteConversation("C1")
        check(try recovered.search("burst").isEmpty && (try recovered.messages(in: "C1", media: media)).isEmpty, "deleting a conversation removes its messages")

        // Optional: a real library (private copy), with timings.
        // Review fix (Eve): a message and its attachments change together or not at all.
        do {
            // Fresh library and media folder: the checks above deleted C1 and damaged a file.
            let media = FolderMedia(directory: root.appendingPathComponent("Atomic/Media"))
            let db = try LibraryDatabase(url: root.appendingPathComponent("Atomic/Library.sqlite"))
            try db.importWorkspace(original, media: media)
            func m3() throws -> [String: Any] { try db.messages(in: "C1", media: media).first { $0["id"] as? String == "M3" } ?? [:] }
            let saved = try m3()
            let seq = try db.messages(in: "C1", media: media).firstIndex { $0["id"] as? String == "M3" } ?? 2
            var changed = saved; changed["text"] = "half-saved edit"
            var parts = saved["attachments"] as? [[String: Any]] ?? []
            parts.append(["id": "A9", "name": "new.png", "mimeType": "image/png", "data": Data("brand new bytes".utf8).base64EncodedString()])
            changed["attachments"] = parts
            let failing = FailingMedia(inner: media, failAfter: 2)
            let threw = (try? db.saveMessage(changed, conversationID: "C1", seq: seq, media: failing)) == nil
            let after = try m3()
            check(threw && NSDictionary(dictionary: after).isEqual(to: saved), "a failed attachment write leaves the saved message and its attachments untouched")
            check(try db.search("half-saved", limit: 5).isEmpty, "search never sees a half-saved edit")
            var broken = changed; var brokenParts = parts; brokenParts[1]["data"] = "%%% not base64 %%%"; broken["attachments"] = brokenParts
            let threwBad = (try? db.saveMessage(broken, conversationID: "C1", seq: seq, media: media)) == nil
            check(try threwBad && NSDictionary(dictionary: m3()).isEqual(to: saved), "an unreadable attachment leaves the saved message untouched")
            try db.saveMessage(changed, conversationID: "C1", seq: seq, media: media)
            check(try (m3()["attachments"] as? [Any])?.count == 3 && (m3()["text"] as? String) == "half-saved edit", "the same edit saves completely once the attachment can be written")
        }
        do {
            let isolated = root.appendingPathComponent("Rollback")
            let fresh = try LibraryDatabase(url: isolated.appendingPathComponent("Library.sqlite"))
            let threw = (try? fresh.importWorkspace(original, media: FailingMedia(inner: FolderMedia(directory: isolated.appendingPathComponent("Media")), failAfter: 1))) == nil
            check(try threw && (fresh.messages(in: "C1", media: media)).isEmpty, "an import that fails partway leaves an empty library, not half of one")
        }
        do {
            let healing = FolderMedia(directory: root.appendingPathComponent("Healing"))
            let bytes = Data("screenshot bytes".utf8)
            let sha = try healing.store(bytes)
            try Data("garbage".utf8).write(to: healing.url(for: sha))
            let damaged = (try? healing.load(sha)) == nil
            _ = try healing.store(bytes)
            check(try damaged && healing.load(sha) == bytes, "saving the same attachment again repairs a damaged copy")
        }
        do {
            let leftovers = (FileManager.default.enumerator(atPath: media.directory.path)?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".partial") }
            check(leftovers.isEmpty, "attachment saves leave no partial files behind")
        }
        do {
            // Project isolation: each Project has its own database and media folder.
            let projectA = root.appendingPathComponent("Projects/A"), projectB = root.appendingPathComponent("Projects/B")
            let mediaA = FolderMedia(directory: projectA.appendingPathComponent("Media")), mediaB = FolderMedia(directory: projectB.appendingPathComponent("Media"))
            let a = try LibraryDatabase(url: projectA.appendingPathComponent("Library.sqlite"))
            let b = try LibraryDatabase(url: projectB.appendingPathComponent("Library.sqlite"))
            try a.importWorkspace(original, media: mediaA)
            check(try !(a.search("silk", limit: 5)).isEmpty && (b.search("silk", limit: 5)).isEmpty && (b.messages(in: "C1", media: mediaB)).isEmpty,
                  "one Project's messages and search never appear in another Project")
            let filesB = (FileManager.default.enumerator(atPath: mediaB.directory.path)?.allObjects as? [String]) ?? []
            check(filesB.isEmpty, "one Project's attachments are never written into another Project's media folder")
        }

        // Review round 2 (Eve): a failure after database changes have begun, invalid
        // attachment references, and attachments stored under the wrong name.
        do {
            let media = FolderMedia(directory: root.appendingPathComponent("Round2/Media"))
            let db = try LibraryDatabase(url: root.appendingPathComponent("Round2/Library.sqlite"))
            try db.importWorkspace(original, media: media)
            func m3() throws -> [String: Any] { try db.messages(in: "C1", media: media).first { $0["id"] as? String == "M3" } ?? [:] }
            let saved = try m3()
            // The message row is written first; the attachment row then fails inside SQLite.
            try db.exec("CREATE TRIGGER explode BEFORE INSERT ON attachments WHEN new.body LIKE '%explode%' BEGIN SELECT RAISE(ABORT, 'simulated failure'); END")
            var changed = saved; changed["text"] = "midway edit"
            var parts = saved["attachments"] as? [[String: Any]] ?? []
            parts.append(["id": "A8", "name": "explode.png", "data": Data("boom".utf8).base64EncodedString()])
            changed["attachments"] = parts
            let threw = (try? db.saveMessage(changed, conversationID: "C1", seq: 2, media: media)) == nil
            let after = try m3()
            check(threw && NSDictionary(dictionary: after).isEqual(to: saved), "a failure after the message row was written rolls the whole save back")
            check(try db.search("midway", limit: 5).isEmpty, "search never sees a save that failed midway")

            let wrong = (try? db.saveMessage(changed, conversationID: "C1", seq: 2, media: WrongNameMedia(inner: media))) == nil
            check(try wrong && NSDictionary(dictionary: m3()).isEqual(to: saved), "an attachment stored under the wrong name is refused before the database changes")

            try db.exec("UPDATE attachments SET sha256 = '../../../etc/hosts' WHERE message_id = 'M2'")
            let refused = (try? db.messages(in: "C1", media: media)) == nil
            check(refused && (try? media.load("../outside")) == nil, "an invalid attachment reference can never read outside the media folder")
        }
        do {
            let target = root.appendingPathComponent("Round2Import")
            let fresh = try LibraryDatabase(url: target.appendingPathComponent("Library.sqlite"))
            try fresh.exec("CREATE TRIGGER explode BEFORE INSERT ON attachments WHEN new.body LIKE '%note.txt%' BEGIN SELECT RAISE(ABORT, 'simulated failure'); END")
            let threw = (try? fresh.importWorkspace(original, media: FolderMedia(directory: target.appendingPathComponent("Media")))) == nil
            let left = try fresh.rows("SELECT count(*) FROM messages").first?.first as? Int
            check(threw && left == 0, "an import that fails after rows were written leaves an empty library")
        }

        if let sample = ProcessInfo.processInfo.environment["SILKWIRE_LIBRARY_SAMPLE"], !sample.isEmpty {
            let data = try Data(contentsOf: URL(fileURLWithPath: sample))
            let realMedia = FolderMedia(directory: root.appendingPathComponent("RealMedia"))
            let realDB = try LibraryDatabase(url: root.appendingPathComponent("Real.sqlite"))
            var started = Date()
            let real = try realDB.importWorkspace(data, media: realMedia)
            let importSeconds = Date().timeIntervalSince(started)
            started = Date()
            let exact = try realDB.matches(original: data, media: realMedia)
            let verifySeconds = Date().timeIntervalSince(started)
            let dbBytes = ((try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("Real.sqlite").path)[.size]) as? Int) ?? 0
            print("SAMPLE: \(real.conversations) conversations, \(real.messages) messages, \(real.attachments) attachments (\(real.uniqueMedia) unique); import \(String(format: "%.2f", importSeconds)) s, verify \(String(format: "%.2f", verifySeconds)) s; database \(dbBytes / 1_000_000) MB vs file \(data.count / 1_000_000) MB")
            check(exact, "real library reproduces exactly from SQLite")
            if let conversation = try realDB.rows("SELECT conversation_id, MAX(seq) FROM messages GROUP BY conversation_id ORDER BY COUNT(*) DESC LIMIT 1").first,
               let id = conversation[0] as? String, let last = conversation[1] as? Int {
                started = Date()
                for i in 1...100 {
                    try realDB.saveMessage(["id": UUID().uuidString, "author": "Jason", "text": "timing message \(i)", "state": "sent"], conversationID: id, seq: last + i, media: realMedia)
                }
                let perSave = Date().timeIntervalSince(started) / 100 * 1000
                print("SAMPLE: one message save (fsync, crash-safe) takes \(String(format: "%.1f", perSave)) ms on average")
                check(perSave < 250, "saving one message on a real library is fast")
            }
        }
        print(failures == 0 ? "PASS: LibraryDatabaseTests all checks" : "FAIL: \(failures) checks failed")
        exit(failures == 0 ? 0 : 1)
    }
}
