import Foundation

// Storage layout (Jason, Nov 1): a separate app database plus one self-contained folder per
// Project. The split must reproduce the original library exactly, keep machine-only
// permissions out of Project folders, keep each Project usable on its own, and be all-or-nothing.
// Optional: SILKWIRE_LIBRARY_SAMPLE=/path/to/a/private/copy/workspace.json splits a real
// library copy too. The sample is only read.
@main struct LibraryLayoutTests {
    static var failures = 0
    static func check(_ condition: Bool, _ name: String) {
        if condition { print("PASS: " + name) } else { failures += 1; print("FAIL: " + name) }
    }
    static let image = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 17) })

    static func fixture(breakAttachment: Bool = false) throws -> Data {
        let shot = image.base64EncodedString()
        let note = Data("plain note\n".utf8).base64EncodedString()
        func message(_ id: String, _ text: String, _ attachments: [[String: Any]]? = nil) -> [String: Any] {
            var value: [String: Any] = ["id": id, "author": "Jason", "text": text, "state": "sent", "createdAt": 783_000_000.5]
            if let attachments { value["attachments"] = attachments }
            return value
        }
        let workspace: [String: Any] = [
            "version": 1, "activeID": "C2", "environment": "staging",
            "preferences": ["chime": true, "zoom": 1.25],
            "projects": [
                ["id": "P1", "name": "Silkwire", "brief": "Build the app", "memory": [["kind": "decision", "text": "SQLite"]],
                 "library": ["entries": [["title": "Note", "body": "Alexandria page"]]], "participants": ["eve", "claude", "codex"],
                 "replyOrder": "shuffle", "color": "orange", "icon": "spider", "expanded": true,
                 "folders": [["id": "F1", "root": "/Users/fixture/Projects"]],
                 "accessVerifications": [["folder": "F1", "ok": true]], "trustedStaging": ["enabled": true]],
                ["id": "P2", "name": "The Descent", "brief": "", "memory": [Any](), "library": [String: Any](),
                 "participants": ["eve"], "folders": [Any](), "expanded": false],
                ["id": "../../evil", "name": "Odd id", "participants": [Any]()]
            ],
            "conversations": [
                ["id": "C1", "title": "Main", "projectID": "P1",
                 "messages": [message("M1", "hello silk"), message("M2", "screenshot", [["id": "A1", "name": "shot.png", "data": shot]])]],
                ["id": "C2", "title": "Descent", "projectID": "P2",
                 "messages": [message("M3", "same shot", [["id": "A2", "name": "shot.png", "data": shot],
                                                         ["id": "A3", "name": "note.txt", "data": breakAttachment ? "%%% not base64 %%%" : note]])]],
                ["id": "C3", "title": "Side", "projectID": "P1", "messages": [message("M4", "side chat")]],
                ["id": "C4", "title": "Orphan", "projectID": "GONE", "messages": [message("M5", "lost project")]],
                ["id": "C5", "title": "No project", "messages": [message("M6", "no project")]],
                ["id": "C6", "title": "Odd", "projectID": "../../evil", "messages": [message("M7", "odd")]]
            ]
        ]
        return try JSONSerialization.data(withJSONObject: workspace)
    }

    static func ids(_ value: Any?) -> [String] { ((value as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String } }

    static func main() throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appendingPathComponent("LibraryLayoutTests-" + UUID().uuidString)
        defer { try? files.removeItem(at: base) }
        let root = base.appendingPathComponent("Library")
        let original = try fixture()

        let report = try LibraryLayout.importLibrary(original, into: root)
        check(report == LibraryLayout.Report(projects: 3, conversations: 6, messages: 7, attachments: 3, uniqueMedia: 3),
              "import counts Projects, conversations, messages and attachments")
        let folders = Set((try? files.contentsOfDirectory(atPath: LibraryLayout.projectsFolder(root).path)) ?? [])
        let oddFolder = LibraryLayout.folderName(for: "../../evil")
        check(files.fileExists(atPath: LibraryLayout.appURL(root).path) && folders == ["P1", "P2", "_unfiled", oddFolder],
              "the app has its own database and each Project its own folder")
        let baseItems = try files.contentsOfDirectory(atPath: base.path).filter { !$0.hasSuffix(".migration-lock") }
        check(oddFolder.hasPrefix("p-") && baseItems == ["Library"],
              "an unusual Project id cannot place files outside the library")
        check(try LibraryLayout.matches(original: original, root: root), "the split library reproduces the original exactly")
        check(ids(try LibraryLayout.exportLibrary(from: root)["conversations"]) == ["C1", "C2", "C3", "C4", "C5", "C6"],
              "conversation order is kept across Projects")

        do {
            let p1 = try LibraryDatabase(url: LibraryLayout.projectDatabaseURL(root, "P1")).exportWorkspace(media: LibraryLayout.projectMedia(root, "P1"))
            let project = p1["project"] as? [String: Any] ?? [:]
            check(project["brief"] as? String == "Build the app" && project["library"] != nil && project["memory"] != nil,
                  "a Project's brief, memory and Alexandria live in its own folder")
            check(LibraryLayout.machineOnlyProjectKeys.allSatisfy { project[$0] == nil },
                  "folder grants, access checks and trusted staging never go into a Project's folder")
            let layout = try LibraryDatabase(url: LibraryLayout.appURL(root)).meta("layout") as? [String: Any]
            let local = (layout?["projects"] as? [[String: Any]])?.first { $0["id"] as? String == "P1" }
            check(local?["folders"] != nil && local?["trustedStaging"] != nil && local?["accessVerifications"] != nil,
                  "machine-only Project settings stay in the app database")
            check(ids(p1["conversations"]) == ["C1", "C3"], "each Project holds only its own conversations")
        }
        do {
            let unfiled = try LibraryDatabase(url: LibraryLayout.projectDatabaseURL(root, nil)).exportWorkspace(media: LibraryLayout.projectMedia(root, nil))
            check(ids(unfiled["conversations"]) == ["C4", "C5"], "conversations whose Project is gone are kept, not dropped")
        }
        do {
            // Exporting a Project is copying its folder; the copy works on its own.
            let copy = base.appendingPathComponent("Exported-P1")
            try files.copyItem(at: LibraryLayout.projectFolder(root, "P1"), to: copy)
            let database = try LibraryDatabase(url: copy.appendingPathComponent("Library.sqlite"))
            let messages = try database.messages(in: "C1", media: FolderMedia(directory: copy.appendingPathComponent("Media")))
            let bytes = ((messages.last?["attachments"] as? [[String: Any]])?.first?["data"] as? String).flatMap { Data(base64Encoded: $0) }
            check(bytes == image, "a copied Project folder opens on its own, attachments included")
        }
        do {
            let sha = FolderMedia.digest(image)
            check(files.fileExists(atPath: LibraryLayout.projectMedia(root, "P1").url(for: sha).path)
                  && files.fileExists(atPath: LibraryLayout.projectMedia(root, "P2").url(for: sha).path),
                  "a screenshot shared by two Projects is kept in each, so either can be exported alone")
        }
        do {
            let before = files.enumerator(atPath: root.path)?.allObjects.count ?? -1
            let refused = (try? LibraryLayout.importLibrary(original, into: root)) == nil
            check(refused && (files.enumerator(atPath: root.path)?.allObjects.count ?? -2) == before,
                  "importing over an existing library is refused and changes nothing")
        }
        do {
            let target = base.appendingPathComponent("Broken")
            let threw = (try? LibraryLayout.importLibrary(try fixture(breakAttachment: true), into: target)) == nil
            let leftovers = (try files.contentsOfDirectory(atPath: base.path)).filter { $0.contains("importing") }
            check(threw && !files.fileExists(atPath: target.path) && leftovers.isEmpty, "an import that fails partway leaves nothing behind")
        }

        // Review round 2 (Eve): capitalization collisions, deliberate wrong-Project access,
        // and a consistent Project export while the app is still saving.
        do {
            var workspace = try JSONSerialization.jsonObject(with: original) as? [String: Any] ?? [:]
            workspace["projects"] = [["id": "Alpha", "name": "One"], ["id": "alpha", "name": "Two"]]
            workspace["conversations"] = [[String: Any]]()
            let target = base.appendingPathComponent("CaseClash")
            let threw = (try? LibraryLayout.importLibrary(try JSONSerialization.data(withJSONObject: workspace), into: target)) == nil
            check(threw && !files.fileExists(atPath: target.path), "two Project ids that differ only by capitalization are refused, not merged into one folder")
        }
        do {
            let noteSHA = FolderMedia.digest(Data("plain note\n".utf8))
            check(!files.fileExists(atPath: LibraryLayout.projectMedia(root, "P1").url(for: noteSHA).path),
                  "an attachment used only in one Project is never written into another Project's folder")
            let p2WithP1Media = try LibraryDatabase(url: LibraryLayout.projectDatabaseURL(root, "P2"))
            let crossRead = (try? p2WithP1Media.messages(in: "C2", media: LibraryLayout.projectMedia(root, "P1"))) == nil
            check(crossRead, "opening one Project with another Project's attachments fails instead of mixing them")
            let p1 = try LibraryDatabase(url: LibraryLayout.projectDatabaseURL(root, "P1"))
            check(try p1.messages(in: "C2", media: LibraryLayout.projectMedia(root, "P1")).isEmpty && (try p1.search("same shot", limit: 5)).isEmpty,
                  "one Project's database cannot see another Project's conversations or search results")
        }
        do {
            // A save is in progress (uncommitted) while the Project is exported.
            let writer = try LibraryDatabase(url: LibraryLayout.projectDatabaseURL(root, "P1"))
            try writer.beginUncommitted()
            try writer.saveMessage(["id": "M99", "author": "Eve", "text": "still being written"], conversationID: "C1", seq: 9, media: LibraryLayout.projectMedia(root, "P1"))
            let shard = LibraryLayout.projectMedia(root, "P1").url(for: FolderMedia.digest(image)).deletingLastPathComponent()
            try Data("half".utf8).write(to: shard.appendingPathComponent(".junk.partial"), options: [])
            let exportedFolder = base.appendingPathComponent("Snapshot-P1")
            try LibraryLayout.exportProject("P1", from: root, to: exportedFolder)
            let copy = try LibraryDatabase(url: exportedFolder.appendingPathComponent("Library.sqlite"))
            let copied = try copy.messages(in: "C1", media: FolderMedia(directory: exportedFolder.appendingPathComponent("Media")))
            let partials = (files.enumerator(atPath: exportedFolder.path)?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".partial") }
            check(copied.count == 2 && !copied.contains { $0["id"] as? String == "M99" } && partials.isEmpty,
                  "exporting a Project while it is saving gives a consistent copy without half-written data")
            let bytes = ((copied.last?["attachments"] as? [[String: Any]])?.first?["data"] as? String).flatMap { Data(base64Encoded: $0) }
            check(bytes == image, "the exported Project opens on its own with its attachments")
        }

        // Review round 3 (Eve): export only verified, referenced attachments; reveal only after
        // validation; folder permissions never travel inside a Project.
        do {
            let p1Media = LibraryLayout.projectMedia(root, "P1")
            let orphan = try p1Media.store(Data("left over from a deleted message".utf8))
            let exported = base.appendingPathComponent("Clean-P1")
            try LibraryLayout.exportProject("P1", from: root, to: exported)
            let exportedFiles = (files.enumerator(atPath: exported.appendingPathComponent("Media").path)?.allObjects as? [String] ?? [])
                .filter { FolderMedia.isValidDigest(($0 as NSString).lastPathComponent) }
            check(exportedFiles.count == 1 && !exportedFiles.contains { $0.hasSuffix(orphan) },
                  "an export carries only the attachments its messages use, not leftovers")

            let imageFile = p1Media.url(for: FolderMedia.digest(image))
            try Data("damaged".utf8).write(to: imageFile)
            let damagedTarget = base.appendingPathComponent("Damaged-P1")
            let damagedRefused = (try? LibraryLayout.exportProject("P1", from: root, to: damagedTarget)) == nil
            try files.removeItem(at: imageFile)
            let missingTarget = base.appendingPathComponent("Missing-P1")
            let missingRefused = (try? LibraryLayout.exportProject("P1", from: root, to: missingTarget)) == nil
            let hidden = (try files.contentsOfDirectory(atPath: base.path)).filter { $0.contains("exporting") }
            check(damagedRefused && missingRefused && !files.fileExists(atPath: damagedTarget.path) && !files.fileExists(atPath: missingTarget.path) && hidden.isEmpty,
                  "a damaged or missing attachment stops the export, and nothing half-finished is left")
            _ = try p1Media.store(image)
        }
        do {
            var workspace = try JSONSerialization.jsonObject(with: original) as? [String: Any] ?? [:]
            var projects = workspace["projects"] as? [[String: Any]] ?? []
            projects[1]["library"] = ["links": [["title": "Docs", "bookmark": "AAAA"]]]
            workspace["projects"] = projects
            let target = base.appendingPathComponent("NestedPermission")
            let refused = (try? LibraryLayout.importLibrary(try JSONSerialization.data(withJSONObject: workspace), into: target)) == nil
            check(refused && !files.fileExists(atPath: target.path), "a folder permission hidden deeper in a Project stops the move instead of travelling with it")

            projects = (try JSONSerialization.jsonObject(with: original) as? [String: Any])?["projects"] as? [[String: Any]] ?? []
            projects[0]["folders"] = [["id": "F1", "bookmark": "BBBB"]]
            projects[0]["accessVerifications"] = ["claude:F1": ["folder": ["id": "F1", "bookmark": "CCCC"]]]
            workspace = try JSONSerialization.jsonObject(with: original) as? [String: Any] ?? [:]
            workspace["projects"] = projects
            let real = base.appendingPathComponent("RealShape")
            let realData = try JSONSerialization.data(withJSONObject: workspace)
            try LibraryLayout.importLibrary(realData, into: real)
            let p1 = try LibraryDatabase(url: LibraryLayout.projectDatabaseURL(real, "P1")).exportWorkspace(media: LibraryLayout.projectMedia(real, "P1"))
            let p1Text = String(decoding: try JSONSerialization.data(withJSONObject: p1["project"] as? [String: Any] ?? [String: Any]()), as: UTF8.self)
            let realMatches = try LibraryLayout.matches(original: realData, root: real)
            check(!p1Text.contains("bookmark") && realMatches,
                  "folder permissions nested inside the machine-only fields stay in the app database and round-trip exactly")
        }

        // Migration gates (Eve): a Project's database refuses other Projects' conversations, and
        // portable Projects never carry folder permissions or sign-ins.
        do {
            let p1 = try LibraryDatabase(url: LibraryLayout.projectDatabaseURL(root, "P1"))
            let otherProject = (try? p1.saveConversation(["id": "CX", "title": "Wrong", "projectID": "P2"], position: 9)) == nil
            let noProject = (try? p1.saveConversation(["id": "CY", "title": "Unlabelled"], position: 9)) == nil
            let strayMessage = (try? p1.saveMessage(["id": "MX", "text": "stray"], conversationID: "C2", seq: 0, media: LibraryLayout.projectMedia(root, "P1"))) == nil
            let nothingLanded = try p1.messages(in: "C2", media: LibraryLayout.projectMedia(root, "P1")).isEmpty
            check(otherProject && noProject && strayMessage && nothingLanded,
                  "a Project's database refuses another Project's conversations and messages")
            let ownSave = (try? p1.saveConversation(["id": "C3", "title": "Side, renamed", "projectID": "P1"], position: 2)) != nil
            check(ownSave, "a Project's own conversations still save normally")
        }
        do {
            let exported = base.appendingPathComponent("Portable-P1")
            try LibraryLayout.exportProject("P1", from: root, to: exported)
            let cleanAccepted = (try? LibraryLayout.checkPortableFolder(exported)) != nil
            let tampered = base.appendingPathComponent("Tampered-P1")
            try files.copyItem(at: exported, to: tampered)
            try LibraryDatabase(url: tampered.appendingPathComponent("Library.sqlite"))
                .exec("UPDATE conversations SET body = json_set(body, '$.identities', json('{\"refreshToken\":\"abc\"}')) WHERE id = 'C1'")
            let tamperedRefused = (try? LibraryLayout.checkPortableFolder(tampered)) == nil
            check(cleanAccepted && tamperedRefused, "a Project folder from elsewhere is refused if it carries a sign-in or folder permission")

            var workspace = try JSONSerialization.jsonObject(with: original) as? [String: Any] ?? [:]
            var projects = workspace["projects"] as? [[String: Any]] ?? []
            projects[1]["library"] = ["provider": ["apiKey": "sk-not-real"]]
            workspace["projects"] = projects
            let target = base.appendingPathComponent("SignInInside")
            let refused = (try? LibraryLayout.importLibrary(try JSONSerialization.data(withJSONObject: workspace), into: target)) == nil
            check(refused && !files.fileExists(atPath: target.path), "a sign-in stored inside a Project stops the move instead of travelling with it")
        }

        // Eve: both Projects hold a conversation with the SAME id; saves must still land only in
        // the right Project.
        do {
            let p1Media = LibraryLayout.projectMedia(root, "P1"), p2Media = LibraryLayout.projectMedia(root, "P2")
            let p1 = try LibraryDatabase(url: LibraryLayout.projectDatabaseURL(root, "P1"))
            let p2 = try LibraryDatabase(url: LibraryLayout.projectDatabaseURL(root, "P2"))
            try p2.saveConversation(["id": "C1", "title": "Descent twin", "projectID": "P2"], position: 5)
            let p1Before = try p1.messages(in: "C1", media: p1Media)
            let titleBefore = try p1.rows("SELECT title FROM conversations WHERE id = 'C1'").first?.first as? String

            let conversationRefused = (try? p1.saveConversation(["id": "C1", "title": "Descent twin", "projectID": "P2"], position: 0)) == nil
            let messageRefused = (try? p1.saveMessage(["id": "MT1", "author": "Eve", "text": "twinmessage"], conversationID: "C1", projectID: "P2", seq: 9, media: p1Media)) == nil
            try p2.saveMessage(["id": "MT1", "author": "Eve", "text": "twinmessage"], conversationID: "C1", projectID: "P2", seq: 0, media: p2Media)

            let p1After = try p1.messages(in: "C1", media: p1Media)
            let titleAfter = try p1.rows("SELECT title FROM conversations WHERE id = 'C1'").first?.first as? String
            let p1Search = try p1.search("twinmessage", limit: 5)
            let p2Has = try p2.messages(in: "C1", media: p2Media).contains { $0["id"] as? String == "MT1" }
            check(conversationRefused && messageRefused && titleAfter == titleBefore && NSArray(array: p1After).isEqual(to: p1Before) && p1Search.isEmpty && p2Has,
                  "with the same conversation id in two Projects, each save lands only in its own Project")
        }

        // Eve: a second attempt must never delete the staging folder of an attempt that is still
        // running. Simulate a live attempt by holding its lock and its hidden staging folder.
        do {
            let parent = base.appendingPathComponent("Concurrent")
            try files.createDirectory(at: parent, withIntermediateDirectories: true)
            let target = parent.appendingPathComponent("Library")
            let activeStaging = parent.appendingPathComponent(".Library.importing-STILL-RUNNING")
            try files.createDirectory(at: activeStaging, withIntermediateDirectories: true)
            try Data("in progress".utf8).write(to: activeStaging.appendingPathComponent("App.sqlite"))
            try Data().write(to: activeStaging.appendingPathComponent(".silkwire-migration-staging"))   // made by Silkwire
            let lookalike = parent.appendingPathComponent(".Library.importing-not-ours")
            try files.createDirectory(at: lookalike, withIntermediateDirectories: true)
            try Data("someone else's".utf8).write(to: lookalike.appendingPathComponent("keep.txt"))
            let lockPath = parent.appendingPathComponent(".Library.migration-lock").path
            let liveLock = open(lockPath, O_CREAT | O_RDWR, 0o600)
            _ = flock(liveLock, LOCK_EX | LOCK_NB)
            let refused = (try? LibraryLayout.importLibrary(original, into: target)) == nil
            let untouched = files.fileExists(atPath: activeStaging.appendingPathComponent("App.sqlite").path) && !files.fileExists(atPath: target.path)
            check(refused && untouched, "a second move refuses to start while another is running and leaves its work untouched")
            close(liveLock)   // the earlier attempt ends (or its app dies); its lock is released
            try LibraryLayout.importLibrary(original, into: target)
            check(try LibraryLayout.matches(original: original, root: target) && !files.fileExists(atPath: activeStaging.path),
                  "once the earlier attempt is gone, the next move clears its leftovers and finishes exactly")
            check(files.fileExists(atPath: lookalike.appendingPathComponent("keep.txt").path),
                  "a folder that only looks like a leftover, without Silkwire's marker, is never deleted")
            check(files.fileExists(atPath: lockPath), "the lock file stays in place; only the lock itself is released")
            // Two attempts back to back on the kept lock file: the second still sees the first's lock.
            let first = open(lockPath, O_RDWR), second = open(lockPath, O_RDWR)
            let firstGot = flock(first, LOCK_EX | LOCK_NB) == 0, secondGot = flock(second, LOCK_EX | LOCK_NB) == 0
            close(first); close(second)
            check(firstGot && !secondGot, "with the kept lock file, two attempts can never both hold the lock")
        }

        if let sample = ProcessInfo.processInfo.environment["SILKWIRE_LIBRARY_SAMPLE"], !sample.isEmpty {
            let data = try Data(contentsOf: URL(fileURLWithPath: sample))
            let target = base.appendingPathComponent("Sample")
            let start = Date()
            let real = try LibraryLayout.importLibrary(data, into: target)
            let seconds = Date().timeIntervalSince(start)
            let projectFolders = (try? files.contentsOfDirectory(atPath: LibraryLayout.projectsFolder(target).path)) ?? []
            print("SAMPLE: \(real.projects) Projects, \(real.conversations) conversations, \(real.messages) messages, \(real.attachments) attachments (\(real.uniqueMedia) stored); split import including exact verification \(String(format: "%.2f", seconds)) s; Project folders: \(projectFolders.count)")
            check(true, "a real library copy splits and verifies exactly")
        }

        print(failures == 0 ? "PASS: LibraryLayoutTests all checks" : "FAIL: \(failures) checks failed")
        if failures > 0 { exit(1) }
    }
}
