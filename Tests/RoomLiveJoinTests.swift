import Foundation
import AppKit

/// Fake teammate that counts connections and can reply slowly or fail its next send.
@MainActor private final class CountingTeammate: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    static var connects: [String: Int] = [:]
    static var closes: [String: Int] = [:]
    static var replyDelay: Duration = .milliseconds(10)
    static var failNext: Set<String> = []
    let agent: String
    init(_ agent: String) { self.agent = agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        Self.connects[agent, default: 0] += 1
        let value = saved ?? ProviderIdentity(id: "synthetic-live-" + agent); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        if Self.failNext.remove(agent) != nil { eventHandler?(.disconnected(message: "Synthetic confirmed helper loss.", uncertain: true)); throw nativeFailure("Synthetic provider failure.") }
        let delay = Self.replyDelay
        Task { @MainActor in
            try? await Task.sleep(for: delay)
            self.eventHandler?(.delta("Reply from " + self.agent))
            self.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() { Self.closes[agent, default: 0] += 1 }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic only") }
}

/// Nov 19 (Jason): adding Grok to Collaboration disconnected Eve, Claude and Codex,
/// and "Retry Eve" then reconnected the whole room. Adding a teammate must connect
/// only the newcomer, even while others are replying, and Retry must touch only the
/// teammate it names. (Eve's combined acceptance sequence, Codex's "sessions stay open".)
@main struct RoomLiveJoinTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let oldBrief = AgentBriefing.folderOverride
        defer { AgentBriefing.folderOverride = oldBrief }
        let root = try NativeTemporaryDirectory.createWorkspace()
        AgentBriefing.folderOverride = root.appendingPathComponent("AboutYou")
        let library = root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        var preferences = WorkspacePreferences(); preferences.grok.created = true; preferences.grok.name = "Grok"
        var project = Project(); project.name = "Synthetic Live Join"; project.participants = ["claude", "codex", "grok"]
        var room = Conversation(); room.projectID = project.id; room.title = "Collaboration"
        room.roomMembers = ["claude", "codex"]; room.recipient = "team"
        var solo = Conversation(); solo.projectID = project.id; solo.title = "Grok one on one"; solo.focusedAgent = "grok"
        try JSONEncoder().encode(ConversationWorkspace(activeID: room.id, conversations: [room, solo], projects: [project], preferences: preferences)).write(to: library.appendingPathComponent("workspace.json"))
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in CountingTeammate(agent) }, sqlite: false)
        var checks = 0
        func check(_ value: Bool, _ label: String) throws { guard value else { throw nativeFailure("FAIL " + label) }; checks += 1; print("PASS " + label) }
        func wait(_ label: String, _ predicate: () -> Bool) async throws {
            let end = Date().addingTimeInterval(20)
            while !predicate() { guard Date() < end else { throw nativeFailure("Timed out: " + label + "; status " + store.status) }; try await Task.sleep(for: .milliseconds(10)) }
        }
        await store.start()
        try await wait("room connects") { !store.connecting && ["claude", "codex"].allSatisfy { store.seats[$0]?.state == "connected" } }
        try check(CountingTeammate.connects == ["claude": 1, "codex": 1], "Claude and Codex connect once")

        // Claude and Codex are replying (slowly) when Jason adds Grok.
        CountingTeammate.replyDelay = .milliseconds(800)
        store.conversation.draft = "Long question for Claude and Codex"
        store.send()
        try await wait("replies start") { store.busy }
        try store.setLocalRoomMember("grok", included: true)
        try check(store.conversation.roomMembers == ["claude", "codex", "grok"], "Grok can be added while teammates are replying")
        try await wait("Grok joins") { store.seats["grok"]?.state == "connected" }
        try check(CountingTeammate.connects == ["claude": 1, "codex": 1, "grok": 1], "only Grok connects; Claude's and Codex's sessions are not reopened")
        try check(CountingTeammate.closes["claude"] == nil && CountingTeammate.closes["codex"] == nil, "Claude's and Codex's sessions are never closed")
        try await wait("replies finish") { !store.busy && store.status == "All replies received." }
        try check(store.conversation.messages.filter { ["Claude", "Codex"].contains($0.author) && $0.state == "completed" && $0.text.contains("Reply from") }.count >= 2, "the replies in progress finish normally (a conversation round may follow)")
        print("INFO status after join: " + store.status)

        // Leave a warm Grok one-on-one, then drop Grok specifically in Collaboration.
        try check(store.selectConversation(solo.id), "open the separate Grok session")
        try await wait("Grok one-on-one ready") { !store.connecting && !store.connectionsLoading && store.seats["grok"]?.state == "connected" }
        try check(store.selectConversation(room.id), "return to Collaboration")
        try await wait("Collaboration ready") { !store.connecting && store.seats["grok"]?.state == "connected" }
        try check(store.sidebarConnection(of: "grok", in: solo.id) == .connected, "the warm one-on-one is still connected")
        let beforeRetry = CountingTeammate.connects

        // Grok's next turn fails; Retry Grok reconnects only Grok.
        CountingTeammate.replyDelay = .milliseconds(10)
        CountingTeammate.failNext = ["grok"]
        store.conversation.recipient = "grok"; store.conversation.draft = "Grok, are you there?"
        store.send()
        try await wait("Grok's failure") { !store.busy && store.seats["grok"]?.state == "disconnected" }
        try check(["claude", "codex"].allSatisfy { store.seats[$0]?.state == "connected" }, "Grok's failure leaves the others connected")
        store.conversation.draft = "Still there?"
        try check(!store.canSubmit && store.sendBlockedReason == "Grok isn't connected in this room. Reconnect from their chip, or choose someone else.", "a dark Send says why: Grok isn't connected in this room")
        try check(store.openRoomState.blocked == store.sendBlockedReason, "the reason reaches the composer row")
        try check(store.sidebarConnection(of: "grok", in: room.id) == .disconnectedHere, "a dropped Collaboration seat with a warm one-on-one offers Retry")
        try check(store.sidebarConnection(of: "grok", in: solo.id) == .connected, "the same teammate is connected when the one-on-one is the room in question")
        let unsent = Attachment(name: "unsent.txt", mimeType: "text/plain", data: Data("fixture".utf8))
        store.conversation.draftAttachments = [unsent]
        store.retryTeammate("grok", in: room.id)
        try await wait("Grok recovers") { !store.connecting && store.seats["grok"]?.state == "connected" }
        var expected = beforeRetry; expected["grok", default: 0] += 1
        try check(CountingTeammate.connects == expected && store.sidebarConnection(of: "grok", in: solo.id) == .connected, "Retry connects only Grok in Collaboration")
        try check(store.conversation.draft == "Still there?" && store.conversation.draftAttachments.map(\.id) == [unsent.id], "Retry preserves the unsent text and attachment")
        store.conversation.draftAttachments = []
        store.conversation.draft = "Second try"
        store.send()
        try await wait("Grok replies") { !store.busy }
        try check(store.conversation.messages.last { $0.author == "Grok" }?.state == "completed", "Grok replies after his own retry")

        // A removal while replies are running is refused, and nothing changes.
        let codexClosesBeforeRemoval = CountingTeammate.closes["codex", default: 0]
        CountingTeammate.replyDelay = .milliseconds(800)
        store.conversation.recipient = "claude"; store.conversation.draft = "Busy for a moment"
        store.send()
        try await wait("Claude busy") { store.busy }
        var refused = false
        do { try store.setLocalRoomMember("codex", included: false) } catch { refused = true }
        try check(refused && store.conversation.roomMembers?.contains("codex") == true && store.seats["codex"]?.state == "connected" && CountingTeammate.closes["codex", default: 0] == codexClosesBeforeRemoval, "a removal refused mid-reply changes neither the roster nor Codex's connection")
        try await wait("Claude done") { !store.busy && store.status == "All replies received." }
        CountingTeammate.replyDelay = .milliseconds(10)
        // Removing an idle teammate leaves the others connected too.
        try store.setLocalRoomMember("codex", included: false)
        try check(store.seats["codex"]?.message == "Not in this room" && store.seats["codex"]?.state != "connected", "Codex shows 'Not in this room' after removal")
        try check(CountingTeammate.closes["codex", default: 0] == codexClosesBeforeRemoval + 1, "an accepted removal actually closes Codex's session in the live room")
        try check(["claude", "grok"].allSatisfy { store.seats[$0]?.state == "connected" } && CountingTeammate.connects == expected, "removing Codex reconnects nobody")
        try check(store.sidebarConnection(of: "codex", in: room.id) == .offHere, "the room labels an explicit removal Off in this room")
        try check(store.sidebarConnection(of: "codex", in: solo.id) != .offHere, "a teammate who was never in the one-on-one is not labelled Off in this room")
        store.conversation.recipient = "team"; store.conversation.draft = "Who is here?"
        try check(store.targets == ["claude", "grok"], "the room now sends to Claude and Grok")
        store.send()
        try await wait("final replies") { !store.busy && store.status == "All replies received." }
        let asked = store.conversation.messages.lastIndex { $0.author == "Jason" && $0.text == "Who is here?" } ?? 0
        let after = store.conversation.messages[asked...].filter { $0.state == "completed" }.map(\.author)
        try check(after.contains("Claude") && after.contains("Grok") && !after.contains("Codex"), "Claude and Grok reply after the membership changes; Codex is not asked")
        let slow = store.conversation.messages.first { $0.author == "Claude" && $0.state == "completed" }
        print("INFO first Claude reply took: " + (slow?.replyDurationLabel ?? "none"))
        try check((slow?.finishedAt?.timeIntervalSince(slow?.startedAt ?? .distantFuture) ?? 0) >= 0.7 && slow?.replyDurationLabel != nil, "a reply records how long its own turn took")
        try check(store.conversation.messages.filter { $0.author == "Jason" }.allSatisfy { $0.replyDurationLabel == nil }, "Jason's messages carry no reply time")
        store.disconnect()
        print("PASS: \(checks) live room-join checks")
    }
}
