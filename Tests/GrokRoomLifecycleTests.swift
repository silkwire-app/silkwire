import Foundation
import AppKit
import Darwin

@main struct GrokRoomLifecycleTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let old = GrokSeat.current, oldBrief = AgentBriefing.folderOverride
        defer { GrokSeat.activate(old); AgentBriefing.folderOverride = oldBrief }
        let root = try NativeTemporaryDirectory.createWorkspace()
        AgentBriefing.folderOverride = root.appendingPathComponent("AboutYou")
        let peer = root.appendingPathComponent("peer"), library = root.appendingPathComponent("library")
        for dir in [peer, library] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let helper = peer.appendingPathComponent("grok")
        let python = ProviderPaths.firstExecutable(["/opt/homebrew/bin/python3", "/usr/bin/python3"])!
        try String(contentsOfFile: "Tests/Fixtures/grok_helper.py", encoding: .utf8).replacingOccurrences(of: "#!PYTHON_FIXTURE", with: "#!" + python).write(to: helper, atomically: true, encoding: .utf8)
        chmod(helper.path, 0o700)
        let config = try GrokHelperConfiguration.fixture(executable: helper.path, root: peer)
        func mode(_ name: String) throws { try name.write(to: peer.appendingPathComponent("mode"), atomically: true, encoding: .utf8) }
        func promptCount() -> Int { ((try? String(contentsOf: peer.appendingPathComponent("prompts.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n").count }
        var preferences = WorkspacePreferences(); preferences.grok.created = true; preferences.grok.name = "Grok room fixture"
        var project = Project(); project.name = "Synthetic Grok Project"; project.participants = ["grok"]
        var conversation = Conversation(); conversation.projectID = project.id; conversation.recipient = "grok"; conversation.draft = "DRAFT BEFORE CONNECT"
        try JSONEncoder().encode(ConversationWorkspace(activeID: conversation.id, conversations: [conversation], projects: [project], preferences: preferences)).write(to: library.appendingPathComponent("workspace.json"))
        try mode("hang")
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in
            if agent == "grok" { return NativeGrokTransport(configuration: config) }
            return UnavailableRemoteTestTransport(agent: agent)
        }, sqlite: false)
        var checks = 0
        func check(_ value: Bool, _ label: String) throws { guard value else { throw nativeFailure("FAIL " + label) }; checks += 1; print("PASS " + label) }
        func wait(_ label: String, _ predicate: () -> Bool) async throws {
            let end = Date().addingTimeInterval(15)
            while !predicate() { guard Date() < end else { throw nativeFailure("Timed out: " + label + "; status " + store.status) }; try await Task.sleep(for: .milliseconds(10)) }
        }
        await store.start()
        try await wait("initial connection") { !store.connecting && store.seats["grok"]?.state == "connected" }
        let identity = store.conversation.identities["grok"]?.id
        try check(store.conversation.draft == "DRAFT BEFORE CONNECT" && promptCount() == 0, "room Connect keeps the draft and performs no automatic inference")
        store.conversation.draft = "Submitted cancellable message"; store.send()
        try await wait("first dispatch") { store.busy && promptCount() == 1 }
        store.conversation.draft = "NEXT DRAFT AFTER STOP"
        store.stop()
        try await wait("Stop settled") { !store.busy }
        try check(store.conversation.draft == "NEXT DRAFT AFTER STOP" && store.conversation.identities["grok"]?.id == identity, "Stop preserves next draft and stable Grok identity")
        store.disconnectAgent("grok")
        try await wait("disconnect") { store.seats["grok"]?.state == "disconnected" }
        try mode("eofgate"); store.recoverAgent("grok")
        try await wait("reconnect") { !store.connecting && store.seats["grok"]?.state == "connected" }
        try check(store.conversation.draft == "NEXT DRAFT AFTER STOP" && promptCount() == 1, "Reconnect does not lose the draft or replay the stopped message")
        store.conversation.draft = "Submitted failure message"; store.send()
        try await wait("failure dispatch") { promptCount() == 2 }
        store.conversation.draft = "PRESERVED FOR EXPLICIT RETRY"
        try Data().write(to: peer.appendingPathComponent("release-eof"))
        try await wait("failure settled") { !store.busy && store.seats["grok"]?.state == "disconnected" }
        try check(store.conversation.draft == "PRESERVED FOR EXPLICIT RETRY", "connection loss preserves the next draft")
        try mode("good"); store.recoverAgent("grok")
        try await wait("Retry ready") { !store.connecting && store.seats["grok"]?.state == "connected" }
        try check(promptCount() == 2 && store.conversation.draft == "PRESERVED FOR EXPLICIT RETRY", "Retry connection itself never sends inference")
        store.send()
        try await wait("explicit Retry completes") { !store.busy && promptCount() == 3 }
        try check(store.conversation.messages.filter { $0.author == "Jason" && $0.text == "Submitted failure message" }.count == 1, "failed turn is never replayed or duplicated")
        try check(store.conversation.messages.contains { $0.author == "Grok room fixture" && $0.state == "completed" && $0.text.contains("Synthetic Grok reply") }, "explicit user Send after Retry returns an attributed completed reply")
        try check(store.conversation.id == conversation.id && store.projects.map(\.id) == [project.id], "reply/cancel/reconnect path creates no extra room or Project")
        store.disconnect()
        print("PASS: \(checks) Grok room/draft lifecycle checks")
    }
}
