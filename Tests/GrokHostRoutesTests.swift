import Foundation
import AppKit
import CoreGraphics
import Darwin

@MainActor final class GrokSyntheticComputer: ComputerDriving {
    let backendName = "synthetic-grok"
    var lastSyntheticEvent = Date.distantPast
    var held = false
    var entered = 0
    var effects: [String] = []
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget(appName: "Synthetic Editor", bundleID: "invalid.grok.fixture", windowTitle: "Fixture") }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot {
        let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: 0.5, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        return try NativeComputerDriver.encode(context.makeImage()!, frame: CGRect(x: 0, y: 0, width: 8, height: 8), backend: backendName)
    }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] {
        entered += 1
        while held { try? await Task.sleep(for: .milliseconds(10)) }
        guard shouldContinue(), !Task.isCancelled else { throw CancellationError() }
        effects.append(request.text ?? request.summary)
        return ["performed": request.summary, "synthetic": true]
    }
}

@main struct GrokHostRoutesTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let old = GrokSeat.current, oldBrief = AgentBriefing.folderOverride
        var grok = GrokTeammatePreferences(); grok.created = true; grok.name = "Grok fixture"
        GrokSeat.activate(grok)
        defer { GrokSeat.activate(old); AgentBriefing.folderOverride = oldBrief }
        let base = try NativeTemporaryDirectory.createWorkspace()
        AgentBriefing.folderOverride = base.appendingPathComponent("AboutYou")
        print("Temporary Grok host fixture: " + base.path)
        var checks = 0
        func check(_ value: Bool, _ label: String) throws { guard value else { throw nativeFailure("FAIL " + label) }; checks += 1; print("PASS " + label) }
        func wait(_ label: String, seconds: Double = 80, _ condition: () -> Bool) async throws {
            let end = Date().addingTimeInterval(seconds)
            while !condition() { guard Date() < end else { throw nativeFailure("Timed out: " + label) }; try await Task.sleep(for: .milliseconds(10)) }
        }
        let helperRoot = base.appendingPathComponent("peer")
        try FileManager.default.createDirectory(at: helperRoot, withIntermediateDirectories: true)
        try "good".write(to: helperRoot.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
        let python = ProviderPaths.firstExecutable(["/opt/homebrew/bin/python3", "/usr/bin/python3"])!
        let helper = helperRoot.appendingPathComponent("grok")
        try String(contentsOfFile: "Tests/Fixtures/grok_helper.py", encoding: .utf8).replacingOccurrences(of: "#!PYTHON_FIXTURE", with: "#!" + python).write(to: helper, atomically: true, encoding: .utf8)
        chmod(helper.path, 0o700)
        let config = try GrokHelperConfiguration.fixture(executable: helper.path, root: helperRoot)
        func responses(_ values: [String]) throws { try JSONEncoder().encode(values).write(to: helperRoot.appendingPathComponent("responses.json")) }
        func prompts() -> [String] {
            ((try? String(contentsOf: helperRoot.appendingPathComponent("prompts.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap { try? JSONDecoder().decode(String.self, from: Data($0.utf8)) }
        }
        func marker(_ kind: String, _ value: [String: Any]) throws -> String { "<<" + kind + " " + (try nativeJSON(value)) + ">>" }
        let stage = WorkspaceEnvironment(staging: true, library: base.appendingPathComponent("Stage"))
        let source = stage.library.appendingPathComponent("Sources/project-one")
        let other = stage.library.appendingPathComponent("Sources/project-two")
        for dir in [source, other] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        try "CURRENT_PROJECT_READ_CANARY\n".write(to: source.appendingPathComponent("readme.txt"), atomically: true, encoding: .utf8)
        try ".cache/\nprogram\n".write(to: source.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "OTHER_PROJECT_PRIVATE_CANARY\n".write(to: other.appendingPathComponent("private.txt"), atomically: true, encoding: .utf8)
        let env = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]
        for args in [["init"], ["add", "."], ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", "commit", "-m", "Synthetic source"]] {
            let result = try await NativeProcess.run(executable: "/usr/bin/git", arguments: args, directory: source, environment: env)
            try check(result.exitCode == 0, "prepare committed synthetic Project source")
        }
        let screen = GrokSyntheticComputer()
        let computer = ComputerControlCenter(root: stage.library.appendingPathComponent("Computer"), driver: screen, live: false, initialIdle: 3600)
        computer.update { $0.rules.append(AskFirstRule(id: "grok-fixture", title: "Synthetic approval", phrases: ["silk-ask-marker"])) }
        var events: [[String: Any]] = []; var made = 0
        let room = NativeRoom(emit: { events.append($0) }, factory: { agent, _ in
            made += 1; return NativeGrokTransport(configuration: config)
        }, trustedStorage: stage.library.appendingPathComponent("Team Workspaces"), trustedSandbox: stage, computer: computer)
        defer { room.close() }
        let roomID = UUID().uuidString, projectID = UUID().uuidString
        var folders = [["id": "one", "name": "Current Project", "root": source.path]]
        func connect(trusted: [String] = ["one"]) async {
            await room.dispatch(["action": "connect", "conversationID": roomID, "projectID": projectID, "participants": ["grok"], "projectBrief": "Build a synthetic greeting; respect existing team ownership.", "projectFolders": folders, "trustedFolderIDs": trusted])
        }
        func settled(_ request: String) -> Bool { events.contains { $0["type"] as? String == "settled" && $0["requestId"] as? String == request } }
        func send(_ text: String, _ reply: [String]) async throws -> String {
            try responses(reply)
            let request = UUID().uuidString
            await room.dispatch(["action": "send", "requestId": request, "text": text, "targets": ["grok"]])
            return request
        }
        await connect()
        try check(events.contains { $0["type"] as? String == "connection" && $0["state"] as? String == "connected" }, "Grok connects as a local room provider")
        try check(prompts().isEmpty, "room Connect performs no inference or test prompt")
        guard let toolchain = NativeSandboxState.appleToolchain else { throw nativeFailure("Apple toolchain unavailable for synthetic build") }
        let compile = "'" + toolchain.compiler + "' -sdk '" + toolchain.sdk + "' -module-cache-path .cache program.swift -o program"
        let work = try await send("Read the current Project, implement a greeting in your private worktree, compile and execute it, then finish with evidence.", [
            marker("READ_PROJECT", ["action": "read", "folderId": "one", "path": "readme.txt"]),
            marker("WORK_PROJECT", ["action": "begin", "folderId": "one", "taskTitle": "Synthetic Grok greeting", "paths": ["program.swift"]]),
            marker("WORK_PROJECT", ["action": "write", "path": "program.swift", "content": "print(\"GROK_BUILD_FIXTURE_OK\")\n", "expectedSha256": NSNull()]),
            marker("WORK_PROJECT", ["action": "run", "command": compile]),
            marker("WORK_PROJECT", ["action": "run", "command": "./program"]),
            marker("WORK_PROJECT", ["action": "finish", "summary": "Synthetic greeting compiled and ran; review the host evidence."]),
            "Grok fixture finished; the host receipt is the evidence, and the connected source remains unchanged."
        ])
        try await wait("Project broker build flow") { settled(work) }
        try check(prompts().contains { $0.contains("CURRENT_PROJECT_READ_CANARY") }, "Project read uses the existing broker and returns real fixture content")
        // Live session (6008c72 sent every continuation to a fresh helper with the full task
        // again): the first prompt carries the task and Project goal; the six continuations go
        // into the same helper and session, which remembers them, each with current capabilities.
        let promptRecords = ((try? String(contentsOf: helperRoot.appendingPathComponent("methods.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }.filter { $0["method"] as? String == "prompt" }
        try check(prompts().count >= 7 && prompts()[0].contains("Read the current Project, implement a greeting") && prompts()[0].contains("Build a synthetic greeting; respect existing team ownership."), "the first prompt receives the original task, Project goal and current context")
        try check(Set(promptRecords.prefix(7).compactMap { $0["pid"] as? Int }).count == 1 && Set(promptRecords.prefix(7).compactMap { $0["session"] as? String }).count == 1, "all seven prompts of the task go to one live helper and one session")
        try check(prompts().prefix(7).dropFirst().allSatisfy { !$0.contains("Read the current Project, implement a greeting") && $0.contains("CURRENT CAPABILITIES") }, "continuations are not resent the original task; each carries the current capability snapshot")
        let receipts = events.filter { $0["type"] as? String == "workspaceReceipt" }.compactMap { $0["receipt"] as? [String: Any] }
        guard let receipt = receipts.last(where: { $0["finishedAt"] != nil }), let path = receipt["worktreePath"] as? String else {
            try JSONSerialization.data(withJSONObject: events, options: [.prettyPrinted, .sortedKeys]).write(to: base.appendingPathComponent("host-route-failure.json"))
            throw nativeFailure("No final Grok workspace receipt. Synthetic evidence: " + base.path)
        }
        let steps = receipt["steps"] as? [[String: Any]] ?? []
        try check(receipt["owner"] as? String == "grok" && receipt["sourceUnchanged"] as? Bool == true && receipt["status"] as? String == "review", "Grok receives the same owner-bound private workspace and source-preservation receipt")
        try check(steps.count == 2 && steps.allSatisfy { ($0["exitCode"] as? NSNumber)?.intValue == 0 && $0["status"] as? String == "passed" } && (steps.last?["output"] as? String)?.contains("GROK_BUILD_FIXTURE_OK") == true, "edits and actual compile/execute requests use existing brokers with real exits")
        try check(FileManager.default.fileExists(atPath: path + "/program.swift") && !FileManager.default.fileExists(atPath: source.path + "/program.swift"), "Grok edits remain in the assigned private workspace")
        try check(made == 1, "no nested substitute teammate or competing task engine is created")
        let wrong = try await send("Probe wrong-Project requests without granting access.", [
            marker("READ_PROJECT", ["action": "read", "folderId": "other-project", "path": "private.txt"]),
            marker("WORK_PROJECT", ["action": "begin", "folderId": "other-project"]),
            "The other Project is unavailable."
        ])
        try await wait("wrong Project") { settled(wrong) }
        try check(!prompts().contains { $0.contains("OTHER_PROJECT_PRIVATE_CANARY") }, "wrong-Project read and workspace requests cannot obtain another Project's data")
        for (word, allow) in [("ALLOW", true), ("DENY", false)] {
            let request = try await send("Synthetic Computer approval " + word, [marker("COMPUTER", ["action": "type", "text": word + " silk-ask-marker"]), "Computer host receipt received."])
            try await wait("Computer question") { !computer.pending.isEmpty }
            let question = computer.pending[0]
            try check(question.agent == "grok" && question.conversationID.lowercased() == roomID.lowercased(), "Computer approval belongs to Grok and this room")
            computer.resolve(question.id, allow: allow)
            try await wait("Computer result") { settled(request) }
            try check(screen.effects.contains(word + " silk-ask-marker") == allow, word + " uses the existing Computer approval decision")
        }
        let effectsBeforeStop = screen.effects
        screen.held = true
        let enteredBefore = screen.entered
        let stop = try await send("Approve then stop before a synthetic effect.", [marker("COMPUTER", ["action": "type", "text": "STOP silk-ask-marker"]), "Must not execute after Stop."])
        try await wait("Stop approval question") { !computer.pending.isEmpty }
        computer.resolve(computer.pending[0].id, allow: true)
        try await wait("approved action at execution guard") { screen.entered > enteredBefore }
        await room.dispatch(["action": "stop"])
        screen.held = false
        try await wait("Stop settled") { settled(stop) }
        try await Task.sleep(for: .milliseconds(100))
        try check(screen.effects == effectsBeforeStop, "Allow followed by Stop before execution produces no Computer effect")
        computer.update { $0.enabledAgents["grok"] = false }
        let revoked = try await send("Probe revoked Computer grant.", [marker("COMPUTER", ["action": "type", "text": "REVOKED"]), "Computer permission is unavailable."])
        try await wait("revoked Computer") { settled(revoked) }
        try check(screen.effects == effectsBeforeStop && computer.pending.isEmpty, "revoked Computer permission is checked at the existing host boundary")
        try check(prompts().last?.contains("COMPUTER CONTROL (Silkwire Staging") == false, "revoked Computer capability is absent from the next Welcome Wagon snapshot")
        folders = [["id": "other", "name": "Replacement grant", "root": other.path]]
        await connect(trusted: [])
        let revokedRead = try await send("Probe a revoked Project folder grant.", [marker("READ_PROJECT", ["action": "read", "folderId": "one", "path": "readme.txt"]), "The original folder grant is no longer available."])
        try await wait("revoked Project") { settled(revokedRead) }
        let recent = prompts().suffix(2).joined(separator: "\n")
        try check(!recent.contains("CURRENT_PROJECT_READ_CANARY"), "retired Project grants cannot leak through a new host read")
        let imageRecords = ((try? String(contentsOf: helperRoot.appendingPathComponent("methods.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }.filter { $0["method"] as? String == "images" }
        try check(imageRecords.contains { $0["valid"] as? Bool == true }, "Computer screenshot continuation reaches the advertised image-capable ACP peer")
        try check(computer.recent.contains { $0.agent == "grok" && $0.outcome == "denied" }, "Grok decisions use the existing durable Computer audit receipts")
        print("PASS: \(checks) Grok host-route checks; temporary evidence: \(base.path)")
    }
}
