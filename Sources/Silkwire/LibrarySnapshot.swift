import Foundation
import Darwin

/// One read-only authority for diagnostics and library seeding. A published SQLite library
/// is authoritative even when workspace.json is present, missing, stale or damaged.
/// No ConversationStore / persister.load(): those perform migration and startup saves.
enum LibrarySnapshot {
    struct Snapshot {
        let data: Data
        let sourceKind: String
        /// JSON: exact file bytes. SQLite: canonical logical snapshot (not the main DB file,
        /// which can omit newer committed WAL records). Scoped copies hash only their scope.
        let sourceSHA256: String
    }
    static func exists(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        guard errno == ENOENT else { throw LibraryDatabase.Failure("The source library cannot be inspected.") }
        return false
    }
    static func unlinked(_ url: URL, directory: Bool = false) throws {
        let normalized = url.standardizedFileURL
        guard normalized.resolvingSymlinksInPath() == normalized else {
            throw LibraryDatabase.Failure("Library snapshots refuse linked source paths.")
        }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true, directory ? values.isDirectory == true : values.isRegularFile == true else {
            throw LibraryDatabase.Failure("A source library path has the wrong type.")
        }
    }
    /// Follows the app's publication boundary: a migration marker means SQLite has never
    /// received saves, so JSON is still current. A finished SQLite root must open or fail.
    static func read(library: URL, projectID: UUID? = nil) throws -> Snapshot {
        try Task.checkCancellation()
        try unlinked(library, directory: true)
        let root = library.appendingPathComponent("SQLite Library", isDirectory: true)
        if try exists(root) {
            try unlinked(root, directory: true)
            let marker = root.appendingPathComponent(".silkwire-migration-staging")
            if try !exists(marker) {
                let url = root.appendingPathComponent("Library.sqlite")
                try unlinked(url)
                for suffix in ["-wal", "-shm"] {
                    let sidecar = URL(fileURLWithPath: url.path + suffix)
                    if try exists(sidecar) { try unlinked(sidecar) }
                }
                let database = try LibraryDatabase(url: url, readOnly: true)
                let object = try database.readSnapshot(media: ReadOnlyMedia(directory: root.appendingPathComponent("Media")), projectID: projectID)
                let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
                return Snapshot(data: data, sourceKind: "sqlite", sourceSHA256: FolderMedia.digest(data))
            }
            try unlinked(marker)
        }
        let json = library.appendingPathComponent("workspace.json")
        try unlinked(json)
        // One descriptor survives concurrent atomic replacement of the JSON file.
        let fd = Darwin.open(json.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw LibraryDatabase.Failure("The JSON source could not be opened read-only.") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let original = try handle.readToEnd() ?? Data()
        guard var object = try JSONSerialization.jsonObject(with: original) as? [String: Any] else {
            throw LibraryDatabase.Failure("The JSON library is unreadable.")
        }
        if let projectID { object = try scoped(object, projectID: projectID) }
        if object["version"] as? Int == 6 {
            guard object["draftMediaVersion"] as? Int == 1,
                  let version = object["modelVersion"] as? Int, (1...5).contains(version),
                  let rooms = object["conversations"] as? [[String: Any]] else {
                throw LibraryDatabase.Failure("This JSON media format is unsupported or damaged.")
            }
            let media = ReadOnlyMedia(directory: library.appendingPathComponent("Media"))
            object["conversations"] = try rooms.map { try DraftAttachmentStorage.restore($0, media: media) }
            object["version"] = version
            object.removeValue(forKey: "modelVersion"); object.removeValue(forKey: "draftMediaVersion")
        }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return Snapshot(data: data, sourceKind: "json", sourceSHA256: FolderMedia.digest(original))
    }
    /// Scope before touching any foreign Project's draft/message attachments.
    static func scoped(_ object: [String: Any], projectID: UUID) throws -> [String: Any] {
        var result = object
        let projects = (object["projects"] as? [[String: Any]] ?? []).filter { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) == projectID }
        let rooms = (object["conversations"] as? [[String: Any]] ?? []).filter { ($0["projectID"] as? String).flatMap(UUID.init(uuidString:)) == projectID }
        guard projects.count == 1, let first = rooms.first else {
            throw LibraryDatabase.Failure("Diagnostic copy refused: the currently authorized Project has no saved snapshot.")
        }
        result["projects"] = projects; result["conversations"] = rooms
        let active = (result["activeID"] as? String).flatMap(UUID.init(uuidString:))
        if !rooms.contains(where: { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) == active }) { result["activeID"] = first["id"] }
        return result
    }
    struct ReadOnlyMedia: LibraryMedia {
        let directory: URL
        func store(_ data: Data) throws -> String { throw LibraryDatabase.Failure("Snapshot media is read-only.") }
        func load(_ sha256: String) throws -> Data {
            guard FolderMedia.isValidDigest(sha256) else { throw LibraryDatabase.Failure("An attachment reference is invalid.") }
            let media = FolderMedia(directory: directory)
            try LibrarySnapshot.unlinked(media.url(for: sha256))
            return try media.load(sha256)
        }
    }
}
