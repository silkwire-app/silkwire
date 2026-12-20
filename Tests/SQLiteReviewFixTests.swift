import Foundation
import SQLite3

// Regression tests for outside Codex's Nov 7 reviews of 0799ae9 and faca5e6. Each check turns
// one of the review's independent probes into a permanent test, including injected sync failures.
@main struct SQLiteReviewFixTests {
    static var failures = 0
    static func check(_ condition: Bool, _ name: String) {
        if condition { print("PASS: " + name) } else { failures += 1; print("FAIL: " + name) }
    }

    static func rawScalar(_ path: String, _ sql: String) -> String? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { sqlite3_close(db); return nil }
        defer { sqlite3_close(db) }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(st) }
        guard sqlite3_step(st) == SQLITE_ROW, let text = sqlite3_column_text(st, 0) else { return nil }
        return String(cString: text)
    }

    static func rawExec(_ path: String, _ sql: String) -> Bool {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else { sqlite3_close(db); return false }
        defer { sqlite3_close(db) }
        return sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    static func workspace(_ text: String = "hello silk") throws -> Data {
        let shot = Data((0..<2048).map { UInt8(truncatingIfNeeded: $0 &* 31) }).base64EncodedString()
        let value: [String: Any] = [
            "version": 1,
            "projects": [["id": "P1", "name": "Silkwire", "participants": ["eve"]]],
            "conversations": [["id": "C1", "title": "Main", "projectID": "P1",
                                "messages": [["id": "M1", "author": "Jason", "text": text],
                                             ["id": "M2", "author": "Eve", "text": "shot",
                                              "attachments": [["id": "A1", "name": "shot.png", "data": shot]]]]]]
        ]
        return try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }

    static func same(_ a: URL, _ b: URL) -> Bool { a.standardizedFileURL.resolvingSymlinksInPath().path == b.standardizedFileURL.resolvingSymlinksInPath().path }

    static func finishedLibraryIsComplete(_ root: URL, marker: String) -> Bool {
        guard !FileManager.default.fileExists(atPath: root.appendingPathComponent(marker).path),
              let db = try? LibraryDatabase(url: LibraryLayout.projectDatabaseURL(root, "P1")),
              (try? db.rows("SELECT count(*) FROM messages").first?.first as? Int) == 2,
              let sha = (try? db.rows("SELECT sha256 FROM attachments").first?.first) as? String else { return false }
        return (try? LibraryLayout.projectMedia(root, "P1").load(sha)) != nil
    }

    static func main() throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appendingPathComponent("SQLiteReviewFixTests-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base); FolderMedia.failSync = nil }
        let marker = ".silkwire-migration-staging"

        // 1. A database from a newer Silkwire is refused before anything about it changes.
        let future = base.appendingPathComponent("Future.sqlite").path
        check(rawExec(future, "PRAGMA user_version = 4; CREATE TABLE marker(x); INSERT INTO marker VALUES (1);"), "future-format fixture created")
        let journalBefore = rawScalar(future, "PRAGMA journal_mode")
        var refused = false
        do { _ = try LibraryDatabase(url: URL(fileURLWithPath: future)) } catch { refused = "\(error)".contains("newer version") }
        check(refused, "newer database version is refused with a clear message")
        check(rawScalar(future, "PRAGMA user_version") == "4", "refused database keeps its version")
        check(rawScalar(future, "PRAGMA journal_mode") == journalBefore, "refused database keeps its journal mode (no PRAGMA writes)")
        check(rawScalar(future, "SELECT count(*) FROM sqlite_master WHERE name = 'messages'") == "0", "refused database gets no new tables")
        check(!files.fileExists(atPath: future + "-wal"), "refused database gets no write-ahead log")
        let current = try? LibraryDatabase(url: base.appendingPathComponent("Current.sqlite"))
        check(current?.journalMode == "wal", "current-version database opens in WAL")

        // 2. Attachments: every newly created folder, and the existing parent above them, is
        //    flushed; the existing-bytes path re-flushes the Project folder too.
        let project = base.appendingPathComponent("ProjectX", isDirectory: true)
        try files.createDirectory(at: project, withIntermediateDirectories: true)
        let mediaDir = project.appendingPathComponent("Media", isDirectory: true)
        let media = FolderMedia(directory: mediaDir)
        var synced: [URL] = []
        FolderMedia.failSync = { synced.append($0); return false }
        let bytes = Data("same attachment".utf8)
        let sha = try media.store(bytes)
        check(synced.contains { same($0, mediaDir) }, "new Media folder is flushed")
        check(synced.contains { same($0, project) }, "Project folder holding the new Media folder is flushed")
        check(synced.contains { same($0, media.url(for: sha).deletingLastPathComponent()) }, "new shard folder is flushed")
        synced = []
        check((try? media.store(bytes)) == sha, "storing existing intact bytes succeeds with the same name")
        check(synced.contains { same($0, project) } && synced.contains { same($0, mediaDir) }, "existing-bytes retry re-flushes Media and its Project folder")
        FolderMedia.failSync = { same($0, project) }
        var mediaRefused = false
        do { _ = try media.store(bytes) } catch { mediaRefused = true }
        check(mediaRefused, "a failed Project-folder flush stops the save before the database can reference the bytes")
        FolderMedia.failSync = nil
        check((try? media.load(sha)) == bytes, "attachment reads back intact")

        // 3a. Normal import publishes without a marker or leftovers.
        let data = try workspace()
        let root = base.appendingPathComponent("Library", isDirectory: true)
        check((try? LibraryLayout.importLibrary(data, into: root))?.messages == 2, "import reports both messages")
        check(finishedLibraryIsComplete(root, marker: marker), "published library is complete and unmarked")
        check(((try? files.contentsOfDirectory(atPath: base.path)) ?? []).filter { $0.hasPrefix(".Library.importing-") }.isEmpty, "no hidden staging folder remains")

        // 3b. Stopped after the rename, still marked: the retry finishes the same library.
        try Data().write(to: root.appendingPathComponent(marker))
        check((try? LibraryLayout.importLibrary(data, into: root)) != nil, "retry finishes a marked library")
        check(finishedLibraryIsComplete(root, marker: marker), "finished library keeps every message and attachment")

        // 3c. A marked library from a different source is left untouched.
        try Data().write(to: root.appendingPathComponent(marker))
        var mismatch = false
        do { _ = try LibraryLayout.importLibrary(try workspace("different text"), into: root) } catch { mismatch = "\(error)".contains("does not match") }
        check(mismatch && files.fileExists(atPath: root.appendingPathComponent(marker).path), "a marked library from a different source is refused and keeps its marker")
        try files.removeItem(at: root.appendingPathComponent(marker))

        // 3d. Stopped before the rename: the marked hidden folder is cleared and the move redone.
        let root2 = base.appendingPathComponent("Second", isDirectory: true)
        let stale = base.appendingPathComponent(".Second.importing-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: stale, withIntermediateDirectories: true)
        try Data().write(to: stale.appendingPathComponent(marker))
        check((try? LibraryLayout.importLibrary(data, into: root2))?.messages == 2, "import succeeds after an interrupted earlier attempt")
        check(!files.fileExists(atPath: stale.path), "marked hidden staging folder is cleared")
        var refusedExisting = false
        do { _ = try LibraryLayout.importLibrary(data, into: root2) } catch { refusedExisting = "\(error)".contains("already exists") }
        check(refusedExisting, "an existing finished library is never overwritten")

        // 4. Injected sync failures during publication always leave a state a retry finishes.
        func injected(_ name: String, failWhen: @escaping (URL, URL) -> Bool) {
            let target = base.appendingPathComponent(name, isDirectory: true)
            var failedOnce = false
            FolderMedia.failSync = { url in
                guard !failedOnce, failWhen(url, target) else { return false }
                failedOnce = true
                return true
            }
            var firstFailed = false
            do { _ = try LibraryLayout.importLibrary(data, into: target) } catch { firstFailed = true }
            FolderMedia.failSync = nil
            check(firstFailed && failedOnce, "\(name): the injected sync failure stops the move")
            check(!files.fileExists(atPath: target.path) || files.fileExists(atPath: target.appendingPathComponent(marker).path),
                  "\(name): no unmarked, unconfirmed library is left behind")
            var retried = false
            do { _ = try LibraryLayout.importLibrary(data, into: target); retried = true } catch { print("\(name) retry error: \(error)") }
            check(retried, "\(name): the retry succeeds without manual cleanup")
            check(finishedLibraryIsComplete(target, marker: marker), "\(name): the retried library is complete with its attachment")
        }
        injected("ParentSyncFails") { url, target in same(url, base) && files.fileExists(atPath: target.path) }
        injected("FinalRootSyncFails") { url, target in
            same(url, target) && !files.fileExists(atPath: target.appendingPathComponent(marker).path)
        }
        injected("StagingFolderSyncFails") { url, _ in url.lastPathComponent.hasPrefix(".") && url.lastPathComponent.contains("importing-") }

        // 4b. The same failures during a recovery retry are themselves retryable.
        let root3 = base.appendingPathComponent("RecoveryFails", isDirectory: true)
        _ = try LibraryLayout.importLibrary(data, into: root3)
        try Data().write(to: root3.appendingPathComponent(marker))
        var sawRecoveryRoot = false
        FolderMedia.failSync = { url in
            if same(url, root3) { sawRecoveryRoot = true }
            return sawRecoveryRoot && same(url, base)   // fail the parent flush inside recovery itself
        }
        var recoveryFailed = false
        do { _ = try LibraryLayout.importLibrary(data, into: root3) } catch { recoveryFailed = true }
        FolderMedia.failSync = nil
        check(recoveryFailed && files.fileExists(atPath: root3.appendingPathComponent(marker).path), "a parent-sync failure during recovery keeps the marker")
        check((try? LibraryLayout.importLibrary(data, into: root3)) != nil && finishedLibraryIsComplete(root3, marker: marker), "the next recovery retry finishes it")

        // 5. Missing folders above the destination are created durably before the move.
        let deep = base.appendingPathComponent("Deep", isDirectory: true)
        let nested = deep.appendingPathComponent("Nested", isDirectory: true)
        let root4 = nested.appendingPathComponent("Library", isDirectory: true)
        var ancestors: [URL] = []
        FolderMedia.failSync = { ancestors.append($0); return false }
        let deepReport = try? LibraryLayout.importLibrary(data, into: root4)
        FolderMedia.failSync = nil
        check(deepReport?.messages == 2, "import into missing destination folders succeeds")
        check(ancestors.contains { same($0, nested) } && ancestors.contains { same($0, deep) }, "each newly created destination folder is flushed")
        check(ancestors.contains { same($0, base) }, "the existing parent above the new folders is flushed")
        let firstPublication = ancestors.firstIndex { $0.lastPathComponent.contains("importing-") } ?? Int.max
        let lastAncestor = [ancestors.firstIndex { same($0, nested) }, ancestors.firstIndex { same($0, deep) }].compactMap { $0 }.max() ?? Int.max
        check(lastAncestor < firstPublication, "destination folders are flushed before the library is built inside them")
        FolderMedia.failSync = { same($0, deep) }
        var deepFailed = false
        let root5 = deep.appendingPathComponent("Other", isDirectory: true).appendingPathComponent("Library", isDirectory: true)
        do { _ = try LibraryLayout.importLibrary(data, into: root5) } catch { deepFailed = true }
        FolderMedia.failSync = nil
        check(deepFailed && !files.fileExists(atPath: root5.path), "a failed flush of a new destination folder stops the move before publishing")
        check((try? LibraryLayout.importLibrary(data, into: root5))?.messages == 2, "the retry creates the missing folders again and succeeds")

        // 6. Persistent failures: while an ancestor flush keeps failing, every retry must keep
        //    refusing. Nothing may be committed or published until the disk confirms the chain.
        let projectY = base.appendingPathComponent("ProjectY", isDirectory: true)
        try files.createDirectory(at: projectY, withIntermediateDirectories: true)
        let mediaY = FolderMedia(directory: projectY.appendingPathComponent("Media", isDirectory: true))
        let bytesY = Data("persistent failure attachment".utf8)
        FolderMedia.failSync = { same($0, projectY) }
        var refusals = 0
        for _ in 0..<3 { do { _ = try mediaY.store(bytesY) } catch { refusals += 1 } }
        check(refusals == 3, "attachment saves keep refusing while the Project-folder flush keeps failing (3 retries)")
        FolderMedia.failSync = nil
        check((try? mediaY.store(bytesY)) == FolderMedia.digest(bytesY), "the attachment saves once the Project folder can be flushed")

        let projectRoot = base.appendingPathComponent("LibRoot", isDirectory: true)
        let chainMedia = FolderMedia(directory: projectRoot.appendingPathComponent("Projects/P9/Media", isDirectory: true), durableRoot: projectRoot)
        try files.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        var chain: [URL] = []
        FolderMedia.failSync = { chain.append($0); return false }
        _ = try chainMedia.store(Data("chain".utf8))
        chain = []
        _ = try chainMedia.store(Data("chain".utf8))
        FolderMedia.failSync = nil
        let expectedChain = ["Media", "P9", "Projects", "LibRoot"]
        check(expectedChain.allSatisfy { name in chain.contains { $0.lastPathComponent == name } }, "existing-bytes retry re-flushes every folder up to the library root")

        let deep2 = base.appendingPathComponent("Deep2", isDirectory: true)
        let root6 = deep2.appendingPathComponent("Nested2", isDirectory: true).appendingPathComponent("Library", isDirectory: true)
        FolderMedia.failSync = { same($0, deep2) }
        var importRefusals = 0
        for _ in 0..<3 { do { _ = try LibraryLayout.importLibrary(data, into: root6) } catch { importRefusals += 1 } }
        check(importRefusals == 3 && !files.fileExists(atPath: root6.path), "nested import keeps refusing and publishes nothing while a higher ancestor flush keeps failing")
        FolderMedia.failSync = nil
        check((try? LibraryLayout.importLibrary(data, into: root6))?.messages == 2, "nested import succeeds once every ancestor can be flushed")

        print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
