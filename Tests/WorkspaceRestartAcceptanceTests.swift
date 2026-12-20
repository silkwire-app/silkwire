import Foundation

// Synthetic persistence acceptance only: no providers, live library or job execution.
@main struct WorkspaceRestartAcceptanceTests {
    static var failures = 0
    static var checks = 0
    static func check(_ value: Bool, _ label: String) {
        checks += 1
        if value { print("PASS: " + label) } else { failures += 1; print("FAIL: " + label) }
    }
    static func bytes<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("WorkspaceRestartAcceptance-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("Library.sqlite")
        let media = FolderMedia(directory: root.appendingPathComponent("Media"))
        func open() throws -> SQLiteWorkspacePersister {
            try SQLiteWorkspacePersister(database: LibraryDatabase(url: url), media: media)
        }
        var project = Project(); project.name = "Synthetic restart project"
        var first = Conversation(); first.projectID = project.id; first.title = "Focused work"; first.focusedAgent = "eve"
        first.draft = "Unsent draft — keep this 🧵\nsecond line"
        first.draftAttachments = [Attachment(name: "draft.txt", mimeType: "text/plain", data: Data([0, 1, 2, 255]))]
        first.queuedText = "Queued addition, not sent"
        first.queuedAttachments = [Attachment(name: "queued.txt", mimeType: "text/plain", data: Data("queued bytes".utf8))]
        first.messages = [Message(author: "Jason", text: "Synthetic prompt", state: "completed")]
        var job = BackgroundJobCard(id: UUID(), agent: "eve", title: "Synthetic test job", originRequestID: "fixture-request", work: "{}", workspaceID: UUID())
        job.phase = .stopping; job.revision = 7; job.stopRequested = true; job.stopRecorded = true
        job.physicalChecked = true; job.physicalHold = "fixture-held-operation"; job.progress = "Waiting for host evidence"
        first.backgroundJobs = [job]
        var second = Conversation(); second.projectID = project.id; second.title = "Other room"; second.draft = "Different draft"
        var expected = ConversationWorkspace(activeID: second.id, conversations: [second, first], projects: [project])
        expected.preferences.reduceMotion = true; expected.preferences.completionChime = false
        expected.preferences.sidebarVisible = false; expected.preferences.readFirst = false
        do { let writer = try open(); try writer.persist(expected, revision: 1) }
        let reader = try open()
        guard var actual = try reader.load() else { throw NSError(domain: "RestartAcceptance", code: 1) }
        check(actual.conversations.map(\.id) == expected.conversations.map(\.id), "room order survives a fresh persister")
        check(actual.activeID == second.id, "active room survives")
        check(actual.preferences == expected.preferences, "nondefault workspace settings survive")
        let saved = actual.conversations.first { $0.id == first.id }
        check(saved?.draft == first.draft, "Unicode multiline unsent draft survives")
        check(saved?.draftAttachments == first.draftAttachments, "draft attachment identity and exact bytes survive")
        check(saved?.queuedText == first.queuedText && saved?.queuedAttachments == first.queuedAttachments, "queued addition stays distinct from draft")
        check(saved?.focusedAgent == "eve", "focused-room owner survives")
        check(saved?.backgroundJobs == first.backgroundJobs, "job identity, stop intent and physical hold survive exactly")
        check(saved?.backgroundJobs?.first?.stateLabel == "Stopping…", "reopen does not turn a held stopping job into stopped")
        check(try bytes(actual) == bytes(expected), "complete saved workspace matches expected fixture")
        // Save only non-message changes after counter reset; unchanged messages must not hide them.
        actual.conversations[1].draft = "Edited after reopening"
        actual.conversations[1].draftAttachments = []
        actual.conversations[1].queuedText = nil; actual.conversations[1].queuedAttachments = nil
        actual.conversations[1].backgroundJobs?[0].phase = .needsReview
        actual.conversations[1].backgroundJobs?[0].physicalHold = nil
        actual.conversations[1].backgroundJobs?[0].resultAcknowledged = true
        actual.preferences.reduceMotion = false
        actual.conversations.swapAt(0, 1); actual.activeID = first.id
        try reader.persist(actual, revision: 1)
        let reopened = try open()
        guard let final = try reopened.load() else { throw NSError(domain: "RestartAcceptance", code: 2) }
        check(try bytes(final) == bytes(actual), "non-message edits after restart all persist with reset snapshot counter")
        check(final.conversations[0].draftAttachments.isEmpty, "removed draft attachment does not resurrect")
        check(final.conversations[0].queuedText == nil && final.conversations[0].queuedAttachments == nil, "consumed queue remains cleared")
        check(final.conversations[0].backgroundJobs?.first?.resultAcknowledged == true, "job acknowledgement survives another reopen")
        check(final.conversations[0].backgroundJobs?.first?.stateLabel == "Stopped · needs review", "terminal evidence remains distinct from success")
        check(final.conversations[1].draft == second.draft, "editing focused room leaves other room draft unchanged")
        print("WorkspaceRestartAcceptanceTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
