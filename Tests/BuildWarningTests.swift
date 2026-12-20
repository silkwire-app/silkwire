import Foundation
import Darwin

@main @MainActor struct BuildWarningTests {
    static var failures = 0
    static func check(_ ok: Bool, _ label: String) {
        print((ok ? "PASS " : "FAIL ") + label)
        if !ok { failures += 1 }
    }

    static func main() async throws {
        setbuf(stdout, nil)
        let root = TestIsolation.place(.temporary).appendingPathComponent("Warnings")
        let source = root.appendingPathComponent("Source")
        let fm = FileManager.default
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        func git(_ args: [String]) async throws -> String {
            let result = try await NativeProcess.run(executable: "/usr/bin/git",
                arguments: ["-c","user.name=Fixture","-c","user.email=fixture@example.org"] + args, directory: source,
                environment: ["PATH":"/bin:/usr/bin","GIT_CONFIG_GLOBAL":"/dev/null","GIT_CONFIG_NOSYSTEM":"1"])
            guard result.exitCode == 0 else { throw nativeFailure("Fixture Git failed") }
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func commit(_ name: String, _ value: String) async throws {
            try Data(value.utf8).write(to: source.appendingPathComponent(name))
            _ = try await git(["add","-A"])
            _ = try await git(["commit","-qm","fixture"])
        }
        func builder() -> NativeBuilder { NativeBuilder(onReceipt: { _ in }, storageRoot: root.appendingPathComponent("Private")) }
        func begin(_ engine: NativeBuilder, revision: String? = nil, id: UUID? = nil) async -> [String:Any] {
            do {
                let receipt = try await engine.beginTrusted(source: source, task: "Check warnings", owner: "eve", runID: id, revision: revision)
                for line in BuildCheck.lines(receipt) where line.contains("Warning") { print(line) }
                return receipt
            } catch {
                print("BEGIN REFUSED", error.localizedDescription)
                return [:]
            }
        }
        func warns(_ engine: NativeBuilder, _ action: String, _ word: String) -> Bool {
            engine.trustedActive && engine.buildCheck.failure == nil && engine.buildCheck.items.contains {
                $0.action == action && $0.outcome == .warning && $0.detail.localizedCaseInsensitiveContains(word)
            }
        }
        func run(_ engine: NativeBuilder, _ command: String) async throws -> [String:Any] {
            let result = try await engine.trustedOperation(["action":"run","command":command])
            print("COMMAND", result["status"] ?? "refused", result["exitCode"] ?? "-", result["output"] ?? result["error"] ?? "")
            return result
        }
        func stopped(_ engine: NativeBuilder, _ stage: String, revision: String? = nil) async throws {
            _ = await begin(engine, revision: revision)
            check(!engine.trustedActive && engine.buildCheck.items.contains { $0.action == stage && $0.outcome == .failed }, "\(stage) failure still stops begin")
            if engine.trustedActive { _ = try await engine.finishTrusted(summary: "Unexpected") }
        }

        _ = try await git(["init"])
        try await commit("README.md", "Clean source")
        let manifest = #"{"dependencies":{"silkwire-missing-fixture":"1.0.0"}}"#
        let late = builder()
        _ = await begin(late)
        let added = try await late.trustedOperation(["action":"write","expectedSha256":NSNull(),"path":"package.json","content":manifest])
        check(added["ok"] as? Bool == true, "added dependency after begin")
        let first = try await run(late, "node -p '6 * 7'")
        check(first["ok"] as? Bool == true && (first["output"] as? String)?.contains("42") == true, "new dependency cannot stop the first command")
        check(BuildCheck.lines(first).contains { $0.contains("Warning") && $0.contains("silkwire-missing-fixture") }, "run reports the new dependency warning")
        _ = try await late.finishTrusted(summary: "Late manifest")

        try await commit("package.json", manifest)
        let js = builder()
        let receipt = await begin(js)
        check(warns(js, "tools", "silkwire-missing-fixture") && BuildCheck.lines(receipt).contains { $0.contains("Warning") }, "fresh JavaScript checkout opens and names the missing package")
        if js.trustedActive {
            let edit = try await js.trustedOperation(["action":"write","expectedSha256":NSNull(),"path":"edit.js","content":"console.log(42)"])
            check(edit["ok"] as? Bool == true, "edit with no node_modules")
            let plain = try await run(js, "node edit.js")
            check(plain["ok"] as? Bool == true && (plain["output"] as? String)?.contains("42") == true, "plain Node works")
            let need = try await run(js, #"node -e "require('silkwire-missing-fixture')""#)
            check(need["status"] as? String == "failed" && (need["output"] as? String)?.contains("Cannot find module 'silkwire-missing-fixture'") == true, "Node reports its own missing module error")
            let next = try await run(js, "printf still-here")
            check(next["ok"] as? Bool == true && (next["output"] as? String)?.contains("still-here") == true, "unrelated command succeeds after missing module")
            // Shell-local stand-in, with no registry or package manager involved.
            let install = try await run(js, #"npm() { printf 'fixture npm failed: %s\n' "$1" >&2; return 37; }; npm install"#)
            check(install["exitCode"] as? Int32 == 37 && (install["output"] as? String)?.contains("fixture npm failed: install") == true, "simulated npm install starts and reports its own error")
            let refused = try await run(js, "printf " + "sk-" + String(repeating:"q", count:22))
            check((refused["error"] as? String)?.contains("without credentials") == true && refused["exitCode"] == nil, "credential-bearing command still refused before execution")
            let done = try await js.finishTrusted(summary: "Fixture")
            let steps = NativeWorkspaceReceipt.boundedResult(done, action: "finish")["commands"] as? [[String:Any]] ?? []
            check(steps.count == 4 && (steps.last?["output"] as? String)?.contains("fixture npm failed: install") == true, "receipt retains install stderr and has no prohibited step")
        }

        try await stopped(builder(), "revision", revision: "no-such-fixture-base")
        let dirty = source.appendingPathComponent("pending")
        try Data("pending".utf8).write(to: dirty)
        try await stopped(builder(), "source")
        try fm.removeItem(at: dirty)
        // This sandbox rule only removes write access to the private checkout.
        let readOnly = builder()
        readOnly.testReadOnly = true
        try await stopped(readOnly, "workspace")
        let id = UUID()
        let privateRoot = root.appendingPathComponent("Private").appendingPathComponent(id.uuidString)
        try fm.createDirectory(at: privateRoot, withIntermediateDirectories: true)
        try Data("obstruction".utf8).write(to: privateRoot.appendingPathComponent("transfer"))
        let transfer = builder()
        _ = await begin(transfer, id: id)
        check(!transfer.trustedActive && transfer.buildCheck.items.contains { $0.action == "transfer" && $0.outcome == .failed }, "unusable handoff folder still stops begin")
        try fm.removeItem(at: source.appendingPathComponent("package.json"))
        try await commit("requirements.txt", "silkwire-missing-requirement==1.0.0\n")
        let python = builder()
        _ = await begin(python)
        check(warns(python, "tools", "silkwire-missing-requirement"), "Python requirement warning names the package")
        if python.trustedActive {
            check(try await run(python, "printf python")["ok"] as? Bool == true, "missing Python requirement permits commands")
            _ = try await python.finishTrusted(summary: "Python")
        }
        try fm.removeItem(at: source.appendingPathComponent("requirements.txt"))
        try await commit("playwright.config.ts", "export default {}")
        let browser = builder()
        _ = await begin(browser)
        check(warns(browser, "browser", "browser"), "Playwright config with no browser warns")
        if browser.trustedActive {
            check(try await run(browser, "printf browser")["ok"] as? Bool == true, "missing browser permits commands")
            _ = try await browser.finishTrusted(summary: "Browser")
        }
        try fm.removeItem(at: source.appendingPathComponent("playwright.config.ts"))
        try await commit("README.md", "Preview fixture")
        let preview = builder()
        preview.testPreviewUnavailable = true
        _ = await begin(preview)
        check(warns(preview, "preview", "preview") && preview.buildCheck.items.last?.action == "transfer", "failed preview warns and handoff probe still runs")
        if preview.trustedActive {
            check(try await run(preview, "printf preview")["ok"] as? Bool == true, "failed preview permits commands")
            _ = try await preview.finishTrusted(summary: "Preview")
        }
        for code: Int32 in [10,11,12,13,14,15,16,17,19,20] {
            var report = BuildCheck()
            report.toolsResult(code)
            check(report.failure == nil && report.items.first?.outcome == .warning, "availability code \(code) only warns")
        }
        let fake = "sk-" + String(repeating: "q", count: 22)
        var names = BuildCheck()
        names.toolsResult(17, output: "@scope/example")
        names.toolsResult(17, output: fake)
        names.toolsResult(20, output: "unsafe\nname")
        check(names.items[0].detail.contains("@scope/example") && !names.items[1].detail.contains(fake) && !names.items[2].detail.contains("unsafe"), "warning names accept scoped packages and withhold credentials or multiline output")
        for code: Int32 in [18,99] {
            var report = BuildCheck()
            report.toolsResult(code)
            check(report.failure != nil, "manifest or unexpected error \(code) remains blocking")
        }
        check(try await git(["status","--porcelain"]).isEmpty, "shared source stays clean")
        exit(failures == 0 ? 0 : 1)
    }
}
