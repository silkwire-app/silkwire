import Foundation
import Darwin

// Project files switched off while a read is still running (safe-rollback-1). A search or tree is
// held open, Jason switches Project files off, the read is let go and finishes: the teammate must
// receive the "off" refusal, and no file name or text. An OpenRouter test seat (Marie) goes through
// the real OpenRouterRoomTransport and a fake OpenRouter server; a remote OpenClaw test seat (Hedy)
// through the real NativeOpenClawTransport and a fake gateway. Synthetic only: no network, no keys.
// The two fakes are copies of the ones in GuestSeatToolsTests.

// MARK: fake OpenRouter (in process; the sealed sandbox has no network)

private final class GuestRouter: URLProtocol {
    static let lock = NSLock()
    nonisolated(unsafe) static var queue: [String] = []
    nonisolated(unsafe) static var requests: [[[String: String]]] = []
    static func script(_ replies: [String]) { lock.lock(); queue = replies; lock.unlock() }
    static var sent: [[[String: String]]] { lock.lock(); defer { lock.unlock() }; return requests }
    static func ok(_ text: String) -> String {
        let object: [String: Any] = ["id": "gen-guest", "model": "synthetic/guest-model",
                                     "choices": [["finish_reason": "stop", "message": ["role": "assistant", "content": text]]],
                                     "usage": ["prompt_tokens": 10, "completion_tokens": 10, "cost": 0.0001]]
        return String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096)
            while true { let n = stream.read(&bytes, maxLength: bytes.count); if n <= 0 { break }; body.append(contentsOf: bytes.prefix(n)) }
        }
        let messages = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["messages"] as? [[String: String]] ?? []
        Self.lock.lock()
        Self.requests.append(messages)
        let reply = Self.queue.isEmpty ? "Marie: nothing more." : Self.queue.removeFirst()
        Self.lock.unlock()
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.ok(reply).utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

// MARK: fake OpenClaw gateway (a copy of RemoteGatewayTestFixtures, scripted per message)

