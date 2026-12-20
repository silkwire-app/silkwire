import AppKit

@MainActor private final class ReplayTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var calls = 0
    var last = ""
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let id = saved ?? ProviderIdentity(id: UUID().uuidString, started: false)
        identity = id
        return id
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { calls += 1; last = text }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic") }
}

@main @MainActor struct WorkspaceContinueTests {
    static var checks = 0, failures = 0
    static func check(_ value: Bool, _ label: String) {
        checks += 1
        if !value { failures += 1 }
        print((value ? "PASS " : "FAIL ") + label)
    }
    static func wait(_ label: String, _ ready: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(20)
        while !ready() {
            guard Date() < deadline else { throw nativeFailure("Timeout " + label) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    static func main() async throws {
        setbuf(stdout, nil)
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen rules required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let root = TestIsolation.place(.temporary).appendingPathComponent("recovery")
        let repo = root.appendingPathComponent("Sources/Fixture")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try Data("Hello".utf8).write(to: repo.appendingPathComponent("README.md"))
        try Data("X".utf8).write(to: repo.appendingPathComponent("target.txt"))
        try Data("B".utf8).write(to: repo.appendingPathComponent("letter.txt"))
        for arguments in [["init"], ["add", "."], ["-c", "user.name=Fixture", "-c", "user.email=test@example.org", "commit", "-m", "Fixture"]] {
            let result = try await NativeProcess.run(executable: "/usr/bin/git", arguments: arguments, directory: repo, environment: ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"])
            guard result.exitCode == 0 else { throw nativeFailure("Fixture repository") }
        }
        let grant = ProjectFolder(name: "Fixture", path: repo.path, bookmark: try repo.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess]), builderAllowed: true)
        var project = Project()
        project.trustedStaging = true; project.name = "Synthetic build"; project.participants = ["eve"]; project.folders = [grant]
        var origin = Conversation()
        origin.projectID = project.id; origin.roomMembers = ["eve"]; origin.recipient = "eve"; origin.focusedAgent = "eve"; origin.title = "Room recovery"
        var prefs = WorkspacePreferences(); prefs.completionChime = false; prefs.reduceMotion = true
        var workspace = ConversationWorkspace(activeID: origin.id, conversations: [origin], projects: [project], preferences: prefs)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        AgentBriefing.folderOverride = root.appendingPathComponent("About You"); SetupModel.folderOverride = root.appendingPathComponent("Setup")
        try SetupModel.persist(SetupState(completed: true)); SetupModel.shared.reload()
        let env = WorkspaceEnvironment(staging: true, library: root)
        let eve = ReplayTransport()
        func open() -> ConversationStore {
            ConversationStore(directory: root, transportFactory: { agent, _ in agent == "eve" ? eve : ReplayTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        }
        let store = open()
        defer { store.shutdown() }
        await store.start()
        try await wait("connection") { !store.connecting && store.seats["eve"]?.state == "connected" }
        func send(_ text: String) async throws {
            let before = eve.calls
            store.conversation.draft = text
            store.send()
            try await wait("send") { eve.calls > before }
        }
        func step(_ args: [String: Any], duplicateDelivery: Bool = false) async throws {
            let before = eve.calls
            let marker = "<<WORK_PROJECT " + (try nativeJSON(args)) + ">>"
            for _ in 0...(duplicateDelivery ? 1 : 0) {
                eve.eventHandler?(.delta(marker))
                eve.eventHandler?(.finished(status: "completed", message: nil))
            }
            try await wait("step") { !store.busy || eve.calls > before }
        }
        func write(_ content: String, replacing prior: String) -> [String: Any] {
            ["action": "write", "path": "letter.txt", "content": content, "expectedSha256": NativeScopedRoot.sha256(Data(prior.utf8))]
        }
        let writeA = write("A", replacing: "B")
        let read: [String: Any] = ["action": "read", "path": "letter.txt"]
        let list: [String: Any] = ["action": "list", "path": ""]
        let run: [String: Any] = ["action": "run", "command": "/bin/cat letter.txt"]
        let checkpoint: [String: Any] = ["action": "checkpoint", "summary": "Save progress"]
        let replace: [String: Any] = ["action": "replace", "path": "README.md", "find": "Hello", "replace": "Hello!"]
        try await send("Edit the fixture and verify it.")
        try await step(["action": "begin", "folderId": grant.id.uuidString.lowercased()])
        guard let id = store.trustedReceipts.keys.first, let path = store.trustedReceipts[id]?["worktreePath"] as? String else { throw nativeFailure("Fixture did not open") }
        let files = try NativeScopedRoot(URL(fileURLWithPath: path))
        func contents(_ path: String) -> String? {
            guard let bytes = try? files.readData(path, limit: 256, singleLink: true) else { return nil }
            return String(data: bytes, encoding: .utf8)
        }
        func receiptRows(_ key: String) -> [[String: Any]] { store.trustedReceipts[id]?[key] as? [[String: Any]] ?? [] }
        func count(_ action: String) -> Int {
            receiptRows("fileOperations").filter { $0["action"] as? String == action && $0["status"] as? String == "completed" }.count
        }
        func results() -> [String] {
            receiptRows("steps").filter { $0["status"] as? String == "passed" }.compactMap { $0["output"] as? String }
        }
        try await step(writeA)
        try await step(run)
        try await step(checkpoint)
        try await step(read)
        func withHash(_ edit: [String: Any], _ text: String) -> [String: Any] {
            var request = edit
            request["expectedSha256"] = NativeScopedRoot.sha256(Data(text.utf8))
            return request
        }
        let earlier: [String: Any] = ["action": "replace", "path": "target.txt", "find": "X", "replace": "Y"]
        let restore: [String: Any] = ["action": "replace", "path": "target.txt", "find": "Y", "replace": "new X"]
        try await step(earlier)
        check(contents("target.txt") == "Y", "first replacement produced Y")
        try await step(withHash(restore, "Y"))
        check(contents("target.txt") == "new X", "later edit restored X in newer content")
        for _ in 1...119 { try await step(list) }
        try await step(replace)
        try await step(["action": "read", "path": "README.md"])
        check(!store.busy && store.conversation.messages.contains { $0.state == "workspacePaused" && $0.requestId == id }, "paused on read after replace")
        check(contents("README.md") == "Hello!" && contents("letter.txt") == "A" && count("read") == 2 && results() == ["A"], "initial edits, read and real command recorded")
        try await send("Continue")
        let prior = count("replace")
        let refusal = "This file changed after that earlier edit. Include the current file's hash to change it. Nothing ran."
        try await step(earlier)
        check(contents("target.txt") == "new X" && count("replace") == prior, "hashless replay preserves newer content")
        check(store.conversation.messages.last { $0.author == names["eve"] }?.workspaceNotice == refusal &&
              eve.last.contains(refusal), "one plain refusal and matching host feedback")
        try await step(withHash(earlier, "X"))
        check(contents("target.txt") == "new X" && count("replace") == prior && eve.last.contains(refusal),
              "stale hash cannot authorize the earlier replacement")
        try await step(withHash(earlier, "new X"))
        check(contents("target.txt") == "new Y" && count("replace") == prior + 1, "current hash authorizes the earlier replacement once")
        try await step(restore)
        check(contents("target.txt") == "new Y" && count("replace") == prior + 1 && eve.last.contains(refusal),
              "dropping a previously supplied hash cannot bypass the guard")
        let protectedCount = count("replace")
        try await step(replace)
        let notices = store.conversation.messages.last { $0.author == names["eve"] }?.workspaceNotice ?? ""
        check(count("replace") == protectedCount && contents("README.md") == "Hello!" && notices.components(separatedBy: "No step was repeated").count == 2, "single plain replay refusal protects earlier replace")
        let beforeReplay = receiptRows("fileOperations").count
        try await step(writeA)
        check(receiptRows("fileOperations").count == beforeReplay && eve.last.contains("No step was repeated"),
              "earlier write also refused before normal hash validation")
        try await step(write("B", replacing: "A"))
        try await step(read)
        check(count("read") == 3 && eve.last.contains(NativeScopedRoot.sha256(Data("B".utf8))), "same read sees changed content")
        try await step(list)
        check(count("list") == 120, "same list runs again")
        try await step(run, duplicateDelivery: true)
        check(results() == ["A", "B"], "identical run records the new result once despite duplicate terminal delivery")
        try await step(checkpoint)
        check(count("checkpoint") == 2, "same checkpoint can commit subsequent changes")
        try await step(writeA)
        check(count("write") == 3 && contents("letter.txt") == "A", "original write A runs again after B")
        try await step(write("C", replacing: "A"))
        try await step(writeA)
        check(contents("letter.txt") == "C" && receiptRows("fileOperations").last?["status"] as? String == "rejected", "unrelated stale precondition still rejected by the write broker")
        try await step(replace)
        check(count("replace") == protectedCount && contents("README.md") == "Hello!", "edits to another path do not invalidate replay protection")
        try await step(["action": "replace", "path": "README.md", "find": "Hello!", "replace": "Hello again"])
        check(contents("README.md") == "Hello again" && count("replace") == protectedCount + 1, "different replace runs without a hash")
        try await step(replace)
        check(contents("README.md") == "Hello again" && eve.last.contains(refusal), "same guard after an edit made during Continue")
        try await step(withHash(replace, "Hello again"))
        check(count("replace") == protectedCount + 2 && contents("README.md") == "Hello! again", "same replacement applies with the current hash")
        try await step(checkpoint)
        let savedCheckpoints = count("checkpoint")
        for _ in 1...128 where store.busy { try await step(list) }
        check(!store.busy && store.conversation.messages.contains { $0.state == "workspacePaused" && $0.requestId == id }, "second pause keeps the same owner")
        try await send("Continue")
        try await step(checkpoint)
        check(count("checkpoint") == savedCheckpoints && eve.last.contains("No step was repeated"), "unchanged checkpoint refused after another pause")
        try await step(replace)
        check(contents("README.md") == "Hello! again" && eve.last.contains("No step was repeated"), "second window also protects its changed replace result")
        try await step(["action": "finish", "summary": "Verified fixture"])
        eve.eventHandler?(.delta("Done."))
        eve.eventHandler?(.finished(status: "completed", message: nil))
        try await wait("finish") { !store.busy }
        check(store.trustedReceipts.count == 1 && store.trustedReceipts[id]?["finishedAt"] != nil, "same workspace finished")
        let shaA = NativeScopedRoot.sha256(Data("A".utf8))
        check(receiptRows("fileOperations").filter { $0["afterSha256"] as? String == shaA }.count == 2, "both completed writes recorded their content hashes")
        let tree = (store.trustedReceipts[id]?["transfer"] as? [String: Any])?["afterTree"] as? String
        let recorded = receiptRows("fileOperations").compactMap { $0["afterTree"] as? String }
        check(tree != nil && recorded.count == 3 && Set(recorded).count == 3 && tree == recorded.last, "checkpoints and finish recorded the resulting Git trees")

        // A completed delivery ID cannot be replayed. Identical text under
        // another ID is a distinct turn even in the same room.
        let peer = ReplayTransport()
        var events: [[String: Any]] = []
        let room = NativeRoom(emit: { events.append($0) }, factory: { _, _ in peer },
                              trustedStorage: root.appendingPathComponent("Delivery Workspaces"), trustedSandbox: env)
        defer { room.close() }
        await room.dispatch(["action": "connect", "conversationID": UUID().uuidString, "participants": ["eve"],
                             "projectFolders": [["id": "fixture", "name": "Fixture", "root": repo.path]], "trustedFolderIDs": ["fixture"]])
        let delivery = UUID().uuidString
        var input: [String: Any] = ["action": "send", "requestId": delivery, "text": "Check the board.", "targets": ["eve"]]
        await room.dispatch(input)
        try await wait("board request") { peer.calls == 1 }
        peer.eventHandler?(.delta(#"<<WORK_PROJECT {"action":"board"}>>"#))
        peer.eventHandler?(.finished(status: "completed", message: nil))
        try await wait("board result") { peer.calls == 2 }
        peer.eventHandler?(.delta("Checked."))
        peer.eventHandler?(.finished(status: "completed", message: nil))
        try await wait("board settled") { events.contains { $0["type"] as? String == "settled" } }
        await room.dispatch(input)
        let rejected = events.last?["type"] as? String == "rejected"
        check(rejected && peer.calls == 2, "duplicate delivery of a settled workspace turn is refused")
        if !rejected {
            // Let the old build settle the duplicate so the fresh-ID check is independent.
            try await wait("duplicate sent") { peer.calls == 3 }
            peer.eventHandler?(.delta("Checked."))
            peer.eventHandler?(.finished(status: "completed", message: nil))
            try await wait("duplicate settled") { events.filter { $0["type"] as? String == "settled" }.count == 2 }
        }
        let previous = peer.calls
        input["requestId"] = UUID().uuidString
        await room.dispatch(input)
        try await wait("fresh request") { peer.calls > previous }
        check(peer.calls == previous + 1, "fresh request ID with identical text accepted")
        print("WorkspaceContinueTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
