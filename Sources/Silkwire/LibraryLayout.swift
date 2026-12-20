import Foundation

/// On-disk layout Jason chose (Nov 1): the app is its own "Project" with a small, separate
/// database, and every Project is a self-contained folder.
///
///     <root>/App.sqlite                     app settings, the Project list and order, and the
///                                           machine-only part of each Project (folder grants,
///                                           access checks, trusted staging). These never travel
///                                           with a Project.
///     <root>/Projects/<id>/Library.sqlite   that Project's brief, memory, Alexandria,
///                                           participants and conversations
///     <root>/Projects/<id>/Media/           that Project's attachments, each stored once
///     <root>/Projects/_unfiled/             conversations whose Project no longer exists
///
/// Exporting a Project is copying its folder. Damage to one file never reaches the others.
/// Import is all-or-nothing: it builds into a hidden sibling folder, verifies the result
/// reproduces the original exactly, and only then renames it into place. The original
/// library file is only read.
enum LibraryLayout {
    /// Project fields tied to this Mac and its permissions; kept in the app database only.
    static let machineOnlyProjectKeys = ["folders", "accessVerifications", "trustedStaging"]
    static let unfiledFolderName = "_unfiled"

    struct Report: Equatable { var projects = 0, conversations = 0, messages = 0, attachments = 0, uniqueMedia = 0 }

    static func appURL(_ root: URL) -> URL { root.appendingPathComponent("App.sqlite") }
    static func projectsFolder(_ root: URL) -> URL { root.appendingPathComponent("Projects", isDirectory: true) }
    /// `nil` is the unfiled folder.
    static func projectFolder(_ root: URL, _ id: String?) -> URL {
        projectsFolder(root).appendingPathComponent(id.map(folderName(for:)) ?? unfiledFolderName, isDirectory: true)
    }
    static func projectDatabaseURL(_ root: URL, _ id: String?) -> URL { projectFolder(root, id).appendingPathComponent("Library.sqlite") }
    static func projectMedia(_ root: URL, _ id: String?) -> FolderMedia {
        FolderMedia(directory: projectFolder(root, id).appendingPathComponent("Media", isDirectory: true), durableRoot: root)
    }
    /// The app database holds no attachments; this folder is never written.
    private static func appMedia(_ root: URL) -> FolderMedia { FolderMedia(directory: root.appendingPathComponent("AppMedia", isDirectory: true)) }

    /// Project ids become folder names. Anything that is not plain letters, digits and dashes
    /// is replaced by a hash, so an id can never point outside the Projects folder or collide
    /// with the unfiled folder.
    static func folderName(for id: String) -> String {
        let safe = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-")
        if !id.isEmpty, id.count <= 64, id.allSatisfy({ safe.contains($0) }) { return id }
        return "p-" + String(FolderMedia.digest(Data(id.utf8)).prefix(32))
    }

    /// Keys that would carry a sign-in if they ever appeared in Project data.
    static let signInKeys: Set<String> = ["token", "accesstoken", "refreshtoken", "idtoken", "apikey", "api_key", "secret",
                                         "clientsecret", "password", "credential", "credentials", "authorization", "cookie", "cookies"]

    /// Where a folder permission (a key naming a bookmark) or a sign-in field appears in a value, if anywhere.
    static func permissionPath(in value: Any, at path: String = "") -> String? {
        if let object = value as? [String: Any] {
            for (key, child) in object {
                let here = path.isEmpty ? key : path + "/" + key
                let lowered = key.lowercased()
                if lowered.contains("bookmark") || signInKeys.contains(lowered) { return here }
                if let found = permissionPath(in: child, at: here) { return found }
            }
        } else if let list = value as? [Any] {
            for (index, child) in list.enumerated() {
                if let found = permissionPath(in: child, at: path + "[\(index)]") { return found }
            }
        }
        return nil
    }

    /// Anything in a Project database tied to this Mac or an account: folder permissions or
    /// sign-in fields in the Project's own data or in any conversation's settings.
    static func portabilityProblem(in database: LibraryDatabase) throws -> String? {
        if let workspace = try database.meta("workspace"), let path = permissionPath(in: workspace) { return path }
        for row in try database.rows("SELECT id, body FROM conversations") {
            guard let text = row[1] as? String else { continue }
            if let path = permissionPath(in: try LibraryDatabase.object(text), at: "conversation \(row[0] as? String ?? "?")") { return path }
        }
        return nil
    }

