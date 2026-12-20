@testable import SilkwireCore
import Foundation
import CryptoKit
import Security

@MainActor final class RemoteMemoryVault: OpenClawCredentialStore {
    var value: OpenClawCredentials?
    var reads = 0, writes = 0
    enum ReadApproval { case automatic, promptAndAllow, deny }
    var readApproval = ReadApproval.automatic
    private(set) var approvalRequests = 0
    func load() throws -> OpenClawCredentials? {
        reads += 1
        switch readApproval {
        case .automatic: break
        case .promptAndAllow: approvalRequests += 1
        case .deny: approvalRequests += 1; throw OpenClawCredentialReadError.approvalRequired
        }
        return value
    }
    func save(_ value: OpenClawCredentials) throws { writes += 1; self.value = value }
}
@MainActor final class RemoteMemoryTunnel: OpenClawTunnel {
    var starts = 0, stops = 0, running = false
    func start() async throws { starts += 1; running = true }
    func healthy() async -> Bool { running }
    func stop() { stops += 1; running = false }
}
@MainActor final class RemoteMemorySocket: NativeGatewaySocket {
    unowned let server: RemoteGatewayFixture
    var frames: [URLSessionWebSocketTask.Message] = []
    var pending: CheckedContinuation<URLSessionWebSocketTask.Message, Error>?
    var closed = false
    init(_ server: RemoteGatewayFixture) { self.server = server }
    func resume() { deliver(["type": "event", "event": "connect.challenge", "payload": ["nonce": server.nonce, "ts": server.timestamp]]) }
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
@MainActor final class RemoteGatewayFixture {
    var nonce = "synthetic-server-challenge"
    var timestamp: Any = 1793836800123 as Int64
    var sockets: [RemoteMemorySocket] = []
    var methods: [String] = []
    var connectParams: [[String: Any]] = []
    var sentParams: [[String: Any]] = []
    var requests: [[String: Any]] = []
    var endpoints: [URL] = []
    var withholdConnectReply = false
    var authMethod = "token"
    var issueDeviceToken = true
    var capabilities: [String] = []
    var profileID = "synthetic-person-a"
    var enforceProfileBinding = false
    var failMethod: String?
    var failure: [String: Any] = ["code": "FORBIDDEN", "message": "RAW_SECRET_MUST_STAY_HIDDEN", "details": ["unexpected": "RAW_SECRET_MUST_STAY_HIDDEN"]]
    var granted = OpenClawDeviceIdentity.scopes
    var mode = "complete"
    var runID = "", session = ""
    var active = false, completed = false
    var seq = 0, sends = 0, aborts = 0
    var replyText = "Synthetic Hedy reply"
    func socket(_ endpoint: URL) -> any NativeGatewaySocket {
        endpoints.append(endpoint)
        let socket = RemoteMemorySocket(self); sockets.append(socket); return socket
    }
    func respond(_ socket: RemoteMemorySocket, id: String, _ payload: [String: Any]) { socket.deliver(["type": "res", "id": id, "ok": true, "payload": payload]) }
    var message: [String: Any] { ["role": "assistant", "content": [["type": "text", "text": replyText]], "stopReason": "stop", "__openclaw": ["id": "synthetic-message", "runId": runID]] }
    func chat(_ socket: RemoteMemorySocket, state: String, run: String? = nil, sequence: Int = 1, text: String? = nil) {
        seq += 1
        var payload: [String: Any] = ["sessionKey": session, "runId": run ?? runID, "seq": sequence, "state": state]
        if let text { payload["deltaText"] = text }
        var frame: [String: Any] = ["type": "event", "event": "chat", "seq": seq, "payload": payload]
        if authMethod == "tailscale" { frame["recipientProfileId"] = profileID }
        socket.deliver(frame)
    }
    func handle(_ socket: RemoteMemorySocket, _ frame: [String: Any]) {
        let id = frame["id"] as! String, method = frame["method"] as! String, params = frame["params"] as! [String: Any]
        methods.append(method)
        requests.append(frame)
        if method == "connect" {
            connectParams.append(params)
            if withholdConnectReply { return }
        }
        if failMethod == method { socket.deliver(["type": "res", "id": id, "ok": false, "error": failure]); return }
        if enforceProfileBinding, let expected = frame["expectedProfileId"] as? String, expected != profileID {
            socket.deliver(["type": "res", "id": id, "ok": false, "error": ["code": "FORBIDDEN"]]); return
        }
        switch method {
        case "connect":
            seq = 0
            var auth: [String: Any] = ["role": "operator", "scopes": granted, "method": authMethod]
            if issueDeviceToken { auth["deviceToken"] = "synthetic-issued-device-token" }
            respond(socket, id: id, ["type": "hello-ok", "protocol": 4, "auth": auth, "features": ["capabilities": capabilities], "policy": ["tickIntervalMs": 30000]])
        case "users.self": respond(socket, id: id, ["profile": ["id": profileID, "displayName": "Synthetic person"]])
        case "sessions.create":
            session = params["key"] as! String; respond(socket, id: id, ["key": session, "sessionId": "synthetic-session"])
        case "sessions.messages.subscribe": respond(socket, id: id, ["key": params["key"]!, "subscribed": true])
        case "chat.history":
            respond(socket, id: id, ["sessionKey": session, "sessionInfo": ["hasActiveRun": active, "activeRunIds": active ? [runID] : []], "pendingInputs": ["queuedCount": 0], "messages": completed ? [message] : []])
        case "chat.message.get": respond(socket, id: id, ["ok": true, "message": message])
        case "chat.send":
            sends += 1; sentParams.append(params); runID = params["idempotencyKey"] as! String
            active = true; completed = false
            if mode == "lost-ack" {
                active = false; completed = true; socket.cancel(with: .goingAway, reason: nil); return
            }
            respond(socket, id: id, ["runId": runID])
            if mode == "pending" { return }
            chat(socket, state: "delta", run: "foreign", text: "must not leak")
            chat(socket, state: "delta", sequence: 1, text: "preview")
            chat(socket, state: "delta", sequence: 1, text: "duplicate")
            active = false; completed = true
            if mode == "gap" { seq += 1 }
            chat(socket, state: "final", sequence: 2)
        case "chat.abort":
            aborts += 1; active = false; completed = false; respond(socket, id: id, ["ok": true]); chat(socket, state: "aborted", sequence: 99)
        default: socket.deliver(["type": "res", "id": id, "ok": false, "error": ["code": "INVALID_REQUEST"]])
        }
    }
}
