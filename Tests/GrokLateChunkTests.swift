import Foundation
import AppKit
import Darwin

/// Late text from turn 1 must never reach turn 2, on screen or saved, and turn 2's own reply
/// must still arrive in full, streaming while Grok replies. Synthetic helper and library only.
/// Written to compile on ebe95c9 too (run there with this file and the same fixture).
@main struct GrokLateChunkTests {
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
        await preflight("GrokLateChunkTests", folder: root)
        AgentBriefing.folderOverride = root.appendingPathComponent("AboutYou")
        let peer = root.appendingPathComponent("peer"), library = root.appendingPathComponent("library")
        for dir in [peer, library] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let helper = peer.appendingPathComponent("grok")
        let python = ProviderPaths.firstExecutable(["/opt/homebrew/bin/python3", "/usr/bin/python3"])!
        try String(contentsOfFile: "Tests/Fixtures/grok_helper.py", encoding: .utf8).replacingOccurrences(of: "#!PYTHON_FIXTURE", with: "#!" + python).write(to: helper, atomically: true, encoding: .utf8)
        chmod(helper.path, 0o700)
        try "lateinturn".write(to: peer.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
        let config = try GrokHelperConfiguration.fixture(executable: helper.path, root: peer)
        var preferences = WorkspacePreferences(); preferences.grok.created = true; preferences.grok.name = "Grok"
        var project = Project(); project.name = "Synthetic Grok Project"; project.participants = ["grok"]
        var conversation = Conversation(); conversation.projectID = project.id; conversation.recipient = "grok"
        try JSONEncoder().encode(ConversationWorkspace(activeID: conversation.id, conversations: [conversation], projects: [project], preferences: preferences)).write(to: library.appendingPathComponent("workspace.json"))
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in
            if agent == "grok" { return NativeGrokTransport(configuration: config) }
            return UnavailableRemoteTestTransport(agent: agent)
        }, sqlite: false)
        var checks = 0, failures: [String] = []
        func check(_ value: Bool, _ label: String) { checks += 1; if value { print("PASS " + label) } else { failures.append(label); print("FAIL " + label) } }
        func saved() -> String { (try? String(contentsOf: library.appendingPathComponent("workspace.json"), encoding: .utf8)) ?? "" }
        func grok() -> [Message] { store.conversation.messages.filter { $0.author == "Grok" } }
        func wait(_ label: String, _ predicate: () -> Bool) async throws {
            let end = Date().addingTimeInterval(20)
            while !predicate() { guard Date() < end else { throw nativeFailure("Timed out: " + label + "; status " + store.status) }; try await Task.sleep(for: .milliseconds(5)) }
        }
        await store.start()
        try await wait("connected") { !store.connecting && store.seats["grok"]?.state == "connected" }
        store.conversation.draft = "Turn 1. Reply OK."; store.send()
        try await wait("turn 1") { !store.busy && grok().count == 1 && grok()[0].state == "completed" }
        // Turn 2: the helper first sends a late piece of turn 1, then turn 2's own reply in
        // three pieces 0.4 s apart. Watch the screen state and the saved file the whole time.
        store.conversation.draft = "Turn 2. Reply in three parts."; store.send()
        var lateOnScreen = false, lateSaved = false, partialWhileReplying = false
        let end = Date().addingTimeInterval(20)
        while store.busy || grok().count < 2 {
            guard Date() < end else { throw nativeFailure("Timed out: turn 2; status " + store.status) }
            if let reply = grok().dropFirst().first {
                if reply.text.contains("LATE TEXT") { lateOnScreen = true }
                if reply.text.contains("part one") && !reply.text.contains("the end") && reply.state != "completed" { partialWhileReplying = true }
            }
            if saved().contains("LATE TEXT") { lateSaved = true }
            try await Task.sleep(for: .milliseconds(5))
        }
        let second = grok().dropFirst().first
        let full = "Turn two reply, part one. Part two. Part three, the end."
        // Let any pending save land, then read the saved transcript.
        let saveEnd = Date().addingTimeInterval(10)
        while !saved().contains("Part three, the end."), Date() < saveEnd { try await Task.sleep(for: .milliseconds(50)) }
        if saved().contains("LATE TEXT") { lateSaved = true }
        print("Turn 2 on screen: \((second?.text ?? "").debugDescription) · state \(second?.state ?? "none") · detail \((second?.detail ?? "").debugDescription)")
        check(!lateOnScreen, "turn 1's late text never appeared in turn 2 on screen")
        check(!lateSaved, "turn 1's late text never appeared in the saved transcript")
        check(second?.state == "completed" && second?.text == full, "turn 2's own reply appears in full on screen")
        check(saved().contains(full), "turn 2's own reply is saved in full")
        check(partialWhileReplying, "turn 2's verified text showed while Grok was still replying (not held until the end)")
        check(store.seats["grok"]?.state == "connected", "Grok stays connected")
        store.disconnect()
        print("\(checks - failures.count)/\(checks) Grok late-chunk checks passed")
        if !failures.isEmpty { print("FAILED: " + failures.joined(separator: "; ")); exit(1) }
    }
}