    /// Checks a Project folder arriving from elsewhere before Silkwire uses it. A portable
    /// Project carries work only; permissions and sign-ins are always granted fresh on this Mac.
    static func checkPortableFolder(_ folder: URL) throws {
        let url = folder.appendingPathComponent("Library.sqlite")
        guard FileManager.default.fileExists(atPath: url.path) else { throw LibraryDatabase.Failure("\(folder.lastPathComponent) is not a Silkwire Project folder.") }
        if let path = try portabilityProblem(in: try LibraryDatabase(url: url)) {
            throw LibraryDatabase.Failure("\(folder.lastPathComponent) contains a folder permission or sign-in (\(path)) and was not opened.")
        }
    }

    // MARK: Import

    /// How an imported library is laid out. `.split` is the per-Project layout above;
    /// `.single` keeps everything in one database (Jason's Nov 8 decision: one file now,
    /// per-Project split later), with the same locked, verified, durable publication.
    enum Shape { case split, single }
    static func singleDatabaseURL(_ root: URL) -> URL { root.appendingPathComponent("Library.sqlite") }
    static func singleMedia(_ root: URL) -> FolderMedia { FolderMedia(directory: root.appendingPathComponent("Media", isDirectory: true)) }

    @discardableResult
    static func importLibrary(_ data: Data, into root: URL, durableBase: URL? = nil, shape: Shape = .split) throws -> Report {
        guard let workspace = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LibraryDatabase.Failure("The library file is not a JSON object.")
        }
        let files = FileManager.default
        // A library under the real name is final unless it still carries the move's marker,
        // which means an earlier move stopped after its rename (finished below).
        guard !files.fileExists(atPath: root.path)
              || files.fileExists(atPath: root.appendingPathComponent(".silkwire-migration-staging").path) else {
            throw LibraryDatabase.Failure("A library already exists at \(root.lastPathComponent); nothing was changed.")
        }
        // Create any missing folders above the library durably, so their entries reach the disk
        // before anything is published inside them.
        // Every attempt re-flushes the whole chain above the library, up to `durableBase` (or the
        // volume root), so a folder left unconfirmed by an earlier failed attempt is always retried.
        try FolderMedia.createDurably(root.deletingLastPathComponent(), through: durableBase ?? URL(fileURLWithPath: "/"))
        // Only one move of a given library may run at a time. The lock is released when this
        // move ends, and macOS releases it automatically if the app crashes, so a lock held by
        // a dead attempt never blocks the next one.
        let lockURL = root.deletingLastPathComponent().appendingPathComponent(".\(root.lastPathComponent).migration-lock")
        let lock = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard lock >= 0 else { throw LibraryDatabase.Failure("Could not prepare the library move; nothing was changed.") }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            close(lock)   // the other attempt keeps its lock file; nothing of it is touched
            throw LibraryDatabase.Failure("Another move of this library is already running; nothing was changed.")
        }
        // The lock file stays in place; only the lock is released. Deleting the file could let a
        // later attempt lock a fresh file while another still holds the old one.
        defer { flock(lock, LOCK_UN); close(lock) }
        let marker = ".silkwire-migration-staging"
        let parent = root.deletingLastPathComponent()
        // A move that stopped after its rename leaves the verified library under the real name,
        // still marked. Finish it: check it again against the original, then publish it the same
        // durable way. A marked library that no longer matches is left untouched and reported.
        if files.fileExists(atPath: root.appendingPathComponent(marker).path) {
            guard try matches(original: workspace, root: root, shape: shape) else {
                throw LibraryDatabase.Failure("An unfinished library move at \(root.lastPathComponent) does not match this library; nothing was changed.")
            }
            try finishPublication(root: root, parent: parent, marker: marker)
            // Report what the finished library holds, not zero, so a completed move never
            // looks like an empty one.
            return expectedReport(workspace, shape: shape)
        }
        guard !files.fileExists(atPath: root.path) else {
            throw LibraryDatabase.Failure("A library already exists at \(root.lastPathComponent); nothing was changed.")
        }
        // Holding the lock means no other attempt is alive, so any hidden staging folder left
        // by an interrupted move (crash, power loss) is safe to clear.
        // A move that was interrupted before (crash, power loss) leaves only a hidden staging
        // folder, never a half-built library under the real name. Clear those leftovers first.
        let leftoverPrefix = ".\(root.lastPathComponent).importing-"
        // Only folders Silkwire itself created (they carry a marker file) are removed; anything
        // else that merely has a similar name is left alone.
        for name in (try? files.contentsOfDirectory(atPath: root.deletingLastPathComponent().path)) ?? [] where name.hasPrefix(leftoverPrefix) {
            let candidate = root.deletingLastPathComponent().appendingPathComponent(name)
            if files.fileExists(atPath: candidate.appendingPathComponent(marker).path) { try? files.removeItem(at: candidate) }
        }
        let staging = root.deletingLastPathComponent()
            .appendingPathComponent(leftoverPrefix + UUID().uuidString, isDirectory: true)
        do {
            try files.createDirectory(at: staging, withIntermediateDirectories: true)
            try Data().write(to: staging.appendingPathComponent(marker))
            let report = shape == .split ? try build(workspace, at: staging) : try buildSingle(workspace, at: staging)
            guard try matches(original: workspace, root: staging, shape: shape) else {
                throw LibraryDatabase.Failure("The new library did not match the original; nothing was changed.")
            }
            // Verified. The marker stays through publication. A failure or crash before the
            // rename leaves a marked hidden folder (cleared on retry); any failure after it
            // leaves a marked library under the real name (finished on retry).
            try syncFolders(in: staging)
            try files.moveItem(at: staging, to: root)
            try finishPublication(root: root, parent: parent, marker: marker)
            return report
        } catch {
            try? files.removeItem(at: staging)
            throw error
        }
    }

    private static func buildSingle(_ workspace: [String: Any], at root: URL) throws -> Report {
        let database = try LibraryDatabase(url: singleDatabaseURL(root))
        let part = try database.importObject(workspace, media: singleMedia(root))
        var report = Report()
        // Counted the same way as the split layout: every Project with an id.
        report.projects = (workspace["projects"] as? [[String: Any]] ?? []).filter { $0["id"] is String }.count
        report.conversations = part.conversations
        report.messages = part.messages
        report.attachments = part.attachments
        report.uniqueMedia = part.uniqueMedia
        return report
    }

    /// What a completed import of this workspace holds, counted by the same rules as a fresh
    /// import in that layout. Used when a move interrupted after its rename is finished on retry.
    /// Stored media is counted per media store: one store for `.single`, and one per Project
    /// (plus the unfiled store) for `.split`, so the same image in two Projects counts twice there.
    static func expectedReport(_ workspace: [String: Any], shape: Shape) -> Report {
        var report = Report()
        let projectIDs = Set((workspace["projects"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String })
        report.projects = (workspace["projects"] as? [[String: Any]] ?? []).filter { $0["id"] is String }.count
        var stores: [String: Set<String>] = [:]   // media store key -> distinct media digests
        for conversation in workspace["conversations"] as? [[String: Any]] ?? [] where conversation["id"] is String {
            report.conversations += 1
            let store: String
            switch shape {
            case .single: store = ""
            case .split:
                if let projectID = conversation["projectID"] as? String, projectIDs.contains(projectID) { store = "p:" + projectID } else { store = "unfiled" }
            }
            for attachment in (try? DraftAttachmentStorage.attachments(in: conversation)) ?? [] {
                report.attachments += 1
                if let encoded = attachment["data"] as? String, let bytes = Data(base64Encoded: encoded) {
                    stores[store, default: []].insert(FolderMedia.digest(bytes))
                }
            }
            for message in conversation["messages"] as? [[String: Any]] ?? [] {
                report.messages += 1
                for attachment in message["attachments"] as? [[String: Any]] ?? [] {
                    report.attachments += 1
                    if let encoded = attachment["data"] as? String, let bytes = Data(base64Encoded: encoded) {
                        stores[store, default: []].insert(FolderMedia.digest(bytes))
                    }
                }
            }
        }
        report.uniqueMedia = stores.values.reduce(0) { $0 + $1.count }
        return report
    }

    static func matches(original: [String: Any], root: URL, shape: Shape) throws -> Bool {
        switch shape {
        case .split: return try matches(original: original, root: root)
        case .single:
            guard FileManager.default.fileExists(atPath: singleDatabaseURL(root).path) else { return false }
            return NSDictionary(dictionary: original).isEqual(to: try LibraryDatabase(url: singleDatabaseURL(root)).exportWorkspace(media: singleMedia(root)))
        }
    }

    /// Flushes a folder and every folder inside it, deepest first, so each one's entries are
    /// on disk before its parent is published. Any failure stops the move; a retry flushes again.
    static func syncFolders(in folder: URL) throws {
        var folders: [URL] = [folder]
        if let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) {
            for case let url as URL in walker {
                let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if values.isDirectory == true && values.isSymbolicLink != true { folders.append(url) }
            }
        }
        for url in folders.sorted(by: { $0.pathComponents.count > $1.pathComponents.count }) {
            try FolderMedia.fullSync(url)
        }
    }

    /// Last step of a move, for a library already renamed into place and still marked.
    /// Everything, including the parent's record of the real name, is flushed while the marker
    /// still says "unfinished", so any sync failure leaves a state the next retry finishes.
    /// Only then is the marker removed; if that removal cannot be flushed, the marker is put
    /// back and the error reported, so the library is never left unmarked but unconfirmed.
    static func finishPublication(root: URL, parent: URL, marker: String) throws {
        try syncFolders(in: root)
        try FolderMedia.fullSync(parent)
        let markerURL = root.appendingPathComponent(marker)
        try FileManager.default.removeItem(at: markerURL)
        do {
            try FolderMedia.fullSync(root)
        } catch {
            try? Data().write(to: markerURL)
            throw error
        }
    }

    private static func build(_ workspace: [String: Any], at root: URL) throws -> Report {
        var app = workspace
        let hadProjects = app["projects"] != nil, hadConversations = app["conversations"] != nil
        let projects = app.removeValue(forKey: "projects") as? [[String: Any]] ?? []
        let conversations = app.removeValue(forKey: "conversations") as? [[String: Any]] ?? []

        var registry: [[String: Any]] = [], portable: [String: [String: Any]] = [:], folders = Set<String>()
        for project in projects {
            guard let id = project["id"] as? String else { throw LibraryDatabase.Failure("A Project has no id.") }
            // Mac folders usually ignore capitalization, so "Alpha" and "alpha" would share one
            // folder. Compare folder names case-insensitively and refuse instead of mixing.
            guard portable[id] == nil, folders.insert(folderName(for: id).lowercased()).inserted else {
                throw LibraryDatabase.Failure("Two Projects share the id \(id).")
            }
            var body = project, local: [String: Any] = ["id": id]
            for key in machineOnlyProjectKeys { if let value = body.removeValue(forKey: key) { local[key] = value } }
            // Folder permissions (macOS bookmarks) must only live in the machine-only fields above.
            // If one turns up anywhere else, stop rather than let it travel inside a Project.
            if let path = permissionPath(in: body) {
                throw LibraryDatabase.Failure("Project \(id) has a folder permission in an unexpected place (\(path)); nothing was changed.")
            }
            portable[id] = body
            registry.append(local)
        }

        var grouped: [String: [[String: Any]]] = [:], unfiled: [[String: Any]] = [], order: [String] = [], seen = Set<String>()
        for conversation in conversations {
            guard let id = conversation["id"] as? String, seen.insert(id).inserted else {
                throw LibraryDatabase.Failure("A conversation is missing its id or shares it with another.")
            }
            order.append(id)
            var header = conversation; header.removeValue(forKey: "messages")
            if let path = permissionPath(in: header) {
                throw LibraryDatabase.Failure("Conversation \(id) has a folder permission in an unexpected place (\(path)); nothing was changed.")
            }
            if let projectID = conversation["projectID"] as? String, portable[projectID] != nil {
                grouped[projectID, default: []].append(conversation)
            } else {
                unfiled.append(conversation)
            }
        }

        try FileManager.default.createDirectory(at: projectsFolder(root), withIntermediateDirectories: true)
        do {
            let appDatabase = try LibraryDatabase(url: appURL(root))
            try appDatabase.importObject(app, media: appMedia(root))
            let layout: [String: Any] = ["projects": registry, "unfiled": !unfiled.isEmpty, "conversationOrder": order,
                                         "hadProjects": hadProjects, "hadConversations": hadConversations]
            try appDatabase.setMeta("layout", layout)
        }

        var report = Report()
        func add(_ id: String?, _ object: [String: Any]) throws {
            let database = try LibraryDatabase(url: projectDatabaseURL(root, id))
            if let id { try database.setMeta("owner", id) }
            let part = try database.importObject(object, media: projectMedia(root, id))
            report.conversations += part.conversations
            report.messages += part.messages
            report.attachments += part.attachments
            report.uniqueMedia += part.uniqueMedia
        }
        for local in registry {
            guard let id = local["id"] as? String else { continue }
            try add(id, ["project": portable[id] ?? [:], "conversations": grouped[id] ?? []])
            report.projects += 1
        }
        if !unfiled.isEmpty { try add(nil, ["unfiled": true, "conversations": unfiled]) }
        return report
    }

    // MARK: Exporting one Project

    /// Writes a consistent copy of one Project to `destination` (a new folder), even while the
    /// app keeps saving: the database is copied as a single SQLite snapshot (VACUUM INTO), then
    /// the attachment files are copied. Attachments are written before any row refers to them
    /// and never change afterwards, so every attachment the snapshot needs is already there.
    /// Half-written temporary files are skipped. Machine-only settings are not included.
    static func exportProject(_ id: String, from root: URL, to destination: URL) throws {
        let files = FileManager.default
        let source = projectDatabaseURL(root, id)
        guard files.fileExists(atPath: source.path) else { throw LibraryDatabase.Failure("The library for Project \(id) is missing.") }
        guard !files.fileExists(atPath: destination.path) else { throw LibraryDatabase.Failure("\(destination.lastPathComponent) already exists; nothing was exported.") }
        try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Built in a hidden folder beside the destination, verified, then revealed with one rename,
        // so a half-finished or failed export never appears under the requested name.
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).exporting-\(UUID().uuidString)", isDirectory: true)
        do {
            try files.createDirectory(at: staging, withIntermediateDirectories: true)
            let snapshotURL = staging.appendingPathComponent("Library.sqlite")
            try LibraryDatabase(url: source).exec("VACUUM INTO '\(snapshotURL.path.replacingOccurrences(of: "'", with: "''"))'")
            do {
                let snapshot = try LibraryDatabase(url: snapshotURL)
                let sourceMedia = projectMedia(root, id)
                let exportedMedia = FolderMedia(directory: staging.appendingPathComponent("Media", isDirectory: true))
                // Only the attachments the snapshot refers to: leftovers from deleted messages or
                // failed saves stay behind. Each is checked against its fingerprint first, so a
                // missing or damaged attachment stops the export instead of being skipped.
                for sha in try snapshot.referencedMediaDigests() {
                    _ = try exportedMedia.store(try sourceMedia.load(sha))
                }
                // The finished copy must open on its own and read every message and attachment.
                _ = try snapshot.exportWorkspace(media: exportedMedia)
                if let path = try portabilityProblem(in: snapshot) {
                    throw LibraryDatabase.Failure("Project \(id) contains a folder permission or sign-in (\(path)); nothing was exported.")
                }
            }
            try files.moveItem(at: staging, to: destination)
        } catch {
            try? files.removeItem(at: staging)
            throw error
        }
    }

    // MARK: Export and verification

    /// Reassembles the original library: same Projects, same conversation order, attachments included.
    static func exportLibrary(from root: URL) throws -> [String: Any] {
        let files = FileManager.default
        guard files.fileExists(atPath: appURL(root).path) else { throw LibraryDatabase.Failure("The app library is missing.") }
        let appDatabase = try LibraryDatabase(url: appURL(root))
        var workspace = try appDatabase.exportWorkspace(media: appMedia(root))
        workspace.removeValue(forKey: "conversations")
        guard let layout = try appDatabase.meta("layout") as? [String: Any],
              let registry = layout["projects"] as? [[String: Any]],
              let order = layout["conversationOrder"] as? [String] else {
            throw LibraryDatabase.Failure("The app library is missing its Project list.")
        }

        var byID: [String: [String: Any]] = [:]
        func load(_ id: String?) throws -> [String: Any] {
            let url = projectDatabaseURL(root, id)
            guard files.fileExists(atPath: url.path) else {
                throw LibraryDatabase.Failure("The library for Project \(id ?? unfiledFolderName) is missing.")
            }
            let exported = try LibraryDatabase(url: url).exportWorkspace(media: projectMedia(root, id))
            for conversation in exported["conversations"] as? [[String: Any]] ?? [] {
                if let conversationID = conversation["id"] as? String { byID[conversationID] = conversation }
            }
            return exported
        }

        var projects: [[String: Any]] = []
        for local in registry {
            guard let id = local["id"] as? String else { throw LibraryDatabase.Failure("A Project in the app library has no id.") }
            var project = try load(id)["project"] as? [String: Any] ?? [:]
            for (key, value) in local where key != "id" { project[key] = value }
            projects.append(project)
        }
        if layout["unfiled"] as? Bool == true { _ = try load(nil) }

        let conversations = try order.map { id -> [String: Any] in
            guard let conversation = byID[id] else { throw LibraryDatabase.Failure("Conversation \(id) is missing.") }
            return conversation
        }
        if layout["hadProjects"] as? Bool != false { workspace["projects"] = projects }
        if layout["hadConversations"] as? Bool != false { workspace["conversations"] = conversations }
        return workspace
    }

    /// True only if the split library reproduces the original exactly.
    static func matches(original: [String: Any], root: URL) throws -> Bool {
        NSDictionary(dictionary: original).isEqual(to: try exportLibrary(from: root))
    }
    static func matches(original data: Data, root: URL) throws -> Bool {
        guard let original = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return try matches(original: original, root: root)
    }
}