@MainActor private final class GuestVault: OpenClawCredentialStore {
    var value: OpenClawCredentials?
    func load() throws -> OpenClawCredentials? { value }
    func save(_ value: OpenClawCredentials) throws { self.value = value }
}
@MainActor private final class GuestTunnel: OpenClawTunnel {
    var running = false
    func start() async throws { running = true }
    func healthy() async -> Bool { running }
    func stop() { running = false }
}
@MainActor private final class GuestSocket: NativeGatewaySocket {
    unowned let server: GuestGateway
    var frames: [URLSessionWebSocketTask.Message] = []
    var pending: CheckedContinuation<URLSessionWebSocketTask.Message, Error>?
    var closed = false
    init(_ server: GuestGateway) { self.server = server }
    func resume() { deliver(["type": "event", "event": "connect.challenge", "payload": ["nonce": "guest-nonce", "ts": 1793836800123 as Int64]]) }
    func receive() async throws -> URLSessionWebSocketTask.Message {
        if closed { throw nativeFailure("Synthetic socket closed") }
        if !frames.isEmpty { return frames.removeFirst() }
        return try await withCheckedThrowingContinuation { pending = $0 }
    }
    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        guard !closed else { throw nativeFailure("Synthetic socket closed") }
        let data: Data
        switch message { case .string(let text): data = Data(text.utf8); case .data(let bytes): data = bytes; @unknown default: throw nativeFailure("Synthetic frame") }
        server.handle(self, try JSONSerialization.jsonObject(with: data) as! [String: Any])
    }
    func deliver(_ frame: [String: Any]) {
        guard !closed else { return }
        let message = URLSessionWebSocketTask.Message.data(try! JSONSerialization.data(withJSONObject: frame))
        if let pending { self.pending = nil; pending.resume(returning: message) } else { frames.append(message) }
    }
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        closed = true; let waiter = pending; pending = nil; waiter?.resume(throwing: nativeFailure("Synthetic close"))
    }
}
@MainActor private final class GuestGateway {
    var runID = "", session = "", seq = 0
    var active = false, completed = false
    var replyText = ""
    /// Every message Hedy was sent (chat.send's `message`), in order.
    var messages: [String] = []
    /// Hedy's next reply for a message.
    var respond: (String) -> String = { _ in "Hedy: nothing more." }
    func socket(_ endpoint: URL) -> any NativeGatewaySocket { GuestSocket(self) }
    private func reply(_ socket: GuestSocket, id: String, _ payload: [String: Any]) { socket.deliver(["type": "res", "id": id, "ok": true, "payload": payload]) }
    private var message: [String: Any] { ["role": "assistant", "content": [["type": "text", "text": replyText]], "stopReason": "stop", "__openclaw": ["id": "guest-message-" + runID, "runId": runID]] }
    func handle(_ socket: GuestSocket, _ frame: [String: Any]) {
        let id = frame["id"] as! String, method = frame["method"] as! String, params = frame["params"] as! [String: Any]
        switch method {
        case "connect":
            seq = 0
            reply(socket, id: id, ["type": "hello-ok", "protocol": 4, "auth": ["role": "operator", "scopes": OpenClawDeviceIdentity.scopes, "method": "token", "deviceToken": "guest-device-token"], "features": ["capabilities": []], "policy": ["tickIntervalMs": 30000]])
        case "users.self": reply(socket, id: id, ["profile": ["id": "guest-profile", "displayName": "Synthetic person"]])
        case "sessions.create": session = params["key"] as! String; reply(socket, id: id, ["key": session, "sessionId": "guest-session"])
        case "sessions.messages.subscribe": reply(socket, id: id, ["key": params["key"]!, "subscribed": true])
        case "chat.history":
            reply(socket, id: id, ["sessionKey": session, "sessionInfo": ["hasActiveRun": active, "activeRunIds": active ? [runID] : []], "pendingInputs": ["queuedCount": 0], "messages": completed ? [message] : []])
        case "chat.message.get": reply(socket, id: id, ["ok": true, "message": message])
        case "chat.send":
            let text = params["message"] as? String ?? ""
            messages.append(text)
            runID = params["idempotencyKey"] as! String
            replyText = respond(text)
            active = true; completed = false
            reply(socket, id: id, ["runId": runID])
            active = false; completed = true
            seq += 1
            socket.deliver(["type": "event", "event": "chat", "seq": seq, "payload": ["sessionKey": session, "runId": runID, "seq": 1, "state": "final"]])
        default: socket.deliver(["type": "res", "id": id, "ok": false, "error": ["code": "INVALID_REQUEST"]])
        }
    }
}

