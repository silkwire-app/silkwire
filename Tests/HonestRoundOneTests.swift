import AppKit
import SwiftUI
import ObjectiveC.runtime

@MainActor private final class RoundTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?; var identity: ProviderIdentity?; var sends = 0
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { let id = saved ?? ProviderIdentity(id: UUID().uuidString); identity = id; return id }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { sends += 1 }
    func stop() async throws {}; func stopPrevious() async throws {}; func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic") }
}
extension NSApplication { @objc dynamic func roundOneActive() -> Bool { true } }
@main struct HonestRoundOneTests {
    static func json(_ value: [String: Any]) { print(String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self)); fflush(stdout) }
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        if CommandLine.arguments.contains("auth") { json(["loggedIn": true, "authMethod": "claude.ai", "email": "synthetic@example.invalid"]); return }
        if CommandLine.arguments.contains("-p") {
            let a = CommandLine.arguments; let i = a.firstIndex(of: "--session-id") ?? a.firstIndex(of: "--resume")!
            // Drain the whole finite request before exiting; do not race the parent write.
            _ = FileHandle.standardInput.readDataToEndOfFile()
            json(["type": "system", "subtype": "init", "session_id": a[i + 1], "tools": []])
            json(["type": "stream_event", "event": ["delta": ["type": "text_delta", "text": "Received before helper crash"]]])
            exit(42)
        }
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen protection required") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("round-one-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var failures = 0, checks = 0
        func check(_ ok: Bool, _ label: String) { checks += 1; if !ok { failures += 1 }; json(["check": label, "pass": ok]) }
        func wait(_ predicate: () -> Bool) async throws { let end = Date().addingTimeInterval(12); while !predicate() { guard Date() < end else { throw nativeFailure("Fixture timeout") }; try await Task.sleep(for: .milliseconds(10)) } }
        func fixture(_ name: String, factory: @escaping (String, String) -> NativeAgentTransport) throws -> ConversationStore {
            let dir = root.appendingPathComponent(name); try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var project = Project(); project.participants = ["claude"]; project.autoPlaceholder = false
            var room = Conversation(); room.projectID = project.id; room.roomMembers = ["claude"]; room.recipient = "claude"
            var prefs = WorkspacePreferences(); prefs.completionChime = false
            try JSONEncoder().encode(ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: prefs)).write(to: dir.appendingPathComponent("workspace.json"))
            let env = WorkspaceEnvironment(staging: true, library: dir)
            return ConversationStore(directory: dir, transportFactory: factory, environment: env, workspaceSandbox: env, sqlite: false)
        }
        // The view receives a focused reading room but no composer focus. Call its actual
        // private geometry callback through the appended same-file shim, not a copied helper.
        let reader = try fixture("reading", factory: { _, _ in RoundTransport() })
        func unread() { var reply = Message(author: "Claude", text: "Synthetic reply", state: "completed"); reply.unread = true; reader.conversation.messages = [reply]; reader.conversation.unread = true }
        func column(_ writing: Bool) -> RoomColumn { RoomColumn(store: reader, conversation: reader.conversation, state: reader.openRoomState, ui: RoomUI(), isOpen: true, isWriting: writing, width: 600, rename: {}, askActions: { _ in nil }, headerTrailing: AnyView(EmptyView()), strips: AnyView(EmptyView()), pills: RoomPaneControls.pills(store: reader, room: reader.conversation.id), closeControl: AnyView(EmptyView()), notices: AnyView(EmptyView()), field: AnyView(EmptyView()), thumbnails: AnyView(EmptyView()), controls: AnyView(EmptyView()), boxFooter: AnyView(EmptyView()), resizeGrip: AnyView(EmptyView())) }
        // Simulate application activation only; never activate the desktop test process.
        let active = class_getInstanceMethod(NSApplication.self, #selector(getter: NSApplication.isActive))!
        let fake = class_getInstanceMethod(NSApplication.self, #selector(NSApplication.roundOneActive))!
        method_exchangeImplementations(active, fake)
        unread(); column(false).roundOneMeasure(y: nil, viewport: 400)
        check(reader.conversation.unread, "opening without measured reply does not clear")
        column(false).roundOneMeasure(y: 800, viewport: 400)
        check(reader.conversation.unread, "focused reading above newest does not clear")
        column(false).roundOneMeasure(y: 200, viewport: 400, current: false)
        check(reader.conversation.unread, "stale geometry does not clear")
        column(false).roundOneMeasure(y: 200, viewport: 400)
        check(!reader.conversation.unread, "focused visible reply clears without composer focus")
        unread(); var unfocused = column(false); unfocused.readingFocused = false
        unfocused.roundOneMeasure(y: 200, viewport: 400)
        check(reader.conversation.unread, "open unfocused column does not clear")
        method_exchangeImplementations(active, fake)
        column(false).roundOneMeasure(y: 200, viewport: 400)
        check(reader.conversation.unread, "inactive application does not clear")
        reader.shutdown()
        for scenario in ["drop", "crash", "unknown", "refusal"] {
            let t = RoundTransport()
            let helperDir = root.appendingPathComponent("helper-" + scenario); try FileManager.default.createDirectory(at: helperDir, withIntermediateDirectories: true)
            let helper = NativeClaudeTransport(directory: helperDir, executable: URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path, journalFolder: helperDir.appendingPathComponent("journal"))
            let store = try fixture(scenario, factory: { agent, _ in agent == "claude" ? (scenario == "crash" ? (helper as NativeAgentTransport) : t) : RoundTransport() })
            await store.start(); try await wait { !store.connecting }; print("FIXTURE " + scenario + " " + String(describing: store.seats["claude"])); try await wait { store.seats["claude"]?.state == "connected" }
            store.conversation.draft = "Synthetic request"; store.send()
            if scenario != "crash" {
                try await wait { t.sends == 1 }
                if scenario == "drop" { t.eventHandler?(.disconnected(message: "Synthetic confirmed drop", uncertain: true)) }
                else { t.eventHandler?(.providerFailure(ProviderTurnFailure.parse(scenario == "refusal" ? ["error": ["category": "refusal"]] : [:], provider: "Anthropic"))) }
            }
            do { try await wait { !store.busy } } catch { print("TERMINAL " + scenario + " " + String(describing: store.seats["claude"]) + " " + store.status); throw error }
            let expected = ["drop", "crash"].contains(scenario) ? "disconnected" : "connected"
            check(store.seats["claude"]?.state == expected, scenario + " state survives finish cleanup")
            if ["drop", "crash"].contains(scenario) {
                check(store.sidebarRoomActivity(store.conversation).steady.light == .problem, scenario + " sidebar stays red")
                check(store.openRoomState.disconnected.contains("claude"), scenario + " user reconnect control available")
            }
            if scenario != "crash" { check(t.sends == 1, scenario + " nothing resent") }
            try await Task.sleep(for: .milliseconds(150))
            check(store.seats["claude"]?.state == expected, scenario + " settled state stable")
            store.shutdown()
        }
        print("HonestRoundOneTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
