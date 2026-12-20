import Foundation
import AppKit
import Darwin

/// Grok keeps one live helper and session per room (synthetic helper, synthetic library).
/// Written to compile on 6008c72 too, so the same checks show the old fresh-per-turn design
/// failing: every check runs and is reported, then the suite exits 1 if any failed.
@main struct GrokLiveSessionTests {
    /// Grok's helper, the synthetic one too, always runs under its own sandbox-exec profile,
    /// and macOS refuses a second profile inside a sandboxed process ("sandbox_apply:
    /// Operation not permitted", exit 71). Say so plainly, with the folders, instead of timing out.
    @MainActor static func preflight(_ suite: String, folder: URL) async {
        print(suite + " test folder (must be writable): " + folder.path)
        print("Fixture root (TMPDIR from Scripts/test.swift): " + (ProcessInfo.processInfo.environment["TMPDIR"] ?? "unset"))
        guard NativeSandboxState.isSandboxed else { return }
        let probe = try? await NativeProcess.run(executable: "/usr/bin/sandbox-exec", arguments: ["-p", "(version 1)(allow default)(deny network*)", "/usr/bin/true"], directory: folder, environment: ["PATH": "/usr/bin:/bin"], timeoutSeconds: 5, outputLimit: 4096, boundedIO: true)
        guard probe?.exitCode != 0 else { return }
        print("SKIP " + suite + ": this process is inside a command sandbox, and macOS refused the nested sandbox Grok's helper must run in (sandbox-exec exit \(probe?.exitCode ?? -1): \((probe?.stderr ?? "").trimmingCharacters(in: .whitespacesAndNewlines))). Run it outside the sandbox; it needs write access to the folders above, /private/tmp and this checkout's output/tests.")
        exit(77)
    }
    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let old = GrokSeat.current, oldBrief = AgentBriefing.folderOverride
        defer { GrokSeat.activate(old); AgentBriefing.folderOverride = oldBrief }
        let root = try NativeTemporaryDirectory.createWorkspace()
        await preflight("GrokLiveSessionTests", folder: root)
        AgentBriefing.folderOverride = root.appendingPathComponent("AboutYou")
        let peer = root.appendingPathComponent("peer"), library = root.appendingPathComponent("library")
        for dir in [peer, library] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let helper = peer.appendingPathComponent("grok")
        let python = ProviderPaths.firstExecutable(["/opt/homebrew/bin/python3", "/usr/bin/python3"])!
        try String(contentsOfFile: "Tests/Fixtures/grok_helper.py", encoding: .utf8).replacingOccurrences(of: "#!PYTHON_FIXTURE", with: "#!" + python).write(to: helper, atomically: true, encoding: .utf8)
        chmod(helper.path, 0o700)
        try "good".write(to: peer.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
        let config = try GrokHelperConfiguration.fixture(executable: helper.path, root: peer)
        func prompts() -> [String] {
            ((try? String(contentsOf: peer.appendingPathComponent("prompts.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap { try? JSONDecoder().decode(String.self, from: Data($0.utf8)) }
        }
        // Both fixtures record each ACP message the helper reads, with the reading process's pid.
        func promptPIDs() -> [Int] {
            ((try? String(contentsOf: peer.appendingPathComponent("methods.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n")
                .compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
                .filter { $0["method"] as? String == "session/prompt" }.compactMap { $0["pid"] as? Int }
        }
        var preferences = WorkspacePreferences(); preferences.grok.created = true; preferences.grok.name = "Grok"
        var project = Project(); project.name = "Synthetic Grok Project"; project.participants = ["grok"]
        var conversation = Conversation(); conversation.projectID = project.id; conversation.recipient = "grok"
        // A little earlier conversation, so a full catch-up is visibly bigger than the gap.
        for index in 1...12 {
            conversation.messages.append(Message(author: "Jason", text: "Earlier synthetic question \(index) about the greeting app.", state: "sent"))
            conversation.messages.append(Message(author: "Grok", text: "Earlier synthetic answer \(index): " + String(repeating: "detail ", count: 40), state: "completed"))
        }
        try JSONEncoder().encode(ConversationWorkspace(activeID: conversation.id, conversations: [conversation], projects: [project], preferences: preferences)).write(to: library.appendingPathComponent("workspace.json"))
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in
            if agent == "grok" { return NativeGrokTransport(configuration: config) }
            return UnavailableRemoteTestTransport(agent: agent)
        }, sqlite: false)
        var checks = 0, failures: [String] = []
        func check(_ value: Bool, _ label: String) { checks += 1; if value { print("PASS " + label) } else { failures.append(label); print("FAIL " + label) } }
        func wait(_ label: String, _ predicate: () -> Bool) async throws {
            let end = Date().addingTimeInterval(20)
            while !predicate() { guard Date() < end else { throw nativeFailure("Timed out: " + label + "; status " + store.status) }; try await Task.sleep(for: .milliseconds(10)) }
        }
        func grokReplies() -> [Message] { store.conversation.messages.filter { $0.author == "Grok" && $0.state == "completed" } }
        await store.start()
        try await wait("connected") { !store.connecting && store.seats["grok"]?.state == "connected" }
        let word = "MOONBASE-" + String(Int.random(in: 1000...9999))
        let before = grokReplies().count
        store.conversation.draft = "Turn 1. Remember this for later. CODE WORD: \(word). Reply with just OK."; store.send()
        try await wait("turn 1 reply") { !store.busy && grokReplies().count == before + 1 }
        store.conversation.draft = "Turn 2. Please REPEAT THE CODE WORD I gave you earlier."; store.send()
        try await wait("turn 2 reply") { !store.busy && grokReplies().count == before + 2 }
        let sent = prompts(), pids = promptPIDs()
        print("Outbound bytes to Grok: turn 1 \(sent.first?.utf8.count ?? 0), turn 2 \(sent.dropFirst().first?.utf8.count ?? 0); helper pids \(pids)")
        check(sent.count == 2 && pids.count == 2, "two turns reached Grok's helper")
        check(pids.count == 2 && pids[0] == pids[1], "turn 2 uses the same helper process as turn 1")
        check(sent.first?.contains(word) == true, "turn 1's outbound text carries the code word")
        check(sent.count == 2 && !sent[1].contains(word), "the code word is absent from turn 2's outbound text (not sent again)")
        check(sent.count == 2 && !sent[1].contains("Earlier synthetic question 3 about"), "turn 2 does not resend the room's earlier history")
        check(sent.count == 2 && sent[1].contains("REPEAT THE CODE WORD"), "turn 2 carries Jason's new message")
        check(grokReplies().last?.text.contains(word) == true, "Grok repeats the code word (6008c72 can only by resending the history)")
        store.disconnect()
        print("\(checks - failures.count)/\(checks) Grok live-session checks passed")
        if !failures.isEmpty { print("FAILED: " + failures.joined(separator: "; ")); exit(1) }
    }
}
