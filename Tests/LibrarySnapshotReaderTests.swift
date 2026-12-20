import Foundation

/// Read-only connection, publication selection and cross-query consistency without UI/providers.
@main struct LibrarySnapshotReaderTests {
    static var passes = 0
    static func check(_ value: Bool, _ label: String) throws {
        guard value else { throw LibraryDatabase.Failure("FAIL: " + label) }
        passes += 1; print("PASS: " + label)
    }
    final class CommitOnRead: LibraryMedia {
        let media: LibraryMedia
        var commit: (() throws -> Void)?
        init(_ media: LibraryMedia, commit: @escaping () throws -> Void) { self.media = media; self.commit = commit }
        func store(_ bytes: Data) throws -> String { throw LibraryDatabase.Failure("No snapshot writes") }
        func load(_ sha: String) throws -> Data {
            if let action = commit { commit = nil; try action() }
            return try media.load(sha)
        }
    }
    static func main() throws {
        let files = FileManager.default
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("LibrarySnapshotReaderTests-" + UUID().uuidString)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        print("FIXTURES retained: " + base.path)
        var project = Project(); project.name = "Snapshot project"
        var room = Conversation(); room.projectID = project.id; room.title = "Before commit"
        room.messages = [Message(author: "Jason", text: "BEFORE ONE", state: "completed", attachments: [Attachment(name: "one", mimeType: "text/plain", data: Data("one".utf8))]), Message(author: "Jason", text: "BEFORE TWO", state: "completed")]
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project])
        workspace.environment = "staging"
        let original = try JSONEncoder().encode(workspace)
        try original.write(to: base.appendingPathComponent("workspace.json"))
        let sqlite = base.appendingPathComponent("SQLite Library")
        try LibraryLayout.importLibrary(original, into: sqlite, durableBase: base, shape: .single)
        let url = LibraryLayout.singleDatabaseURL(sqlite), media = LibraryLayout.singleMedia(sqlite)
        let writer = try LibraryDatabase(url: url)
        let persister = try SQLiteWorkspacePersister(database: writer, media: media); _ = try persister.load()
        let reader = try LibraryDatabase(url: url, readOnly: true)
        var writeRefused = false
        do { try reader.setMeta("never-write-this", "forbidden") } catch { writeRefused = true }
        try check(writeRefused && (try writer.meta("never-write-this")) == nil, "SQLite read-only handle rejects writes")
        let committing = CommitOnRead(media) {
            workspace.conversations[0].title = "After commit"
            workspace.conversations[0].messages[0].text = "AFTER ONE"
            workspace.conversations[0].messages[1].text = "AFTER TWO"
            var added = Conversation(); added.projectID = project.id; added.title = "After-only room"
            workspace.conversations.append(added)
            try persister.persist(workspace, revision: 20)
        }
        let pinned = try reader.readSnapshot(media: committing)
        let pinnedRooms = pinned["conversations"] as! [[String: Any]]
        let pinnedMessages = pinnedRooms[0]["messages"] as! [[String: Any]]
        try check(committing.commit == nil, "real writer commits while snapshot is restoring attachment")
        try check(pinnedRooms.count == 1 && pinnedRooms[0]["title"] as? String == "Before commit" && pinnedMessages.map { $0["text"] as? String } == ["BEFORE ONE", "BEFORE TWO"], "all snapshot queries remain on one revision across concurrent commit")
        let later = try LibrarySnapshot.read(library: base)
        let laterModel = try JSONDecoder().decode(ConversationWorkspace.self, from: later.data)
        try check(later.sourceKind == "sqlite" && laterModel.conversations.count == 2 && laterModel.conversations[0].messages[1].text == "AFTER TWO", "next snapshot observes entire later revision")
        // A schema supported for reading must not be upgraded by a diagnostic connection.
        try writer.exec("PRAGMA user_version=2")
        _ = try LibrarySnapshot.read(library: base)
        try check(try writer.rows("PRAGMA user_version").first?.first as? Int == 2, "read-only snapshot performs no schema migration")
        try writer.exec("PRAGMA user_version=3")
        // Completed root broken/missing DB is not a JSON-only source.
        let absent = base.appendingPathComponent("MissingDatabase")
        try files.createDirectory(at: absent.appendingPathComponent("SQLite Library"), withIntermediateDirectories: true)
        try original.write(to: absent.appendingPathComponent("workspace.json"))
        var missingRefused = false
        do { _ = try LibrarySnapshot.read(library: absent) } catch { missingRefused = true }
        try check(missingRefused && !files.fileExists(atPath: absent.appendingPathComponent("SQLite Library/Library.sqlite").path), "missing published SQLite fails closed and creates no database")
        // SQLite isn't authoritative until its migration marker has been removed.
        let marker = sqlite.appendingPathComponent(".silkwire-migration-staging")
        try Data().write(to: marker)
        let unfinished = try LibrarySnapshot.read(library: base)
        let oldModel = try JSONDecoder().decode(ConversationWorkspace.self, from: unfinished.data)
        try check(unfinished.sourceKind == "json" && oldModel.conversations[0].title == "Before commit" && files.fileExists(atPath: marker.path), "unfinished migration uses current JSON without completing migration")
        try files.moveItem(at: marker, to: base.appendingPathComponent("retained-marker"))
        // A foreign missing blob cannot affect a selected Project copy, but a whole-library
        // seed correctly fails rather than dropping that attachment.
        var other = Project(); other.name = "Other"
        var foreign = Conversation(); foreign.projectID = other.id
        let foreignBytes = Data("foreign attachment not authorized".utf8)
        foreign.draftAttachments = [Attachment(name: "foreign", mimeType: "text/plain", data: foreignBytes)]
        workspace.projects.append(other); workspace.conversations.append(foreign)
        try persister.persist(workspace, revision: 21)
        let foreignURL = media.url(for: FolderMedia.digest(foreignBytes))
        try files.moveItem(at: foreignURL, to: base.appendingPathComponent("retained-foreign-blob"))
        let scoped = try LibrarySnapshot.read(library: base, projectID: project.id)
        let scopedModel = try JSONDecoder().decode(ConversationWorkspace.self, from: scoped.data)
        try check(scopedModel.projects.count == 1 && scopedModel.conversations.count == 2, "scoped SQLite snapshot does not read another Project's missing media")
        var fullRefused = false
        do { _ = try LibrarySnapshot.read(library: base) } catch { fullRefused = true }
        try check(fullRefused, "whole-library snapshot fails rather than omitting missing attachment")
        let link = base.appendingPathComponent("LinkedLibrary")
        try files.createSymbolicLink(at: link, withDestinationURL: absent)
        var linkRefused = false
        do { _ = try LibrarySnapshot.read(library: link) } catch { linkRefused = true }
        try check(linkRefused, "linked library source is refused")
        print("LibrarySnapshotReaderTests: \(passes) passed")
    }
}
