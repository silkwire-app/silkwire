import Foundation
import SQLite3

/// Black-box checks of both copy entry points. Every source, repo and destination is synthetic.
@main struct DiagnosticSnapshotTests {
    static var passes = 0, failures = 0
    static func check(_ value: Bool, _ label: String) {
        if value { passes += 1 } else { failures += 1 }
        let row: [String: Any] = ["check": label, "passed": value]
        print(String(decoding: try! JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), as: UTF8.self))
    }
    static func command(_ args: [String], at root: URL) throws -> Int32 {
        let job = Process(); job.executableURL = URL(fileURLWithPath: args[0]); job.arguments = Array(args.dropFirst())
        job.currentDirectoryURL = root
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "SILKWIRE_LIVE_PROVIDER_TESTS")
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"; environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        job.environment = environment
        let log = root.appendingPathComponent("command-" + UUID().uuidString + ".log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let handle = try FileHandle(forWritingTo: log); defer { try? handle.close() }
        job.standardOutput = handle; job.standardError = handle
        try job.run(); job.waitUntilExit()
        print("COMMAND exit=\(job.terminationStatus) log=\(log.path)")
        if job.terminationStatus != 0 { print(String(decoding: try Data(contentsOf: log), as: UTF8.self)) }
        return job.terminationStatus
    }
    static func portable(_ url: URL) throws -> ConversationWorkspace {
        try JSONDecoder().decode(ConversationWorkspace.self, from: Data(contentsOf: url.appendingPathComponent("workspace.json")))
    }
    /// Durable source bytes (SHM is SQLite's volatile reader/writer coordination, not saved content).
    static func manifest(_ root: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        let files = FileManager.default
        for case let url as URL in files.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])! {
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
               !url.lastPathComponent.hasSuffix("-shm") {
                result[String(url.path.dropFirst(root.path.count))] = FolderMedia.digest(try Data(contentsOf: url))
            }
        }
        return result
    }
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        let files = FileManager.default
        let base = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("DiagnosticSnapshotTests-" + UUID().uuidString)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        print("FIXTURES retained: " + base.path)
        let source = base.appendingPathComponent("Library"), work = base.appendingPathComponent("Worktree")
        try files.createDirectory(at: source, withIntermediateDirectories: true)
        try files.createDirectory(at: work, withIntermediateDirectories: true)
        var project = Project(); project.name = "Authorized fixture"; project.trustedStaging = true
        project.folders = [ProjectFolder(name: "never inherit", path: work.path, bookmark: Data([1]), builderAllowed: true)]
        var room = Conversation(); room.projectID = project.id; room.title = "Original room"
        room.identities = ["eve": ProviderIdentity(id: "source-identity", started: true)]
        room.messages = [Message(author: "Jason", text: "OLD JSON", state: "completed")]
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project])
        workspace.environment = "staging"
        let oldJSON = try JSONEncoder().encode(workspace)
        try oldJSON.write(to: source.appendingPathComponent("workspace.json"))
        // Migrate through the actual approved publication path, then save newer content only to SQLite.
        let sqliteRoot = source.appendingPathComponent("SQLite Library")
        try LibraryLayout.importLibrary(oldJSON, into: sqliteRoot, durableBase: source, shape: .single)
        let database = try LibraryDatabase(url: LibraryLayout.singleDatabaseURL(sqliteRoot))
        let media = LibraryLayout.singleMedia(sqliteRoot)
        let persister = try SQLiteWorkspacePersister(database: database, media: media)
        _ = try persister.load()
        workspace.conversations[0].messages.append(Message(author: "Claude", text: "NEW SQLITE MESSAGE", state: "streaming", requestId: "historical-request"))
        let attachment = Attachment(name: "new.txt", mimeType: "text/plain", data: Data("NEW SQLITE ATTACHMENT".utf8))
        workspace.conversations[0].messages[1].attachments = [attachment]
        workspace.conversations[0].draftAttachments = [attachment]
        workspace.conversations[0].queuedAttachments = [attachment]
        var newerRoom = Conversation(); newerRoom.projectID = project.id; newerRoom.title = "NEW SQLITE ROOM"
        newerRoom.messages = [Message(author: "Jason", text: "New room message", state: "completed")]
        workspace.conversations.append(newerRoom)
        var other = Project(); other.name = "FOREIGN PROJECT"
        var otherRoom = Conversation(); otherRoom.projectID = other.id; otherRoom.title = "FOREIGN ROOM"
        otherRoom.messages = [Message(author: "Jason", text: "FOREIGN PRIVATE TEXT", state: "completed")]
        workspace.projects.append(other); workspace.conversations.append(otherRoom)
        workspace.activeID = otherRoom.id
        try persister.persist(workspace, revision: 2)
        let before = try manifest(source)
        func diagnostic(_ label: String) throws -> ConversationWorkspace {
            let dest = work.appendingPathComponent("output/diagnostics/" + label)
            _ = try StagingDiagnosticCopy.create(library: source, destination: dest, projectID: project.id, workspace: work)
            return try portable(dest)
        }
        func currentChecks(_ copy: ConversationWorkspace, _ label: String) {
            check(copy.conversations.count == 2 && copy.conversations.contains { $0.title == "NEW SQLITE ROOM" }, label + ": includes newer room")
            let message = copy.conversations.flatMap(\.messages).first { $0.text == "NEW SQLITE MESSAGE" }
            check(message != nil, label + ": includes newer message")
            check(message?.attachments?.first?.data == attachment.data, label + ": includes newer message attachment")
            check(copy.conversations.first?.draftAttachments.first?.data == attachment.data && copy.conversations.first?.queuedAttachments?.first?.data == attachment.data, label + ": includes draft and queued attachment bytes")
            check(message?.state == "unconfirmed" && message?.requestId == nil, label + ": historical in-flight message cannot replay")
            check(copy.projects.count == 1 && !copy.conversations.contains { $0.title == "FOREIGN ROOM" }, label + ": scopes before media restoration")
            check(copy.projects.allSatisfy { $0.connectedFolders.isEmpty && $0.trustedStaging != true } && copy.conversations.allSatisfy { $0.identities.isEmpty && $0.historyContext == nil }, label + ": strips identities and grants")
            check(copy.conversations.contains { $0.id == copy.activeID }, label + ": repairs foreign active room")
        }
        currentChecks(try diagnostic("sqlite"), "SQLite diagnostic")
        check(try manifest(source) == before, "diagnostic leaves durable source files byte-identical")
        check(try Data(contentsOf: source.appendingPathComponent("workspace.json")) == oldJSON, "JSON backup remains stale and untouched")
        // A held real write is deterministic: copy must see all of the last committed revision.
        try database.beginUncommitted()
        let partial: [String: Any] = ["id": newerRoom.id.uuidString, "projectID": project.id.uuidString, "title": "UNCOMMITTED ROOM"]
        try database.saveConversation(partial, position: 1, media: media)
        let midWrite = try manifest(source)
        currentChecks(try diagnostic("mid-write"), "Mid-write diagnostic")
        check(try manifest(source) == midWrite, "mid-write copy neither commits nor checkpoints source writer")
        try database.exec("ROLLBACK")
        // The CLI seeder must use the same authority and restore all Projects, without old identities.
        let repo = base.appendingPathComponent("Repo"); try files.createDirectory(at: repo, withIntermediateDirectories: true)
        try Data("synthetic source".utf8).write(to: repo.appendingPathComponent("fixture.txt"))
        let git = ["/usr/bin/git", "-c", "core.hooksPath=/dev/null", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", "-c", "commit.gpgsign=false"]
        guard try command(git + ["init", "-q"], at: repo) == 0,
              try command(git + ["add", "fixture.txt"], at: repo) == 0,
              try command(git + ["commit", "-qm", "Synthetic snapshot seed"], at: repo) == 0 else { throw nativeFailure("Fixture repository failed") }
        let script = URL(fileURLWithPath: files.currentDirectoryPath).appendingPathComponent("Scripts/seed-staging.swift")
        func seed(_ library: URL, _ label: String) throws -> (Int32, URL) {
            let dest = base.appendingPathComponent(label)
            let code = try command(["/usr/bin/swift", script.path, "--source-library", library.path, "--source-repo", repo.path, "--original-source", repo.path, "--destination", dest.path], at: base)
            return (code, dest)
        }
        try database.beginUncommitted()
        try database.saveConversation(partial, position: 1, media: media)
        let seedBefore = try manifest(source)
        let (seedCode, seeded) = try seed(source, "SQLiteSeed")
        check(seedCode == 0, "SQLite CLI seed exits zero")
        if seedCode == 0 {
            let imported = try portable(seeded)
            check(imported.conversations.contains { $0.title == "NEW SQLITE ROOM" } && imported.conversations.flatMap(\.messages).contains { $0.text == "NEW SQLITE MESSAGE" && $0.attachments?.first?.data == attachment.data }, "CLI seed includes current SQLite rooms, messages and attachments")
            check(imported.projects.count == 2 && imported.conversations.allSatisfy { $0.identities.isEmpty } && imported.projects.allSatisfy { $0.connectedFolders.isEmpty && $0.trustedStaging != true }, "CLI seed keeps all content ownership isolated and source grants stripped")
            check(imported.conversations.first?.draftAttachments.first?.data == attachment.data, "CLI seed inlines external draft media")
        }
        check(try manifest(source) == seedBefore, "CLI seed leaves durable source byte-identical during held writer")
        try database.exec("ROLLBACK")
        // No JSON backup at all: a legitimate SQLite-only source still copies and seeds.
        try files.moveItem(at: source.appendingPathComponent("workspace.json"), to: base.appendingPathComponent("old-json-retained"))
        do { currentChecks(try diagnostic("sqlite-only"), "SQLite-only diagnostic") }
        catch { check(false, "SQLite-only diagnostic: " + error.localizedDescription) }
        let (onlyCode, onlySeed) = try seed(source, "SQLiteOnlySeed")
        check(onlyCode == 0, "SQLite-only CLI seed does not require JSON backup")
        if onlyCode == 0 { check(try portable(onlySeed).conversations.count == 3, "SQLite-only seed contains all current rooms") }
        // JSON-only remains valid, including version-6 draft-media manifests.
        let jsonOnly = base.appendingPathComponent("JSONOnly"); try files.createDirectory(at: jsonOnly, withIntermediateDirectories: true)
        let jsonWriter = JSONWorkspacePersister(target: jsonOnly.appendingPathComponent("workspace.json"), writer: { try $0.write(to: $1, options: .atomic) })
        try jsonWriter.persist(workspace, revision: 1)
        let jsonBefore = try manifest(jsonOnly)
        let jsonDest = work.appendingPathComponent("output/diagnostics/json-only")
        _ = try StagingDiagnosticCopy.create(library: jsonOnly, destination: jsonDest, projectID: project.id, workspace: work)
        currentChecks(try portable(jsonDest), "JSON-only diagnostic")
        let (jsonCode, jsonSeed) = try seed(jsonOnly, "JSONSeed")
        check(jsonCode == 0, "JSON-only CLI seed supports external draft-media format")
        if jsonCode == 0 { check(try portable(jsonSeed).conversations.first?.draftAttachments.first?.data == attachment.data, "JSON-only seed contains attachment bytes") }
        check(try manifest(jsonOnly) == jsonBefore && !files.fileExists(atPath: jsonOnly.appendingPathComponent("SQLite Library").path), "JSON-only copies do not migrate or change source")
        // A published but corrupt SQLite library must never silently export its older JSON backup.
        let broken = base.appendingPathComponent("Broken"); try files.createDirectory(at: broken.appendingPathComponent("SQLite Library"), withIntermediateDirectories: true)
        try oldJSON.write(to: broken.appendingPathComponent("workspace.json"))
        try Data("not sqlite".utf8).write(to: broken.appendingPathComponent("SQLite Library/Library.sqlite"))
        var refused = false
        do { _ = try StagingDiagnosticCopy.create(library: broken, destination: work.appendingPathComponent("output/diagnostics/broken"), projectID: project.id, workspace: work) } catch { refused = true }
        check(refused, "corrupt published SQLite fails closed, never stale JSON")
        let (brokenCode, _) = try seed(broken, "BrokenSeed")
        check(brokenCode != 0, "CLI seed also refuses corrupt published SQLite")
        print("DiagnosticSnapshotTests: \(passes) passed, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
