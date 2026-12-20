import Foundation
import Darwin

/// LIVE, opt-in only (SILKWIRE_LIVE_GROK=1): talks to the real, signed-in Grok helper
/// through Silkwire's exact official sandbox profile, arguments and environment
/// (GrokHelperConfiguration.official). It answers one question before any connector
/// change: can one helper process and one ACP session serve turn 2 without being sent
/// turn 1 again? No library, room or Keychain is touched; Grok's own sign-in file is
/// used only by the helper, exactly as Silkwire uses it today. Exit 77 when not opted in.
@main struct GrokLivePromptIDProbeTests {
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
            print("SKIP GrokLivePromptIDProbeTests: set SILKWIRE_LIVE_GROK=1 to talk to the real signed-in Grok helper."); exit(77)
        }
        let config = GrokHelperConfiguration.official
        let (peer, root, _, _) = try await open("promptid", config: config)
        let (session, _) = try await newSession(peer, root: root)
        func describe(_ from: Int) -> [String] {
            peer.lines[from...].map { item in
                let o = item.1, params = o["params"] as? [String: Any] ?? [:], update = params["update"] as? [String: Any] ?? [:]
                let meta = params["_meta"] as? [String: Any] ?? [:]
                if o["method"] == nil { let result = o["result"] as? [String: Any] ?? [:]; return String(format: "%.2f", item.0) + " RESPONSE id=\(o["id"] ?? "") resultKeys=\(result.keys.sorted()) _meta=\(String(describing: result["_meta"] ?? "none"))" }
                return String(format: "%.2f", item.0) + " \(o["method"] ?? "") \(update["sessionUpdate"] ?? "") promptId=\(meta["promptId"] ?? "none")"
            }
        }
        for n in 1...2 {
            let mark = peer.lines.count
            _ = try await prompt(peer, session: session, text: "Silkwire probe turn \(n). Reply with one short sentence about the Moon.")
            try await Task.sleep(for: .seconds(2))
            print("TURN \(n) messages:"); describe(mark).forEach { print("  " + $0) }
        }
        let mark = peer.lines.count
        let cancelled = Task { @MainActor in try await prompt(peer, session: session, text: "Silkwire probe turn 3. Count slowly from 1 to 200, one number per line.") }
        try await Task.sleep(for: .seconds(2.5))
        try peer.write(["jsonrpc": "2.0", "method": "session/cancel", "params": ["sessionId": session]])
        let turn = try await cancelled.value
        print("CANCEL: stop reason \(turn.stop), helper alive \(peer.exited == nil)")
        try await Task.sleep(for: .seconds(2))
        describe(mark).suffix(6).forEach { print("  " + $0) }
        let after = try await prompt(peer, session: session, text: "Silkwire probe turn 4. Reply with just the word READY.")
        print("AFTER CANCEL same session: \(after.stop) \(after.text.debugDescription)")
        _ = await close(peer)
        try? FileManager.default.removeItem(at: root)
    }
}
