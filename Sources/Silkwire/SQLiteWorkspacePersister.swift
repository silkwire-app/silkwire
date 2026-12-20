import Foundation

/// Step 3b: SQLite storage behind the WorkspacePersister seam. Each save writes only what
/// SaveChangeDetector found changed, in one transaction, with every message stamped by a
/// revision so an older copy can never overwrite a newer one.
///
/// Revisions: the store's snapshot counter restarts at 1 every launch, so this persister
/// adds the highest revision already in the library. A relaunch therefore never writes
/// "older" revisions than the previous session did.
final class SQLiteWorkspacePersister: WorkspacePersister, @unchecked Sendable {
    struct Failure: Error, CustomStringConvertible { let description: String }
    let database: LibraryDatabase
    let media: LibraryMedia
    private let detector = SaveChangeDetector(pictureReferences: true)
    private let revisionBase: Int
    /// Pictures the app holds as Media references are saved as those references, never
    /// re-read from disk to be saved again (pictures-lazy-1).
    private let encoder: JSONEncoder = { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; e.userInfo[.attachmentReferences] = true; return e }()
    /// Copies whose revision the database refused (should never happen with one serial writer).
    private(set) var refusedMessageIDs: [UUID] = []

    init(database: LibraryDatabase, media: LibraryMedia) throws {
        self.database = database
        self.media = media
        self.revisionBase = try database.highestMessageRevision()
    }

    /// Reads the saved workspace and makes it the baseline, so the first save after launch
    /// writes only what changed since. nil when the library holds no workspace yet.
    /// Pictures come back as references into Media (each checked to be present at its saved
    /// size); their bytes are read only when shown, opened, sent or exported (pictures-lazy-1).
    func load() throws -> ConversationWorkspace? { try load(normalizeDrafts: true) }

    func load(normalizeDrafts: Bool) throws -> ConversationWorkspace? {
        guard try database.meta("workspace") != nil else { return nil }
        if normalizeDrafts { try database.externalizeDraftAttachments(media: media) }
        let object = try database.exportWorkspace(media: media, pictures: .references)
        let data = try JSONSerialization.data(withJSONObject: object)
        let decoder = JSONDecoder(); decoder.userInfo[.attachmentMedia] = media
        let workspace = try decoder.decode(ConversationWorkspace.self, from: data)
        detector.markWritten(try detector.changes(in: workspace))
        return workspace
    }

    func persist(_ workspace: ConversationWorkspace, revision: UInt64) throws {
        try workspace.validate()
        var changes = try detector.changes(in: workspace)
        guard !changes.isEmpty else { return }
        let saveRevision = revisionBase + max(1, Int(clamping: revision))
        var positions: [UUID: Int] = [:], projects: [UUID: String] = [:]
        for (index, room) in workspace.conversations.enumerated() {
            positions[room.id] = index
            projects[room.id] = room.projectID?.uuidString ?? ""
        }
        var refused: Set<UUID> = []
        var keptRooms: Set<UUID> = []
        var relocations: [(UUID, UUID, Int)] = []
        try database.transaction {
            // The saved room order before this save, used to place any room a stale
            // deletion has to keep (outside Codex, c430397 review).
            let previousOrder = try database.conversationOrder()
            if let data = changes.workspace { try database.setMeta("workspace", try JSONSerialization.jsonObject(with: data)) }
            // Rooms and their details first, so moved messages have somewhere to land.
            for (id, data) in changes.rooms {
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure(description: "Room \(id) could not be prepared for saving.") }
                try database.saveConversation(object, position: positions[id] ?? 0, media: media)
            }
            // Messages BEFORE any deletion: a deleted room's cascade must never remove a newer
            // message before its revision is checked (outside Codex, 8029973 review).
            for change in changes.messages {
                guard let object = try JSONSerialization.jsonObject(with: encoder.encode(change.message)) as? [String: Any] else { throw Failure(description: "Message \(change.message.id) could not be prepared for saving.") }
                let accepted = try database.saveMessage(object, conversationID: change.conversationID.uuidString, projectID: projects[change.conversationID] ?? "", seq: change.position, revision: saveRevision, media: media)
                if !accepted {
                    refused.insert(change.message.id)
                    // The newer content stays, but if its old room is being deleted the row moves
                    // to where this snapshot puts it, so the deletion cannot cascade over it.
                    if let home = try database.savedConversation(ofMessage: change.message.id.uuidString),
                       changes.removedRooms.contains(where: { $0.uuidString == home }) {
                        try database.relocateMessage(change.message.id.uuidString, to: change.conversationID.uuidString, seq: change.position)
                        relocations.append((change.message.id, change.conversationID, change.position))
                    }
                }
            }
            // A stale snapshot never deletes a newer message.
            for removal in changes.removedMessages {
                let id = removal.messageID.uuidString
                if let saved = try database.savedRevision(of: id), saved > saveRevision { refused.insert(removal.messageID); continue }
                try database.deleteMessage(id)
            }
            // A room still holding a message newer than this snapshot is kept: deleting it would
            // cascade over that newer message (e.g. a refused move out of it). The deletion is
            // left unconfirmed, so a later, newer snapshot retries it.
            for id in changes.removedRooms {
                if try database.messageRevisions(inConversation: id.uuidString).contains(where: { $0.revision > saveRevision }) {
                    keptRooms.insert(id); continue
                }
                try database.deleteConversation(id.uuidString)
            }
            // Positions are normalised across every committed room, including a kept one,
            // so no two rooms share a position and reloads keep a stable order.
            // Also after any room save or removal: a room's own save writes its snapshot index,
            // and a completed earlier-refused deletion leaves a gap, so positions are rewritten
            // for every committed room whenever the set or any room changes (outside Codex, 71928f5).
            if changes.roomOrder != nil || !keptRooms.isEmpty || !changes.removedRooms.isEmpty || !changes.rooms.isEmpty {
                var order = workspace.conversations.map { $0.id.uuidString }
                for kept in keptRooms.map(\.uuidString) where !order.contains(kept) {
                    var insertAt = order.count
                    if let was = previousOrder.firstIndex(of: kept) {
                        for follower in previousOrder[(was + 1)...] {
                            if let index = order.firstIndex(of: follower) { insertAt = index; break }
                        }
                    }
                    order.insert(kept, at: insertAt)
                }
                try database.setConversationPositions(order)
            }
        }
        if !keptRooms.isEmpty { changes.removedRooms.removeAll { keptRooms.contains($0) } }
        // A refused copy was not written, so it must not become the baseline.
        if !refused.isEmpty {
            refusedMessageIDs.append(contentsOf: refused)
            changes.messages.removeAll { refused.contains($0.message.id) }
            changes.removedMessages.removeAll { refused.contains($0.messageID) }
        }
        detector.markWritten(changes)
        // A refused copy whose newer row was relocated: the baseline must match where the
        // row really is now, or a later save restoring the old room is skipped (outside Codex).
        for (id, room, position) in relocations { detector.recordRelocation(of: id, to: room, position: position) }
    }
}
