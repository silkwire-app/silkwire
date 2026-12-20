import Foundation
import AppKit
import Darwin

@main struct HonestRoundTwoTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil); guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen protection required") }; _ = NSApplication.shared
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
        try mode("eofgate")
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in
            if agent == "grok" { return NativeGrokTransport(configuration: config) }
            return UnavailableRemoteTestTransport(agent: agent)
        }, sqlite: false)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) throws { checks += 1; if !value { failures += 1 }; print(String(decoding: try JSONSerialization.data(withJSONObject: ["check": label, "pass": value]), as: UTF8.self)) }
        func wait(_ label: String, _ predicate: () -> Bool) async throws {
            let end = Date().addingTimeInterval(15)
            while !predicate() { guard Date() < end else { throw nativeFailure("Timed out: " + label + "; status " + store.status) }; try await Task.sleep(for: .milliseconds(10)) }
        }
        await store.start()
        try await wait("initial connection") { !store.connecting && store.seats["grok"]?.state == "connected" }
        let identity = store.conversation.identities["grok"]?.id
        try check(store.conversation.draft == "DRAFT BEFORE CONNECT" && promptCount() == 0, "room Connect keeps the draft and performs no automatic inference")
        store.conversation.draft = "Submitted failure message"; store.send()
        try await wait("failure dispatch") { promptCount() == 1 }
        store.conversation.draft = "PRESERVED FOR EXPLICIT RETRY"
        try Data().write(to: peer.appendingPathComponent("release-eof"))
        try await wait("failure settled") { !store.busy && store.seats["grok"]?.state == "disconnected" }
        try check(store.conversation.draft == "PRESERVED FOR EXPLICIT RETRY", "connection loss preserves the next draft")
        let reply = store.conversation.messages.last { $0.author == "Grok room fixture" }
        print("REPLY " + String(describing: reply))
        try check(store.sidebarRoomActivity(store.conversation).steady.light == .problem, "confirmed helper exit leaves sidebar red")
        try check(store.openRoomState.disconnected.contains("grok"), "user initiated Reconnect available")
        try check(reply?.text == "partial" && reply?.state != "completed", "streamed partial text retained but never completed")
        try check((reply?.detail?.contains("The Grok helper connection closed.") == true || reply?.detail?.contains("The Grok helper exited unexpectedly.") == true) && reply?.detail?.contains("Nothing was resent.") == true, "reply note retains sanitized helper error rather than unknown provider summary")
        let settledNote = reply?.detail
        try await Task.sleep(for: .milliseconds(250))
        try check(store.seats["grok"]?.state == "disconnected" && store.conversation.messages.last { $0.author == "Grok room fixture" }?.detail == settledNote, "final red state and reply note stable")
        try check(promptCount() == 1, "helper failure does not auto resend")
        try mode("good"); store.recoverAgent("grok")
        try await wait("Retry ready") { !store.connecting && store.seats["grok"]?.state == "connected" }
        try check(promptCount() == 1 && store.conversation.draft == "PRESERVED FOR EXPLICIT RETRY", "Retry connection itself never sends inference")
        store.send()
        try await wait("explicit Retry completes") { !store.busy && promptCount() == 2 }
        try check(store.conversation.messages.filter { $0.author == "Jason" && $0.text == "Submitted failure message" }.count == 1, "failed turn is never replayed or duplicated")
        try check(store.conversation.messages.contains { $0.author == "Grok room fixture" && $0.state == "completed" && $0.text.contains("Synthetic Grok reply") }, "explicit user Send after Retry returns an attributed completed reply")
        try check(store.conversation.id == conversation.id && store.projects.map(\.id) == [project.id], "reply/cancel/reconnect path creates no extra room or Project")
        store.disconnect()
        print("HonestRoundTwoTests: \(checks) checks, \(failures) failures"); if failures > 0 { exit(1) }
    }
}
