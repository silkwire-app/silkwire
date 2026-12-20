import Foundation

@main struct RoomNestedWriteTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let files = FileManager.default
        let stage = try NativeTemporaryDirectory.createWorkspace()
        let source = stage.appendingPathComponent("Sources/app")
        try files.createDirectory(at: source.appendingPathComponent("existing"), withIntermediateDirectories: true)
        try Data("fixture\n".utf8).write(to: source.appendingPathComponent("existing/base.txt"))
        for args in [["init"], ["add", "."], ["-c", "user.name=Fixture", "-c", "user.email=test@example.org", "commit", "-m", "Fixture"]] {
            let result = try await NativeProcess.run(executable: "/usr/bin/git", arguments: args, directory: source,
                environment: ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"])
            guard result.exitCode == 0 else { throw nativeFailure("Fixture Git setup failed") }
        }
        let room = NativeTrustedWorkspaces(storage: stage.appendingPathComponent("Team Workspaces/" + UUID().uuidString),
            sandbox: WorkspaceEnvironment(staging: true, library: stage), ownership: HostOwnershipDefault.coordinator, receipt: { _, _ in })
        try room.configure(grants: [.init(id: "app", name: "App", root: source)], trustedIDs: ["app"])
        func perform(_ args: [String: Any]) async throws -> [String: Any] {
            let request = try NativeTrustedWorkspaces.parse("<<WORK_PROJECT " + nativeJSON(args) + ">>")!
            return try await room.perform(request, agent: "codex", task: "Exercise private writes")
        }
        let begin = try await perform(["action": "begin", "folderId": "app"])
        let tree = URL(fileURLWithPath: begin["worktreePath"] as! String)
        let text = "Room round trip ☀\n"
        func write(_ path: String, expected: Any = NSNull()) async throws -> [String: Any] {
            try await perform(["action": "write", "path": path, "content": text, "expectedSha256": expected])
        }
        for path in ["existing/note.txt", "new/nested/note.txt"] {
            let result = try await write(path)
            let read = try await perform(["action": "read", "path": path])
            guard result["ok"] as? Bool == true, let content = read["content"] as? String,
                  Data(content.utf8) == Data(text.utf8), read["sha256"] as? String == NativeScopedRoot.sha256(Data(text.utf8))
            else { throw nativeFailure("Round trip failed at \(path): \(result), \(read)") }
            print("PASS \(path) exact \(content.utf8.count) bytes including final LF")
        }
        for action in ["read", "list"] {
            let result = try await perform(["action": action, "path": "absent/child"])
            precondition(result["ok"] as? Bool == false && !files.fileExists(atPath: tree.appendingPathComponent("absent").path))
        }
        try files.createSymbolicLink(at: tree.appendingPathComponent("alias"), withDestinationURL: source)
        try files.createSymbolicLink(at: tree.appendingPathComponent("linked.txt"), withDestinationURL: source.appendingPathComponent("existing/base.txt"))
        try files.linkItem(at: tree.appendingPathComponent("existing/note.txt"), to: tree.appendingPathComponent("hard.txt"))
        do {
            _ = try await perform(["action": "write", "workspaceId": UUID().uuidString, "path": "absent/file", "content": text, "expectedSha256": NSNull()])
            preconditionFailure("Wrong workspace accepted")
        } catch { precondition(error.localizedDescription.contains("not owned")) }
        let hash = String(repeating: "0", count: 64)
        for (path, expected) in [("alias/new/note.txt", NSNull() as Any), ("linked.txt", hash), ("hard.txt", NativeScopedRoot.sha256(Data(text.utf8))), ("existing/base.txt/sub/file", NSNull()),
                                 ("../escape/file", NSNull()), ("absent/.git/file", NSNull()), ("absent/child/file", hash),
                                 ("new/nested/note.txt", NSNull()), ("existing/base.txt", hash)] {
            let result = try await write(path, expected: expected)
            guard result["ok"] as? Bool == false, let reason = result["error"] as? String, !reason.isEmpty else { throw nativeFailure("Expected refusal for \(path)") }
            print("PASS refused \(path) — \(reason)")
        }
        for path in [tree.appendingPathComponent("absent"), tree.deletingLastPathComponent().appendingPathComponent("escape"),
                     source.appendingPathComponent("new"), source.appendingPathComponent("existing/note.txt")] {
            precondition(!files.fileExists(atPath: path.path))
        }
        for root in [source, tree] {
            let bytes = try Data(contentsOf: root.appendingPathComponent("existing/base.txt"))
            precondition(bytes == Data("fixture\n".utf8))
        }
        try files.removeItem(at: tree.appendingPathComponent("hard.txt"))
        try files.removeItem(at: tree.appendingPathComponent("alias"))
        try files.removeItem(at: tree.appendingPathComponent("linked.txt"))
        _ = try await perform(["action": "finish"])
        print("PASS reads, listings and refused replacements create nothing, original source unchanged")
    }
}
