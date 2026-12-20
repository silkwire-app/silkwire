import Foundation
import Darwin

// Future #3 step 4: rooms reconnecting at once must not drop. FAKE providers only: this
// test binary acts as `claude`; its `auth status` delay, answer and stderr come from files
// in the provider directory. Real NativeRoom, NativeClaudeTransport, NativeProcess,
// ProviderSignInChecks, ConversationStore and ConnectionLog, all in TMPDIR fixtures.
// No real provider, sign-in, network, live library or window.
//
// Run: SILKWIRE_TEST_DEADLINE_SECONDS=600 swift Scripts/test.swift ConcurrentReconnectTests
//
// R1 four rooms reconnect at once; the check takes 12 s (over the old 10 s limit)  -> all connect, ONE check
// R2 a room with a different provider directory (configuration)                   -> its own check
// R3 one room closed (Stop) during the shared check                               -> the others connect; one check
// R4 a newer reconnect while an older connect's check is still running            -> the late result changes nothing
// R5 a check that never answers                                                   -> two attempts, a timeout message, never "Signed out"
// R6 store: two rooms (open + live pane) reconnect at once                         -> ONE connect check; later checks are inspections; room=<id> lines
// R7 store: a non-zero Claude exit with prose on stderr                           -> exit code + fixed category only
// R8 after all of the above                                                        -> no raw key / fixture path retained; bounded history

