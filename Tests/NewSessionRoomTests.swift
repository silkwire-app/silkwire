import Foundation
import AppKit

// "New session in this room" (Settings redesign 4, Codex review): one teammate starts a fresh
// provider session in one room.
//  1. Slow to stop: the room is busy with Eve's reply, so it refuses to disconnect Claude. When
//     the wait runs out, nothing changes: Claude's saved session stays, no note is posted, Eve
//     and the other room are untouched, and the panel gets "Couldn't restart Claude…".
//  2. State changes but never confirms (Codex, round 2): same result as the timeout.
//  3. Normal: Claude's saved session is set aside, the note is posted, and Claude reconnects
//     with no old identity. Eve's session and the other room's session are untouched.
//  4. Disconnect everywhere (Codex, round 2): Claude is connected in an idle room (beside) and
//     a busy room (Eve replying). The idle room confirms and is reported disconnected; the busy
//     room refuses and is reported still connected, with which room and why; nothing else changes.
// Synthetic transports and a fixture library under TMPDIR only; no provider is contacted.

@MainActor private final class NSTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String
    /// What each connect was handed: nil means a fresh session.
    var connects: [ProviderIdentity?] = []
    init(agent: String) { self.agent = agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        connects.append(saved)
        identity = saved ?? ProviderIdentity(id: "synthetic-\(agent)-" + UUID().uuidString.prefix(8), started: true); return identity!
    }
    // A reply that never finishes until Stop: keeps the room busy.
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {}
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: "Synthetic Stop")) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic inspection only") }
}

