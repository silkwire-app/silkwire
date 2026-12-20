import Foundation
import Darwin
import SQLite3

/// Stop, seen from a background thread: set once, when the asking reply ends.
final class SafeActionStop: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func stop() { lock.lock(); value = true; lock.unlock() }
    var stopped: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

/// COMPUTER readDatabase: one query against one SQLite file, carried out by Silkwire itself.
///
/// It never asks, because it can't do anything but read one allowed file:
/// - The file must be inside a project folder or the teammate's own scratch folder, judged on the
///   real path after links are resolved, and again on the file Silkwire actually opened. Hard links
///   are refused: their other name could be anywhere.
/// - The file is opened read-only and never handed to SQLite. SQLite reads a private copy (an
///   instant clone where the disk allows), deleted afterwards, so nothing is ever created beside the
///   original and a path swapped after the check can't matter.
/// - One statement. SQLite's authorizer allows reading and nothing else: no ATTACH, no extensions,
///   no writes, no settings. Time, rows, result size and memory are limited, and Stop ends it.
/// - A Silkwire library is refused wherever it is. Copies of the person's own library sit in project
///   folders (safety copies, install backups), and nothing in the file tells one from a test library.
/// - Sign-in stores are refused by name and by what is in them, and so are password and key columns.
/// Looking at any of those still goes through the shell, which still asks.
enum SafeDatabaseRead {
    struct Limits {
        var seconds = 10.0, rows = 200, cell = 4_000, bytes = 100_000
        var fileBytes: Int64 = 2 << 30, memory: Int64 = 256 << 20
    }
    struct Refusal: LocalizedError { let errorDescription: String?; init(_ text: String) { errorDescription = text } }
    static let shellNote = " Nothing was read. If it's really needed, the shell can look, and that asks first."

    // MARK: Which files

    static let signInStores = #"(^(login data|login data for account|web data|cookies|safe browsing cookies|key[34]\.db|logins\.json|cert9\.db|signons\.sqlite|cookies\.sqlite|cookies\.binarycookies|tcc\.db|accounts[34]\.sqlite|1password.*|onepassword.*|bitwarden.*)$|\.keychain|keychain-2)"#
    /// A column that holds a password, key or token (its name says so, whatever the table).
    static let secretColumn = #"^(.*_)?(password|passwd|passphrase|passcode|secret|api_?key|private_?key|secret_?key|access_?key|encryption_?key|(access|refresh|auth|session|id|bearer|csrf|device)_?token|token|credentials?|encrypted_value|totp|otp)(_(hash|value|digest|enc|encrypted|salt|blob|data|b64|base64))?$"#
    static func isSecretColumn(_ name: String) -> Bool {
        // accessToken and access_token are the same name here.
        let snake = name.replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1_$2", options: .regularExpression)
        return snake.range(of: secretColumn, options: [.regularExpression, .caseInsensitive]) != nil
    }
    static func real(_ path: String) -> String? {
        guard let value = realpath(path, nil) else { return nil }
        defer { free(value) }; return String(cString: value)
    }
    private static func within(_ path: String, _ root: String) -> Bool { root.count > 1 && path.hasPrefix(root + "/") }

    /// Why this real path may not be read, or nil. `projects` and `scratch` are real paths already.
    static func refusal(realPath path: String, projects: [String], scratch: [String], home: String) -> String? {
        let name = (path as NSString).lastPathComponent
        if AskFirstPolicy.isCredentialPath(path) || name.range(of: signInStores, options: [.regularExpression, .caseInsensitive]) != nil {
            return "That file is a password or sign-in store."
        }
        if path.range(of: AskFirstPolicy.stableLocation, options: .regularExpression) != nil || path.range(of: #"/Application Support/Silkwire[^/]*(/|$)|/Silkwire (Staging|Dev|Preview)[^/]*\.app/"#, options: .regularExpression) != nil {
            return "That file is part of Silkwire's own library or app."
        }
        if scratch.contains(where: { within(path, $0) }) { return nil }
        // A project folder as wide as the home folder (or wider) says nothing about what is in it.
        let usable = projects.filter { $0 != home && !within(home, $0) && $0 != "/" }
        guard usable.contains(where: { within(path, $0) }), !within(path, home + "/Library") else {
            return "That file isn't inside a project folder or your own scratch folder."
        }
        return nil
    }

