import Foundation
import Darwin

/// LIVE, opt-in only (SILKWIRE_LIVE_GROK=1): talks to the real, signed-in Grok helper
/// through Silkwire's exact official sandbox profile, arguments and environment
/// (GrokHelperConfiguration.official). It answers one question before any connector
/// change: can one helper process and one ACP session serve turn 2 without being sent
/// turn 1 again? No library, room or Keychain is touched; Grok's own sign-in file is
/// used only by the helper, exactly as Silkwire uses it today. Exit 77 when not opted in.
@main struct GrokLiveSessionProbeTests {
    @MainActor final class Peer {
        let started = Date()
        var process: NativeProcess?
        var buffer = Data()
        var lines: [(Double, [String: Any])] = []
        var exited: Int32?
        var nextID = 0
        let label: String
        init(label: String) { self.label = label }
        func now() -> Double { Date().timeIntervalSince(started) }
        func launch(_ config: GrokHelperConfiguration, root: URL) throws {
            process = try NativeProcess(executable: "/usr/bin/sandbox-exec", arguments: config.arguments(root: root), directory: root.appendingPathComponent("workspace"), environment: config.environment(root),
                outputBudget: NativeProcessOutputBudget(stdout: 8 * 1024 * 1024, stderr: 65_536, pending: 524_288), onOutputLimit: {},
                stdout: { [weak self] data in self?.receive(data) }, stderr: { _ in }, onExit: { [weak self] code in self?.exited = code })
        }
        func receive(_ data: Data) {
            buffer.append(data)
            while let end = buffer.firstIndex(of: 10) {
                let line = buffer[..<end]; buffer.removeSubrange(...end)
                guard !line.isEmpty, let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
                lines.append((now(), object))
                // Deny every agent-to-client request, exactly as GrokBuildRPC does.
                if let id = object["id"], object["method"] is String {
                    let reply: [String: Any] = object["method"] as? String == "session/request_permission"
                        ? ["jsonrpc": "2.0", "id": id, "result": ["outcome": ["outcome": "cancelled"]]]
                        : ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Client capability unavailable."]]
                    try? write(reply)
                }
            }
        }
        func write(_ object: [String: Any]) throws {
            var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]); data.append(10)
            try process?.write(data)
        }
        /// Sends a request and waits for its response; returns (response, seconds).
        func request(_ method: String, _ params: [String: Any], timeout: Double = 120) async throws -> ([String: Any], Double) {
            nextID += 1; let id = "probe-\(nextID)"
            let start = now(), mark = lines.count
            try write(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
            let end = Date().addingTimeInterval(timeout)
            while true {
                if let hit = lines[mark...].first(where: { $0.1["id"] as? String == id && $0.1["method"] == nil }) { return (hit.1, hit.0 - start) }
                guard exited == nil else { throw nativeFailure("\(label): helper exited (\(exited!)) during \(method)") }
                guard Date() < end else { throw nativeFailure("\(label): \(method) timed out") }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        func updates(after mark: Int) -> [(Double, [String: Any])] {
            lines[mark...].filter { $0.1["method"] as? String == "session/update" }.compactMap { item in
                guard let update = (item.1["params"] as? [String: Any])?["update"] as? [String: Any] else { return nil }
                return (item.0, update)
            }
        }
    }
    struct Turn { var firstWord: Double?; var done: Double; var text: String; var kinds: [String]; var stop: String }
    @MainActor static func prompt(_ peer: Peer, session: String, text: String) async throws -> Turn {
        let mark = peer.lines.count, start = peer.now()
        let (response, seconds) = try await peer.request("session/prompt", ["sessionId": session, "prompt": [["type": "text", "text": text]]], timeout: 180)
        let updates = peer.updates(after: mark)
        let chunks = updates.filter { $0.1["sessionUpdate"] as? String == "agent_message_chunk" }
        let reply = chunks.compactMap { (($0.1["content"] as? [String: Any])?["text"] as? String) }.joined()
        let stop = (response["result"] as? [String: Any])?["stopReason"] as? String ?? "error: \(response["error"] ?? "none")"
        return Turn(firstWord: chunks.first.map { $0.0 - start }, done: seconds, text: reply, kinds: updates.map { $0.1["sessionUpdate"] as? String ?? "?" }, stop: stop)
    }
    @MainActor static func open(_ label: String, config: GrokHelperConfiguration) async throws -> (Peer, URL, [String: Double], [String: Any]) {
        var timing: [String: Double] = [:]
        let t0 = Date()
        let root = try await config.validate()
        timing["versionCheck"] = Date().timeIntervalSince(t0)
        let peer = Peer(label: label)
        let launch = peer.now()
        try peer.launch(config, root: root)
        timing["spawn"] = peer.now() - launch
        let (initialized, initSeconds) = try await peer.request("initialize", ["protocolVersion": 1, "clientCapabilities": [:] as [String: Any]], timeout: 20)
        timing["helperStartToInitialize"] = initSeconds
        let (auth, authSeconds) = try await peer.request("authenticate", ["methodId": "cached_token", "_meta": ["headless": true]], timeout: 20)
        guard auth["error"] == nil else { throw nativeFailure("\(label): sign-in not confirmed") }
        timing["signIn"] = authSeconds
        return (peer, root, timing, (initialized["result"] as? [String: Any]) ?? [:])
    }
    @MainActor static func newSession(_ peer: Peer, root: URL) async throws -> (String, Double) {
        let (session, seconds) = try await peer.request("session/new", ["cwd": root.appendingPathComponent("workspace").path, "mcpServers": [] as [String]], timeout: 30)
        guard let id = (session["result"] as? [String: Any])?["sessionId"] as? String else { throw nativeFailure("no session id") }
        return (id, seconds)
    }
    @MainActor static func close(_ peer: Peer) async -> Double? {
        let start = peer.now()
        peer.process?.closeInput()
        let end = Date().addingTimeInterval(8)
        while peer.exited == nil, Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
        if peer.exited == nil { peer.process?.terminate() }
        return peer.exited == nil ? nil : peer.now() - start
    }
    static func f(_ value: Double?) -> String { value.map { String(format: "%.2f s", $0) } ?? "n/a" }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        guard ProcessInfo.processInfo.environment["SILKWIRE_LIVE_GROK"] == "1" else {
            print("SKIP GrokLiveSessionProbeTests: set SILKWIRE_LIVE_GROK=1 to talk to the real signed-in Grok helper."); exit(77)
        }
        let config = GrokHelperConfiguration.official
        let word = "PERIWINKLE-" + String(Int.random(in: 1000...9999))
        let first = "Silkwire session probe. Remember this code word for later: \(word). Reply with just the word OK."
        let second = "Silkwire session probe. What code word did I give you earlier in this conversation? Reply with just the code word, or UNKNOWN if you were not given one."
        var report: [String: Any] = ["codeWordLength": word.count, "helperVersion": (try? await NativeProcess.run(executable: config.executable, arguments: ["--no-auto-update", "version"], directory: URL(fileURLWithPath: "/"), environment: ["PATH": "/usr/bin:/bin"], timeoutSeconds: 10).stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? "?"]

        // ---- Fresh-per-turn (6008c72's design): every turn a new helper + sign-in + session.
        var fresh: [[String: Any]] = []
        for (index, text) in [first, second].enumerated() {
            let (peer, root, timing, _) = try await open("fresh-\(index + 1)", config: config)
            let (session, sessionSeconds) = try await newSession(peer, root: root)
            let turn = try await prompt(peer, session: session, text: text)
            let exitSeconds = await close(peer)
            fresh.append(["turn": index + 1, "pid": peer.process?.pid ?? 0, "timing": timing.merging(["sessionOpen": sessionSeconds, "firstWord": turn.firstWord ?? -1, "replyDone": turn.done, "exitAfterEOF": exitSeconds ?? -1]) { $1 },
                          "reply": turn.text, "stop": turn.stop, "updateKinds": Array(Set(turn.kinds)).sorted()])
            print("FRESH turn \(index + 1): version check \(f(timing["versionCheck"])), start→initialize \(f(timing["helperStartToInitialize"])), sign-in \(f(timing["signIn"])), session \(f(sessionSeconds)), first word \(f(turn.firstWord)), done \(f(turn.done)), exit after EOF \(f(exitSeconds)); reply \(turn.text.debugDescription)")
            try? FileManager.default.removeItem(at: root)
        }
        report["fresh"] = fresh
        let freshRemembered = (fresh.last?["reply"] as? String ?? "").contains(word)

        // ---- Reused: one helper, one sign-in, one session; turn 2 is NOT sent turn 1.
        let (peer, root, timing, capabilities) = try await open("reused", config: config)
        let pid = peer.process?.pid ?? 0
        let (session, sessionSeconds) = try await newSession(peer, root: root)
        let turn1 = try await prompt(peer, session: session, text: first)
        let lateMark = peer.lines.count
        try await Task.sleep(for: .seconds(3))
        let between = peer.lines[lateMark...].map { ($0.1["method"] as? String ?? "response") + ":" + ((($0.1["params"] as? [String: Any])?["update"] as? [String: Any])?["sessionUpdate"] as? String ?? "") }
        let alive1 = peer.exited == nil && kill(pid, 0) == 0
        let turn2 = try await prompt(peer, session: session, text: second)
        print("REUSED: version check \(f(timing["versionCheck"])), start→initialize \(f(timing["helperStartToInitialize"])), sign-in \(f(timing["signIn"])), session \(f(sessionSeconds))")
        print("REUSED turn 1: first word \(f(turn1.firstWord)), done \(f(turn1.done)), reply \(turn1.text.debugDescription)")
        print("REUSED between turns (3 s): helper alive \(alive1), late messages \(between)")
        print("REUSED turn 2 (same process \(pid), same session, turn 1 not resent): first word \(f(turn2.firstWord)), done \(f(turn2.done)), reply \(turn2.text.debugDescription)")
        // Idle check: does the helper stay up across a longer pause between turns?
        let idleMark = peer.lines.count
        try await Task.sleep(for: .seconds(90))
        let alive2 = peer.exited == nil && kill(pid, 0) == 0
        let idleMessages = peer.lines[idleMark...].count
        let turn3 = alive2 ? try await prompt(peer, session: session, text: "Silkwire session probe. Repeat the code word once more, just the word.") : nil
        print("REUSED after 90 s idle: helper alive \(alive2), messages while idle \(idleMessages), turn 3 first word \(f(turn3?.firstWord)), reply \((turn3?.text ?? "").debugDescription)")
        let exitSeconds = await close(peer)
        report["reused"] = ["pid": pid, "timing": timing.merging(["sessionOpen": sessionSeconds, "turn1FirstWord": turn1.firstWord ?? -1, "turn1Done": turn1.done, "turn2FirstWord": turn2.firstWord ?? -1, "turn2Done": turn2.done, "turn3FirstWordAfter90sIdle": turn3?.firstWord ?? -1, "exitAfterEOF": exitSeconds ?? -1]) { $1 },
                            "turn1": turn1.text, "turn2": turn2.text, "turn3": turn3?.text ?? "", "stops": [turn1.stop, turn2.stop, turn3?.stop ?? ""],
                            "aliveAfterTurn1": alive1, "aliveAfter90sIdle": alive2, "lateMessagesAfterTurn1": between, "messagesWhileIdle": idleMessages,
                            "updateKinds": Array(Set(turn1.kinds + turn2.kinds + (turn3?.kinds ?? []))).sorted()]
        let remembered = turn2.text.contains(word)

        // ---- Resume check only (not built): can a NEW helper load the old session?
        let loadSession = (capabilities["agentCapabilities"] as? [String: Any])?["loadSession"] as? Bool == true
        report["advertisedAgentCapabilities"] = capabilities["agentCapabilities"] ?? [:]
        var resume = "not advertised (agentCapabilities.loadSession is not true)"
        if loadSession {
            let (peer2, root2, _, _) = try await open("resume", config: config)
            let (loaded, loadSeconds) = try await peer2.request("session/load", ["sessionId": session, "cwd": root.appendingPathComponent("workspace").path, "mcpServers": [] as [String]], timeout: 30)
            if loaded["error"] == nil {
                let turn = try await prompt(peer2, session: session, text: second)
                resume = "session/load accepted in \(f(loadSeconds)); new helper recalled the word: \(turn.text.contains(word)) (reply \(turn.text.debugDescription))"
            } else { resume = "session/load refused: \(loaded["error"] ?? "")" }
            _ = await close(peer2); try? FileManager.default.removeItem(at: root2)
        }
        report["resumeAcrossProcess"] = resume
        try? FileManager.default.removeItem(at: root)
        print("RESUME across a new helper process: \(resume)")

        let outcome = !alive1 ? "c" : remembered ? "a" : "b"
        report["outcome"] = outcome; report["freshTurn2Remembered"] = freshRemembered; report["reusedTurn2Remembered"] = remembered
        print("OUTCOME (\(outcome)): helper stayed up after turn 1: \(alive1); reused session remembered turn 1 without resending: \(remembered); fresh helper (6008c72 design) remembered: \(freshRemembered)")
        if let out = ProcessInfo.processInfo.environment["GROK_PROBE_JSON"] {
            try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: out))
        }
    }
}
