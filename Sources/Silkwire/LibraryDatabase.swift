import Foundation
import SQLite3
import CryptoKit

/// Silkwire's library in SQLite (storage foundation, step 1 of the move away from one
/// big workspace.json). Every change is a small transaction instead of a rewrite of the
/// whole library, and the write-ahead log makes saves crash-safe: a save either lands
/// completely or not at all.
///
/// This layer is deliberately lossless and format-agnostic: each conversation and message
/// keeps its full original JSON (minus attachment bytes), so nothing the app stores today is
/// dropped or reinterpreted. Indexed columns (author, text, order) exist for speed and search.
/// Attachment bytes live in a content-addressed media store; rows keep only their SHA-256.
///
/// Not yet wired into the app: the store keeps saving workspace.json until the import has
/// been verified on real libraries and reviewed.
protocol LibraryMedia {
    /// Saves the bytes once (content-addressed) and returns their SHA-256 in lowercase hex.
    func store(_ data: Data) throws -> String
    func load(_ sha256: String) throws -> Data
    /// Confirms the named bytes are present at the stated size without reading them
    /// (pictures-lazy-1: a reference is only kept or saved while its file is there).
    func verifyPresent(_ sha256: String, byteCount: Int) throws
}
extension LibraryMedia {
    func verifyPresent(_ sha256: String, byteCount: Int) throws {
        guard try load(sha256).count == byteCount else { throw LibraryDatabase.Failure("Attachment \(sha256) is damaged on disk.") }
    }
}
/// How a read of the library returns pictures: complete bytes (exports, verification, the
/// JSON reverse) or references into the media store (the app's own load, pictures-lazy-1).
enum LibraryPictures { case bytes, references }

/// A simple content-addressed folder: `<dir>/<first two hex>/<sha256>`. Identical
/// attachments are stored once. Writes are atomic, so a crash never leaves half a file.
struct FolderMedia: LibraryMedia {
    let directory: URL
    /// The highest folder whose own entry is already known to be on disk (for a Project's media,
    /// the library root). Every save re-flushes the whole chain from the shard up to here, so a
    /// flush that failed on any earlier attempt is always retried, however far up it was.
    /// Defaults to the folder that holds `directory`.
    var durableRoot: URL? = nil
    var chainTop: URL { durableRoot ?? directory.deletingLastPathComponent() }
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    func url(for sha256: String) -> URL { directory.appendingPathComponent(String(sha256.prefix(2)), isDirectory: true).appendingPathComponent(sha256) }
    func store(_ data: Data) throws -> String {
        let sha = Self.digest(data), target = url(for: sha)
        let folder = target.deletingLastPathComponent()
        // Already stored and intact: the bytes are fine, but an earlier save may have failed
        // after the rename and before its folders were flushed. Re-flush the whole folder chain
        // (shard, media folder and the Project folder holding it) every time, so a failed sync
        // is always retried before the database is allowed to reference these bytes.
        if let existing = try? Data(contentsOf: target), Self.digest(existing) == sha {
            try Self.syncChain(from: folder, through: chainTop)
            return sha
        }
        try Self.createDurably(folder, through: chainTop)
        // Durable, atomic write: temp file -> F_FULLFSYNC -> rename -> sync the folder.
        // A crash or power loss leaves either no file or the complete file, never half of one.
        let temp = folder.appendingPathComponent(".\(sha).\(UUID().uuidString).partial")
        try data.write(to: temp)
        do {
            try Self.fullSync(temp)
            if rename(temp.path, target.path) != 0 { throw LibraryDatabase.Failure("Could not save attachment \(sha).") }
            try Self.fullSync(folder)
        } catch { try? FileManager.default.removeItem(at: temp); throw error }
        return sha
    }
    /// Test hook only: return true for a path to make its flush fail. Never set in the app.
    static var failSync: ((URL) -> Bool)? = nil

    /// Creates a folder and any missing parents, then flushes every newly created folder and
    /// the existing parent above them, so the whole new path survives power loss before
    /// anything inside it is referenced.
    /// The chain is flushed on every call, not only when something was created now: a folder left
    /// behind by a failed attempt already exists but is not yet confirmed on disk, at any height.
    static func createDurably(_ folder: URL, through top: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try syncChain(from: folder, through: top)
    }

