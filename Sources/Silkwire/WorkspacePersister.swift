import Foundation

/// The one seam between ConversationStore and storage. Every save path (save(),
/// saveDurably(), the coalesced background save) hands its snapshot here, on the
/// store's serial persistence queue, in the order the snapshots were taken.
///
/// Step 3a keeps today's behaviour exactly: JSONWorkspacePersister writes the whole
/// workspace.json as before. The SQLite persister (step 3b) plugs into the same seam,
/// so the store's save rules (Send waits for durability, one serial queue, failure
/// fence) do not change when the storage does.
protocol WorkspacePersister: AnyObject, Sendable {
    /// `revision` increases with every snapshot the store takes. Called only on the
    /// persistence queue; throwing leaves the store's failure fence in charge.
    func persist(_ workspace: ConversationWorkspace, revision: UInt64) throws
}

/// JSON fallback: write the workspace atomically; unsent attachment bytes live in Media.
final class JSONWorkspacePersister: WorkspacePersister, @unchecked Sendable {
    let target: URL
    let writer: @Sendable (Data, URL) throws -> Void
    init(target: URL, writer: @escaping @Sendable (Data, URL) throws -> Void) {
        self.target = target
        self.writer = writer
    }
    static func media(for target: URL) -> FolderMedia {
        FolderMedia(directory: target.deletingLastPathComponent().appendingPathComponent("Media", isDirectory: true))
    }
    static func load(from target: URL) throws -> ConversationWorkspace {
        try decode(Data(contentsOf: target), media: media(for: target))
    }
    static func decode(_ data: Data, media: LibraryMedia, projectID: UUID? = nil) throws -> ConversationWorkspace {
        guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw LibraryDatabase.Failure("The library file is unreadable.") }
        if let projectID {
            // Scoped diagnostic exports must choose their Project before loading any
            // media. A missing blob in another Project is neither read nor exported.
            let projects = (root["projects"] as? [[String: Any]] ?? []).filter { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) == projectID }
            let rooms = (root["conversations"] as? [[String: Any]] ?? []).filter { ($0["projectID"] as? String).flatMap(UUID.init(uuidString:)) == projectID }
            guard projects.count == 1, let first = rooms.first else {
                throw nativeFailure("Diagnostic copy refused: the currently authorized Project has no saved \(AppEdition.stagingWord)snapshot.")
            }
            root["projects"] = projects; root["conversations"] = rooms
            let active = (root["activeID"] as? String).flatMap(UUID.init(uuidString:))
            if !rooms.contains(where: { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) == active }) { root["activeID"] = first["id"] }
        }
        if root["version"] as? Int == 6 {
            guard root["draftMediaVersion"] as? Int == 1, let version = root["modelVersion"] as? Int,
                  (1...5).contains(version), let rooms = root["conversations"] as? [[String: Any]] else {
                throw LibraryDatabase.Failure("This JSON media format is unsupported or damaged.")
            }
            root["conversations"] = try rooms.map { try DraftAttachmentStorage.restore($0, media: media) }
            root["version"] = version
            root.removeValue(forKey: "draftMediaVersion"); root.removeValue(forKey: "modelVersion")
        }
        let workspace = try JSONDecoder().decode(ConversationWorkspace.self, from: JSONSerialization.data(withJSONObject: root))
        try workspace.validate()
        return workspace
    }
    func persist(_ workspace: ConversationWorkspace, revision: UInt64) throws {
        let target = target, writer = writer
        let externalized = workspace.conversations.contains { !$0.draftAttachments.isEmpty || !($0.queuedAttachments ?? []).isEmpty }
        try PerformanceSignposts.persist(validate: { try workspace.validate() }, encode: {
            let data = try JSONEncoder().encode(workspace)
            guard externalized else { return data }
            guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rooms = root["conversations"] as? [[String: Any]] else { throw LibraryDatabase.Failure("The library file is unreadable.") }
            root["conversations"] = try rooms.map { try DraftAttachmentStorage.store($0, media: Self.media(for: target)) }
            // Older apps fail closed on the external-media format instead of treating a
            // missing payload as an empty attachment. Portable model JSON stays unchanged.
            root["version"] = 6; root["draftMediaVersion"] = 1; root["modelVersion"] = workspace.version
            return try JSONSerialization.data(withJSONObject: root)
        }, write: {
            try writer($0, target)
            if externalized { try FolderMedia.fullSync(target); try FolderMedia.fullSync(target.deletingLastPathComponent()) }
        })
    }
}