    // MARK: Reading

    /// Runs off the main thread. `copies` is a private folder Silkwire owns.
    static func run(path: String, query: String, projects: [String], scratch: [String], copies: URL, stop: SafeActionStop, limits: Limits = Limits(), home: String = FileManager.default.homeDirectoryForCurrentUser.path) throws -> [String: Any] {
        let started = Date()
        guard let resolved = real(path) else { throw Refusal("There is no file at \(path).") }
        let projects = projects.compactMap(real), scratch = scratch.compactMap(real), home = real(home) ?? home
        if let reason = refusal(realPath: resolved, projects: projects, scratch: scratch, home: home) { throw Refusal(reason + shellNote) }
        let files = FileManager.default
        try files.createDirectory(at: copies, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let folder = copies.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        guard mkdir(folder.path, 0o700) == 0 else { throw Refusal("Silkwire couldn't make its private copy. Nothing was read.") }
        defer { try? files.removeItem(at: folder) }
        let copy = folder.appendingPathComponent("copy.db")
        try snapshot(resolved, to: copy, stop: stop, limits: limits, deadline: started.addingTimeInterval(limits.seconds)) { opened in
            refusal(realPath: opened, projects: projects, scratch: scratch, home: home)
        }
        if stop.stopped { throw CancellationError() }
        var result = try read(copy, query: query, stop: stop, limits: limits, deadline: started.addingTimeInterval(limits.seconds))
        result["path"] = resolved
        return result
    }

    private struct Mark: Equatable { var size: off_t, mtime: Int, mtimeNano: Int, inode: UInt64 }
    private static func mark(_ fd: Int32) -> Mark? {
        var info = stat(); guard fstat(fd, &info) == 0 else { return nil }
        return Mark(size: info.st_size, mtime: info.st_mtimespec.tv_sec, mtimeNano: info.st_mtimespec.tv_nsec, inode: UInt64(info.st_ino))
    }
    private static func pathOf(_ fd: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        return fcntl(fd, F_GETPATH, &buffer) == 0 ? String(cString: buffer) : nil
    }
    /// The database and its write-ahead log, copied as one consistent moment. If another program
    /// writes during the copy, the copy is thrown away and made again.
    private static func snapshot(_ path: String, to copy: URL, stop: SafeActionStop, limits: Limits, deadline: Date, refused: (String) -> String?) throws {
        let name = (path as NSString).lastPathComponent
        let parent = open((path as NSString).deletingLastPathComponent, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard parent >= 0 else { throw Refusal("That folder changed while Silkwire was opening it. Nothing was read.") }
        defer { close(parent) }
        func openPart(_ suffix: String) throws -> Int32? {
            let fd = openat(parent, name + suffix, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else {
                if errno == ENOENT, !suffix.isEmpty { return nil }
                throw Refusal(errno == ELOOP ? "That file is a link. Nothing was read." : "Silkwire can't open that file (\(String(cString: strerror(errno)))).")
            }
            var info = stat()
            // The path is checked again on what was really opened, so a folder swapped in between changes nothing.
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, let opened = pathOf(fd) else { close(fd); throw Refusal("That isn't an ordinary file. Nothing was read.") }
            if let reason = refused(opened) { close(fd); throw Refusal(reason + shellNote) }
            guard info.st_nlink == 1 else { close(fd); throw Refusal("That file has a second name somewhere else (a hard link), so Silkwire can't tell whose it is." + shellNote) }
            guard Int64(info.st_size) <= limits.fileBytes else { close(fd); throw Refusal("That database is over \(limits.fileBytes >> 30) GB, too big to read this way." + shellNote) }
            return fd
        }
        for attempt in 0..<4 {
            if stop.stopped { throw CancellationError() }
            if attempt > 0 { usleep(120_000) }
            guard let main = try openPart("") else { throw Refusal("There is no file there.") }
            defer { close(main) }
            var header = [UInt8](repeating: 0, count: 16)
            guard pread(main, &header, 16, 0) == 16, header == Array("SQLite format 3\0".utf8) else { throw Refusal("That isn't a SQLite database. Nothing was read.") }
            let wal = try openPart("-wal"), journal = try openPart("-journal")
            defer { if let wal { close(wal) }; if let journal { close(journal) } }
            if let journal {
                // A live rollback journal: another program is in the middle of a save.
                var magic = [UInt8](repeating: 0, count: 8)
                if pread(journal, &magic, 8, 0) == 8, magic == [0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7] { continue }
            }
            let before = (mark(main), wal.flatMap(mark))
            for suffix in ["", "-wal"] { unlink(copy.path + suffix) }
            try duplicate(main, to: copy.path, stop: stop, deadline: deadline)
            if let wal { try duplicate(wal, to: copy.path + "-wal", stop: stop, deadline: deadline) }
            var walNow = stat()
            let walThere = fstatat(parent, name + "-wal", &walNow, AT_SYMLINK_NOFOLLOW) == 0
            if before == (mark(main), wal.flatMap(mark)), walThere == (wal != nil), !walThere || UInt64(walNow.st_ino) == before.1?.inode { return }
        }
        throw Refusal("Another program keeps writing to that database. Nothing was read; try again in a moment.")
    }
    private static func duplicate(_ source: Int32, to path: String, stop: SafeActionStop, deadline: Date) throws {
        if fclonefileat(source, AT_FDCWD, path, 0) == 0 { chmod(path, 0o600); return }
        let target = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard target >= 0 else { throw Refusal("Silkwire couldn't make its private copy. Nothing was read.") }
        defer { close(target) }
        var buffer = [UInt8](repeating: 0, count: 1 << 20), offset: off_t = 0
        while true {
            if stop.stopped { throw CancellationError() }
            guard Date() < deadline else { throw Refusal("Copying that database took too long. Nothing was read.") }
            let count = pread(source, &buffer, buffer.count, offset)
            guard count >= 0 else { throw Refusal("That file couldn't be read.") }
            if count == 0 { return }
            guard write(target, buffer, count) == count else { throw Refusal("Silkwire couldn't make its private copy. Nothing was read.") }
            offset += off_t(count)
        }
    }

    /// What the two SQLite callbacks share.
    private final class Guardrail {
        let stop: SafeActionStop, deadline: Date, memory: Int64, baseline = sqlite3_memory_used()
        var refusal: String?, ended: String?
        init(stop: SafeActionStop, deadline: Date, memory: Int64) { self.stop = stop; self.deadline = deadline; self.memory = memory }
    }
    private static let plainPragmas: Set<String> = ["user_version", "schema_version", "application_id", "page_count", "page_size", "freelist_count", "encoding"]
    private static let tablePragmas: Set<String> = ["table_info", "table_xinfo", "table_list", "index_list", "index_info", "index_xinfo", "foreign_key_list"]
    private static let refusedFunctions: Set<String> = ["load_extension", "readfile", "writefile", "edit", "fts3_tokenizer"]

    private static func read(_ copy: URL, query: String, stop: SafeActionStop, limits: Limits, deadline: Date) throws -> [String: Any] {
        guard let path = real(copy.path) else { throw Refusal("Silkwire's private copy went missing. Nothing was read.") }
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_PRIVATECACHE, nil)
        defer { sqlite3_close_v2(handle) }
        guard code == SQLITE_OK, let db = handle else { throw Refusal("That database couldn't be opened (\(handle.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory")).") }
        func message() -> String { String(cString: sqlite3_errmsg(db)) }
        // Before anything in the file is read: its own views and triggers get no special functions,
        // nothing is written, and sorting stays in memory.
        for setting in ["trusted_schema=OFF", "query_only=ON", "temp_store=MEMORY", "mmap_size=0", "cell_size_check=ON"] {
            guard sqlite3_exec(db, "PRAGMA " + setting, nil, nil, nil) == SQLITE_OK else { throw Refusal("That database couldn't be read (\(message())).") }
        }
        for (limit, value) in [(SQLITE_LIMIT_LENGTH, 16 << 20), (SQLITE_LIMIT_SQL_LENGTH, 100_000), (SQLITE_LIMIT_ATTACHED, 0), (SQLITE_LIMIT_EXPR_DEPTH, 200),
                               (SQLITE_LIMIT_LIKE_PATTERN_LENGTH, 1_000), (SQLITE_LIMIT_TRIGGER_DEPTH, 10), (SQLITE_LIMIT_WORKER_THREADS, 0)] { sqlite3_limit(db, limit, Int32(value)) }

        let rail = Guardrail(stop: stop, deadline: deadline, memory: limits.memory)
        let context = Unmanaged.passUnretained(rail).toOpaque()
        sqlite3_progress_handler(db, 2_000, { raw in
            let rail = Unmanaged<Guardrail>.fromOpaque(raw!).takeUnretainedValue()
            if rail.stop.stopped { rail.ended = "stopped" }
            else if Date() >= rail.deadline { rail.ended = "time" }
            else if sqlite3_memory_used() - rail.baseline > rail.memory { rail.ended = "memory" }
            return rail.ended == nil ? 0 : 1
        }, context)
        func endedEarly() -> Error? {
            switch rail.ended {
            case "stopped": return CancellationError()
            case "time": return Refusal("The query took longer than \(Int(limits.seconds)) seconds and was ended. Narrow it and try again.")
            case "memory": return Refusal("The query needed too much memory and was ended. Narrow it and try again.")
            default: return nil
            }
        }
        // What is in it, before the query runs.
        var schema: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT lower(name), lower(coalesce(sql,'')) FROM sqlite_master WHERE type='table'", -1, &schema, nil) == SQLITE_OK else {
            sqlite3_finalize(schema); throw endedEarly() ?? Refusal("That database couldn't be read (\(message())).")
        }
        var tables = Set<String>(), definitions = ""
        while sqlite3_step(schema) == SQLITE_ROW {
            tables.insert(sqlite3_column_text(schema, 0).map { String(cString: $0) } ?? "")
            definitions += (sqlite3_column_text(schema, 1).map { String(cString: $0) } ?? "") + "\n"
        }
        sqlite3_finalize(schema)
        if let error = endedEarly() { throw error }
        if tables.isSuperset(of: ["conversations", "messages"]), !tables.isDisjoint(with: ["meta", "attachments", "message_search"]) {
            throw Refusal("That looks like a Silkwire library or a copy of one, and it can hold the user's private conversations." + shellNote)
        }
        if definitions.contains("password_value") || definitions.contains("encrypted_value") || !tables.isDisjoint(with: ["moz_cookies", "moz_logins", "nssprivate", "genp", "inet"]) {
            throw Refusal("That database is a password or sign-in store." + shellNote)
        }

        // From here on SQLite asks before every table, column, function and setting it would use.
        sqlite3_set_authorizer(db, { raw, action, first, second, _, _ in
            let rail = Unmanaged<Guardrail>.fromOpaque(raw!).takeUnretainedValue()
            let one = first.map { String(cString: $0) } ?? "", two = second.map { String(cString: $0) } ?? ""
            func deny(_ reason: String) -> Int32 { if rail.refusal == nil { rail.refusal = reason }; return SQLITE_DENY }
            switch action {
            case SQLITE_SELECT, SQLITE_RECURSIVE: return SQLITE_OK
            case SQLITE_READ:
                return SafeDatabaseRead.isSecretColumn(two) ? deny("\(one).\(two) looks like a password, key or token column. Leave it out (name the columns you need instead of *).") : SQLITE_OK
            case SQLITE_FUNCTION:
                return SafeDatabaseRead.refusedFunctions.contains(two.lowercased()) ? deny("The function \(two) isn't allowed here.") : SQLITE_OK
            case SQLITE_PRAGMA:
                let name = one.lowercased()
                return SafeDatabaseRead.tablePragmas.contains(name) || (SafeDatabaseRead.plainPragmas.contains(name) && second == nil) ? SQLITE_OK : deny("PRAGMA \(one) isn't allowed here.")
            case SQLITE_ATTACH: return deny("Opening a second database (ATTACH) isn't allowed here.")
            default: return deny("This action only reads. It can't change a database or its settings.")
            }
        }, context)

        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let single: Bool = try query.withCString { text in
            var tail: UnsafePointer<CChar>?
            guard sqlite3_prepare_v2(db, text, -1, &statement, &tail) == SQLITE_OK else { throw endedEarly() ?? Refusal(rail.refusal ?? "SQLite couldn't run that query: \(message())") }
            // Only blanks, semicolons and comments may follow: they prepare to nothing.
            while let next = tail, next.pointee != 0 {
                var extra: OpaquePointer?, after: UnsafePointer<CChar>?
                let code = sqlite3_prepare_v2(db, next, -1, &extra, &after)
                defer { sqlite3_finalize(extra) }
                guard code == SQLITE_OK, extra == nil, after != next else { return false }
                tail = after
            }
            return true
        }
        guard single else { throw Refusal("Send one statement at a time. Nothing was read.") }
        guard let statement else { throw Refusal("There is no query to run.") }
        // A read gives columns back. Anything that doesn't (REINDEX with nothing to rebuild) isn't one.
        guard sqlite3_stmt_readonly(statement) != 0, sqlite3_column_count(statement) > 0 else { throw Refusal("This action only reads. It can't change a database or its settings.") }

        let columns = (0..<sqlite3_column_count(statement)).map { sqlite3_column_name(statement, $0).map { String(cString: $0) } ?? "" }
        var rows: [[Any]] = [], bytes = 0, more = false, shortened = false, redacted = false
        stepping: while true {
            let code = sqlite3_step(statement)
            if let error = endedEarly() { throw error }
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw Refusal(rail.refusal ?? "SQLite stopped: \(message())") }
            if rows.count >= limits.rows { more = true; break }
            var row: [Any] = []
            for column in 0..<Int32(columns.count) {
                switch sqlite3_column_type(statement, column) {
                case SQLITE_NULL: row.append(NSNull())
                case SQLITE_INTEGER: row.append(Int(sqlite3_column_int64(statement, column)))
                case SQLITE_FLOAT:
                    let value = sqlite3_column_double(statement, column)
                    row.append(value.isFinite ? value as Any : String(value))
                case SQLITE_BLOB: row.append("<\(sqlite3_column_bytes(statement, column)) bytes>")
                default:
                    var text = sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
                    if text.utf16.count > limits.cell { text = limitedUTF16(text, to: limits.cell); shortened = true }
                    let clean = HostLane.redact(text)
                    if clean != text { redacted = true }
                    row.append(clean)
                }
                bytes += (row.last as? String)?.utf8.count ?? 8
            }
            if bytes > limits.bytes, !rows.isEmpty { more = true; break stepping }
            rows.append(row)
        }
        var result: [String: Any] = ["columns": columns, "rows": rows, "rowCount": rows.count, "moreRows": more]
        var notes: [String] = []
        if more { notes.append("There are more rows than fit; narrow the query or add LIMIT and OFFSET.") }
        if shortened { notes.append("Long text was shortened to \(limits.cell) characters.") }
        if redacted { notes.append("Recognized credentials were removed.") }
        if !notes.isEmpty { result["note"] = notes.joined(separator: " ") }
        return result
    }
}
