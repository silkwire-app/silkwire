import Foundation
import AppKit

@MainActor final class HonestTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var sends = 0
    func connect(_ previous: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { let id = previous ?? ProviderIdentity(id: UUID().uuidString); identity = id; return id }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { sends += 1 }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic") }
}

@main struct HonestStatusTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        var checks = 0, failures = 0
        func check(_ ok: Bool, _ label: String) { checks += 1; failures += ok ? 0 : 1; print((ok ? "PASS " : "FAIL ") + label) }
        func wait(_ predicate: () -> Bool) async throws {
            let end = Date().addingTimeInterval(10)
            while !predicate() { guard Date() < end else { throw nativeFailure("Synthetic fixture timeout") }; try await Task.sleep(for: .milliseconds(10)) }
        }
        let secret = "FAKE_SECRET_never_display_123"
        let payload: [String: Any] = ["error": ["category": "misalignmentPolicyViolation", "message": "blocked by our safety systems: potentially unintended activity " + secret, "token": secret, "request": secret, "guidance": "Please rephrase your request."]]
        let refusal = ProviderTurnFailure.parse(payload, provider: "OpenAI")
        check(refusal.kind == .refusal && refusal.reason == "potentially unintended activity", "recognized reason/category")
        check(refusal.summary.contains("Please rephrase"), "recognized provider guidance")
        check(!String(decoding: try JSONEncoder().encode(refusal), as: UTF8.self).contains(secret), "fake secret excluded from all persisted/UI fields")
        let unknown = ProviderTurnFailure.parse(["error": ["category": secret, "message": secret]], provider: "OpenAI")
        check(unknown.kind == .unknown && !unknown.details.contains(secret), "unknown sanitized Details")
        for provider in ["OpenAI", "Anthropic", "xAI", "OpenClaw"] { check(ProviderTurnFailure.parse(payload, provider: provider).kind == .refusal, provider + " common refusal classification") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("honest-status-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for scenario in ["refusal", "remove", "unknown", "transport"] {
            let dir = root.appendingPathComponent(scenario); try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var project = Project(); project.name = "Synthetic observatory"
            var room = Conversation(); room.projectID = project.id
            var other = Conversation(); other.projectID = project.id; other.title = "Second room"
            var otherReply = Message(author: "Claude", text: "Independent unread reply", state: "completed"); otherReply.unread = true; other.messages = [otherReply]; other.unread = true
            var prefs = WorkspacePreferences(); prefs.completionChime = false
            try JSONEncoder().encode(ConversationWorkspace(activeID: room.id, conversations: [room, other], projects: [project], preferences: prefs)).write(to: dir.appendingPathComponent("workspace.json"))
            var transports: [String: HonestTransport] = [:]
            let store = ConversationStore(directory: dir, transportFactory: { agent, _ in let t = HonestTransport(); transports[agent] = t; return t }, workspaceSandbox: WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("sandbox")))
            await store.start(); try await wait { !store.connecting && store.seats["codex"]?.state == "connected" }
            store.conversation.recipient = "codex"; store.conversation.draft = "Synthetic request"; store.send()
            try await wait { transports["codex"]?.sends == 1 }
            let t = transports["codex"]!
            t.eventHandler?(.delta("Received partial text"))
            try await wait { store.conversation.messages.last?.text == "Received partial text" }
            if scenario == "transport" { t.eventHandler?(.disconnected(message: "Synthetic transport dropped", uncertain: true)) }
            else {
                var p = payload
                if scenario == "remove" { p["remove_content"] = true }
                t.eventHandler?(.providerFailure(scenario == "unknown" ? unknown : ProviderTurnFailure.parse(p, provider: "OpenAI")))
            }
            try await wait { !store.busy }
            let reply = store.conversation.messages.last!
            check(reply.text == (scenario == "remove" ? "" : "Received partial text"), scenario + " received partial retention/removal")
            check(t.sends == 1, scenario + " no automatic resend")
            let state = scenario == "transport" ? "disconnected" : "connected"
            check(store.seats["codex"]?.state == state, scenario + " honest connection state")
            if scenario != "transport" { check(try reply.providerFailure != nil && !String(decoding: JSONEncoder().encode(reply), as: UTF8.self).contains(secret), scenario + " sanitized persisted reply") }
            check(store.conversation.unread && store.sidebarRoomActivity(store.conversation).steady.light == .unread, scenario + " unread resting light with sound muted")
            let newest = reply.id
            store.replyBecameVisible(in: room.id, newest: newest, focused: false, appActive: true, newestVisible: true)
            check(store.conversation.unread, "open unfocused remains unread")
            store.replyBecameVisible(in: room.id, newest: newest, focused: true, appActive: true, newestVisible: false)
            check(store.conversation.unread, "focused scrolled above remains unread")
            store.replyBecameVisible(in: room.id, newest: UUID(), focused: true, appActive: true, newestVisible: true)
            check(store.conversation.unread, "stale measurement cannot clear new reply")
            store.replyBecameVisible(in: room.id, newest: newest, focused: true, appActive: true, newestVisible: true)
            check(!store.conversation.unread && store.unreadCount == 0, "visible newest clears owning room")
            check(store.savedConversation(other.id)?.unread == true, "closed second room stays independently unread")
            store.shutdown()
        }
        print("HonestStatusTests: \(checks) checks, \(failures) failures"); if failures > 0 { exit(1) }
    }
}
