import Foundation
import Darwin

@main struct WorkResultLabelsTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let root = try NativeTemporaryDirectory.createWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("synthetic-source")
        let library = root.appendingPathComponent("disposable-library")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("fixture-needle\n".utf8).write(to: source.appendingPathComponent("README.md"))
        try Data("all:\n\t@false\ntest:\n\t@test -f README.md\n".utf8).write(to: source.appendingPathComponent("Makefile"))
        let env = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]
        for args in [["init", "-q"], ["add", "."], ["-c", "user.name=Fixture", "-c", "user.email=fixture@local.invalid",
                      "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qm", "Label fixture"]] {
            let result = try await NativeProcess.run(executable: "/usr/bin/git", arguments: args, directory: source, environment: env)
            try require(result.exitCode == 0, "Prepare disposable repository: " + result.stderr)
        }

        print("Status labels in disposable library: " + library.path)
        let coordinator = HostExecutionCoordinator(directory: library.appendingPathComponent("Host Ownership"))
        let verify = BackgroundJobExitVerification(coordinator: coordinator).verifyForegroundExit
        for (command, expected, exitCode, evidence) in [
            (nil, "No build run", nil, nil),
            ("/usr/bin/grep -n 'fixture-absent' README.md", "No matches", 1, "noMatches"),
            ("/usr/bin/grep -n 'fixture-needle' README.md", "Search completed", 0, "passed"),
            ("/usr/bin/make", "Build failed", 2, "failed"),
            ("/usr/bin/make test", "Tests passed", 0, "passed")
        ] as [(String?, String, Int32?, String?)] {
            var receipt: [String: Any] = [:]
            let builder = NativeBuilder(onReceipt: { receipt = $0 }, storageRoot: library.appendingPathComponent("workspaces"),
                                        ownership: coordinator, conversationID: UUID(), verifyPhysicalExit: verify)
            _ = try await builder.beginTrusted(source: source, task: "Replay Sidebar trial", owner: "codex")
            if let command {
                let testOnly = command == "/usr/bin/make test"
                let request: [String: Any] = testOnly
                    ? ["action": "run", "checks": [["name": "test", "command": command]]]
                    : ["action": "run", "command": command]
                let result = try await builder.trustedOperation(request)
                let step = testOnly ? (result["checks"] as? [[String: Any]])?.first ?? [:] : result
                try require(step["exitCode"] as? Int32 == exitCode && step["status"] as? String == evidence, "Raw command evidence for " + command)
            }
            _ = try await builder.finishTrusted(summary: "Scripted fixture ended")
            let full = NativeWorkspaceReceipt.text(receipt)
            let compact = BuilderSummary.parse(full)
            let line = BuilderReceiptLine.text(compact, state: "completed")
            try require(receipt["sourceUnchanged"] as? Bool == true && receipt["finishedAt"] != nil, "Final private workspace receipt")
            try require(receipt["message"] as? String != nil && (receipt["message"] as? String)?.hasPrefix(expected + ".") == true &&
                        compact.headline(messageState: "completed") == expected && line.hasSuffix(expected), "Exact label for " + (command ?? "workspace without commands") + ": " + line)
            print("PASS \(command ?? "close workspace without running a build") | exit \(exitCode.map(String.init) ?? "none") | \(line)")
        }
        var backgroundReceipt: [String: Any] = [:]
        let backgroundBuilder = NativeBuilder(onReceipt: { backgroundReceipt = $0 }, storageRoot: library.appendingPathComponent("background-runs"),
                                              ownership: coordinator, conversationID: UUID(), verifyPhysicalExit: verify)
        await backgroundBuilder.start(source: source, task: "Run a real failing build", build: "", test: "", edit: false, command: "/usr/bin/make")
        let note = HostNativeBuilderJobs.failureNote(backgroundReceipt)
        try require(backgroundReceipt["status"] as? String == "failed" && note.contains("Build command did not pass") && note.contains("exit 2"),
                    "The isolated background Builder keeps the build failure and real exit: " + note)
        print("PASS background build receipt | " + note)
        try require(WorkspaceCommand.kind("grep missing README.md || false") == .command &&
                    WorkspaceCommand.kind("rg --files") == .command &&
                    WorkspaceCommand.kind("/usr/bin/grep -En 'one|two' README.md") == .search &&
                    WorkspaceCommand.kind("git grep 'needle' -- README.md") == .search,
                    "Recognize direct searches and keep compound/file-list commands distinct")
        print("PASS only direct search commands use search exit semantics")
    }

    static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw nativeFailure(message) }
    }
}
