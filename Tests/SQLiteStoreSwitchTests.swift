import Foundation

// Switch-on (Jason, Nov 8): the app's store saves to the one-file SQLite library. First launch
// copies the library in through the approved import; workspace.json is never changed; a failed
// copy keeps saving on workspace.json and tries again next launch; a finished SQLite library is
// never silently replaced by the older workspace.json. Synthetic libraries only.
@main struct SQLiteStoreSwitchTests {
    static var failures = 0, passes = 0
    static func check(_ condition: Bool, _ name: String) {
        if condition { passes += 1; print("PASS: " + name) } else { failures += 1; print("FAIL: " + name) }
    }
    static func savedJSON(_ root: URL) -> ConversationWorkspace? {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("workspace.json")) else { return nil }
        return try? JSONDecoder().decode(ConversationWorkspace.self, from: data)
    }

    @MainActor static func main() throws {
        setbuf(stdout, nil)
        let files = FileManager.default
        let base = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("SQLiteStoreSwitchTests-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base); FolderMedia.failSync = nil }
        let marker = ".silkwire-migration-staging"

        // An existing workspace.json library, made by today's store.
        let root = base.appendingPathComponent("Library", isDirectory: true)
        var roomID = UUID()
        do {
            let store = ConversationStore(directory: root)
            check(!store.savesToSQLite && !files.fileExists(atPath: store.sqliteRoot.path), "tests and the working app keep workspace.json unless SQLite is asked for")
            store.conversation.draft = "before the switch"
            store.conversation.messages.append(Message(author: "Jason", text: "kept across the switch", state: "completed"))
            roomID = store.conversation.id
            check(store.save(), "the workspace.json library is saved")
        }
        let jsonURL = root.appendingPathComponent("workspace.json")
        let jsonBytes = try Data(contentsOf: jsonURL)

        // First launch on SQLite: the library is copied in and saving moves to SQLite.
        do {
            let store = ConversationStore(directory: root, sqlite: true)
            check(store.storageError == nil && store.savesToSQLite && store.sqliteImportProblem == nil, "first launch copies the library into SQLite and saves there")
            check(files.fileExists(atPath: LibraryLayout.singleDatabaseURL(store.sqliteRoot).path) && !files.fileExists(atPath: store.sqliteRoot.appendingPathComponent(marker).path), "one finished Library.sqlite is published")
            check(store.conversation.id == roomID && store.conversation.draft == "before the switch" && store.conversation.messages.last?.text == "kept across the switch", "every room, draft and message is there after the copy")
            store.conversation.draft = "after the switch"
            store.conversation.messages.append(Message(author: "Claude", text: "saved to SQLite", state: "completed"))
            check(store.save(), "saving after the switch succeeds")
            check(try Data(contentsOf: jsonURL) == jsonBytes, "workspace.json is byte-for-byte unchanged after copying and saving")
        }

        // Later launches load from SQLite, never from the older workspace.json.
        do {
            let store = ConversationStore(directory: root, sqlite: true)
            check(store.storageError == nil && store.savesToSQLite, "the next launch opens the SQLite library")
            check(store.conversation.draft == "after the switch" && store.conversation.messages.last?.text == "saved to SQLite", "edits saved after the switch come back, not the older workspace.json copy")
            check(try Data(contentsOf: jsonURL) == jsonBytes, "workspace.json is still unchanged")
        }

        // A brand-new library starts on SQLite and never writes workspace.json.
        let fresh = base.appendingPathComponent("Fresh", isDirectory: true)
        var freshID = UUID()
        do {
            let store = ConversationStore(directory: fresh, sqlite: true)
            check(store.storageError == nil && store.savesToSQLite, "a brand-new library starts on SQLite")
            store.conversation.draft = "fresh draft"; freshID = store.conversation.id
            check(store.save(), "a brand-new SQLite library saves")
            check(!files.fileExists(atPath: fresh.appendingPathComponent("workspace.json").path), "no workspace.json is written once saving is on SQLite")
        }
        do {
            let store = ConversationStore(directory: fresh, sqlite: true)
            check(store.conversation.id == freshID && store.conversation.draft == "fresh draft", "a brand-new SQLite library reopens exactly")
        }

        // A failed copy keeps saving on workspace.json; the next launch copies again, edits included.
        let failing = base.appendingPathComponent("Failing", isDirectory: true)
        do { let store = ConversationStore(directory: failing); store.conversation.draft = "json only"; _ = store.save() }
        do {
            FolderMedia.failSync = { _ in true }
            let store = ConversationStore(directory: failing, sqlite: true)
            FolderMedia.failSync = nil
            check(store.storageError == nil && !store.savesToSQLite && store.sqliteImportProblem != nil, "a failed copy is reported and the library still opens")
            check(!files.fileExists(atPath: store.sqliteRoot.path), "a failed copy publishes nothing")
            store.conversation.draft = "saved while the copy failed"
            check(store.save() && savedJSON(failing)?.conversations.first?.draft == "saved while the copy failed", "saving stays on workspace.json after a failed copy")
        }
        do {
            let store = ConversationStore(directory: failing, sqlite: true)
            check(store.savesToSQLite && store.conversation.draft == "saved while the copy failed", "the next launch copies again, including edits saved meanwhile")
        }

        // A copy interrupted at the very end (crash before its marker was removed) is finished on the
        // next launch. Saving never moved to SQLite while it was marked, so workspace.json is current.
        let marked = base.appendingPathComponent("Marked", isDirectory: true)
        let markedRoot = marked.appendingPathComponent("SQLite Library", isDirectory: true)
        do { let store = ConversationStore(directory: marked); store.conversation.draft = "marked draft"; _ = store.save() }
        do { let store = ConversationStore(directory: marked, sqlite: true); check(store.savesToSQLite, "the marked fixture was copied in") }
        try Data().write(to: markedRoot.appendingPathComponent(marker))
        do {
            let store = ConversationStore(directory: marked, sqlite: true)
            check(store.storageError == nil && store.savesToSQLite && !files.fileExists(atPath: markedRoot.appendingPathComponent(marker).path), "a marked SQLite library matching the library is finished and used")
            check(store.conversation.draft == "marked draft", "the finished library has the saved draft")
        }

        // A marked copy that is older than workspace.json (saved to since, e.g. by an older app) is
        // set aside untouched and the library is copied again, so the newer edits are kept.
        let stale = base.appendingPathComponent("Stale", isDirectory: true)
        let staleRoot = stale.appendingPathComponent("SQLite Library", isDirectory: true)
        do { let store = ConversationStore(directory: stale); store.conversation.draft = "first"; _ = store.save() }
        do { _ = ConversationStore(directory: stale, sqlite: true) }
        try Data().write(to: staleRoot.appendingPathComponent(marker))
        do { let store = ConversationStore(directory: stale); store.conversation.draft = "newer in workspace.json"; _ = store.save() }
        do {
            let store = ConversationStore(directory: stale, sqlite: true)
            check(store.storageError == nil && store.savesToSQLite && store.conversation.draft == "newer in workspace.json", "an older marked copy never hides newer workspace.json edits")
            let aside = (try? files.contentsOfDirectory(atPath: stale.path))?.filter { $0.hasPrefix(".SQLite Library.unfinished-") } ?? []
            check(aside.count == 1, "the older marked copy is kept aside, not deleted")
        }

        // Outside Codex P1: a copy published but not openable is set aside before saving continues
        // in workspace.json, so the next launch can never prefer it over those newer saves.
        let handoff = base.appendingPathComponent("Handoff", isDirectory: true)
        let handoffRoot = handoff.appendingPathComponent("SQLite Library", isDirectory: true)
        let handoffDB = LibraryLayout.singleDatabaseURL(handoffRoot)
        do { let store = ConversationStore(directory: handoff); store.conversation.draft = "before the handoff"; _ = store.save() }
        var broke = false
        FolderMedia.failSync = { url in
            if !broke && url.path == handoffRoot.path && !files.fileExists(atPath: handoffRoot.appendingPathComponent(marker).path) {
                try? files.setAttributes([.posixPermissions: 0], ofItemAtPath: handoffDB.path)
                broke = true
            }
            return false
        }
        do {
            let store = ConversationStore(directory: handoff, sqlite: true)
            FolderMedia.failSync = nil
            check(broke && !store.savesToSQLite && store.storageError == nil && store.sqliteImportProblem != nil, "a published copy that cannot be opened is reported and the library still opens")
            check(!files.fileExists(atPath: handoffRoot.path), "the unopenable copy is no longer where the next launch would open it")
            let aside = (try? files.contentsOfDirectory(atPath: handoff.path))?.filter { $0.hasPrefix(".SQLite Library.unfinished-") } ?? []
            check(aside.count == 1, "the unopenable copy is kept aside, not deleted")
            for name in aside {
                try? files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: LibraryLayout.singleDatabaseURL(handoff.appendingPathComponent(name)).path)
            }
            store.conversation.draft = "saved after the failed handoff"
            check(store.save(), "saving continues in workspace.json")
        }
        do {
            let store = ConversationStore(directory: handoff, sqlite: true)
            check(store.savesToSQLite && store.conversation.draft == "saved after the failed handoff", "the next launch copies again and keeps the newer workspace.json save")
        }

        // An unreadable SQLite library stops the app instead of silently using the older JSON.
        let broken = base.appendingPathComponent("Broken", isDirectory: true)
        do { let store = ConversationStore(directory: broken); store.conversation.draft = "older json"; _ = store.save() }
        let brokenJSON = try Data(contentsOf: broken.appendingPathComponent("workspace.json"))
        let brokenRoot = broken.appendingPathComponent("SQLite Library", isDirectory: true)
        try files.createDirectory(at: brokenRoot, withIntermediateDirectories: true)
        try Data("not a database".utf8).write(to: LibraryLayout.singleDatabaseURL(brokenRoot))
        do {
            let store = ConversationStore(directory: broken, sqlite: true)
            check(store.storageError != nil && !store.savesToSQLite, "an unreadable SQLite library is reported, not replaced by the older workspace.json")
            check(store.conversation.draft != "older json", "the older workspace.json draft is not shown in its place")
        }
        check(try Data(contentsOf: broken.appendingPathComponent("workspace.json")) == brokenJSON, "workspace.json is untouched when the SQLite library cannot be read")

        print("SQLiteStoreSwitchTests: \(passes) passed, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