    /// Flushes `folder` and every folder above it up to and including `top`, deepest first, so
    /// each folder's entry is on disk before the folder above it is confirmed. If `top` is not
    /// above `folder`, the walk continues to the volume root rather than stopping early.
    static func syncChain(from folder: URL, through top: URL) throws {
        let stop = top.standardizedFileURL.path
        var url = folder.standardizedFileURL
        while true {
            try fullSync(url)
            if url.path == stop { return }
            let up = url.deletingLastPathComponent()
            if up.path == url.path { return }
            url = up
        }
    }

    /// Forces bytes past the drive's cache (plain fsync is not enough on macOS).
    static func fullSync(_ url: URL) throws {
        if let failSync, failSync(url) { throw LibraryDatabase.Failure("Could not flush \(url.lastPathComponent) to disk.") }
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw LibraryDatabase.Failure("Could not open \(url.lastPathComponent) to save it.") }
        defer { close(fd) }
        if fcntl(fd, F_FULLFSYNC) != 0 && fsync(fd) != 0 { throw LibraryDatabase.Failure("Could not flush \(url.lastPathComponent) to disk.") }
    }
    /// A stored attachment name must be exactly 64 lowercase hex characters, so a damaged or
    /// hostile database row can never point a read outside this Project's media folder.
    static func isValidDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    func load(_ sha256: String) throws -> Data {
        guard Self.isValidDigest(sha256) else { throw LibraryDatabase.Failure("An attachment reference is invalid.") }
        let data = try Data(contentsOf: url(for: sha256))
        guard Self.digest(data) == sha256 else { throw LibraryDatabase.Failure("Attachment \(sha256) is damaged on disk.") }
        return data
    }
    /// A regular file (not a link) of exactly the stated size. Its contents are checked against
    /// the name whenever they are read.
    func verifyPresent(_ sha256: String, byteCount: Int) throws {
        guard Self.isValidDigest(sha256) else { throw LibraryDatabase.Failure("An attachment reference is invalid.") }
        var info = stat()
        guard lstat(url(for: sha256).path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, Int(info.st_size) == byteCount else {
            throw LibraryDatabase.Failure("Attachment \(sha256) is missing or damaged on disk.")
        }
    }
}

