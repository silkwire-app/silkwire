import Foundation

@MainActor private final class MigrationReviewTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { throw nativeFailure("Review must not connect") }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("Review must not send") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic only") }
}
@main struct OneOnOneMigrationReviewTests {
    @MainActor static func main() async throws {
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) { checks += 1; if !value { failures += 1 }; print((value ? "PASS: " : "FAIL: ") + label) }
        func bytes(_ room: Conversation) throws -> Data { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; return try e.encode(room) }
        var project = Project(); project.name = "Review"; project.participants = ["eve", "claude", "codex"]
        func room(_ title: String, _ recipient: String, flag: String? = nil) -> Conversation {
            var r = Conversation(); r.projectID = project.id; r.title = title; r.recipient = recipient; r.focusedAgent = flag
            r.draft = "unsent draft"; r.messages = [Message(author: "Jason", text: "retained history", state: "sent")]
            return r
        }
        var original = [room("Custom title · one on one", "codex"), room("Eve · one on one", "eve"),
            room("Ordinary team room", "claude"), room("Group · one on one", "eve,claude"),
            room("Existing · one on one", "codex", flag: "claude"), room("Unknown · one on one", "unknown"),
            room("Near match · one on one extra", "eve"), room("Team · one on one", "team")]
        original[1].archived = true
        var expected = original; expected[0].focusedAgent = "codex"; expected[1].focusedAgent = "eve"
        var repaired = original
        check(ConversationStore.restoreOneOnOneFlags(&repaired) == 2, "helper repairs exactly the two matching unflagged rooms")
        for i in original.indices { check(try bytes(repaired[i]) == bytes(expected[i]), "helper preserves all unrelated fields and excluded room \(i)") }
        check(ConversationStore.restoreOneOnOneFlags(&repaired) == 0, "second helper call makes no repairs")
        for sql in [false, true] {
            let label = sql ? "SQLite" : "JSON"
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("MigrationReview-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            var workspace = ConversationWorkspace(activeID: original[0].id, conversations: original, projects: [project]); workspace.environment = "staging"
            try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
            let env = WorkspaceEnvironment(staging: true, library: root)
            for opening in 1...2 {
                var store: ConversationStore? = ConversationStore(directory: root, transportFactory: { _, _ in MigrationReviewTransport() }, environment: env, workspaceSandbox: env, sqlite: sql)
                check(store?.storageError == nil, "\(label) open \(opening) loads without storage error")
                for i in original.indices {
                    if let saved = store?.savedConversation(original[i].id) {
                        check(try bytes(saved) == bytes(expected[i]), "\(label) open \(opening) persists exactly the expected room \(i)")
                    } else { check(false, "saved room missing") }
                }
                check(store?.conversation.focusedAgent == "codex" && store?.roomParticipants == ["codex"], "\(label) active repaired room has only its teammate")
                store?.completionHandler = nil; store?.shutdown()
                if let s = store { _ = await s.saveDurably() }
                weak var old = store; store = nil
                for _ in 0..<300 { if old == nil { break }; try? await Task.sleep(for: .milliseconds(10)) }
                check(old == nil, "\(label) store releases before reopening")
            }
        }
        print("OneOnOneMigrationReviewTests: \(checks) checks, \(failures) failures")
        if failures != 0 { exit(1) }
    }
}
