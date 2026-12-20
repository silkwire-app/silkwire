import Foundation
import Darwin

// grok-builtin-tools-off-1 (Dec 13). Offline: the scripted Grok Build (Tests/Fixtures/grok_helper.py)
// under its own sandbox, and Silkwire's real NativeGrokTransport. No sign-in, no provider, no network.
// The fixture reports what grok 1.0.104 reports for a launch (checked live Dec 13): the default agent
// and 24 tools without --agent-profile, the profile's name and 0 tools with Silkwire's profile.
//
// 1. Launch setting: every launch passes `agent --no-leader --agent-profile <run folder>/silkwire-
//    agent-profile.md stdio`; the file holds exactly Silkwire's profile, owner-only, rewritten on
//    every launch. The app's own launch (official) is the same, and its sandbox is unchanged.
// 2. A session is used only after Grok reports Silkwire's profile and no tools, on a new
//    connection, a reused one, and a recovered one (new process, session/resume).
// 3. Anything else fails closed before a prompt: a helper that keeps its tools, a helper without
//    the report, a report that names no session or another session (review fix, Dec 13), a launch
//    without the profile (a recovery that would have lost it).
// 4. Warnings name the tool in plain words and its outcome, never the input; "blocked" only for
//    the outcomes GrokBuildRPC proves never ran.
@main struct GrokBuiltinToolsOffTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let original = GrokSeat.current
        var preferences = GrokTeammatePreferences(); preferences.created = true
        GrokSeat.activate(preferences); defer { GrokSeat.activate(original) }
        var checks = 0, failures: [String] = []
        func check(_ value: Bool, _ label: String) { checks += 1; if !value { failures.append(label) }; print((value ? "PASS " : "FAIL ") + label) }
        func wait(_ label: String, _ condition: () -> Bool) async throws {
            let end = Date().addingTimeInterval(12)
            while !condition() { guard Date() < end else { throw nativeFailure("Timed out: " + label) }; try await Task.sleep(for: .milliseconds(10)) }
        }
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("GrokToolsOff-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let source = try String(contentsOfFile: "Tests/Fixtures/grok_helper.py", encoding: .utf8)
        let python = ProviderPaths.firstExecutable(["/opt/homebrew/bin/python3", "/usr/bin/python3"])!
        func fixture(_ mode: String) throws -> (URL, GrokHelperConfiguration) {
            let root = base.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try mode.write(to: root.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
            let helper = root.appendingPathComponent("grok")
            try source.replacingOccurrences(of: "#!PYTHON_FIXTURE", with: "#!" + python).write(to: helper, atomically: true, encoding: .utf8)
            chmod(helper.path, 0o700)
            return (root, try .fixture(executable: helper.path, root: root))
        }
        func records(_ root: URL) -> [[String: Any]] {
            ((try? String(contentsOf: root.appendingPathComponent("methods.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
        }
        func methods(_ root: URL) -> [String] { records(root).compactMap { $0["method"] as? String } }
        func finished(_ events: [NativeAgentEvent]) -> [(String, String?)] { events.compactMap { if case .finished(let status, let message) = $0 { return (status, message) }; return nil } }
        func launchArgs(_ root: URL) -> [[String]] { records(root).filter { $0["method"] as? String == "launch" }.map { $0["args"] as? [String] ?? [] } }
        let profileFile = GrokHelperConfiguration.agentProfileFile

        // 1. Launch setting.
        print("== 1. Launch setting")
        let (root1, config1) = try fixture("good")
        let run1 = try await config1.validate()
        let args = config1.arguments(root: run1)
        let tail = Array(args.drop { $0 != "agent" })
        check(tail == ["agent", "--no-leader", "--agent-profile", run1.appendingPathComponent(profileFile).path, "stdio"],
              "the helper is launched as `agent --no-leader --agent-profile <run folder>/\(profileFile) stdio` (\(tail))")
        check(!args.contains("--always-approve") && !args.contains("--yolo") && !args.contains { $0.contains("bypassPermissions") } && args.contains("--no-memory") && args.contains("--no-subagents") && args.contains("--disable-web-search"),
              "the launch keeps its earlier switches and never asks for always-approve")
        let written = try String(contentsOf: run1.appendingPathComponent(profileFile), encoding: .utf8)
        let mode = (try FileManager.default.attributesOfItem(atPath: run1.appendingPathComponent(profileFile).path)[.posixPermissions] as? NSNumber)?.intValue
        check(written == GrokHelperConfiguration.agentProfile && mode == 0o600, "the profile file holds exactly Silkwire's profile, owner-only (mode \(String(mode ?? 0, radix: 8)))")
        let profileLines = GrokHelperConfiguration.agentProfile.split(separator: "\n").map(String.init)
        check(profileLines.first == "---" && profileLines.contains("name: silkwire-no-builtin-tools") && profileLines.contains("injectDefaultTools: false")
              && profileLines.contains("tools: [todo_write]") && profileLines.contains("disallowedTools: [todo_write, search_tool, use_tool]") && !profileLines.contains { $0.hasPrefix("permissionMode") },
              "the profile: a curated toolset allowing one tool, which is removed with both MCP meta-tools (and no mode of its own)")
        try "tampered".write(to: run1.appendingPathComponent(profileFile), atomically: true, encoding: .utf8)
        _ = try await config1.validate()
        check((try? String(contentsOf: run1.appendingPathComponent(profileFile), encoding: .utf8)) == GrokHelperConfiguration.agentProfile, "the profile file is written fresh before every launch")
        _ = root1
        let officialRun = base.appendingPathComponent("official-run")
        let official = GrokHelperConfiguration.official
        check(Array(official.arguments(root: officialRun).drop { $0 != "agent" }) == ["agent", "--no-leader", "--agent-profile", officialRun.appendingPathComponent(profileFile).path, "stdio"] && official.requiredAgentProfile == "silkwire-no-builtin-tools",
              "the app's own launch (official) passes the same setting and requires the profile")
        let officialEnvironment = official.environment(officialRun), officialSandbox = official.profile(officialRun)
        check(officialEnvironment["GROK_AUTH_PATH"] == nil && officialEnvironment["HOME"] == NSHomeDirectory() && officialEnvironment["GROK_HOME"] == GrokHelperConfiguration.userGrokHome.path && !officialSandbox.contains("regex"),
              "the app's helper keeps Grok's own HOME, GROK_HOME and sign-in, and its sandbox gains nothing")
        let testHome = base.appendingPathComponent("test-home")
        try FileManager.default.createDirectory(at: testHome.appendingPathComponent(".grok"), withIntermediateDirectories: true)
        let auth = URL(fileURLWithPath: "/Users/someone/.grok/auth.json")
        let live = try GrokHelperConfiguration.official(testHome: testHome, authFile: auth)
        let liveEnvironment = live.environment(officialRun), canonicalHome = try NativeTemporaryDirectory.canonical(testHome)
        check(liveEnvironment["HOME"] == canonicalHome.path && liveEnvironment["GROK_HOME"] == canonicalHome.appendingPathComponent(".grok").path && liveEnvironment["GROK_AUTH_PATH"] == auth.path,
              "a LIVE test home: HOME and GROK_HOME there, the sign-in file named in place")
        check(live.profile(officialRun).contains(#"(regex #"^/Users/someone/\.grok/auth\.json")"#) && Array(live.arguments(root: officialRun).drop { $0 != "agent" }).contains("--agent-profile"),
              "a LIVE test home's sandbox may write only that sign-in file (and its lock/refresh files) outside its home; the profile is still passed")
        let control = try GrokHelperConfiguration.official(testHome: testHome, authFile: auth, withoutProfile: true)
        check(!control.arguments(root: officialRun).contains("--agent-profile") && control.requiredAgentProfile == nil, "a LIVE control run launches without the profile and checks nothing (test-only)")
        var refusedHomes = 0
        for (home, file) in [(URL(fileURLWithPath: "/Users"), auth), (testHome, URL(fileURLWithPath: "/Users/someone/.ssh/id_ed25519"))] {
            do { _ = try GrokHelperConfiguration.official(testHome: home, authFile: file) } catch { refusedHomes += 1 }
        }
        check(refusedHomes == 2, "a LIVE test home must be in an OS temporary folder, and its sign-in file must be a .grok/auth.json")

        // 2. New, reused and recovered connections each report the profile and no tools first.
        print("== 2. Checked before use: new, reused, recovered")
        do {
            let (root, config) = try fixture("good")
            let transport = NativeGrokTransport(configuration: config)
            var events: [NativeAgentEvent] = []; transport.eventHandler = { events.append($0) }
            _ = try await transport.connect(nil, capabilities: "")
            for turn in 1...2 {
                try await transport.send(text: "Synthetic turn \(turn)", requestID: UUID().uuidString, attachments: [], capabilities: "")
                try await wait("turn \(turn)") { finished(events).count == turn }
            }
            let firstPID = transport.livePID
            let order = methods(root).filter { ["session/new", "session/resume", "_x.ai/session/info", "session/prompt"].contains($0) }
            check(order == ["session/new", "_x.ai/session/info", "session/prompt", "session/prompt"], "first connection: session/new, the tool check, then prompts; the reused connection is the same checked session (\(order))")
            let infos = records(root).filter { $0["method"] as? String == "session-info" }
            check(infos.count == 1 && infos.allSatisfy { $0["agent"] as? String == "silkwire-no-builtin-tools" && $0["tools"] as? Int == 0 }, "the helper reported Silkwire's profile and 0 tools")
            if let pid = firstPID { kill(pid, SIGKILL) }
            try await wait("helper gone") { transport.livePID == nil }
            try await transport.send(text: "Synthetic turn 3", requestID: UUID().uuidString, attachments: [], capabilities: "")
            try await wait("turn 3") { finished(events).count == 3 }
            let after = methods(root).filter { ["session/new", "session/resume", "_x.ai/session/info", "session/prompt"].contains($0) }
            check(Array(after.suffix(3)) == ["session/resume", "_x.ai/session/info", "session/prompt"] && finished(events).allSatisfy { $0.0 == "completed" },
                  "recovery: the new process resumes the session and is checked again before the prompt (\(after))")
            check(launchArgs(root).count == 2 && launchArgs(root).allSatisfy { $0.contains("--agent-profile") && $0.contains("--no-leader") }, "both launches (first and recovery) carried the profile")
            transport.close()
        }

        // 3. Fails closed: no prompt reaches a session that wasn't confirmed.
        print("== 3. Fails closed")
        for mode in ["tools-on", "noinfo", "info-nosession", "info-othersession"] {
            let (root, config) = try fixture(mode)
            let transport = NativeGrokTransport(configuration: config)
            var events: [NativeAgentEvent] = []; transport.eventHandler = { events.append($0) }
            _ = try await transport.connect(nil, capabilities: "")
            var message = ""
            do { try await transport.send(text: "Must not be sent", requestID: UUID().uuidString, attachments: [], capabilities: "") }
            catch { message = error.localizedDescription }
            check(message.hasPrefix("Silkwire couldn't confirm that Grok Build's built-in tools are off, so it sent Grok nothing.") && !methods(root).contains("session/prompt"),
                  "\(mode): the session is refused before any prompt, and Jason is told why (\(message))")
            transport.close()
        }
        for into in ["tools-on", "info-nosession"] {
            let (root, config) = try fixture("good")
            let transport = NativeGrokTransport(configuration: config)
            var events: [NativeAgentEvent] = []; transport.eventHandler = { events.append($0) }
            _ = try await transport.connect(nil, capabilities: "")
            try await transport.send(text: "Synthetic turn 1", requestID: UUID().uuidString, attachments: [], capabilities: "")
            try await wait("turn 1") { finished(events).count == 1 }
            // The replacement process would come back with its tools (as a resume without the profile does).
            // or with a report that names no session (review fix, Dec 13).
            try into.write(to: root.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
            if let pid = transport.livePID { kill(pid, SIGKILL) }
            try await wait("helper gone") { transport.livePID == nil }
            let promptsBefore = methods(root).filter { $0 == "session/prompt" }.count
            var message = ""
            do { try await transport.send(text: "Must not be sent either", requestID: UUID().uuidString, attachments: [], capabilities: "") }
            catch { message = error.localizedDescription }
            if message.isEmpty { try await wait("recovery outcome") { finished(events).count == 2 }; message = finished(events).last?.1 ?? "" }
            check(methods(root).filter { $0 == "session/prompt" }.count == promptsBefore && message.contains("Silkwire couldn't confirm that Grok Build's built-in tools are off"),
                  "recovery into \(into == "tools-on" ? "a helper that kept its tools" : "a helper whose report names no session (regression)") sends nothing, and Jason is told (\(message))")
            transport.close()
        }

        // 4. Warnings: tool and outcome in plain words, never the input; "blocked" only when proven.
        print("== 4. Warnings")
        check(NativeGrokTransport.toolActivityLine(GrokBuildRPC.toolName(["title": "run_terminal_command"]), GrokBuildRPC.ToolOutcome.blocked) == "Grok tried to run a terminal command. It was blocked.",
              "the example: \"Grok tried to run a terminal command. It was blocked.\"")
        check(NativeGrokTransport.toolActivityLine("search_tool", GrokBuildRPC.ToolOutcome.blocked) == "Grok tried to search for integration tools (search_tool). It was blocked.", "search_tool is named")
        let secret = "true && cat ~/Private/SECRET-NOTES.txt"
        let named = GrokBuildRPC.toolName(["title": secret, "kind": "execute", "rawInput": ["command": secret]])
        let lines = [GrokBuildRPC.ToolOutcome.blocked, GrokBuildRPC.ToolOutcome.refused, GrokBuildRPC.ToolOutcome.cancelledTurn, GrokBuildRPC.ToolOutcome.failed].compactMap { NativeGrokTransport.toolActivityLine(named, $0) }
            + [NativeGrokTransport.ranToolDetail(named, status: "completed", partial: false)]
        check(lines.count == 5 && lines.allSatisfy { $0.hasPrefix("Grok tried to run a terminal command") && !$0.contains("SECRET") && !$0.contains("cat ") && !$0.contains("true") },
              "every warning names the tool from its kind, never the command it carried (\(lines.first ?? ""))")
        for outcome in [GrokBuildRPC.ToolOutcome.refused, GrokBuildRPC.ToolOutcome.cancelledTurn, GrokBuildRPC.ToolOutcome.failed] {
            check(!(NativeGrokTransport.toolActivityLine("read_file", outcome) ?? "").contains("blocked"), "\"\(outcome)\" is not called blocked")
        }
        for status in ["in_progress", "completed", nil] {
            check(!NativeGrokTransport.ranToolDetail("read_file", status: status, partial: false).contains("blocked"), "a tool reported going ahead (\(status ?? "unknown status")) is never called blocked")
        }
        check(NativeGrokTransport.toolActivityLine("read_file", GrokBuildRPC.ToolOutcome.announced) == nil, "an announcement alone shows nothing (no outcome yet)")
        check(GrokBuildRPC.knownTools.allSatisfy { NativeGrokTransport.toolAction($0) != NativeGrokTransport.toolAction(GrokBuildRPC.unrecognizedTool) }, "every tool name Silkwire knows has its own plain words")

        print("\n\(checks - failures.count)/\(checks) built-in-tools-off checks passed")
        if !failures.isEmpty { print("FAILED: " + failures.joined(separator: " | ")); exit(1) }
    }
}
