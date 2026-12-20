import Foundation

// First launch, one-file layout (Jason, Nov 8): the existing workspace.json is copied into one
// SQLite library through the approved locked, verified, durable import. The JSON is never
// changed, a failed or interrupted import publishes nothing half-made, and the result loads
// straight into the SQLite plug-in and keeps saving.
@main struct SingleFileImportTests {
    static var failures = 0, passes = 0
    static func check(_ condition: Bool, _ name: String) {
        if condition { passes += 1; print("PASS: " + name) } else { failures += 1; print("FAIL: " + name) }
    }
    static let encoder: JSONEncoder = { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; return e }()
    static func same(_ a: ConversationWorkspace?, _ b: ConversationWorkspace) -> Bool {
        guard let a, let x = try? encoder.encode(a), let y = try? encoder.encode(b) else { return false }
        return x == y
    }
    static func fixture() -> ConversationWorkspace {
        var project = Project(); project.name = "Import fixture"; project.participants = ["eve", "codex"]
        var rooms: [Conversation] = []
        for r in 0..<3 {
            var c = Conversation(); c.title = "Room \(r)"; c.projectID = project.id; c.draft = r == 1 ? "half typed" : ""
            c.messages = (0..<20).map { Message(author: $0 % 2 == 0 ? "Jason" : "Claude", text: "Room \(r) message \($0)", state: "completed") }
            if r == 0 { c.messages[3].attachments = [Attachment(name: "shot.png", mimeType: "image/png", data: Data(repeating: 9, count: 5000))] }
            rooms.append(c)
        }
        return ConversationWorkspace(activeID: rooms[1].id, conversations: rooms, projects: [project])
    }
    static func open(_ root: URL) throws -> SQLiteWorkspacePersister {
        try SQLiteWorkspacePersister(database: LibraryDatabase(url: LibraryLayout.singleDatabaseURL(root)), media: LibraryLayout.singleMedia(root))
    }

