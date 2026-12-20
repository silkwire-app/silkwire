import Foundation
import Darwin

// Offline regressions: only a self-hosted mock RPC executable, never a provider,
// account, credential file, real settings parser or network connection.
@main struct CodexLaunchConfigurationTests {
    private static let fixtureFeatures = ["view_image", "image_generation", "shell_tool", "multi_agent", "multi_agent_v2", "apps", "plugins", "hooks", "code_mode", "code_mode_host", "skill_search", "memories", "goals", "remote_plugin", "enable_mcp_apps", "skill_mcp_dependency_install"]

    // Model the reported layered-discovery defect independently of the client:
    // a missing/wrong cwd omits a project server, but thread creation sees both.
    // The marker represents a server start; no MCP server is actually launched.
    private static func fixture() throws {
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let projectName = "project." + directory.lastPathComponent
        let names: Set<String> = ["user-sentinel", projectName]
        let log = directory.appendingPathComponent("rpc.jsonl")
        while let line = readLine() {
            let message = try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
            guard let method = message["method"] as? String else { continue }
            let params = message["params"] as? [String: Any] ?? [:]
            var recorded: [String: Any] = ["method": method]
            for key in ["cwd", "includeLayers", "config", "threadId", "excludeTurns"] { recorded[key] = params[key] }
            var record = try JSONSerialization.data(withJSONObject: recorded, options: [.sortedKeys]); record.append(10)
            if !FileManager.default.fileExists(atPath: log.path) { try Data().write(to: log) }
            let handle = try FileHandle(forWritingTo: log); try handle.seekToEnd(); try handle.write(contentsOf: record); try handle.close()
            guard let id = message["id"] else { continue }
            var result: [String: Any] = [:]
            var failure: [String: Any]?
            switch method {
            case "initialize": break
            case "config/read":
                var servers: [String: Any] = ["user-sentinel": ["command": "/inert/user"]]
                if let supplied = params["cwd"] as? String,
                   URL(fileURLWithPath: supplied).resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path {
                    servers[projectName] = ["command": "/inert/project"]
                }
                var map: [String: Any] = servers
                if directory.lastPathComponent == "malformed" { map = ["bad": "not a table"] }
                result = ["config": ["model_provider": "openai", "web_search": "disabled", "features": Dictionary(uniqueKeysWithValues: fixtureFeatures.map { ($0, false) }), "mcp_servers": map]]
            case "account/read": result = ["account": ["type": "chatgpt"]] // Synthetic, not an account check.
            case "model/list": result = ["data": [["isDefault": true, "model": "fixture-model"]]]
            case "thread/start", "thread/resume":
                let mcp = (params["config"] as? [String: Any])?["mcp_servers"] as? [String: Any] ?? [:]
                if names.contains(where: { (mcp[$0] as? [String: Any])?["enabled"] as? Bool != false }) {
                    try Data("synthetic startup".utf8).write(to: directory.appendingPathComponent("server-started"))
                }
                if method == "thread/resume", params["threadId"] as? String == "missing-rollout" {
                    failure = ["message": "no rollout found"]
                } else {
                    result = ["thread": ["id": "fixture-thread", "status": "idle"], "sandbox": ["type": "readOnly", "networkAccess": false], "approvalPolicy": "on-request", "approvalsReviewer": "user", "cwd": directory.path, "instructionSources": [], "modelProvider": "openai", "model": "fixture-model"]
                }
            case "thread/read": result = ["thread": ["id": "fixture-thread", "status": "idle"]]
            case "thread/turns/list": result = ["data": []]
            case "mcpServerStatus/list":
                let tools: [String: Any] = FileManager.default.fileExists(atPath: directory.appendingPathComponent("server-started").path) ? ["sentinel_noop": [:]] : [:]
                result = ["data": [["name": projectName, "tools": tools]]]
            case "experimentalFeature/list": result = ["data": fixtureFeatures.map { ["name": $0, "enabled": false] as [String: Any] }]
            default: failure = ["message": "Unexpected fixture method"]
            }
            let response: [String: Any] = failure.map { ["id": id, "error": $0] } ?? ["id": id, "result": result]
            var data = try JSONSerialization.data(withJSONObject: response, options: [.sortedKeys]); data.append(10)
            try FileHandle.standardOutput.write(contentsOf: data)
        }
    }

