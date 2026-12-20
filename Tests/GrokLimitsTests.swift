import Foundation
import AppKit
import Darwin

/// limits-1, item 3: Grok's reply size (1 MiB) and turn rule (20 min without progress,
/// 60 min at most). Scripted Grok Build (Tests/Fixtures/grok_helper.py) under Grok's own
/// sandbox, real store, room and NativeGrokTransport, synthetic library. No sign-in.
@main struct GrokLimitsTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let old = GrokSeat.current, oldBrief = AgentBriefing.folderOverride
        defer { GrokSeat.activate(old); AgentBriefing.folderOverride = oldBrief }
        let root = try NativeTemporaryDirectory.createWorkspace()
        if NativeSandboxState.isSandboxed {
            let probe = try? await NativeProcess.run(executable: "/usr/bin/sandbox-exec", arguments: ["-p", "(version 1)(allow default)(deny network*)", "/usr/bin/true"], directory: root, environment: ["PATH": "/usr/bin:/bin"], timeoutSeconds: 5, outputLimit: 4096, boundedIO: true)
            if probe?.exitCode != 0 { print("SKIP GrokLimitsTests: nested sandbox refused (sandbox-exec exit \(probe?.exitCode ?? -1))."); exit(77) }
        }
        AgentBriefing.folderOverride = root.appendingPathComponent("AboutYou")
        ConnectionLog.folderOverride = root.appendingPathComponent("Diagnostics")
        let python = ProviderPaths.firstExecutable(["/opt/homebrew/bin/python3", "/usr/bin/python3"])!
        var failures: [String] = [], checks = 0
        func check(_ ok: Bool, _ label: String) { checks += 1; print((ok ? "PASS " : "FAIL ") + label); if !ok { failures.append(label) } }
        func helper(_ name: String, mode: String) throws -> (URL, GrokHelperConfiguration) {
            let peer = root.appendingPathComponent(name + "/peer")
            try FileManager.default.createDirectory(at: peer, withIntermediateDirectories: true)
            let file = peer.appendingPathComponent("grok")
            try String(contentsOfFile: "Tests/Fixtures/grok_helper.py", encoding: .utf8).replacingOccurrences(of: "#!PYTHON_FIXTURE", with: "#!" + python).write(to: file, atomically: true, encoding: .utf8)
            chmod(file.path, 0o700)
            try mode.write(to: peer.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
            return (peer, try GrokHelperConfiguration.fixture(executable: file.path, root: peer))
        }
        func prompts(_ peer: URL) -> Int { ((try? String(contentsOf: peer.appendingPathComponent("prompts.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n").count }

        // The real values.
        check(GrokLimits.replyBytes == 1_048_576, "real: one Grok reply may carry 1 MiB of text (was 160,000 bytes)")
        check(GrokLimits.idleSeconds == 20 * 60 && NativeGrokTransport.maximumTurnDuration == .seconds(60 * 60), "real: 20 minutes without progress, 60 minutes at most (was 3 / 15)")

        // a. A reply over 1 MiB fails with its text kept, and Grok answers the next message without Reconnect.
        do {
            print("== a. reply over 1 MiB")
            let (peer, config) = try helper("huge", mode: "huge-reply")
            let library = root.appendingPathComponent("huge/library")
            try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
            var preferences = WorkspacePreferences(); preferences.grok.created = true; preferences.grok.name = "Grok"
            var project = Project(); project.name = "Synthetic Grok limits"; project.participants = ["grok"]
            var room = Conversation(); room.projectID = project.id; room.recipient = "grok"
            try JSONEncoder().encode(ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: preferences)).write(to: library.appendingPathComponent("workspace.json"))
            let store = ConversationStore(directory: library, transportFactory: { agent, _ in
                agent == "grok" ? NativeGrokTransport(configuration: config) as NativeAgentTransport : UnavailableRemoteTestTransport(agent: agent)
            }, sqlite: false)
            var states: [String] = []
            func note() { if let state = store.seats["grok"]?.state, states.last != state { states.append(state) } }
            func wait(_ label: String, _ predicate: () -> Bool) async throws {
                let end = Date().addingTimeInterval(30)
                while !predicate() { note(); guard Date() < end else { throw nativeFailure("Timed out: " + label + "; " + store.status) }; try await Task.sleep(for: .milliseconds(10)) }
                note()
            }
            func grokReplies() -> [Message] { store.conversation.messages.filter { $0.author == "Grok" } }
            await store.start()
            try await wait("connected") { !store.connecting && store.seats["grok"]?.state == "connected" }
            store.conversation.draft = "Write me something enormous."; store.send()
            try await wait("huge reply settled") { !store.busy && grokReplies().last.map { ["failed", "unconfirmed", "completed"].contains($0.state) } == true }
            let huge = grokReplies().last
            print("   reply [\(huge?.state ?? "none")] \(huge?.text.utf8.count ?? 0) bytes kept; detail: \(huge?.detail ?? "")")
            check(huge?.state == "failed", "a. the reply over 1 MiB ends as failed")
            check(huge?.text.hasPrefix("HUGE-REPLY-START") == true && (huge?.text.utf8.count ?? 0) > 900_000, "a. the text Grok wrote is kept")
            check((huge?.detail ?? "").contains("1 MiB") && (huge?.detail ?? "").contains("still connected"), "a. the reply says which limit it reached and that Grok is still connected")
            check(!states.contains("disconnected") && store.seats["grok"]?.state == "connected", "a. Grok never showed disconnected")
            try "good".write(to: peer.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
            store.conversation.draft = "Thanks. Now just say hi."; store.send()
            try await wait("next reply") { !store.busy && grokReplies().count == 2 && grokReplies().last?.state != "streaming" && grokReplies().last?.state != "sending" }
            check(grokReplies().last?.state == "completed", "a. Grok answers the next message without Reconnect")
            check(prompts(peer) == 2, "a. nothing was resent: two prompts in all (\(prompts(peer)))")
            check(!states.contains("disconnected"), "a. no disconnect at any point: \(states)")
            store.disconnect()
        }

        // b. The turn rule, scaled (20 min -> 0.5 s, 60 min -> 2 s), through the real transport.
        func turn(_ mode: String) async throws -> (String, String, TimeInterval) {
            let (_, config) = try helper("turn-" + mode, mode: mode)
            let transport = NativeGrokTransport(configuration: config, replyDeadline: 0.5, maximumTurnDuration: .seconds(2))
            var status = "", reason = ""
            transport.eventHandler = { if case .finished(let s, let m) = $0 { status = s; reason = m ?? "" } }
            _ = try await transport.connect(nil, capabilities: "")
            let started = Date()
            try await transport.send(text: "Synthetic long turn", requestID: UUID().uuidString, attachments: [], capabilities: "")
            let end = Date().addingTimeInterval(15)
            while status.isEmpty, Date() < end { try await Task.sleep(for: .milliseconds(10)) }
            let took = Date().timeIntervalSince(started)
            let stillUsable = !transport.requiresReconnect
            transport.close()
            return (status + (stillUsable ? "" : " (needs Reconnect)"), reason, took)
        }
        do {
            print("== b. turn rule")
            let (quietStatus, quietReason, quietTook) = try await turn("progress-then-heartbeats")
            print("   heartbeats only after progress: \(quietStatus) after \(String(format: "%.2f", quietTook)) s: \(quietReason)")
            check(quietReason.contains("timed out waiting for progress") && quietTook < 2, "b. heartbeats aren't progress: the reply ends at the silence limit")
            check(!quietStatus.contains("Reconnect"), "b. Grok stays connected after the silence limit")
            let (steadyStatus, steadyReason, steadyTook) = try await turn("steady-ceiling")
            print("   steady progress: \(steadyStatus) after \(String(format: "%.2f", steadyTook)) s: \(steadyReason)")
            check(steadyTook > 1.0, "b. steady progress runs past the silence limit")
            check(steadyReason.contains("maximum turn duration") && steadyTook >= 2 && steadyTook < 3, "b. nothing passes the ceiling")
            check(steadyReason.contains("Partial output received") && !steadyStatus.contains("Reconnect"), "b. text kept and Grok stays connected at the ceiling")
        }

        print("\(checks - failures.count)/\(checks) Grok limit checks passed")
        if !failures.isEmpty { print("FAILED: " + failures.joined(separator: "; ")); exit(1) }
    }
}