    static func main() throws {
        setbuf(stdout, nil)
        let files = FileManager.default
        let base = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("SingleFileImportTests-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base); FolderMedia.failSync = nil }
        let workspace = fixture()
        let json = try JSONEncoder().encode(workspace)
        let jsonURL = base.appendingPathComponent("workspace.json")
        try json.write(to: jsonURL)
        let marker = ".silkwire-migration-staging"

        // A failed flush publishes nothing; the retry succeeds.
        let root = base.appendingPathComponent("SQLiteLibrary", isDirectory: true)
        FolderMedia.failSync = { _ in true }
        var threw = false
        do { try LibraryLayout.importLibrary(json, into: root, durableBase: base, shape: .single) } catch { threw = true }
        FolderMedia.failSync = nil
        check(threw && !files.fileExists(atPath: root.path), "a failed import publishes no library")
        let report = try LibraryLayout.importLibrary(json, into: root, durableBase: base, shape: .single)
        check(report.conversations == 3 && report.messages == 60 && report.attachments == 1, "the retry imports every room, message and attachment")
        check(report.projects == 1 && report.uniqueMedia == 1, "the report counts the imported Project and its one stored image (outside Codex)")
        check(files.fileExists(atPath: LibraryLayout.singleDatabaseURL(root).path), "one Library.sqlite is published")
        check(!files.fileExists(atPath: root.appendingPathComponent(marker).path), "the published library is unmarked")
        check(try Data(contentsOf: jsonURL) == json, "workspace.json is unchanged")
        let leftovers = try files.contentsOfDirectory(atPath: base.path).filter { $0.contains(".importing-") }
        check(leftovers.isEmpty, "no hidden staging folder is left behind")

        // It loads into the plug-in exactly and keeps saving.
        let persister = try open(root)
        check(same(try persister.load(), workspace), "the imported library loads exactly as workspace.json")
        var edited = workspace
        edited.conversations[2].messages[19].text = "saved after import"
        edited.conversations[0].draft = "new draft"
        try persister.persist(edited, revision: 1)
        check(same(try open(root).load(), edited), "edits after import are saved and reload")
        check(try Data(contentsOf: jsonURL) == json, "saving to SQLite never touches workspace.json")

        // An existing library is never overwritten.
        threw = false
        do { try LibraryLayout.importLibrary(json, into: root, durableBase: base, shape: .single) } catch { threw = true }
        let afterSecond = try open(root).load()
        check(threw && same(afterSecond, edited), "a second import is refused and the saved library is unchanged")

        // An import interrupted after its rename is finished on retry; a mismatching one is refused.
        let second = base.appendingPathComponent("Second", isDirectory: true)
        try LibraryLayout.importLibrary(json, into: second, durableBase: base, shape: .single)
        try Data().write(to: second.appendingPathComponent(marker))
        let finishedReport = try LibraryLayout.importLibrary(json, into: second, durableBase: base, shape: .single)
        check(finishedReport == report, "a library finished on retry reports the same counts as a fresh import, never zero")
        let finished = try open(second).load()
        check(!files.fileExists(atPath: second.appendingPathComponent(marker).path) && same(finished, workspace), "a marked, matching library is finished on retry")
        try Data().write(to: second.appendingPathComponent(marker))
        var other = workspace; other.conversations[0].title = "Different"
        threw = false
        do { try LibraryLayout.importLibrary(try JSONEncoder().encode(other), into: second, durableBase: base, shape: .single) } catch { threw = true }
        check(threw && files.fileExists(atPath: second.appendingPathComponent(marker).path), "a marked library from a different source is refused and keeps its marker")

        // The per-Project layout is unchanged by the new option.
        let split = base.appendingPathComponent("Split", isDirectory: true)
        let splitReport = try LibraryLayout.importLibrary(json, into: split, durableBase: base)
        check(splitReport == report, "both layouts report the same counts for the same library")
        check(files.fileExists(atPath: LibraryLayout.appURL(split).path) && !files.fileExists(atPath: LibraryLayout.singleDatabaseURL(split).path), "the default split layout still imports as before")

        // Outside Codex: the same image in two Projects is stored once per Project in the split
        // layout and once in the single layout. A library finished on retry must count it the
        // same way as a fresh import in that layout.
        var alpha = Project(); alpha.name = "Alpha"; alpha.participants = ["eve"]
        var beta = Project(); beta.name = "Beta"; beta.participants = ["codex"]
        let shared = Attachment(name: "same.png", mimeType: "image/png", data: Data(repeating: 7, count: 4000))
        var twoRooms: [Conversation] = []
        for project in [alpha, beta] {
            var c = Conversation(); c.title = project.name; c.projectID = project.id
            var m = Message(author: "Jason", text: "shared image", state: "completed"); m.attachments = [shared]
            c.messages = [m]
            twoRooms.append(c)
        }
        let twoJSON = try JSONEncoder().encode(ConversationWorkspace(activeID: twoRooms[0].id, conversations: twoRooms, projects: [alpha, beta]))
        for (shape, label, media) in [(LibraryLayout.Shape.split, "split", 2), (.single, "single", 1)] {
            let fresh = base.appendingPathComponent("TwoFresh-" + label, isDirectory: true)
            let freshReport = try LibraryLayout.importLibrary(twoJSON, into: fresh, durableBase: base, shape: shape)
            let retried = base.appendingPathComponent("TwoRetry-" + label, isDirectory: true)
            try LibraryLayout.importLibrary(twoJSON, into: retried, durableBase: base, shape: shape)
            try Data().write(to: retried.appendingPathComponent(marker))
            let retryReport = try LibraryLayout.importLibrary(twoJSON, into: retried, durableBase: base, shape: shape)
            check(freshReport.uniqueMedia == media && freshReport.projects == 2, "\(label): a fresh two-Project import counts \(media) stored image(s)")
            check(retryReport == freshReport, "\(label): a two-Project library finished on retry reports exactly what a fresh import reports")
        }

        print("SingleFileImportTests: \(passes) passed, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