@main struct GuestReadSwitchTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) { checks += 1; if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) } }
        func wait(_ label: String, seconds: Double = 60, _ predicate: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while !predicate() {
                guard Date() < deadline else { print("TIMED OUT: " + label); return false }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return true
        }
        func marker(_ args: [String: Any]) -> String { "<<READ_PROJECT " + ((try? nativeJSON(args)) ?? "{}") + ">>" }

        let hedyConnection = RemoteOpenClawConnection(name: "Hedy", host: "10.23.42.213", user: "openclaw", localPort: 18790, privateKeyPath: "/synthetic/ssh-key", knownHostsPath: "/synthetic/known-hosts")
        let hedy = hedyConnection.agent
        let marieSeat = OpenRouterSeat(name: "Marie", job: "Research and drafting", model: "synthetic/guest-model")
        let marie = marieSeat.agent
        RemoteOpenClawCatalog.records = [hedyConnection]; OpenRouterSeats.activate([marieSeat])
        defer { RemoteOpenClawCatalog.records = []; OpenRouterSeats.activate(nil) }
        let tools = SeatToolsCenter(grants: [:])
        func turn(_ on: Bool, _ agent: String, _ name: String) {
            tools.request(.projectRead, on: on, agent: agent, name: name); if on { tools.confirmWiden() }
        }

        // The secret names and words. None appears in any request a teammate makes.
        let stage = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("silkwire-guest-switch-" + UUID().uuidString)
        let source = stage.appendingPathComponent("Sources/repo")
        try FileManager.default.createDirectory(at: source.appendingPathComponent("zebrafolder"), withIntermediateDirectories: true)
        try Data("quarterly numbers\nCANARY-TEXT-9917\n".utf8).write(to: source.appendingPathComponent("zebrafolder/ledger-canary-7731.md"))
        try Data("EARLIER-CANARY-4410\n".utf8).write(to: source.appendingPathComponent("notes.md"))
        let secrets = ["zebrafolder", "ledger-canary-7731", "CANARY-TEXT-9917", "quarterly numbers"]
        let search = marker(["action": "search", "folderId": "fixture", "path": "", "query": "quarterly"])
        let tree = marker(["action": "tree", "folderId": "fixture", "path": "", "depth": 3])
        let read = marker(["action": "read", "folderId": "fixture", "path": "notes.md"])

        let gateway = GuestGateway()
        let runtime = try RemoteOpenClawRuntime(connection: hedyConnection, tunnel: GuestTunnel(), store: GuestVault())
        runtime.authorize(gatewayToken: "synthetic-not-a-credential")
        defer { runtime.revoke() }
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [GuestRouter.self]
        let client = OpenRouterClient(session: URLSession(configuration: config), read: { _ in "sk-or-v1-guest-dummy" }, write: { _, _ in })
        let roomID = UUID().uuidString.lowercased()
        // Marie's line can be busy with her reply in another room: her request then waits its turn.
        var lineBusy = false, waits = 0
        let host = OpenRouterRoomTransport.Host(seat: { OpenRouterSeats.seat($0) }, admitted: { _, _ in true }, client: { client },
                                                claim: { _, _ in if lineBusy { waits += 1 }; return !lineBusy }, release: { _ in }, receipt: { _, _, _, _ in })
        var events: [[String: Any]] = []
        let room = NativeRoom(emit: { events.append($0) }, factory: { agent, _ in
            if agent == hedy, let transport = try? NativeOpenClawTransport(conversationID: roomID, remote: runtime, socketFactory: gateway.socket) { return transport }
            return OpenRouterRoomTransport(agent: agent, room: UUID(uuidString: roomID)!, host: host)
        }, trustedStorage: stage.appendingPathComponent("Team Workspaces"), trustedSandbox: WorkspaceEnvironment(staging: true, library: stage))
        defer { room.close() }
        room.seatTools = tools
        await room.dispatch(["action": "connect", "conversationID": roomID, "participants": [hedy, marie], "projectFolders": [["id": "fixture", "name": "Synthetic source", "root": source.path]]])
        let connected = await wait("both connect") { Set(events.filter { $0["type"] as? String == "connection" && $0["state"] as? String == "connected" }.compactMap { $0["agent"] as? String }) == [hedy, marie] }
        check(connected, "a remote teammate and an OpenRouter teammate connect")

        func settled(_ id: String) -> Bool { events.contains { $0["type"] as? String == "settled" && $0["requestId"] as? String == id } }
        func begin(_ text: String, to agent: String) async -> String {
            let id = UUID().uuidString.lowercased()
            await room.dispatch(["action": "send", "requestId": id, "text": text, "targets": [agent]]); return id
        }
        func script(_ agent: String, _ replies: [String]) {
            if agent == marie { GuestRouter.script(replies) } else { var queue = replies; gateway.respond = { _ in queue.isEmpty ? "Hedy: done." : queue.removeFirst() } }
        }
        /// Everything sent to a teammate since `start`, whole requests included.
        func sentCount(_ agent: String) -> Int { agent == marie ? GuestRouter.sent.count : gateway.messages.count }
        func sent(_ agent: String, since start: Int) -> [String] {
            agent == marie ? GuestRouter.sent.dropFirst(start).map { $0.map { $0["content"] ?? "" }.joined(separator: "\n") } : Array(gateway.messages.dropFirst(start))
        }
        func verified(_ agent: String) -> Int { events.filter { $0["type"] as? String == "projectAccess" && $0["agent"] as? String == agent && $0["state"] as? String == "verified" }.count }
        func leaks(_ texts: [String], _ words: [String]) -> [String] { words.filter { word in texts.contains { $0.contains(word) } } }

        // Holds the read open until let go.
        var held = false, open = false
        room.duringGuestRead = { _, _ in
            guard open else { return }
            held = true
            while open { try? await Task.sleep(for: .milliseconds(5)) }
        }

        for (agent, name) in [(marie, "Marie (OpenRouter)"), (hedy, "Hedy (remote)")] {
            let short = agent == marie ? "Marie" : "Hedy"
            for (kind, request) in [("search", search), ("tree", tree)] {
                // With the switch left on, the held read really does find and send them.
                turn(true, agent, short)
                var start = sentCount(agent)
                script(agent, [request, short + ": got it."]); held = false; open = true
                var id = await begin("Look around.", to: agent)
                check(await wait("held") { held } && sentCount(agent) == start + 1, "\(name): a \(kind) is held open, nothing is sent yet")
                open = false
                _ = await wait("settled") { settled(id) }
                let found = sent(agent, since: start)
                check(found.count == 2 && leaks([found[1]], ["zebrafolder", "ledger-canary-7731"]).count == 2, "\(name): left on, the \(kind)'s file names arrive (the fixture is real)")

                start = sentCount(agent)
                let seen = verified(agent)
                script(agent, [request, short + ": understood, it's off."]); held = false; open = true
                id = await begin("Look around again.", to: agent)
                check(await wait("held again") { held }, "\(name): a second \(kind) is held open")
                turn(false, agent, short)
                open = false
                _ = await wait("settled off") { settled(id) }
                let after = sent(agent, since: start)
                check(after.count == 2 && after[1].contains("Project files is off for " + short), "\(name): switched off meanwhile, the \(kind) is answered with the off refusal")
                check(leaks(after, secrets).isEmpty, "\(name): and no file name or text reaches them: \(leaks(after, secrets))")
                check(verified(agent) == seen, "\(name): the room doesn't record that \(kind) as a successful read")
                check(events.contains { $0["type"] as? String == "finished" && $0["requestId"] as? String == id && $0["status"] as? String == "completed" }, "\(name): the reply still completes")
            }
        }

        // MARK: an OpenRouter request repeats the reply's earlier results, so those stop too
        do {
            turn(true, marie, "Marie")
            let start = sentCount(marie)
            script(marie, [read, search, "Marie: understood."]); held = false; open = false
            var reads = 0
            room.duringGuestRead = { _, _ in reads += 1; if reads == 2 { held = true; open = true; while open { try? await Task.sleep(for: .milliseconds(5)) } } }
            let id = await begin("Read the notes, then search.", to: marie)
            _ = await wait("second read held") { held }
            check(sent(marie, since: start).last?.contains("EARLIER-CANARY-4410") == true, "an earlier read in the same reply was delivered while the switch was on")
            turn(false, marie, "Marie"); open = false
            _ = await wait("settled") { settled(id) }
            let last = sent(marie, since: start).last ?? ""
            check(sent(marie, since: start).count == 3 && last.contains("Project files is off for Marie") && leaks([last], secrets + ["EARLIER-CANARY-4410"]).isEmpty, "after it goes off, the next request repeats neither result")
            room.duringGuestRead = nil
        }

        // MARK: switched off while her finished result waits its turn to leave
        do {
            turn(true, marie, "Marie")
            let start = sentCount(marie)
            script(marie, [search, "Marie: understood."])
            room.duringGuestRead = { _, _ in lineBusy = true; waits = 0 }
            let id = await begin("Search once more.", to: marie)
            check(await wait("waiting for the line") { waits > 2 } && sentCount(marie) == start + 1, "her search finished with the switch on, and the result waits for her other reply")
            turn(false, marie, "Marie"); lineBusy = false
            _ = await wait("settled") { settled(id) }
            let after = sent(marie, since: start)
            check(after.count == 2 && after[1].contains("Project files is off for Marie") && leaks(after, secrets).isEmpty, "switched off while it waits, the refusal goes instead: \(leaks(after, secrets))")
        }

        print("\(checks - failures)/\(checks) guest-read switch checks passed")
        if failures > 0 { exit(1) }
    }
}
