import Foundation
import Darwin

@main @MainActor struct RefusalReasonsTests {
    static var failures = 0
    static func check(_ condition: Bool, _ label: String) {
        print((condition ? "PASS " : "FAIL ") + label)
        if !condition { failures += 1 }
    }
    static func main() async throws {
        setbuf(stdout, nil)
        let root = TestIsolation.place(.temporary).appendingPathComponent("BlockFixtures")
        let source = root.appendingPathComponent("Sources/Shared")
        let other = root.appendingPathComponent("Other")
        let fm = FileManager.default
        try fm.createDirectory(at: source.appendingPathComponent("handoffs/X"), withIntermediateDirectories: true)
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        let target = source.appendingPathComponent("handoffs/X/RECEIPT.md")
        try Data("first".utf8).write(to: target)
        try Data("other".utf8).write(to: source.appendingPathComponent("RECEIPT.md"))
        try fm.createSymbolicLink(at: source.appendingPathComponent("link"), withDestinationURL: other)
        let access = NativeProjectAccess()
        access.update(grants: [.init(id: "shared", name: "Design Assets", root: source)])
        check(GuestSeatText.readManual(folders: access.grantedFolders).contains("Design Assets — " + source.path), "guest label has real path")
        let outside = NativeProjectReadRequest(action: "read", path: "~/Documents/X/RECEIPT.md")
        do { _ = try access.perform(outside); check(false, "unshared read refused") }
        catch { check(error.localizedDescription.contains("A possible copy is at " + target.path + ". Verify its checksum or revision before relying on it."), "longest matching suffix wins without content comparison") }
        let missing = NativeProjectReadRequest(action: "read", path: other.path + "/absent.md")
        let reason = access.outside(missing)
        check(reason?.cause == .rule && reason?.sentence.contains("Jason can share this folder in Project settings.") == true, "no match names sharing rule")
        let switched = access.outside(missing, computer: true)!
        check(switched.cause == .route && switched.sentence.contains("Computer Control is on"), "Computer Control suggestion only when enabled")
        let secret = "sk-" + String(repeating: "q", count: 22)
        let list = BlockList(directory: root)
        let mac = BuildCheck.reason(NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM)), during: "source")
        let cases: [(BlockReason,BlockCause)] = [
            (mac,.mac), (.local("Workspace access is off. Nothing ran.", lane: .workspace),.rule),
            (.local("This action is on the ask-first list.", lane: .guest),.rule),
            (.local("Trusted workspace file-data budget reached (8 MB).", lane: .workspace),.rule),
            (.local("Invalid JSON", lane: .project),.format), (switched,.route),
            (.provider(.parse(["error":["code":"sandbox_denied"]],provider:"OpenClaw"),provider:"OpenClaw",last:"read",event:"failure"),.sandbox),
            (.provider(.parse(["errorMessage":"permission denied","content":"sandbox denied"],provider:"OpenClaw"),provider:"OpenClaw",last:"read",event:"failure"),.unknown)]
        for (i, item) in cases.enumerated() {
            list.record(item.0, agent: "eve", lane: .workspace, action: "run", command: "/usr/bin/false --token " + secret)
            check(item.0.cause == item.1 && list.history.entries.count == i + 1, "case \(i + 1) recorded once as \(item.1.rawValue)")
        }
        let data = try Data(contentsOf: root.appendingPathComponent("Block list.json"))
        let text = String(decoding: data, as: UTF8.self)
        check(!text.contains(secret) && !text.contains("--token") && list.history.entries.allSatisfy { $0.target == "false" }, "program only, no command arguments")
        list.mark(.rule, build: "41")
        list.record(.limit, agent: "eve", lane: .project, action: "read", path: "README.md")
        let reopened = BlockList(directory: root)
        check(reopened.history.entries.count == cases.count + 1 && reopened.entries(.rule).count - (reopened.history.fixes[BlockCause.rule.rawValue]?.count ?? 0) == 1, "fix and one recurrence survive reopening")
        reopened.clear()
        check(BlockList(directory: root).history.entries.isEmpty && BlockList(directory: root).history.fixes.isEmpty, "clearing removes blocks and fix marks")
        try fm.removeItem(at: source.appendingPathComponent("link"))
        func git(_ args: [String]) async throws -> String {
            let command = ["-c","user.name=Fixture","-c","user.email=fixture@example.org"] + args
            let result = try await NativeProcess.run(executable: "/usr/bin/git", arguments: command, directory: source,
                environment: ["PATH":"/bin:/usr/bin","GIT_CONFIG_GLOBAL":"/dev/null","GIT_CONFIG_NOSYSTEM":"1","GIT_OPTIONAL_LOCKS":"0"])
            guard result.exitCode == 0 else { throw nativeFailure("Fixture Git failed") }
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func commit() async throws -> String {
            _ = try await git(["add","."]); _ = try await git(["commit","-qm","fixture"])
            return try await git(["rev-parse","HEAD"])
        }
        _ = try await git(["init"])
        let old = try await commit()
        try Data("second".utf8).write(to: target)
        let latest = try await commit()
        var receipts = [[String:Any]]()
        let storage = root.appendingPathComponent("Private")
        func builder() -> NativeBuilder { NativeBuilder(onReceipt: { receipts.append($0) }, storageRoot: storage) }
        let success = await builder().checkOnly(source: source)
        for item in success.items { print("PROBE", item.title, item.outcome.rawValue, item.detail) }
        check(success.items.count == 6 && success.failure == nil && success.base == latest, "all six checks pass on current checkout")
        let bad = await builder().checkOnly(source: source, revision: "deadbeef")
        check(bad.failure?.sentence.contains("starting revision") == true && bad.base == nil, "unknown revision has no fallback")
        let readOnly = builder()
        readOnly.testReadOnly = true
        let denied = await readOnly.checkOnly(source: source)
        check(denied.items.contains { $0.action == "workspace" && $0.outcome == .failed }, "read-only command sandbox fails write probe")
        let warning = await builder().checkOnly(source: source, optionalTool: "missing-fixture-tool")
        check(warning.items.contains { $0.outcome == .warning } && warning.failure == nil, "missing optional tool warns only")
        let unchanged = try await git(["status","--porcelain"])
        let inventory = try fm.contentsOfDirectory(atPath: storage.path)
        check(receipts.isEmpty && inventory.isEmpty && unchanged.isEmpty && (try? Data(contentsOf: target)) == Data("second".utf8), "no build receipt, leftover checkout or source changes")
        let sandbox = WorkspaceEnvironment(staging: true, library: root)
        let workspaces = NativeTrustedWorkspaces(storage: root.appendingPathComponent("Team Workspaces"),
            sandbox: sandbox, ownership: HostOwnershipDefault.coordinator, receipt: { _, _ in })
        try workspaces.configure(grants: [.init(id: "fixture", name: "Design Assets", root: source)], trustedIDs: ["fixture"])
        do {
            _ = try await workspaces.perform(["action":"begin", "folderId":"fixture", "revision":"deadbeef"], agent:"eve", task:"Fixture")
            check(false, "invalid revision refused")
        } catch {
            check(!workspaces.active("eve") && error.localizedDescription.contains("starting revision"), "missing base creates no active workspace")
        }
        let pinned = try await workspaces.perform(["action":"begin", "folderId":"fixture", "revision":String(old.prefix(10))], agent:"eve", task:"Fixture")
        check(pinned["baseCommit"] as? String == old && workspaces.active("eve"), "ordinary begin resolves and pins the requested base after a refusal")
        _ = try await workspaces.perform(["action":"finish"], agent:"eve", task:"Fixture")
        let current = try await git(["rev-parse","HEAD"])
        check(current == latest, "checking out an older base leaves the shared source at its newer revision")
        let engine = builder()
        let started = try await engine.beginTrusted(source: source, task: "Verify source", owner: "eve", revision: String(old.prefix(10)))
        let contents = try await engine.trustedOperation(["action":"read","path":"handoffs/X/RECEIPT.md"])
        check(started["baseCommit"] as? String == old && contents["content"] as? String == "first", "older requested revision actually used as base")
        let failed = try await engine.trustedOperation(["action":"run","command":"printf 'Browser executable missing\\n' >&2; exit 17"])
        check(failed["ok"] as? Bool == false && (failed["output"] as? String)?.contains("Browser executable missing") == true, "real isolated failure retains stderr")
        let done = try await engine.finishTrusted(summary: "Synthetic test")
        let commands = NativeWorkspaceReceipt.boundedResult(done, action: "finish")["commands"] as? [[String:Any]]
        check((commands?.first?["output"] as? String)?.contains("Browser executable missing") == true, "finish gives the failed command's output to the teammate")
        let output = NativeBuilder.failureOutput(String(repeating:"x",count:65000) + "\nFailure --token " + secret)
        check(!output.contains(secret) && output.contains("Failure") && output.count < 2000, "bounded and redacted diagnostics preserve tail")
        try Data(#"{"devDependencies":{"@playwright/test":"1.0.0"},"scripts":{"test":"touch SHOULD_NOT_RUN"}}"#.utf8).write(to: source.appendingPathComponent("package.json"))
        _ = try await commit()
        let browser = await builder().checkOnly(source: source)
        for item in browser.items where item.outcome != .pass { print("BROWSER", item.detail) }
        check(browser.failure == nil && browser.items.contains { $0.action == "browser" && $0.outcome == .warning }, "missing browser-test dependency warns separately from Node")
        let ready = builder()
        let opened = try await ready.beginTrusted(source: source, task: "Check browser readiness", owner: "eve")
        check(ready.trustedActive && (opened["steps"] as? [[String:Any]])?.isEmpty == true, "browser warning permits begin without starting a build command")
        _ = try await ready.finishTrusted(summary: "Browser check")
        check(try await git(["status","--porcelain"]).isEmpty && !fm.fileExists(atPath: source.appendingPathComponent("SHOULD_NOT_RUN").path), "manifest script never executed and project unchanged")
        exit(failures == 0 ? 0 : 1)
    }
}
