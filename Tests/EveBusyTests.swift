import Foundation

// eve-busy-1, the cases that must fail on 207adfd (1 and 2) and on b50a72d (Reconnect, 2 to 4). The real store, room and OpenClaw transport
// against a pretend gateway in this process, on real time. Nothing connects to OpenClaw, and no real
// library, config or credential is read. This file uses nothing that is new in eve-busy-1, so the
// same file runs on both revisions; new facts are read from the saved message's own JSON.

/// A pretend OpenClaw. Each session.patch (the no-tools check) is answered as the test says.
@MainActor final class BusyGateway {
    enum Answer { case now, after(Double), never }
    final class Socket: NativeGatewaySocket {
        let gateway: BusyGateway, number: Int
        var frames: [URLSessionWebSocketTask.Message] = [], waiter: CheckedContinuation<URLSessionWebSocketTask.Message, Error>?, closed = false
        init(_ gateway: BusyGateway, _ number: Int) { self.gateway = gateway; self.number = number }
        func resume() {
            let hello: [String: Any] = ["type": "event", "event": "connect.challenge", "payload": ["nonce": "pretend-nonce", "ts": 1_793_836_800_123]]
            let wait = gateway.greetAfter
            if wait > 0 { Task { try? await Task.sleep(for: .seconds(wait)); deliver(hello) } } else { deliver(hello) }
        }
        func receive() async throws -> URLSessionWebSocketTask.Message {
            if closed { throw nativeFailure("Pretend socket closed") }
            if !frames.isEmpty { return frames.removeFirst() }
            return try await withCheckedThrowingContinuation { waiter = $0 }
        }
        func send(_ message: URLSessionWebSocketTask.Message) async throws {
            guard !closed, case .string(let text) = message else { throw nativeFailure("Pretend socket closed") }
            gateway.handle(self, try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any])
        }
        func deliver(_ frame: [String: Any]) {
            guard !closed else { return }
            let message = URLSessionWebSocketTask.Message.data(try! JSONSerialization.data(withJSONObject: frame))
            if let waiter { self.waiter = nil; waiter.resume(returning: message) } else { frames.append(message) }
        }
        func reply(_ id: String, _ payload: [String: Any]) { deliver(["type": "res", "id": id, "ok": true, "payload": payload]) }
        func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
            closed = true; let w = waiter; waiter = nil; w?.resume(throwing: nativeFailure("Pretend close"))
        }
    }
    var sockets: [Socket] = [], patches = 0, answer = Answer.now
    /// How long OpenClaw takes to greet a new connection.
    var greetAfter = 0.0
    /// Every message OpenClaw was given for Eve, by request.
    var delivered: [String] = []
    func socket(_ url: URL) -> any NativeGatewaySocket { let s = Socket(self, sockets.count + 1); sockets.append(s); return s }
    func handle(_ socket: Socket, _ frame: [String: Any]) {
        let id = frame["id"] as! String, params = frame["params"] as? [String: Any] ?? [:], key = params["key"] as? String ?? params["sessionKey"] as? String ?? ""
        switch frame["method"] as! String {
        case "connect":
            socket.reply(id, ["type": "hello-ok", "protocol": 4, "auth": ["role": "operator", "scopes": ["operator.read", "operator.write", "operator.admin"]], "policy": ["tickIntervalMs": 600_000]])
        case "sessions.create": socket.reply(id, ["ok": true, "key": key, "sessionId": "pretend-session"])
        case "sessions.patch":
            patches += 1
            let payload: [String: Any] = ["ok": true, "key": key, "entry": ["sessionId": "pretend-session", "permissionMode": "read-only", "inheritedToolDeny": ["*"]]]
            switch answer {
            case .now: socket.reply(id, payload)
            case .after(let seconds): Task { try? await Task.sleep(for: .seconds(seconds)); socket.reply(id, payload) }
            case .never: break
            }
        case "tools.effective": socket.reply(id, ["agentId": "main", "groups": [[String: Any]]()])
        case "chat.history":
            let run = delivered.last ?? ""
            let messages: [[String: Any]] = delivered.isEmpty ? [] : [["role": "assistant", "content": "Hello from pretend Eve", "stopReason": "stop", "__openclaw": ["id": "m", "runId": run]]]
            socket.reply(id, ["sessionKey": key, "sessionInfo": ["hasActiveRun": false, "activeRunIds": [String]()], "messages": messages])
        case "chat.message.get":
            socket.reply(id, ["ok": true, "message": ["role": "assistant", "content": "Hello from pretend Eve", "__openclaw": ["id": "m", "runId": delivered.last ?? ""]]])
        case "agent":
            let run = params["idempotencyKey"] as! String
            delivered.append(run); socket.reply(id, ["runId": run])
            socket.deliver(["type": "event", "event": "chat", "payload": ["sessionKey": key, "runId": run, "seq": 1, "state": "final"]])
        default: socket.reply(id, [:])
        }
    }
}

