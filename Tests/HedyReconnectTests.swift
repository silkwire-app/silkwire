import Darwin
import Foundation
import Security

@MainActor @main struct HedyReconnectTests {
    enum Scenario: String, CaseIterable { case oneClick, rapidClicks, forceRecovery, timeout, lockedRoomChip }
    static var passed = 0
    static func check(_ condition: Bool, _ label: String) throws {
        guard condition else { throw nativeFailure(label) }
        passed += 1
        print("PASS " + label)
    }
    static func wait(seconds: Double = 8, for description: String = "the synthetic seat", _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw nativeFailure("Timed out waiting for " + description) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    static func main() async throws {
        ConnectionLog.folderOverride = SilkwireTemporary.directory.appendingPathComponent("hedy-diagnostics")
        defer { ConnectionLog.folderOverride = nil }
        var failures = 0
        for scenario in Scenario.allCases {
            passed = 0
            do {
                try await run(scenario)
                print("CASE \(scenario.rawValue) pass=\(passed) fail=0")
            } catch {
                failures += 1
                print("CASE \(scenario.rawValue) pass=\(passed) fail=1: \(error.localizedDescription)")
            }
            fflush(stdout)
        }
        if failures > 0 { exit(1) }
    }
    static func record(name: String = "Hedy", port: Int = 18790) -> RemoteOpenClawConnection {
        RemoteOpenClawConnection(name: name, host: "10.23.42.213", user: "openclaw", localPort: port, privateKeyPath: "/synthetic/ssh-key", knownHostsPath: "/synthetic/known-hosts")
    }
    static func rejection(_ operation: () async throws -> Void) async -> String {
        do { try await operation(); return "UNEXPECTED_SUCCESS" } catch { return error.localizedDescription }
    }
    /// Simulate one app restart by rebuilding the store, runtime and transport from a saved
    /// library. Only the fake Keychain and the fake gateway persist across the restart.
    static func run(_ scenario: Scenario) async throws {
        let original = RemoteOpenClawCatalog.records
        defer { RemoteOpenClawCatalog.records = original }
        RemoteOpenClawCatalog.records = []
        let hedy = RemoteOpenClawConnection(name: "Hedy", host: "", user: "", localPort: 0,
            privateKeyPath: "", knownHostsPath: "", personalEndpoint: "wss://hedy.synthetic.ts.net/")
        let vault = RemoteMemoryVault(), gateway = RemoteGatewayFixture()
        gateway.authMethod = "tailscale"; gateway.issueDeviceToken = false
        gateway.capabilities = ["profile-binding-v1"]; gateway.enforceProfileBinding = true
        let directory = SilkwireTemporary.directory.appendingPathComponent("hedy-restart-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        // Use the same Foundation spelling as the catalog’s linked-file check.
        let library = directory.resolvingSymlinksInPath()
        try RemoteOpenClawCatalog.add(hedy, to: library)
        var project = Project(); project.name = "Synthetic Hedy"
        var room = Conversation(); room.projectID = project.id; room.focusedAgent = hedy.agent
        room.remoteParticipants = [hedy.agent]; room.recipient = hedy.agent
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project])
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
        let env = WorkspaceEnvironment(staging: true, library: library)
        func open(_ runtime: RemoteOpenClawRuntime) throws -> ConversationStore {
            let store = ConversationStore(directory: library, transportFactory: { agent, id in
                if agent == hedy.agent { return try! NativeOpenClawTransport(conversationID: id, remote: runtime, socketFactory: gateway.socket) }
                return UnavailableRemoteTestTransport(agent: agent)
            }, environment: env, workspaceSandbox: env)
            if let error = store.storageError { throw nativeFailure("Synthetic library startup: " + error) }
            return store
        }
        do {
            let first = try RemoteOpenClawRuntime(connection: hedy, tunnel: RemoteMemoryTunnel(), store: vault)
            let originalStore = try open(first)
            defer { originalStore.shutdown(); first.revoke() }
            try originalStore.openRemoteConversation(first, gatewayToken: nil)
            try await wait { !originalStore.connecting && originalStore.seats[hedy.agent]?.state == "connected" }
            try check(originalStore.save() && vault.value?.personalProfileID == gateway.profileID, "fixture starts with a verified, saved Hedy sign-in")
        }
        // A real process exit releases its library lock. In this single-process restart,
        // queued callbacks may briefly retain the first store after shutdown.
        let lock = library.appendingPathComponent(".conversation.lock")
        try await wait(seconds: 20, for: "the previous synthetic store to release its library lock") {
            let fd = Darwin.open(lock.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return false }
            defer { Darwin.close(fd) }
            return flock(fd, LOCK_EX | LOCK_NB) == 0
        }
        let originalKey = vault.value?.privateKey
        let reads = vault.reads, writes = vault.writes, handshakes = gateway.connectParams.count
        func trace(_ phase: String) {
            print("Hedy fixture · \(phase) · reads \(vault.reads - reads), writes \(vault.writes - writes), fake read approvals \(vault.approvalRequests), gateway connects \(gateway.connectParams.count - handshakes)")
        }
        let restarted = try RemoteOpenClawRuntime(connection: hedy, tunnel: RemoteMemoryTunnel(), store: vault)
        let store = try open(restarted)
        defer { store.shutdown(); restarted.revoke() }
        vault.readApproval = .promptAndAllow
        store.connect() // Restart's ordinary room restore has no current in-app consent.
        try await wait { !store.connecting && store.seats[hedy.agent]?.state == "disconnected" }
        trace("after restart")
        try check(!restarted.authorized && restarted.savedSignIn == .unchecked && vault.reads == reads &&
                  vault.approvalRequests == 0 && gateway.connectParams.count == handshakes, "restart: 0 fake macOS approvals, 0 reads, 0 gateway handshakes")

        if scenario == .lockedRoomChip {
            store.retryTeammate(hedy.agent, in: room.id)
            try await wait { store.seats[hedy.agent]?.state == "disconnected" && store.seats[hedy.agent]?.message.contains("Settings > Teammates") == true }
            trace("after one room-chip Reconnect without Allow")
            try check(!restarted.authorized && vault.reads == reads && vault.writes == writes &&
                      vault.approvalRequests == 0 && gateway.connectParams.count == handshakes,
                      "the room chip directs the user to in-app consent without requesting Keychain or gateway approval")
            return
        }

        try store.openRemoteConversation(restarted, gatewayToken: nil)
        try check(store.seats[hedy.agent]?.state == "connecting", "first click immediately disables the card")
        if scenario == .rapidClicks { try store.openRemoteConversation(restarted, gatewayToken: nil) }
        try await wait { !store.connecting && store.seats[hedy.agent]?.state == "connected" }
        trace("after approved reconnect")
        try check(vault.reads - reads == 1, "exactly one credential read after restart")
        try check(gateway.connectParams.count - handshakes == 1, "exactly one gateway connect request after restart")
        try check(vault.approvalRequests == 1 && vault.writes == writes, "one fake read approval and zero writes")
        try check(gateway.methods.filter { $0 == "users.self" }.count == 2 &&
                  vault.value?.privateKey == originalKey && vault.value?.personalProfileID == gateway.profileID &&
                  restarted.savedSignIn == .saved && gateway.sends == 0,
                  "saved device and personal profile survive restart without sending chat")
        if scenario == .oneClick || scenario == .rapidClicks { return }

        if scenario == .timeout {
            let beforeTimeout = gateway.connectParams.count
            gateway.withholdConnectReply = true
            store.reconnectMember(hedy.agent, forceConnectedRemote: true)
            try await wait { gateway.connectParams.count == beforeTimeout + 1 }
            try check(store.seats[hedy.agent]?.state == "connecting", "silent gateway leaves the attempted reconnect pending")
            try await wait(seconds: 48) { store.seats[hedy.agent]?.state == "disconnected" }
            let reason = store.seats[hedy.agent]?.message ?? ""
            try check(reason.contains("TIMEOUT") || reason.localizedCaseInsensitiveContains("timed out"),
                      "real reconnect deadline released the seat: " + reason)
            try check(gateway.connectParams.count == beforeTimeout + 1, "timeout starts no additional handshake")
            gateway.withholdConnectReply = false
            try store.openRemoteConversation(restarted, gatewayToken: nil)
            try await wait { store.seats[hedy.agent]?.state == "connected" }
            try check(gateway.connectParams.count == beforeTimeout + 2 && gateway.sends == 0,
                      "a later explicit click reconnects the timed-out seat with one handshake and no chat")
            return
        }
        var stale = ConnectionDetail(agent: hedy.agent, installed: true, signedIn: false, account: "Check unavailable",
            model: "", effort: "", speed: "", permissions: "", usage: [], models: [], note: nil)
        stale.recordAccountStatus(.unavailable)
        store.connectionDetails = [stale]
        try check(store.accountMarker(hedy.agent) == .signedIn && !store.hasDisconnectedSeat(hedy.agent, in: room.id),
                  "live seat supersedes a late unavailable check")
        try store.openRemoteConversation(restarted, gatewayToken: nil)
        store.retryTeammate(hedy.agent, in: room.id)
        try check(!store.connecting && store.seats[hedy.agent]?.state == "connected" &&
                  gateway.connectParams.count == handshakes + 1 && vault.reads == reads + 1 && vault.approvalRequests == 1,
                  "a stale click in a working room causes 0 additional approval requests or handshakes")

        let readsBeforeForce = vault.reads
        let priorSession = store.conversation.identities[hedy.agent]?.id
        try check(store.canForceRemoteRecovery(hedy.agent), "an idle connected Hedy offers explicit recovery")
        store.reconnectMember(hedy.agent, forceConnectedRemote: true)
        try check(!store.canForceRemoteRecovery(hedy.agent), "explicit recovery is disabled while it is in flight")
        store.reconnectMember(hedy.agent, forceConnectedRemote: true)
        try await wait { store.seats[hedy.agent]?.state == "connected" }
        try check(vault.reads - readsBeforeForce == 0, "Reconnect Hedy only makes exactly zero credential reads")
        try check(gateway.connectParams.count == handshakes + 2 &&
                  store.conversation.identities[hedy.agent]?.id == priorSession && gateway.sends == 0,
                  "two force clicks make one handshake, reuse the credential and preserve Hedy’s session")
        try check([errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed].allSatisfy(OpenClawCredentialReadError.requiresApproval) &&
                  !OpenClawCredentialReadError.requiresApproval(errSecItemNotFound),
                  "cancellation and approval-required statuses are distinct from an absent Keychain item")
        let refused = try RemoteOpenClawRuntime(connection: hedy, tunnel: RemoteMemoryTunnel(), store: vault)
        vault.readApproval = .deny; refused.authorize(gatewayToken: nil)
        let failed = await rejection { _ = try await refused.prepare(owner: UUID()) }
        try check(failed.contains(RemoteSavedSignIn.needsApproval.label) && refused.savedSignIn == .needsApproval &&
                  vault.approvalRequests == 2 && vault.writes == writes && vault.value?.privateKey == originalKey,
                  "a declined read preserves the item and reports macOS approval")
        refused.revoke()
        let empty = RemoteMemoryVault()
        let unpaired = try RemoteOpenClawRuntime(connection: record(), tunnel: RemoteMemoryTunnel(), store: empty)
        unpaired.authorize(gatewayToken: nil)
        let absent = await rejection { _ = try await unpaired.prepare(owner: UUID()) }
        try check(absent.contains(RemoteSavedSignIn.missing.label) && unpaired.savedSignIn == .missing &&
                  empty.reads == 1 && empty.writes == 0 && empty.approvalRequests == 0,
                  "empty Keychain and no pairing token report no saved sign-in without writing an identity")
        unpaired.revoke()
    }

}

// Embedded shared synthetic fixture so CC1 runner stays byte-identical.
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
