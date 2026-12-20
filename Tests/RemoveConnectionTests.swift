import Foundation

/// Codex's review of stage 2b: Remove must be all or nothing. If either save fails, the rooms
/// and the connection list stay as they were, in memory and on disk, also after reopening.
@MainActor private final class RCTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ previous: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { identity = previous ?? ProviderIdentity(id: UUID().uuidString, started: false); return identity! }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {}
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic only") }
}

/// Lets the first save through to disk, then fails every later one.
private final class OnceThenFailPersister: WorkspacePersister, @unchecked Sendable {
    let real: JSONWorkspacePersister
    var calls = 0
    init(_ file: URL) { real = JSONWorkspacePersister(target: file, writer: { try $0.write(to: $1, options: .atomic) }) }
    func persist(_ workspace: ConversationWorkspace, revision: UInt64) throws {
        calls += 1
        guard calls == 1 else { throw nativeFailure("Synthetic second save failure") }
        try real.persist(workspace, revision: revision)
    }
}

private final class FailingPersister: WorkspacePersister, @unchecked Sendable {
    func persist(_ workspace: ConversationWorkspace, revision: UInt64) throws { throw nativeFailure("Synthetic save failure") }
}

@main struct RemoveConnectionTests {
    @MainActor static func main() async throws {
        var checks = 0, failures = 0
        func check(_ condition: Bool, _ name: String) {
            checks += 1
            if condition { print("PASS " + name) } else { failures += 1; print("FAIL " + name) }
        }
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("remove-connection-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root); RemoteOpenClawCatalog.records = [] }
        let env = WorkspaceEnvironment(staging: true, library: root)
        func open() -> ConversationStore { ConversationStore(directory: root, transportFactory: { _, _ in RCTransport() }, environment: env, workspaceSandbox: env) }
        let catalogURL = root.appendingPathComponent("remote-openclaw-connections.json")
        func savedRoom(_ id: UUID) throws -> Conversation? {
            try JSONDecoder().decode(ConversationWorkspace.self, from: Data(contentsOf: root.appendingPathComponent("workspace.json"))).conversations.first { $0.id == id }
        }
        let remy = RemoteOpenClawConnection(name: "Remy", host: "", user: "", localPort: 0, privateKeyPath: "", knownHostsPath: "", personalEndpoint: "wss://remy.synthetic.ts.net/")

        var store: ConversationStore! = open()
        check(store.storageError == nil, "synthetic library opens")
        try store.addRemoteConnection(remy)
        try store.setRemoteRoomMember(remy.agent, included: true)
        store.conversation.recipient = remy.agent
        check(store.save(), "room with Remy as its recipient is saved")
        let roomID = store.conversation.id

        // 1. The connection list can't be written: nothing changes.
        let catalogBytes = try Data(contentsOf: catalogURL)
        try FileManager.default.removeItem(at: catalogURL)
        try FileManager.default.createDirectory(at: catalogURL, withIntermediateDirectories: false)
        do { try store.removeRemoteConnection(remy); check(false, "a failed connection-list write is reported") }
        catch { check(error.localizedDescription.contains("nothing was removed"), "a failed connection-list write is reported in plain words") }
        check(store.conversation.remoteParticipants == [remy.agent] && store.conversation.recipient == remy.agent, "connection-list failure: the room keeps Remy and its recipient in memory")
        check(RemoteOpenClawCatalog.records.contains { $0.id == remy.id }, "connection-list failure: Remy is still listed")
        check(try savedRoom(roomID)?.remoteParticipants == [remy.agent], "connection-list failure: the saved room still has Remy")
        try FileManager.default.removeItem(at: catalogURL)
        try catalogBytes.write(to: catalogURL)

        // Reopen the library from disk: still exactly as before.
        store.shutdown(); _ = await store.saveDurably()
        weak var previous = store
        store = nil
        for _ in 0..<300 { if previous == nil { break }; try await Task.sleep(for: .milliseconds(10)) }
        check(previous == nil, "the first store closes before reopening")
        store = open()
        if let problem = store.storageError { print("reopen storage error: " + problem) }
        check(store.storageError == nil && RemoteOpenClawCatalog.records.contains { $0.id == remy.id }, "reopened: Remy is still listed")
        check(store.savedConversation(roomID)?.remoteParticipants == [remy.agent], "reopened: the room still has Remy")

        // 2. The rooms can't be saved: nothing changes.
        if store.conversation.id != roomID { _ = store.selectConversation(roomID, reconnect: false) }
        store.persisterOverride = FailingPersister()
        do { try store.removeRemoteConnection(remy); check(false, "a failed room save is reported") }
        catch { print("room-save error: " + error.localizedDescription); check(error.localizedDescription.contains("nothing was removed"), "a failed room save is reported in plain words") }
        check(store.savedConversation(roomID)?.remoteParticipants == [remy.agent], "room-save failure: the room keeps Remy in memory")
        check(RemoteOpenClawCatalog.records.contains { $0.id == remy.id }, "room-save failure: Remy is still listed")
        let listed = try JSONDecoder().decode([RemoteOpenClawConnection].self, from: Data(contentsOf: catalogURL))
        check(listed.contains { $0.id == remy.id }, "room-save failure: the saved connection list still has Remy")
        check(try savedRoom(roomID)?.remoteParticipants == [remy.agent], "room-save failure: the saved room still has Remy")
        // 3. Double failure (Codex): the rooms save, the connection list can't be written, and
        // putting the rooms back fails too. The message must say so, and reopening must agree.
        func reopen() async throws {
            store.shutdown(); _ = await store.saveDurably()
            weak var old = store; store = nil
            for _ in 0..<300 { if old == nil { break }; try await Task.sleep(for: .milliseconds(10)) }
            store = open()
        }
        try await reopen()
        check(store.storageError == nil && store.savedConversation(roomID)?.remoteParticipants == [remy.agent], "double failure setup: reopened with Remy in the room")
        if store.conversation.id != roomID { _ = store.selectConversation(roomID, reconnect: false) }
        store.persisterOverride = OnceThenFailPersister(root.appendingPathComponent("workspace.json"))
        try FileManager.default.removeItem(at: catalogURL)
        try FileManager.default.createDirectory(at: catalogURL, withIntermediateDirectories: false)
        do { try store.removeRemoteConnection(remy); check(false, "a double failure is reported") }
        catch {
            print("double-failure error: " + error.localizedDescription)
            check(error.localizedDescription.contains("couldn't put the rooms back") && !error.localizedDescription.contains("nothing was removed"), "double failure: the message doesn't claim nothing changed")
            check(error.localizedDescription.contains("Add to this room"), "double failure: the message says how to recover")
        }
        check(RemoteOpenClawCatalog.records.contains { $0.id == remy.id }, "double failure: Remy is still listed")
        try FileManager.default.removeItem(at: catalogURL)
        try catalogBytes.write(to: catalogURL)
        check(try savedRoom(roomID)?.remoteParticipants?.contains(remy.agent) != true, "double failure: on disk the room really is missing Remy (what the message says)")
        try await reopen()
        check(RemoteOpenClawCatalog.records.contains { $0.id == remy.id }, "double failure, reopened: Remy is still listed")
        check(store.savedConversation(roomID)?.remoteParticipants?.contains(remy.agent) != true, "double failure, reopened: the room is missing Remy, as warned")
        try store.setRemoteRoomMember(remy.agent, included: true)
        check(store.roomParticipants.contains(remy.agent), "double failure: Add to this room restores Remy")
        store.shutdown()

        print("RemoveConnectionTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
        print("SUITE PASS: RemoveConnectionTests")
    }
}