@main struct EveBusyTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var passed = 0, total = 0
        func check(_ value: Bool, _ label: String) { total += 1; if value { passed += 1 }; print((value ? "PASS: " : "FAIL: ") + label) }
        func wait(_ seconds: Double, _ done: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while !done() { guard Date() < end else { return false }; try? await Task.sleep(for: .milliseconds(10)) }
            return true
        }
        let files = FileManager.default
        let root = try NativeTemporaryDirectory.canonical(SilkwireTemporary.directory).appendingPathComponent("EveBusy-" + UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        ConnectionLog.folderOverride = root.appendingPathComponent("log"); defer { ConnectionLog.folderOverride = nil }

        func makeStore(_ name: String, _ gateway: BusyGateway) throws -> ConversationStore {
            let library = root.appendingPathComponent(name); try files.createDirectory(at: library, withIntermediateDirectories: true)
            let config = library.appendingPathComponent("pretend-openclaw.json")
            try JSONSerialization.data(withJSONObject: ["gateway": ["mode": "local", "port": 1, "auth": ["mode": "token", "token": "pretend-not-a-credential"]]]).write(to: config)
            var project = Project(); project.name = "Pretend"; project.participants = ["eve"]
            var room = Conversation(); room.projectID = project.id; room.title = "Group room"; room.roomMembers = ["eve"]; room.recipient = "team"
            var preferences = WorkspacePreferences(); preferences.localOpenClawDisplayName = "Eve"
            var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: preferences); workspace.environment = "staging"
            try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
            let env = WorkspaceEnvironment(staging: true, library: library)
            return ConversationStore(directory: library, transportFactory: { _, id in
                NativeEveTransport(conversationID: id, configurationURL: config, staging: true, socketFactory: gateway.socket)
            }, environment: env, workspaceSandbox: env)
        }
        func reply(_ store: ConversationStore) -> Message? { store.conversation.messages.last { $0.author == "Eve" } }
        func say(_ text: String, _ store: ConversationStore) { store.conversation.draft = text; store.send() }

        // 1. What happened on Dec 11: OpenClaw answers the check correctly, after 10.5 seconds.
        do {
            let gateway = BusyGateway(), store = try makeStore("slow", gateway); defer { store.shutdown() }
            store.connect()
            check(await wait(10) { store.seats["eve"]?.state == "connected" && !store.connecting }, "slow answer: Eve starts connected")
            gateway.answer = .after(10.5)
            let began = Date(); say("Good morning", store)
            var status: [String] = []
            let ended = await wait(40) { if status.last != store.status { status.append(store.status) }; return !store.busy && reply(store) != nil }
            let took = Date().timeIntervalSince(began)
            check(ended && reply(store)?.state == "completed" && reply(store)?.text == "Hello from pretend Eve", "slow answer: Eve's reply arrives (\(reply(store)?.state ?? "none"): \(reply(store)?.detail ?? reply(store)?.text ?? ""))")
            check(gateway.delivered.count == 1, "slow answer: Eve got the message exactly once (\(gateway.delivered.count))")
            check(took > 10.4 && gateway.sockets.count == 1, "slow answer: on the same connection, after waiting \(Int(took * 10)) tenths of a second")
            check(status.contains("OpenClaw is busy. Still trying to reach Eve…"), "slow answer: the room said it was still trying")
            gateway.answer = .now
            say("Still there?", store)
            _ = await wait(20) { !store.busy }
            check(gateway.delivered.count == 2 && reply(store)?.state == "completed", "slow answer: the next message works too (\(reply(store)?.detail ?? reply(store)?.state ?? ""))")
        }

        // 2. OpenClaw never answers the check.
        do {
            let gateway = BusyGateway(), store = try makeStore("silent", gateway); defer { store.shutdown() }
            store.connect()
            check(await wait(10) { store.seats["eve"]?.state == "connected" && !store.connecting }, "no answer: Eve starts connected")
            gateway.answer = .never
            say("Anyone home?", store)
            let ended = await wait(100) { !store.busy && reply(store)?.state != "queued" && reply(store)?.state != "streaming" }
            check(ended && gateway.delivered.isEmpty, "no answer: nothing was sent to Eve")
            let room = store.conversation.id
            check(store.seats["eve"]?.state == "disconnected" && store.openRoomState.disconnected.contains("eve"), "no answer: her chip shows she is disconnected (\(store.seats["eve"]?.state ?? "none"))")
            check(store.roomMarker("eve", in: room) == .notConnected, "no answer: the Team panel says Not connected (\(store.roomMarker("eve", in: room).label))")
            let settings = TeammateSummary.rooms(store.teammateRooms("eve"))
            check(settings.marker == .notConnected, "no answer: Settings says the same (\(settings.text))")
            let saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reply(store)!)) as! [String: Any], problem = saved["sendProblem"] as? [String: Any]
            check(reply(store)?.detail == "OpenClaw was too busy to answer. Your message wasn't sent to Eve.", "no answer: the reply says what happened (\(reply(store)?.detail ?? "nothing"))")
            check((problem?["details"] as? String)?.contains("sessions.patch: TIMEOUT") == true, "no answer: the raw reason is kept for Details")
            check(store.hasDisconnectedSeat("eve", in: room), "no answer: Reconnect is offered")
            // Still slow when Reconnect is pressed: it waits that out too (this room is still live).
            gateway.answer = .after(10.5)
            store.retryTeammate("eve", in: room)
            _ = await wait(40) { ["connected", "disconnected"].contains(store.seats["eve"]?.state ?? "") }
            check(store.seats["eve"]?.state == "connected", "no answer: Reconnect works, even when OpenClaw takes 10.5 seconds (\(store.seats["eve"]?.message ?? ""))")
            try? await Task.sleep(for: .seconds(1))
            check(gateway.delivered.isEmpty, "no answer: reconnecting sends nothing by itself")
        }
        // 3. Reconnect is as patient as sending: pressed while OpenClaw is busy, at two different steps.
        for (name, check1, greeting) in [("slow check", 10.5, 0.0), ("slow greeting", 0.0, 13.0)] {
            let gateway = BusyGateway(), store = try makeStore("reconnect " + name, gateway); defer { store.shutdown() }
            store.connect(); _ = await wait(10) { store.seats["eve"]?.state == "connected" && !store.connecting }
            store.disconnect(); _ = await wait(5) { store.seats["eve"]?.state == "disconnected" }
            gateway.answer = check1 > 0 ? .after(check1) : .now; gateway.greetAfter = greeting
            let began = Date(); store.retryTeammate("eve", in: store.conversation.id)
            var said: [String] = []
            _ = await wait(45) { for text in [store.status, store.seats["eve"]?.message ?? ""] where !said.contains(text) { said.append(text) }; return !["connecting"].contains(store.seats["eve"]?.state ?? "") && !store.connecting }
            let took = Date().timeIntervalSince(began)
            check(store.seats["eve"]?.state == "connected" && took > 10.4, "reconnect, \(name): it waits and connects (\(store.seats["eve"]?.state ?? "none") after \(Int(took))s: \(store.seats["eve"]?.message ?? ""))")
            check(said.contains("OpenClaw is busy. Still trying to reach Eve…"), "reconnect, \(name): it says it is still trying")
            try? await Task.sleep(for: .seconds(1))
            check(gateway.delivered.isEmpty, "reconnect, \(name): nothing is sent")
        }
        // 4. Reconnect, and OpenClaw never answers.
        do {
            let gateway = BusyGateway(), store = try makeStore("reconnect silent", gateway); defer { store.shutdown() }
            store.connect(); _ = await wait(10) { store.seats["eve"]?.state == "connected" && !store.connecting }
            store.disconnect(); _ = await wait(5) { store.seats["eve"]?.state == "disconnected" }
            gateway.answer = .never
            let began = Date(); store.retryTeammate("eve", in: store.conversation.id)
            _ = await wait(45) { store.seats["eve"]?.state == "disconnected" && !store.connecting }
            let took = Date().timeIntervalSince(began)
            check(took > 29 && took < 33 && store.seats["eve"]?.message == "OpenClaw was too busy to answer, so connecting Eve timed out. Nothing was sent.", "reconnect, no answer: it stops after 30 seconds and says why (\(Int(took))s: \(store.seats["eve"]?.message ?? ""))")
            check(gateway.delivered.isEmpty && store.hasDisconnectedSeat("eve", in: store.conversation.id), "reconnect, no answer: nothing is sent, and Reconnect is offered again")
        }
        print("\(passed)/\(total) Eve busy checks passed")
        exit(passed == total ? 0 : 1)
    }
}