@main struct ConcurrentReconnectTests {
    static func json(_ value: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return }
        print(String(decoding: data, as: UTF8.self)); fflush(stdout)
    }
    static func append(_ path: String, _ line: String) {
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        let data = Data((line + "\n").utf8)
        _ = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        close(fd)
    }
    static let prose = "Prompt was: please summarise my private medical results PROSE_CANARY_7Q"
    static func value(_ cwd: String, _ name: String) -> String {
        ((try? String(contentsOfFile: cwd + "/" + name, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static func fakeClaude() {
        let args = CommandLine.arguments, cwd = FileManager.default.currentDirectoryPath
        if args.contains("auth") {
            append(cwd + "/auth-calls", "start \(getpid())")
            if let hold = Double(value(cwd, "auth-delay")), hold > 0 { Thread.sleep(forTimeInterval: hold) }
            json(["loggedIn": value(cwd, "auth-mode") != "signedout", "authMethod": "claude.ai"])
            append(cwd + "/auth-calls", "done \(getpid())"); return
        }
        guard let index = args.firstIndex(of: "--resume") ?? args.firstIndex(of: "--session-id"), index + 1 < args.count else { exit(23) }
        _ = FileHandle.standardInput.readDataToEndOfFile()
        if value(cwd, "p-mode") == "exit1-prose" {
            // Unknown prompt prose and a credential on stderr: neither may reach the log.
            FileHandle.standardError.write(Data((prose + "\nAuthorization: Bearer sk-ant-oat01-SECRETSECRETSECRET token=abc123secretvalue\n").utf8))
            exit(1)
        }
        json(["type": "system", "subtype": "init", "session_id": args[index + 1], "tools": [Any]()])
        json(["type": "stream_event", "event": ["delta": ["type": "text_delta", "text": "ok"]]])
        json(["type": "result", "subtype": "success", "is_error": false, "result": "ok"])
    }

    @MainActor final class Probe {
        let label: String
        let started = Date()
        var room: NativeRoom!
        var events: [(Double, [String: Any])] = []
        init(_ label: String, directory: URL, executable: String, environment: WorkspaceEnvironment) {
            self.label = label
            room = NativeRoom(emit: { [weak self] event in
                guard let self else { return }
                self.events.append((Date().timeIntervalSince(self.started), event))
                if event["type"] as? String == "connection" {
                    ConcurrentReconnectTests.json(["room": self.label, "t": Date().timeIntervalSince(self.started), "state": event["state"] as? String ?? "", "message": event["message"] as? String ?? ""])
                }
            }, factory: { _, _ in NativeClaudeTransport(directory: directory, executable: executable, journalFolder: directory.appendingPathComponent("journal")) }, trustedSandbox: environment)
        }
        func connections() -> [[String: Any]] { events.map { $0.1 }.filter { $0["type"] as? String == "connection" } }
        var connected: Bool { connections().last?["state"] as? String == "connected" }
        var lastMessage: String { connections().last?["message"] as? String ?? "" }
        func connect() async { await room.dispatch(["action": "connect", "conversationID": UUID().uuidString.lowercased(), "participants": ["claude"]]) }
    }
    @MainActor static func waitUntil(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !condition() { if Date() > end { return false }; try? await Task.sleep(for: .milliseconds(20)) }
        return true
    }
    static func calls(_ dir: URL, _ kind: String = "start") -> Int {
        ((try? String(contentsOf: dir.appendingPathComponent("auth-calls"), encoding: .utf8)) ?? "").split(separator: "\n").filter { $0.hasPrefix(kind + " ") }.count
    }
    static func provider(_ root: URL, _ name: String, delay: Double = 0, mode: String = "confirmed", pMode: String = "ok") throws -> URL {
        let dir = root.appendingPathComponent(name + "/Provider Processes/Claude")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try String(delay).write(to: dir.appendingPathComponent("auth-delay"), atomically: true, encoding: .utf8)
        try mode.write(to: dir.appendingPathComponent("auth-mode"), atomically: true, encoding: .utf8)
        try pMode.write(to: dir.appendingPathComponent("p-mode"), atomically: true, encoding: .utf8)
        return dir
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        if CommandLine.arguments.contains("auth") || CommandLine.arguments.contains("-p") { fakeClaude(); return }
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
        let root = try NativeTemporaryDirectory.canonical(FileManager.default.temporaryDirectory).appendingPathComponent("ConcurrentReconnect-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        ConnectionLog.folderOverride = root.appendingPathComponent("Diagnostics")
        let environment = WorkspaceEnvironment(staging: true, library: root)
        print("Synthetic fixture root (fake providers only): " + root.path)
        var failures: [String] = []
        func check(_ ok: Bool, _ name: String) { print((ok ? "PASS " : "FAIL ") + name); if !ok { failures.append(name) } }

        // R1 + R2: four rooms with one configuration and one room with another, all at once.
        do {
            let shared = try provider(root, "R1", delay: 12), other = try provider(root, "R2", delay: 2)
            let rooms = (1...4).map { Probe("R1-\($0)", directory: shared, executable: executable, environment: environment) }
            let different = Probe("R2", directory: other, executable: executable, environment: environment)
            await withTaskGroup(of: Void.self) { group in
                for probe in rooms + [different] { group.addTask { @MainActor in await probe.connect() } }
            }
            check(rooms.allSatisfy { $0.connected }, "R1 four rooms reconnecting at once with a 12 s check all connect (base: 10 s limit)")
            check(calls(shared) == 1, "R1 they shared one `claude auth status` (\(calls(shared)) started)")
            check(different.connected && calls(other) == 1, "R2 the room with a different configuration had its own check")
            for probe in rooms + [different] { probe.room.close() }
        }
        // R3: one room closed during the shared check.
        do {
            let dir = try provider(root, "R3", delay: 4)
            let a = Probe("R3-a", directory: dir, executable: executable, environment: environment), b = Probe("R3-b", directory: dir, executable: executable, environment: environment), c = Probe("R3-c", directory: dir, executable: executable, environment: environment)
            async let x: Void = a.connect(); async let y: Void = b.connect(); async let z: Void = c.connect()
            try? await Task.sleep(for: .seconds(1))
            a.room.close()
            await x; await y; await z
            check(!a.connected && b.connected && c.connected, "R3 the closed room did not connect; the other two did")
            check(calls(dir) == 1 && calls(dir, "done") == 1, "R3 the shared check kept running for them and was not restarted")
            b.room.close(); c.room.close()
        }
        // R4: a newer connect while an older connect's check is still running.
        do {
            let dir = try provider(root, "R4", delay: 3)
            let p = Probe("R4", directory: dir, executable: executable, environment: environment)
            async let older: Void = p.connect()
            try? await Task.sleep(for: .seconds(1))
            await p.connect() // newer: retires the first seat, starts a new one
            await older
            try? await Task.sleep(for: .seconds(4))
            let states = p.connections().compactMap { $0["state"] as? String }
            check(p.connected && states.filter { $0 == "connected" }.count == 1, "R4 exactly one 'connected', from the newer connect (\(states))")
            check(!p.connections().contains { ($0["message"] as? String ?? "").contains("timed out") }, "R4 no late timeout overwrote the newer state")
            p.room.close()
        }
        // R5: a check that never answers: two attempts, a timeout, never "Signed out".
        do {
            let dir = try provider(root, "R5", delay: 60)
            let p = Probe("R5", directory: dir, executable: executable, environment: environment)
            let started = Date(); await p.connect(); let elapsed = Date().timeIntervalSince(started)
            check(!p.connected && p.lastMessage.contains("didn't answer in time") && p.lastMessage.contains("2 tries") && !p.lastMessage.contains("Signed out"), "R5 '\(p.lastMessage)'")
            check(calls(dir) == 2 && elapsed < 40, "R5 two attempts, inside the room's 40 s connect deadline (\(Int(elapsed)) s)")
            p.room.close()
            let out = try provider(root, "R5-out", mode: "signedout")
            let q = Probe("R5-out", directory: out, executable: executable, environment: environment)
            await q.connect()
            check(!q.connected && q.lastMessage.hasPrefix("Signed out.") && calls(out) == 1, "R5 a real sign-out still says 'Signed out.' and is not retried")
            q.room.close()
        }
        // R6 + R7: the store, two rooms reconnecting at once (open room + live pane).
        // Each room's "ready" also starts a Connections inspection (refreshConnections),
        // which runs `claude auth status` again AFTER the shared connect check finished.
        // So two checks in all is expected: one shared by both connects, then one shared by
        // the inspections. R6 attributes every check instead of only counting processes.
        do {
            let dir = try provider(root, "R6", delay: 12)
            let storeRoot = root.appendingPathComponent("store")
            try FileManager.default.createDirectory(at: storeRoot, withIntermediateDirectories: true)
            var project = Project(); project.name = "Synthetic Project"; project.participants = ["claude"]
            var a = Conversation(); a.title = "Room A"; a.projectID = project.id; a.recipient = "claude"
            var b = Conversation(); b.title = "Room B"; b.projectID = project.id; b.recipient = "claude"
            var workspace = ConversationWorkspace(activeID: a.id, conversations: [a, b], projects: [project]); workspace.environment = "staging"
            try JSONEncoder().encode(workspace).write(to: storeRoot.appendingPathComponent("workspace.json"))
            let storeEnvironment = WorkspaceEnvironment(staging: true, library: storeRoot)
            let store = ConversationStore(directory: storeRoot, transportFactory: { _, _ in NativeClaudeTransport(directory: dir, executable: executable, journalFolder: dir.appendingPathComponent("journal")) }, environment: storeEnvironment, workspaceSandbox: storeEnvironment, sqlite: false)
            check(store.storageError == nil, "R6 synthetic store opened")
            store.setBackgroundRoom(true)
            let roomA = a.id.uuidString.lowercased(), roomB = b.id.uuidString.lowercased()
            let firstFlight = (ProviderSignInChecks.shared.history.last?.number ?? 0) + 1
            store.connect(); store.showPanes([b.id])
            let ready = await waitUntil(45) { store.seats["claude"]?.state == "connected" && store.paneStates[b.id].map { !$0.connecting && !$0.needsConnection } == true }
            // Let the post-ready inspections finish too, then attribute every check of this fixture.
            _ = await waitUntil(40) { ProviderSignInChecks.shared.history.filter { $0.number >= firstFlight }.allSatisfy { $0.ended != nil } && calls(dir) == calls(dir, "done") }
            let flights = ProviderSignInChecks.shared.history.filter { $0.number >= firstFlight }
            for f in flights { print("R6 flight #\(f.number) key \(f.keyTag) \(f.outcome) attempts=\(f.attempts) waiters=\(f.waiters.map { $0.purpose.rawValue + "@" + String($0.room.prefix(8)) })") }
            let connectFlights = flights.filter { $0.waiters.contains { $0.purpose == .connect } }
            check(ready, "R6 open room and pane both connect")
            check(connectFlights.count == 1 && Set(connectFlights[0].waiters.filter { $0.purpose == .connect }.map { $0.room }) == [roomA, roomB], "R6 ONE check served both rooms' connects (\(connectFlights.count) connect checks)")
            check(flights.filter { $0.waiters.contains { $0.purpose == .connect } == false }.allSatisfy { $0.waiters.allSatisfy { $0.purpose == .inspection } }, "R6 every other check was a Connections inspection")
            let sameKey = Dictionary(grouping: flights, by: { $0.keyTag }).values
            check(sameKey.allSatisfy { group in zip(group, group.dropFirst()).allSatisfy { ($0.0.ended ?? .distantFuture) <= $0.1.started } }, "R6 no two checks for the same configuration overlapped")
            check(calls(dir) == flights.reduce(0) { $0 + $1.attempts }, "R6 every `auth status` process is accounted for (\(calls(dir)) processes)")
            let log = (try? String(contentsOf: ConnectionLog.url, encoding: .utf8)) ?? ""
            for line in log.split(separator: "\n") { print("LOG " + line) }
            check(log.contains(" claude connected room=\(roomA) ") && log.contains(" claude connected room=\(roomB) "), "R6 each room's connect line carries its room ID")
            // R7: a send whose Claude process exits 1 with prompt prose and a credential on stderr.
            try "exit1-prose".write(to: dir.appendingPathComponent("p-mode"), atomically: true, encoding: .utf8)
            try "0".write(to: dir.appendingPathComponent("auth-delay"), atomically: true, encoding: .utf8)
            store.conversation.draft = "Synthetic R7"
            store.send()
            let exited = await waitUntil(30) { ((try? String(contentsOf: ConnectionLog.url, encoding: .utf8)) ?? "").contains(" claude process-exit ") }
            let after = (try? String(contentsOf: ConnectionLog.url, encoding: .utf8)) ?? ""
            let line = after.split(separator: "\n").first { $0.contains(" claude process-exit ") }.map(String.init) ?? ""
            print("LOG " + line)
            check(exited && line.hasSuffix(" claude process-exit room=\(roomA) Claude process exited with code 1; stderr category: unrecognized"), "R7 the exit line is exactly room ID + exit code + fixed category")
            check(!after.contains("PROSE_CANARY_7Q") && !after.contains("medical") && !after.contains("Prompt was") && !after.contains("sk-ant-") && !after.contains("abc123"), "R7 no prompt prose or credential anywhere in connections.log")
            store.shutdown(); _ = await store.saveDurably()
        }

        // R8: after every check above has finished, the app-wide coordinator holds no raw
        // key: no fixture path (each key embeds its provider directory) anywhere in it.
        do {
            _ = await waitUntil(20) { ProviderSignInChecks.shared.retainedKeyCount == 0 }
            var found: [String] = [], seen = Set<ObjectIdentifier>()
            func walk(_ value: Any, _ depth: Int) {
                guard depth < 40 else { return }
                if let text = value as? String { if text.contains(root.path) { found.append(text) }; return }
                let mirror = Mirror(reflecting: value)
                if mirror.displayStyle == .class { let id = ObjectIdentifier(value as AnyObject); if seen.contains(id) { return }; seen.insert(id) }
                for child in mirror.children { walk(child.value, depth + 1) }
            }
            walk(ProviderSignInChecks.shared, 0)
            check(ProviderSignInChecks.shared.retainedKeyCount == 0 && found.isEmpty, "R8 no raw key or fixture path is retained after the checks finished (\(found.count))")
            check(ProviderSignInChecks.shared.history.count <= ProviderSignInChecks.historyLimit && ProviderSignInChecks.shared.history.allSatisfy { $0.keyTag.count == 16 && $0.waiters.count <= ProviderSignInChecks.waiterLimit }, "R8 check history and its identifiers are bounded")
        }

        print(failures.isEmpty ? "ALL PASS" : "FAILED (\(failures.count)): " + failures.joined(separator: "; "))
        exit(failures.isEmpty ? 0 : 1)
    }
}