    @MainActor static func main() async throws {
        if CommandLine.arguments.dropFirst().first == "app-server" { try fixture(); return }
        setbuf(stdout, nil)
        var checks = 0
        func check(_ condition: Bool, _ name: String) {
            checks += 1
            guard condition else { fatalError("FAIL: \(name)") }
            print("PASS: \(name)")
        }
        let arguments = try NativeCodexRPC.launchArguments()
        check(Array(arguments.prefix(3)) == ["app-server", "--listen", "stdio://"], "the transport still uses the app-server stdio protocol")
        check((arguments.count - 3) % 2 == 0, "every launch override has a separate -c argument")
        var overrides: [String: Any] = [:]
        for i in stride(from: 3, to: arguments.count, by: 2) {
            check(arguments[i] == "-c", "override flag is separate from its value")
            let pair = arguments[i + 1].split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { fatalError("FAIL: malformed launch override") }
            overrides[pair[0]] = try JSONSerialization.jsonObject(with: Data(pair[1].utf8), options: [.fragmentsAllowed])
        }
        check(!overrides.keys.contains(where: { $0 == "mcp_servers" || $0.hasPrefix("mcp_servers.") }), "fresh installs never receive partial or invented MCP server definitions")
        check(overrides["model_provider"] as? String == "openai", "provider routing remains pinned to OpenAI")
        check(overrides["approvals_reviewer"] as? String == "user", "the runtime cannot approve its own tools")
        check(overrides["web_search"] as? String == "disabled", "web search stays disabled")
        check(overrides["project_doc_max_bytes"] as? Int == 0, "project-document loading stays disabled")
        check(overrides["features.remote_control"] as? Bool == false, "remote control stays disabled")
        let disabled = ["view_image", "image_generation", "shell_tool", "multi_agent", "multi_agent_v2", "apps", "plugins", "hooks", "code_mode", "code_mode_host", "skill_search", "memories", "goals", "remote_plugin", "enable_mcp_apps", "skill_mcp_dependency_install"]
        for name in disabled {
            check(overrides["features." + name] as? Bool == false, "feature remains disabled: \(name)")
        }
        check(try NativeCodexRPC.disabledMCPServers(in: [:]).isEmpty, "a new profile with no server map produces no server overrides")
        check(try NativeCodexRPC.disabledMCPServers(in: ["mcp_servers": [String: Any]()]).isEmpty, "an empty server map needs no dummy command")
        let servers: [String: Any] = [
            "computer-use": ["command": "/fixture/computer", "enabled": true],
            "node_repl": ["command": "/fixture/node", "enabled": false],
            "other.layered.server": ["url": "https://fixture.invalid/mcp", "enabled": true]
        ]
        let effective: [String: Any] = ["mcp_servers": servers]
        let mcp = try NativeCodexRPC.disabledMCPServers(in: effective)
        check(Set(mcp.keys) == Set(servers.keys), "all effective server names are covered, including arbitrary and layered names")
        for name in servers.keys {
            let value = mcp[name] as? [String: Any]
            check(value?["enabled"] as? Bool == false && value?.count == 1, "thread override only disables existing server: \(name)")
        }
        check((effective["mcp_servers"] as? NSDictionary)?.isEqual(to: servers) == true, "building overrides never mutates the effective config")
        let one = try NativeCodexRPC.disabledMCPServers(in: ["mcp_servers": ["other": ["command": "/fixture/other"]]])
        check(Set(one.keys) == ["other"], "unrelated installations do not acquire computer-use or node_repl stubs")
        for invalid: Any in ["bad map", ["bad server": "not a table"], NSNull()] {
            do {
                _ = try NativeCodexRPC.disabledMCPServers(in: ["mcp_servers": invalid])
                check(false, "malformed effective MCP config must fail closed")
            } catch { check(true, "malformed effective MCP config is refused") }
        }
        let source = try String(contentsOfFile: "Sources/Silkwire/NativeCodexTransport.swift", encoding: .utf8)
        check(source.contains("var arguments = try Self.launchArguments()"), "RPC construction uses the tested launch arguments")
        check(source.contains("let mcp = try NativeCodexRPC.disabledMCPServers(in: config)"), "thread configuration uses tested effective-server overrides")
        check(source.contains("Codex MCP tools remain exposed.") && source.contains("Codex inventory was incomplete."), "MCP tool exposure and incomplete inventories still fail closed")
        check(source.contains("sandbox[\"type\"] as? String == \"readOnly\"") && source.contains("Deny EVERY request originating at the runtime"), "read-only verification and runtime request denial remain in place")
        let setup = try String(contentsOfFile: "Sources/Silkwire/NativeProviderSetup.swift", encoding: .utf8)
        check(setup.contains("NativeCodexRPC(executable: codex"), "account setup shares the corrected RPC launch path")
        let settingsCategory = "Codex couldn't read its settings (configuration error)."
        for text in ["Error: invalid transport\nin `mcp_servers.computer-use`", "INVALID TRANSPORT\npassword: two word secret\nPIN: 1234"] {
            check(NativeCodexRPC.diagnosticCategory(from: Data(text.utf8)) == settingsCategory, "invalid transport produces only the fixed settings category")
        }
        check(NativeCodexRPC.diagnosticCategory(from: Data()) == nil, "empty stderr does not invent a cause")
        check(NativeCodexRPC.diagnosticCategory(from: Data("two word secret 1234".utf8)) == "Codex stopped with an error Silkwire doesn't recognize yet.", "unknown stderr remains a fixed generic category")

        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("codex-layered-rpc-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
        func folder(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        func records(_ directory: URL) throws -> [[String: Any]] {
            try String(contentsOf: directory.appendingPathComponent("rpc.jsonl"), encoding: .utf8).split(separator: "\n").map {
                try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
            }
        }
        func connect(_ directory: URL, saved: ProviderIdentity?, label: String) async throws -> ProviderIdentity {
            let transport = NativeCodexTransport(directory: directory, executable: executable)
            defer { transport.close() }
            let identity: ProviderIdentity
            do { identity = try await transport.connect(saved, capabilities: "Synthetic Project selection only; no grants.") }
            catch {
                print("Mock handshake failed: " + label)
                print(try String(contentsOf: directory.appendingPathComponent("rpc.jsonl"), encoding: .utf8))
                throw error
            }
            let log = try records(directory)
            let discovery = log.last { $0["method"] as? String == "config/read" }!
            let threads = log.filter { ["thread/start", "thread/resume"].contains($0["method"] as? String ?? "") }
            let latest = threads.last!
            check(discovery["cwd"] as? String == directory.path && discovery["includeLayers"] as? Bool == false, "\(label): discovery uses the exact resolved conversation folder")
            check(latest["cwd"] as? String == discovery["cwd"] as? String, "\(label): discovery and creation/resume folders match on the wire")
            for thread in threads {
                let overrides = (thread["config"] as? [String: Any])?["mcp_servers"] as? [String: Any] ?? [:]
                check(Set(overrides.keys) == ["user-sentinel", "project." + directory.lastPathComponent], "\(label): every thread request covers both synthetic configuration layers")
                check(overrides.values.allSatisfy { ($0 as? [String: Any])?["enabled"] as? Bool == false }, "\(label): every discovered server is disabled before creation/resume")
            }
            check(!fm.fileExists(atPath: directory.appendingPathComponent("server-started").path), "\(label): no synthetic server-start marker")
            check(!log.contains { $0["method"] as? String == "turn/start" }, "\(label): no model turn is sent")
            check(log.firstIndex { $0["method"] as? String == "config/read" }! < log.firstIndex { ["thread/start", "thread/resume"].contains($0["method"] as? String ?? "") }!, "\(label): directory-aware discovery precedes thread requests")
            if saved != nil {
                check(threads.contains { $0["method"] as? String == "thread/resume" && $0["threadId"] as? String == saved!.id && $0["excludeTurns"] as? Bool == true }, "\(label): the saved thread is actually resumed without transcript replay")
            }
            return identity
        }
        let original = try folder("original folder")
        var saved = try await connect(original, saved: nil, label: "fresh thread")
        saved.started = true
        let changed = try folder("changed selected folder")
        _ = try await connect(changed, saved: saved, label: "saved thread reopened in a changed Project folder")
        _ = try await connect(original, saved: saved, label: "retained transport folder differs from the later selection")
        var unstarted = ProviderIdentity(id: "missing-rollout"); unstarted.started = false
        let fallback = try folder("resume fallback")
        _ = try await connect(fallback, saved: unstarted, label: "missing unstarted rollout replacement")
        check(try records(fallback).filter { ["thread/start", "thread/resume"].contains($0["method"] as? String ?? "") }.count == 2, "fallback exercises both resume and replacement start with the same disable map")

        let malformed = try folder("malformed")
        let rejected = NativeCodexTransport(directory: malformed, executable: executable)
        defer { rejected.close() }
        do {
            _ = try await rejected.connect(nil, capabilities: "Synthetic only")
            check(false, "malformed layered map must stop before thread creation")
        } catch {
            check(!((try records(malformed)).contains { ["thread/start", "thread/resume"].contains($0["method"] as? String ?? "") }), "malformed layered map stops before any thread request")
        }

        // Positive control: deliberately repeat the old discovery omission against
        // the mock, proving the fixture exposes a missed project server.
        let control = try folder("positive control")
        let rpc = try NativeCodexRPC(executable: executable, directory: control, onEvent: { _ in }, onClose: { _ in })
        defer { rpc.close() }
        _ = try await rpc.request("initialize")
        let raw = try await rpc.request("config/read", ["includeLayers": false])
        let incomplete = try NativeCodexRPC.disabledMCPServers(in: raw["config"] as! [String: Any])
        _ = try await rpc.request("thread/start", ["cwd": control.path, "config": ["mcp_servers": incomplete]])
        check(fm.fileExists(atPath: control.appendingPathComponent("server-started").path), "positive control reproduces synthetic project-server startup when cwd is omitted")
        print("PASS: \(checks) offline Codex launch/configuration and mock start/resume checks; no live provider or actual MCP server was tested")
    }
}