final class LibraryDatabase {
    struct Failure: LocalizedError, CustomStringConvertible {
        let description: String
        var errorDescription: String? { description }
        init(_ message: String) { description = message }
    }
    struct ImportReport: Equatable {
        var conversations = 0, messages = 0, attachments = 0, uniqueMedia = 0
    }
    static let schemaVersion = 3
    let url: URL
    private var db: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Read-only exports never create directories, migrate, change journal mode or run
    /// persister startup normalization. SQLite still coordinates WAL readers through SHM.
    init(url: URL, readOnly: Bool = false, immutable: Bool = false) throws {
        self.url = url
        if !readOnly { try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true) }
        var handle: OpaquePointer?
        let flags = (readOnly ? SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) | SQLITE_OPEN_FULLMUTEX | (immutable ? SQLITE_OPEN_URI : 0)
        // Foundation normalizes /private/var back to /var on macOS. SQLite's
        // NOFOLLOW rejects that system alias, so pass its real path after refusing
        // a linked/non-regular database leaf. The snapshot reader checks parents.
        var openPath = url.path
        if readOnly {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  let canonical = realpath(url.path, nil) else { throw Failure("The SQLite source is unavailable or linked.") }
            openPath = String(cString: canonical); free(canonical)
        }
        if immutable { openPath = URL(fileURLWithPath: openPath).absoluteString + "?immutable=1" }
        let code = sqlite3_open_v2(openPath, &handle, flags, nil)
        guard code == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Cannot open the library database."
            sqlite3_close(handle)
            throw Failure(message)
        }
        db = handle
        // Refuse a database written by a newer Silkwire before changing anything about it:
        // no journal-mode switch, no PRAGMA writes, no migration. An older app must never
        // write into a format it does not understand.
        let existingVersion = (try rows("PRAGMA user_version").first?.first as? Int) ?? 0
        guard existingVersion <= Self.schemaVersion else {
            sqlite3_close_v2(handle); db = nil
            throw Failure("This library was saved by a newer version of Silkwire (format \(existingVersion)). Update Silkwire to open it.")
        }
        if readOnly {
            guard existingVersion >= 1 else {
                sqlite3_close_v2(handle); db = nil
                throw Failure("The SQLite source has no supported library schema.")
            }
            try exec("PRAGMA query_only=ON")
            return
        }
        // WAL: readers never block the writer and an interrupted write is rolled back on
        // the next open. FULL sync: a committed save survives power loss, not just a crash.
        // fullfsync: on macOS a plain fsync can leave data in the drive's cache; F_FULLFSYNC
        // makes a committed save truly reach the disk before SQLite reports success.
        try exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA fullfsync=ON; PRAGMA checkpoint_fullfsync=ON; PRAGMA foreign_keys=ON;")
        try migrate()
    }
    deinit { sqlite3_close_v2(db) }

    /// The caller holds the library's exclusive lock. SQLite's ordinary read-only connection
    /// may create or change WAL shared memory. With no sidecars an immutable open is safe;
    /// otherwise read a private copy of the main file and journal, with its own shared memory.
    static func withStartupReader<T>(at url: URL, _ read: (LibraryDatabase) throws -> T) throws -> T {
        try LibrarySnapshot.unlinked(url)
        let sidecars = try ["-wal", "-journal"].compactMap { suffix -> URL? in
            let sidecar = URL(fileURLWithPath: url.path + suffix)
            guard try LibrarySnapshot.exists(sidecar) else { return nil }
            try LibrarySnapshot.unlinked(sidecar)
            return sidecar
        }
        guard !sidecars.isEmpty else {
            return try read(LibraryDatabase(url: url, readOnly: true, immutable: true))
        }
        let files = FileManager.default
        let folder = SilkwireTemporary.directory.appendingPathComponent("Silkwire startup " + UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: folder) }
        for source in [url] + sidecars {
            try files.copyItem(at: source, to: folder.appendingPathComponent(source.lastPathComponent))
        }
        return try read(LibraryDatabase(url: folder.appendingPathComponent(url.lastPathComponent), readOnly: true))
    }

    var journalMode: String { (try? rows("PRAGMA journal_mode").first?.first as? String) ?? "" }

    // MARK: Schema

    private func migrate() throws {
        try migrateToFirstFormat()
        // Format 2: every message row carries the revision it was saved at, so an older copy
        // of a message (a late streaming checkpoint) can never overwrite a newer one.
        let version = (try rows("PRAGMA user_version").first?.first as? Int) ?? 0
        if version < 2 {
            try transaction {
                try exec("ALTER TABLE messages ADD COLUMN revision INTEGER NOT NULL DEFAULT 0; PRAGMA user_version = 2;")
            }
        }
        if version < 3 {
            try transaction {
                // Keep existing search contents. Only real indexed-content/row-id changes
                // delete and insert an FTS entry; revision/state/attachment edits do not.
                try exec("""
                DROP TRIGGER IF EXISTS messages_au;
                CREATE TRIGGER messages_au AFTER UPDATE ON messages
                WHEN old.text IS NOT new.text OR old.rowid IS NOT new.rowid BEGIN
                    INSERT INTO message_search(message_search, rowid, text) VALUES ('delete', old.rowid, old.text);
                    INSERT INTO message_search(rowid, text) VALUES (new.rowid, new.text); END;
                PRAGMA user_version = 3;
                """)
            }
        }
    }

    private func migrateToFirstFormat() throws {
        let version = (try rows("PRAGMA user_version").first?.first as? Int) ?? 0
        guard version < 1 else { return }
        try transaction {
            try exec("""
            CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS conversations(
                id TEXT PRIMARY KEY, position INTEGER NOT NULL, title TEXT NOT NULL DEFAULT '', body TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS messages(
                id TEXT PRIMARY KEY,
                conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                seq INTEGER NOT NULL, author TEXT NOT NULL DEFAULT '', text TEXT NOT NULL DEFAULT '', body TEXT NOT NULL);
            CREATE INDEX IF NOT EXISTS messages_in_order ON messages(conversation_id, seq);
            CREATE TABLE IF NOT EXISTS attachments(
                message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
                position INTEGER NOT NULL, body TEXT NOT NULL, sha256 TEXT NOT NULL, byte_count INTEGER NOT NULL,
                PRIMARY KEY(message_id, position));
            CREATE VIRTUAL TABLE IF NOT EXISTS message_search USING fts5(text, content='messages', content_rowid='rowid');
            CREATE TRIGGER IF NOT EXISTS messages_ai AFTER INSERT ON messages BEGIN
                INSERT INTO message_search(rowid, text) VALUES (new.rowid, new.text); END;
            CREATE TRIGGER IF NOT EXISTS messages_ad AFTER DELETE ON messages BEGIN
                INSERT INTO message_search(message_search, rowid, text) VALUES ('delete', old.rowid, old.text); END;
            CREATE TRIGGER IF NOT EXISTS messages_au AFTER UPDATE ON messages BEGIN
                INSERT INTO message_search(message_search, rowid, text) VALUES ('delete', old.rowid, old.text);
                INSERT INTO message_search(rowid, text) VALUES (new.rowid, new.text); END;
            PRAGMA user_version = 1;
            """)
        }
    }

    // MARK: Incremental saves (one small transaction each)

    /// Saves one conversation's own fields (its messages are saved separately).
    func saveConversation(_ conversation: [String: Any], position: Int, media: LibraryMedia? = nil) throws {
        guard let id = conversation["id"] as? String else { throw Failure("A conversation has no id.") }
        // A Project's database only accepts that Project's conversations, so a mix-up in the
        // app can never file one Project's work inside another.
        if let owner = try meta("owner") as? String, conversation["projectID"] as? String != owner {
            throw Failure("Conversation \(id) belongs to another Project and was not saved here.")
        }
        var body = try DraftAttachmentStorage.store(conversation, media: media); body.removeValue(forKey: "messages")
        try run("""
            INSERT INTO conversations(id, position, title, body) VALUES (?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET position = excluded.position, title = excluded.title, body = excluded.body
            """, [id, position, conversation["title"] as? String ?? "", try Self.json(body)])
    }

    /// Saves one message: a few kilobytes, never the whole library. Attachment bytes go to
    /// the media store once; re-saving an unchanged message rewrites only its row.
    /// Unversioned save, for fresh imports and messages that were never versioned. It can
    /// never overwrite a message saved with a revision: that would let a stale copy win.
    func saveMessage(_ message: [String: Any], conversationID: String, seq: Int, media: LibraryMedia) throws {
        try writeMessage(message, conversationID: conversationID, seq: seq, media: media, revision: nil)
    }

    private func writeMessage(_ message: [String: Any], conversationID: String, seq: Int, media: LibraryMedia, revision: Int?) throws {
        guard let id = message["id"] as? String else { throw Failure("A message has no id.") }
        var body = message; let attachments = body.removeValue(forKey: "attachments") as? [[String: Any]]
        // Keep an empty placeholder so a message that had an (even empty) attachments list
        // reads back with one; the real entries come from the attachments table.
        if attachments != nil { body["attachments"] = [Any]() }
        // Step 1, outside the database: validate and store every attachment's bytes first.
        // Media is content-addressed, so a failure here leaves at most an unused file and the
        // saved message is untouched.
        var prepared: [(meta: [String: Any], sha: String, count: Int)] = []
        for (position, attachment) in (attachments ?? []).enumerated() {
            var meta = attachment
            // A picture the app holds as a reference into this media store (pictures-lazy-1):
            // its bytes are already stored under their own fingerprint; confirm the file is
            // there at that size and save the same row the bytes would have produced.
            if meta["data"] == nil, meta["mediaSHA256"] != nil || meta["mediaByteCount"] != nil {
                guard let sha = meta.removeValue(forKey: "mediaSHA256") as? String, FolderMedia.isValidDigest(sha),
                      let count = meta.removeValue(forKey: "mediaByteCount") as? Int, count >= 0 else { throw Failure("Attachment \(position) of message \(id) has an invalid reference.") }
                try media.verifyPresent(sha, byteCount: count)
                prepared.append((meta, sha, count))
                continue
            }
            let encoded = meta.removeValue(forKey: "data") as? String ?? ""
            guard let bytes = Data(base64Encoded: encoded) else { throw Failure("Attachment \(position) of message \(id) is not valid base64.") }
            let sha = try media.store(bytes)
            // The reference must be the content's own fingerprint; anything else is refused
            // before the database is touched.
            guard sha == FolderMedia.digest(bytes) else { throw Failure("Attachment \(position) of message \(id) was stored under a wrong name.") }
            prepared.append((meta, sha, bytes.count))
        }
        // Step 2: the message row and its attachment rows change together or not at all.
        try atomically {
            if revision == nil, let saved = try savedRevision(of: id), saved > 0 {
                throw Failure("Message \(id) was saved with revision \(saved); an unversioned save cannot overwrite it.")
            }
            try run("""
                INSERT INTO messages(id, conversation_id, seq, author, text, body, revision) VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET conversation_id = excluded.conversation_id, seq = excluded.seq,
                    author = excluded.author, text = excluded.text, body = excluded.body, revision = excluded.revision
                """, [id, conversationID, seq, message["author"] as? String ?? "", message["text"] as? String ?? "", try Self.json(body), revision ?? 0])
            try run("DELETE FROM attachments WHERE message_id = ?", [id])
            for (position, item) in prepared.enumerated() {
                try run("INSERT INTO attachments(message_id, position, body, sha256, byte_count) VALUES (?, ?, ?, ?, ?)",
                        [id, position, try Self.json(item.meta), item.sha, item.count])
            }
        }
    }

    /// The save app code should use: it names the Project the message belongs to, and a
    /// database owned by a different Project refuses it, even when both Projects happen to
    /// have a conversation with the same id.
    func saveMessage(_ message: [String: Any], conversationID: String, projectID: String, seq: Int, media: LibraryMedia) throws {
        if let owner = try meta("owner") as? String, owner != projectID {
            throw Failure("A message for Project \(projectID) was not saved in another Project's library.")
        }
        try saveMessage(message, conversationID: conversationID, seq: seq, media: media)
    }

    /// The save the app's incremental writer uses. Each copy of a message carries the
    /// revision it was captured at; an older copy than the one already saved is refused
    /// (returns false) and changes nothing, so a late streaming checkpoint can never
    /// overwrite a finished reply even if saves arrive out of order. An equal revision is
    /// the same capture retried and is accepted.
    @discardableResult
    func saveMessage(_ message: [String: Any], conversationID: String, projectID: String, seq: Int, revision: Int, media: LibraryMedia) throws -> Bool {
        guard let id = message["id"] as? String else { throw Failure("A message has no id.") }
        // Revision 0 means "never versioned" (rows from format 1 or unversioned imports).
        guard revision >= 1 else { throw Failure("Message \(id) needs a revision of 1 or more.") }
        if let owner = try meta("owner") as? String, owner != projectID {
            throw Failure("A message for Project \(projectID) was not saved in another Project's library.")
        }
        var accepted = false
        try atomically {
            if let saved = try savedRevision(of: id), saved > revision { return }
            try writeMessage(message, conversationID: conversationID, seq: seq, media: media, revision: revision)
            accepted = true
        }
        return accepted
    }

    /// The revision a message was last saved at, or nil when it is not saved.
    func savedRevision(of id: String) throws -> Int? {
        try rows("SELECT revision FROM messages WHERE id = ?", [id]).first?.first as? Int
    }

    /// The room a saved message currently belongs to, or nil when it is not saved.
    func savedConversation(ofMessage id: String) throws -> String? {
        try rows("SELECT conversation_id FROM messages WHERE id = ?", [id]).first?.first as? String
    }

    /// Moves a saved message to another room and position without touching its content or revision.
    func relocateMessage(_ id: String, to conversationID: String, seq: Int) throws {
        try run("UPDATE messages SET conversation_id = ?, seq = ? WHERE id = ?", [conversationID, seq, id])
    }

    /// Every saved message in a room with its revision.
    func messageRevisions(inConversation id: String) throws -> [(id: String, revision: Int)] {
        try rows("SELECT id, revision FROM messages WHERE conversation_id = ?", [id]).compactMap { row in
            guard let message = row[0] as? String, let revision = row[1] as? Int else { return nil }
            return (message, revision)
        }
    }

    /// Saved room ids in display order.
    func conversationOrder() throws -> [String] {
        try rows("SELECT id FROM conversations ORDER BY position, rowid").compactMap { $0.first as? String }
    }

    /// The highest revision any saved message carries (0 for none).
    func highestMessageRevision() throws -> Int {
        (try rows("SELECT COALESCE(MAX(revision), 0) FROM messages").first?.first as? Int) ?? 0
    }

    /// Rewrites only the room order: position i for ids[i].
    func setConversationPositions(_ ids: [String]) throws {
        try atomically {
            for (position, id) in ids.enumerated() { try run("UPDATE conversations SET position = ? WHERE id = ?", [position, id]) }
        }
    }

    func deleteMessage(_ id: String) throws { try run("DELETE FROM messages WHERE id = ?", [id]) }
    func deleteConversation(_ id: String) throws { try run("DELETE FROM conversations WHERE id = ?", [id]) }

    // MARK: Reading

    func messages(in conversationID: String, media: LibraryMedia, pictures: LibraryPictures = .bytes) throws -> [[String: Any]] {
        var result: [[String: Any]] = []
        for row in try rows("SELECT id, body FROM messages WHERE conversation_id = ? ORDER BY seq", [conversationID]) {
            guard let id = row[0] as? String, let text = row[1] as? String, var message = try Self.object(text) as? [String: Any] else { throw Failure("A saved message is unreadable.") }
            let attachmentRows = try rows("SELECT body, sha256, byte_count FROM attachments WHERE message_id = ? ORDER BY position", [id])
            if !attachmentRows.isEmpty || message["attachments"] != nil {
                message["attachments"] = try attachmentRows.map { item -> [String: Any] in
                    guard let body = item[0] as? String, let sha = item[1] as? String, var meta = try Self.object(body) as? [String: Any] else { throw Failure("A saved attachment is unreadable.") }
                    switch pictures {
                    case .bytes: meta["data"] = try media.load(sha).base64EncodedString()
                    case .references:
                        // The same check a full read starts with (the file is there, at its saved
                        // size), without reading the bytes. They are verified whenever read.
                        guard let count = item[2] as? Int else { throw Failure("A saved attachment is unreadable.") }
                        try media.verifyPresent(sha, byteCount: count)
                        meta["mediaSHA256"] = sha; meta["mediaByteCount"] = count
                    }
                    return meta
                }
            }
            result.append(message)
        }
        return result
    }

    /// Full-text search across every message; returns matching message ids, best first.
    func search(_ query: String, limit: Int = 20) throws -> [String] {
        let quoted = "\"" + query.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        return try rows("""
            SELECT m.id FROM message_search JOIN messages m ON m.rowid = message_search.rowid
            WHERE message_search MATCH ? ORDER BY rank LIMIT ?
            """, [quoted, limit]).compactMap { $0[0] as? String }
    }

    // MARK: One-time import from workspace.json, and the exact reverse for verification

    /// Imports a whole workspace.json in one transaction. The original file is only read.
    @discardableResult func importWorkspace(_ data: Data, media: LibraryMedia) throws -> ImportReport {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure("The library file is not a JSON object.") }
        return try importObject(root, media: media)
    }

    /// Small named values (app settings, layout) kept beside the library, as JSON.
    func setMeta(_ key: String, _ value: Any) throws {
        try run("INSERT INTO meta(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", [key, try Self.json(value)])
    }
    func meta(_ key: String) throws -> Any? {
        guard let text = try rows("SELECT value FROM meta WHERE key = ?", [key]).first?.first as? String else { return nil }
        return try Self.object(text)
    }

    /// Same as importWorkspace, for an already-parsed library (used by LibraryLayout).
    @discardableResult func importObject(_ object: [String: Any], media: LibraryMedia) throws -> ImportReport {
        var root = object
        let conversations = root.removeValue(forKey: "conversations") as? [[String: Any]] ?? []
        var report = ImportReport(), hashes = Set<String>()
        try transaction {
            try run("INSERT INTO meta(key, value) VALUES ('workspace', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", [try Self.json(root)])
            for (position, conversation) in conversations.enumerated() {
                try saveConversation(conversation, position: position, media: media)
                guard let id = conversation["id"] as? String else { continue }
                for (seq, message) in (conversation["messages"] as? [[String: Any]] ?? []).enumerated() {
                    try saveMessage(message, conversationID: id, seq: seq, media: media)
                    report.messages += 1
                    for attachment in message["attachments"] as? [[String: Any]] ?? [] {
                        report.attachments += 1
                        if let encoded = attachment["data"] as? String, let bytes = Data(base64Encoded: encoded) { hashes.insert(FolderMedia.digest(bytes)) }
                    }
                }
                for attachment in try DraftAttachmentStorage.attachments(in: conversation) {
                    report.attachments += 1
                    if let encoded = attachment["data"] as? String, let bytes = Data(base64Encoded: encoded) { hashes.insert(FolderMedia.digest(bytes)) }
                }
                report.conversations += 1
            }
        }
        report.uniqueMedia = hashes.count
        return report
    }

    /// Convert legacy inline drafts atomically after their bytes are durable. A failed
    /// conversion leaves every old room intact and can be retried on the next open.
    func externalizeDraftAttachments(media: LibraryMedia) throws {
        try transaction {
            for row in try rows("SELECT id, body FROM conversations") {
                guard let id = row[0] as? String, let text = row[1] as? String,
                      let room = try Self.object(text) as? [String: Any] else { throw Failure("A saved conversation is unreadable.") }
                if try DraftAttachmentStorage.hasInlineBytes(room) {
                    let stored = try DraftAttachmentStorage.store(room, media: media)
                    try run("UPDATE conversations SET body = ? WHERE id = ?", [try Self.json(stored), id])
                    #if SILKWIRE_UPDATER_TEST
                    UpdaterTestLaunch.duringDraftMove()
                    #endif
                }
            }
        }
    }
    /// Project exports copy all referenced bytes, including unsent and legacy queued drafts.
    func referencedMediaDigests() throws -> Set<String> {
        var hashes = Set(try rows("SELECT DISTINCT sha256 FROM attachments").compactMap { $0.first as? String })
        for row in try rows("SELECT body FROM conversations") {
            guard let text = row.first as? String, let room = try Self.object(text) as? [String: Any] else { throw Failure("A saved conversation is unreadable.") }
            hashes.formUnion(try DraftAttachmentStorage.digests(in: room))
        }
        return hashes
    }

    /// Rebuilds the workspace as a JSON object, in the original order, attachments included.
    func exportWorkspace(media: LibraryMedia, pictures: LibraryPictures = .bytes) throws -> [String: Any] {
        var root: [String: Any] = [:]
        if let text = try rows("SELECT value FROM meta WHERE key = 'workspace'").first?.first as? String, let saved = try Self.object(text) as? [String: Any] { root = saved }
        var conversations: [[String: Any]] = []
        for row in try rows("SELECT id, body FROM conversations ORDER BY position") {
            guard let id = row[0] as? String, let text = row[1] as? String, var conversation = try Self.object(text) as? [String: Any] else { throw Failure("A saved conversation is unreadable.") }
            conversation = try DraftAttachmentStorage.restore(conversation, media: media, pictures: pictures)
            conversation["messages"] = try messages(in: id, media: media, pictures: pictures)
            conversations.append(conversation)
        }
        root["conversations"] = conversations
        return root
    }

    /// A single deferred read transaction pins one committed WAL revision across metadata,
    /// rooms, messages and attachments. It does not wait on or commit a held writer. Media is
    /// content-addressed and durable before publication, so its referenced bytes are immutable.
    /// Project filtering happens before any attachment is restored.
    func readSnapshot(media: LibraryMedia, projectID: UUID? = nil) throws -> [String: Any] {
        try exec("BEGIN")
        do {
            guard var root = try meta("workspace") as? [String: Any] else {
                throw Failure("The SQLite library has no saved workspace; JSON was not used in its place.")
            }
            root["conversations"] = try rows("SELECT body FROM conversations ORDER BY position").map { row -> [String: Any] in
                guard let text = row.first as? String, let room = try Self.object(text) as? [String: Any] else {
                    throw Failure("A saved conversation is unreadable.")
                }
                return room
            }
            if let projectID { root = try LibrarySnapshot.scoped(root, projectID: projectID) }
            root["conversations"] = try (root["conversations"] as? [[String: Any]] ?? []).map { room -> [String: Any] in
                guard let id = room["id"] as? String else { throw Failure("A saved conversation has no id.") }
                var restored = try DraftAttachmentStorage.restore(room, media: media)
                restored["messages"] = try messages(in: id, media: media)
                return restored
            }
            try exec("COMMIT")
            return root
        } catch { try? exec("ROLLBACK"); throw error }
    }

    /// True only if the database reproduces the original library exactly.
    func matches(original data: Data, media: LibraryMedia) throws -> Bool {
        guard let original = try JSONSerialization.jsonObject(with: data) as? NSDictionary else { return false }
        return original.isEqual(to: try exportWorkspace(media: media))
    }

    // MARK: SQLite plumbing

    /// All-or-nothing: a full transaction when none is open, otherwise a savepoint inside the
    /// caller's transaction (so it also works during a whole-library import).
    func atomically(_ body: () throws -> Void) throws {
        guard sqlite3_get_autocommit(db) == 0 else { return try transaction(body) }
        try exec("SAVEPOINT atomic_step")
        do { try body(); try exec("RELEASE atomic_step") }
        catch { try? exec("ROLLBACK TO atomic_step"); try? exec("RELEASE atomic_step"); throw error }
    }
    func transaction(_ body: () throws -> Void) throws {
        try exec("BEGIN IMMEDIATE")
        do { try body(); try exec("COMMIT") } catch { try? exec("ROLLBACK"); throw error }
    }
    /// Starts a write that is never committed: lets tests prove an interrupted save leaves
    /// no trace after the database is reopened.
    func beginUncommitted() throws { try exec("BEGIN IMMEDIATE") }

    private func failure() -> Failure { Failure(db.map { String(cString: sqlite3_errmsg($0)) } ?? "Library database is closed.") }
    func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }
    private func prepare(_ sql: String, _ values: [Any?]) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure() }
        for (index, value) in values.enumerated() {
            let slot = Int32(index + 1), code: Int32
            switch value {
            case let text as String: code = sqlite3_bind_text(statement, slot, text, -1, Self.transient)
            case let number as Int: code = sqlite3_bind_int64(statement, slot, Int64(number))
            case let number as Double: code = sqlite3_bind_double(statement, slot, number)
            default: code = sqlite3_bind_null(statement, slot)
            }
            guard code == SQLITE_OK else { sqlite3_finalize(statement); throw failure() }
        }
        return statement
    }
    func run(_ sql: String, _ values: [Any?] = []) throws {
        let statement = try prepare(sql, values); defer { sqlite3_finalize(statement) }
        let code = sqlite3_step(statement)
        guard code == SQLITE_DONE || code == SQLITE_ROW else { throw failure() }
    }
    func rows(_ sql: String, _ values: [Any?] = []) throws -> [[Any?]] {
        let statement = try prepare(sql, values); defer { sqlite3_finalize(statement) }
        var result: [[Any?]] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw failure() }
            result.append((0..<sqlite3_column_count(statement)).map { column -> Any? in
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER: return Int(sqlite3_column_int64(statement, column))
                case SQLITE_FLOAT: return sqlite3_column_double(statement, column)
                case SQLITE_TEXT:
                    guard let bytes = sqlite3_column_text(statement, column) else { return "" }
                    return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, column))), as: UTF8.self)
                default: return nil
                }
            })
        }
        return result
    }
    static func json(_ value: Any) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]), as: UTF8.self) }
    static func object(_ text: String) throws -> Any { try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]) }
}