@main struct NewSessionRoomTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        func wait(_ label: String, _ predicate: () -> Bool) async throws {
            for _ in 0..<800 { if predicate() { return }; try await Task.sleep(for: .milliseconds(10)) }
            throw nativeFailure("Fixture timeout: " + label)
        }

        let root = try NativeTemporaryDirectory.createWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = Project(); project.name = "Synthetic Project"; project.participants = ["eve", "claude", "codex"]
        var team = Conversation(); team.title = "Team"; team.projectID = project.id; team.recipient = "team"
        var claudeOne = Conversation(); claudeOne.title = "Claude · one on one"; claudeOne.projectID = project.id; claudeOne.recipient = "claude"; claudeOne.focusedAgent = "claude"
        claudeOne.identities["claude"] = ProviderIdentity(id: "claude-one-on-one-session", started: true)
        var workspace = ConversationWorkspace(activeID: team.id, conversations: [team, claudeOne], projects: [project]); workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let environment = WorkspaceEnvironment(staging: true, library: root)
        final class Box { var made: [NSTransport] = [] }
        let box = Box()
        let store = ConversationStore(directory: root, transportFactory: { agent, _ in
            let fake = NSTransport(agent: agent); box.made.append(fake); return fake
        }, environment: environment, workspaceSandbox: environment)
        store.completionHandler = { _ in }; store.builderCompletionHandler = {}
        guard store.storageError == nil else { throw nativeFailure(store.storageError!) }
        let room = team.id
        store.connect()
        try await wait("team connected") { ["eve", "claude", "codex"].allSatisfy { store.seats[$0]?.state == "connected" } && !store.connecting }
        try await wait("identities saved") { store.conversation.identities["claude"] != nil && store.conversation.identities["eve"] != nil }
        let claudeBefore = store.conversation.identities["claude"]?.id, eveBefore = store.conversation.identities["eve"]?.id
        let codexBefore = store.conversation.identities["codex"]?.id
        func notes() -> Int { store.conversation.messages.filter { $0.author == "Silkwire" && $0.text == ConversationStore.newSessionNotice("Claude") }.count }

        // 1. Slow to stop: Eve is replying, so the room won't let Claude go yet.
        store.conversation.recipient = "eve"; store.conversation.draft = "Please take a look."
        store.send()
        try await wait("Eve replying") { store.busy && store.seats["eve"]?.active == true }
        check(store.canStartNewSession("claude", in: room), "Claude is idle and connected, so New session is offered")
        var outcome: String?? = nil
        store.startNewSession("claude", in: room, waitSteps: 5) { outcome = .some($0) }
        try await wait("New session gives up") { outcome != nil }
        check(outcome == .some(ConversationStore.newSessionFailed("Claude")), "when the old session doesn't stop in time, the panel is told: \(ConversationStore.newSessionFailed("Claude"))")
        check(store.conversation.identities["claude"]?.id == claudeBefore, "Claude's saved session in this room is kept")
        check(notes() == 0, "no 'started a new session' note is posted")
        check(store.seats["claude"]?.state == "connected", "Claude is still connected here")
        check(store.conversation.identities["eve"]?.id == eveBefore && store.conversation.identities["codex"]?.id == codexBefore, "Eve's and Codex's sessions are untouched")
        check(store.savedConversation(claudeOne.id)?.identities["claude"]?.id == "claude-one-on-one-session", "Claude's session in the other room is untouched")

        // 2. The connection changes state but never confirms it stopped.
        outcome = nil
        store.startNewSession("claude", in: room, waitSteps: 5) { outcome = .some($0) }
        store.seats["claude"]?.state = "connecting"   // changed, but never "disconnected"
        try await wait("New session gives up again") { outcome != nil }
        check(outcome == .some(ConversationStore.newSessionFailed("Claude")), "a state change that never confirms the stop: the retry message shows")
        check(store.conversation.identities["claude"]?.id == claudeBefore && notes() == 0, "and the saved session stays, with no note posted")
        check(store.conversation.identities["eve"]?.id == eveBefore && store.conversation.identities["codex"]?.id == codexBefore
              && store.savedConversation(claudeOne.id)?.identities["claude"]?.id == "claude-one-on-one-session", "and other teammates and rooms are untouched")
        store.seats["claude"]?.state = "connected"
        store.stop()
        try await wait("Eve stopped") { !store.busy && store.seats["eve"]?.active != true }

        // 2. Normal: the room is idle.
        let connectsBefore = box.made.filter { $0.agent == "claude" }.count
        outcome = nil
        store.startNewSession("claude", in: room) { outcome = .some($0) }
        try await wait("New session done") { outcome != nil }
        check(outcome == .some(nil), "with the room idle, New session goes ahead")
        check(notes() == 1, "the room gets one note that Claude started a new session")
        try await wait("Claude reconnected") { store.seats["claude"]?.state == "connected" && !store.connecting }
        let fresh = box.made.filter { $0.agent == "claude" }.dropFirst(connectsBefore)
        check(!fresh.isEmpty && fresh.allSatisfy { $0.connects.allSatisfy { $0 == nil } }, "Claude reconnects with no old identity (a fresh session)")
        check(store.conversation.identities["claude"]?.id != claudeBefore, "this room now holds Claude's new session")
        check(store.conversation.identities["eve"]?.id == eveBefore && store.conversation.identities["codex"]?.id == codexBefore, "Eve's and Codex's sessions are still untouched")
        check(store.savedConversation(claudeOne.id)?.identities["claude"]?.id == "claude-one-on-one-session", "Claude's session in the other room is still untouched")

        // 4. Disconnect everywhere: an idle room beside, and this room busy with Eve.
        store.setBackgroundRoom(true)
        store.showPanes([claudeOne.id])
        try await wait("Claude connected in the room beside") { store.roomSeat("claude", in: claudeOne.id)?.state == "connected" }
        check(Set(store.liveRooms(of: "claude").map(\.id)) == [room, claudeOne.id], "Claude is connected in both rooms")
        store.conversation.recipient = "eve"; store.conversation.draft = "One more look, please."
        store.send()
        try await wait("Eve replying again") { store.busy && store.seats["eve"]?.active == true }
        let eveIdentity = store.conversation.identities["eve"]?.id, claudeHere = store.conversation.identities["claude"]?.id
        var report: ConversationStore.DisconnectReport?
        store.disconnectEverywhere("claude", waitSteps: 10) { report = $0 }
        try await wait("Disconnect everywhere reports") { report != nil }
        check(report?.disconnected == ["Claude · one on one"], "the idle room confirms and is reported disconnected")
        check(report?.stillConnected.map(\.title) == ["Team"] && report?.stillConnected.first?.reason.contains("a reply is still running there") == true,
              "the busy room is reported still connected, naming the room and why")
        check(store.roomSeat("claude", in: claudeOne.id)?.state == "disconnected" && store.seats["claude"]?.state == "connected", "the idle room really disconnected; the busy room really didn't")
        check(store.seats["eve"]?.active == true && store.seats["codex"]?.state == "connected" && store.conversation.identities["eve"]?.id == eveIdentity
              && store.conversation.identities["claude"]?.id == claudeHere, "nothing else changed: Eve still replying, Codex connected, sessions kept")
        store.stop()
        try await wait("Eve stopped again") { !store.busy }
        store.disconnect()

        print("NewSessionRoomTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
