import Foundation
import CryptoKit
import Security

@MainActor @main struct RemoteOpenClawTransportTests {
    static var checks = 0
    static func check(_ condition: Bool, _ label: String) throws {
        checks += 1; guard condition else { throw nativeFailure("FAIL " + label) }; print("PASS " + label); fflush(stdout)
    }
    static func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<800 { if condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        throw nativeFailure("Timed out waiting for synthetic outcome")
    }
    static func record(name: String = "Hedy", port: Int = 18790) -> RemoteOpenClawConnection {
        RemoteOpenClawConnection(name: name, host: "10.23.42.213", user: "openclaw", localPort: port, privateKeyPath: "/synthetic/ssh-key", knownHostsPath: "/synthetic/known-hosts")
    }
    static func rejection(_ operation: () async throws -> Void) async -> String {
        do { try await operation(); return "UNEXPECTED_SUCCESS" } catch { return error.localizedDescription }
    }
    static func main() async throws {
        let diagnostic = SilkwireTemporary.directory.appendingPathComponent("remote-diagnostics-" + UUID().uuidString)
        ConnectionLog.folderOverride = diagnostic
        let fixture = RemoteGatewayFixture(), vault = RemoteMemoryVault(), tunnel = RemoteMemoryTunnel(), connection = record()
        let runtime = try RemoteOpenClawRuntime(connection: connection, tunnel: tunnel, store: vault)
        let transport = try NativeOpenClawTransport(conversationID: UUID().uuidString, remote: runtime, socketFactory: fixture.socket)
        defer { transport.close(); runtime.revoke(); ConnectionLog.folderOverride = nil }
        let noConsent = await rejection { _ = try await transport.connect(nil, capabilities: "none") }
        try check(noConsent.contains("Approve") && vault.reads == 0 && vault.writes == 0 && tunnel.starts == 0 && fixture.methods.isEmpty, "no authorization means no credential access, tunnel, or socket")
        let keychain = OpenClawKeychainStore(connectionID: UUID(), authorized: { false })
        let deniedKeychain = await rejection { _ = try keychain.load() }
        try check(deniedKeychain.contains("approval"), "production Keychain adapter refuses before calling Security without approval")
        runtime.authorize(gatewayToken: "synthetic-not-a-credential")
        var terminal = "", replacement = "", deltas = "", recoveries = 0, disconnection = ""
        transport.eventHandler = { event in
            switch event {
            case .finished(let status, _): terminal = status
            case .delta(let text): deltas += text
            case .replace(let text): replacement = text
            case .recovery(_, let status, let text): if status == "completed" && text == fixture.replyText { recoveries += 1 }
            case .disconnected(let message, _): disconnection = message
            default: break
            }
        }
        let initial = try await transport.connect(nil, capabilities: "none")
        let params = fixture.connectParams[0], auth = params["auth"] as! [String: Any], device = params["device"] as! [String: Any]
        try check((params["client"] as? [String: Any])?["mode"] as? String == "ui", "remote sign-in avoids the reserved backend pairing bypass")
        try check(params["role"] as? String == "operator" && params["scopes"] as? [String] == ["operator.sessions.write"], "exact narrow operator scope requested")
        try check(auth["token"] as? String == "synthetic-not-a-credential" && device["nonce"] as? String == fixture.nonce && device["signedAt"] as? Int64 == 1793836800123, "signed sign-in binds the actual challenge and server timestamp")
        let identity = try OpenClawDeviceIdentity(raw: vault.value!.privateKey)
        let data = Data(identity.payload(nonce: fixture.nonce, signedAt: 1793836800123, token: "synthetic-not-a-credential").utf8)
        let signature = decodeBase64URL(device["signature"] as! String)
        try check(identity.key.publicKey.isValidSignature(signature, for: data), "Gateway connect carries a verifiable Ed25519 signature")
        try check(vault.value?.deviceToken == "synthetic-issued-device-token" && vault.value?.scopes == ["operator.sessions.write"], "issued token retained only with confirmed narrow scope")
        try check(fixture.methods == ["connect", "sessions.create", "sessions.messages.subscribe", "chat.history"], "setup uses only the signed connect and session-specific methods")
        try check(initial.id.hasPrefix("agent:main:subagent:silkwire-staging-remote-"), "remote conversation cannot become Eve or the main session")
        try await transport.send(text: "Synthetic private message", requestID: "synthetic-request", attachments: [], capabilities: "none")
        try await wait { terminal == "completed" }
        try check(deltas == "preview" && replacement == fixture.replyText && transport.identity?.runId == nil, "shared engine fences foreign/duplicate deltas and confirms exact full history")
        try check(!fixture.methods.contains("agent") && !fixture.methods.contains("sessions.patch") && !fixture.methods.contains("tools.effective") && !fixture.methods.contains("system-presence"), "no Eve admin path or broad diagnostic is used remotely")
        try check(!(fixture.sentParams[0]["message"] as! String).contains("You are Eve"), "remote sender identity comes from Connections")
        let saved = transport.identity!, completedDevice = device["id"] as! String, sends = fixture.sends
        _ = try await transport.connect(saved, capabilities: "none")
        try check(recoveries == 1 && fixture.sends == sends, "completed reply recovered on reconnect without resending")
        let reconnect = fixture.connectParams.last!, newDevice = reconnect["device"] as! [String: Any]
        try check(newDevice["id"] as? String == completedDevice && (reconnect["auth"] as? [String: Any])?["token"] as? String == "synthetic-issued-device-token", "same persistent identity reconnects using the issued device token")
        let secondRuntime = try RemoteOpenClawRuntime(connection: connection, tunnel: RemoteMemoryTunnel(), store: vault)
        secondRuntime.authorize(gatewayToken: nil)
        let restored = try await secondRuntime.prepare(owner: UUID())
        try check(restored.0.id == completedDevice && restored.1 == "synthetic-issued-device-token", "fresh runtime restores identity and token from credential store")
        secondRuntime.revoke()
        terminal = ""; fixture.mode = "lost-ack"
        try await transport.send(text: "Synthetic lost acknowledgement", requestID: "lost-ack-request", attachments: [], capabilities: "none")
        try await wait { terminal == "completed" }
        try check(fixture.sends == sends + 1, "lost acknowledgement reconnects and recovers without replay")
        terminal = ""; fixture.mode = "gap"
        let oldConnects = fixture.connectParams.count
        try await transport.send(text: "Synthetic sequence gap", requestID: "gap-request", attachments: [], capabilities: "none")
        try await wait { terminal == "completed" }
        try check(fixture.connectParams.count > oldConnects && fixture.sends == sends + 2, "sequence gap re-subscribes and reconciles the original turn")
        terminal = ""; fixture.mode = "pending"
        try await transport.send(text: "Synthetic Stop", requestID: "stop-request", attachments: [], capabilities: "none")
        try await transport.stop()
        try check(terminal == "interrupted" && fixture.aborts == 1, "remote Stop uses the same exact-run abort and idle confirmation")
        let detail = try await transport.connectionDetail()
        try check(detail.agent == connection.agent && detail.permissions == "operator.sessions.write", "connection status reports confirmed granted scope and remote seat")
        transport.close()
        try check(!tunnel.running && fixture.sockets.allSatisfy(\.closed), "close releases the owned tunnel and every socket")
        // Failures at each method must carry that exact method and no raw Gateway text.
        for method in ["connect", "sessions.create", "sessions.messages.subscribe", "chat.history"] {
            fixture.failMethod = method; fixture.completed = false; fixture.active = false
            let error = await rejection { _ = try await transport.connect(nil, capabilities: "none") }
            try check(error.hasPrefix(method + ":") && error.contains("FORBIDDEN") && !error.contains("RAW_SECRET") && !tunnel.running, "sanitized fail-closed refusal at " + method)
        }
        fixture.failMethod = "connect"
        let requestID = UUID().uuidString.lowercased()
        fixture.failure = ["code": "NOT_PAIRED", "message": "RAW_SECRET_MUST_STAY_HIDDEN", "details": ["code": "PAIRING_REQUIRED", "requestId": requestID, "deviceId": "RAW_SECRET_MUST_STAY_HIDDEN"]]
        let pairing = await rejection { _ = try await transport.connect(nil, capabilities: "none") }
        try check(pairing.contains(requestID) && pairing.contains("PAIRING_REQUIRED") && !pairing.contains("RAW_SECRET"), "only exact pairing request ID is extracted from nested details")
        fixture.failure = ["code": "RAW_SECRET_MUST_STAY_HIDDEN", "details": ["code": "PAIRING_REQUIRED", "requestId": "not-a-uuid RAW_SECRET_MUST_STAY_HIDDEN"]]
        let malformed = await rejection { _ = try await transport.connect(nil, capabilities: "none") }
        try check(!malformed.contains("RAW_SECRET"), "malformed pairing identifiers and arbitrary codes are hidden")
        fixture.failMethod = nil; fixture.failure = ["code": "FORBIDDEN", "message": "RAW_SECRET_MUST_STAY_HIDDEN"]
        for scopes in [[], ["operator.admin"], ["operator.sessions.write", "operator.admin"]] {
            fixture.granted = scopes
            let before = vault.writes
            let error = await rejection { _ = try await transport.connect(nil, capabilities: "none") }
            try check(error.contains("GRANTED_SCOPE_MISMATCH") && vault.writes == before && !tunnel.running, "missing or broader scope is refused without token persistence")
        }
        fixture.granted = ["operator.sessions.write"]; fixture.mode = "complete"
        _ = try await transport.connect(nil, capabilities: "none")
        fixture.failMethod = "chat.message.get"; disconnection = ""
        try await transport.send(text: "Synthetic history failure", requestID: "history-failure", attachments: [], capabilities: "none")
        try await wait { !disconnection.isEmpty }
        try check(disconnection.hasPrefix("chat.message.get:") && !disconnection.contains("RAW_SECRET") && !tunnel.running, "full-history permission failure is surfaced, not swallowed or retried")
        fixture.failMethod = nil; fixture.active = false; fixture.completed = false
        for invalid: Any in [true, -1, 1.25, 9_007_199_254_740_992.0] {
            fixture.timestamp = invalid
            let before = fixture.connectParams.count
            let failure = await rejection { _ = try await transport.connect(nil, capabilities: "none") }
            try check(failure != "UNEXPECTED_SUCCESS" && fixture.connectParams.count == before && !tunnel.running, "malformed challenge timestamp cannot produce a signed connect")
        }
        fixture.timestamp = 1793836800123 as Int64
        _ = try await transport.connect(nil, capabilities: "none")
        fixture.failMethod = "chat.send"; terminal = ""; disconnection = ""
        let sendFailure = await rejection { try await transport.send(text: "Synthetic refused send", requestID: "refused-send", attachments: [], capabilities: "none") }
        // eve-busy-1: the reply says it in plain words; the raw code is under Details.
        try check(sendFailure.hasPrefix("OpenClaw refused the request.") && transport.sendProblem?.details.hasPrefix("chat.send:") == true && transport.sendProblem?.neverLeft == false && terminal == "failed" && !tunnel.running && !disconnection.isEmpty, "chat.send permission refusal clears run and stops the connection")
        let staleIdentity = vault.value!.privateKey
        var differentHost = connection; differentHost.host = "10.23.42.3"
        let mismatched = try RemoteOpenClawRuntime(connection: differentHost, tunnel: RemoteMemoryTunnel(), store: vault)
        mismatched.authorize(gatewayToken: nil)
        let bindingFailure = await rejection { _ = try await mismatched.prepare(owner: UUID()) }
        try check(bindingFailure.contains("CREDENTIAL_BINDING_MISMATCH") && vault.value?.privateKey == staleIdentity, "changing endpoint cannot reuse or replace an existing device identity/token")
        let otherVault = RemoteMemoryVault(), sharedTunnel = RemoteMemoryTunnel()
        let other = try RemoteOpenClawRuntime(connection: record(name: "Second remote", port: 18791), tunnel: sharedTunnel, store: otherVault)
        other.authorize(gatewayToken: "synthetic-second-token")
        let ownerA = UUID(), ownerB = UUID()
        let secondIdentity = try await other.prepare(owner: ownerA)
        _ = try await other.prepare(owner: ownerB)
        try check(secondIdentity.0.id != completedDevice, "a second configured connection gets an independent device identity")
        other.release(owner: ownerA)
        try check(sharedTunnel.running, "one room cannot stop a tunnel still leased by another room")
        other.release(owner: ownerB)
        try check(!sharedTunnel.running, "last room releases the shared tunnel")
        other.revoke()
        try await pairingRetry()
        try await personalSignIn()
        try await personalProfileFences()
        try await signingVector()
        try await tunnels()
        try await listenerOwnership()
        try await roomIntegration()
        print("RemoteOpenClawTransportTests: \(checks) checks passed; synthetic only, no real credentials, Keychain, SSH server or Gateway used")
    }
    static func pairingRetry() async throws {
        let fixture = RemoteGatewayFixture(), vault = RemoteMemoryVault(), tunnel = RemoteMemoryTunnel()
        let runtime = try RemoteOpenClawRuntime(connection: record(), tunnel: tunnel, store: vault)
        let transport = try NativeOpenClawTransport(conversationID: UUID().uuidString, remote: runtime, socketFactory: fixture.socket)
        defer { transport.close(); runtime.revoke() }
        fixture.failMethod = "connect"
        fixture.failure = ["code": "NOT_PAIRED", "details": ["code": "PAIRING_REQUIRED", "requestId": UUID().uuidString]]
        runtime.authorize(gatewayToken: "  synthetic-pairing-token\n")
        _ = await rejection { _ = try await transport.connect(nil, capabilities: "none") }
        let first = fixture.connectParams.last!
        runtime.authorize(gatewayToken: "")
        _ = await rejection { _ = try await transport.connect(nil, capabilities: "none") }
        let retry = fixture.connectParams.last!
        try check(fixture.connectParams.count == 2 && (retry["auth"] as? [String: Any])?["token"] as? String == "synthetic-pairing-token", "blank pairing retry retains approved in-memory token and trims paste whitespace")
        try check((first["device"] as? [String: Any])?["id"] as? String == (retry["device"] as? [String: Any])?["id"] as? String && vault.value?.deviceToken == nil && !runtime.hasSavedDeviceCredential, "pairing retry keeps device identity without claiming or saving a device token")
        runtime.authorize(gatewayToken: "synthetic-replacement")
        fixture.failMethod = nil
        _ = try await transport.connect(nil, capabilities: "none")
        try check((fixture.connectParams.last?["auth"] as? [String: Any])?["token"] as? String == "synthetic-replacement" && runtime.hasSavedDeviceCredential, "replacement token is used and saved-credential status follows successful pairing")
        let unpairedVault = RemoteMemoryVault(), unpairedTunnel = RemoteMemoryTunnel()
        let unpaired = try RemoteOpenClawRuntime(connection: record(), tunnel: unpairedTunnel, store: unpairedVault)
        unpaired.authorize(gatewayToken: "synthetic-pending")
        _ = try await unpaired.prepare(owner: UUID())
        unpaired.revoke(); unpaired.authorize(gatewayToken: nil)
        let locked = await rejection { _ = try await unpaired.prepare(owner: UUID()) }
        try check(locked.contains("GATEWAY_TOKEN_REQUIRED") && !unpairedTunnel.running, "locking sign-in forgets an unpaired Gateway token")
        unpaired.revoke()
    }
    static func decodeBase64URL(_ value: String) -> Data {
        let base = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: base + String(repeating: "=", count: (4 - base.count % 4) % 4))!
    }
    static func personalSignIn() async throws {
        let fixture = RemoteGatewayFixture(), vault = RemoteMemoryVault(), tunnel = RemoteMemoryTunnel()
        let original = record()
        var connection = original; connection.personalEndpoint = "wss://mini.synthetic.ts.net/"
        let deviceIdentity = try OpenClawDeviceIdentity()
        vault.value = OpenClawCredentials(binding: original.binding, privateKey: deviceIdentity.key.rawRepresentation, deviceToken: "synthetic-legacy-token-must-not-leak", scopes: OpenClawDeviceIdentity.scopes)
        fixture.authMethod = "tailscale"; fixture.issueDeviceToken = false
        fixture.capabilities = ["profile-binding-v1"]; fixture.enforceProfileBinding = true
        let runtime = try RemoteOpenClawRuntime(connection: connection, tunnel: tunnel, store: vault)
        let room = UUID().uuidString
        let transport = try NativeOpenClawTransport(conversationID: room, remote: runtime, socketFactory: fixture.socket)
        defer { transport.close(); runtime.revoke() }
        runtime.authorize(gatewayToken: "synthetic-pasted-token-must-not-leak")
        let initial = try await transport.connect(nil, capabilities: "none")
        let params = fixture.connectParams[0], device = params["device"] as! [String: Any]
        let encodedParams = try nativeJSON(params)
        try check((params["auth"] as? [String: Any])?.isEmpty == true && !encodedParams.contains("must-not-leak"), "personal handshake sends no shared, device, bootstrap or pasted tokens")
        try check(tunnel.starts == 0 && fixture.endpoints == [URL(string: connection.personalEndpoint!)!], "personal connection goes directly to exact WSS Serve endpoint without SSH fallback")
        try check(device["id"] as? String == deviceIdentity.id && deviceIdentity.key.publicKey.isValidSignature(decodeBase64URL(device["signature"] as! String), for: Data(deviceIdentity.payload(nonce: fixture.nonce, signedAt: 1793836800123, token: "").utf8)), "personal handshake retains device identity and signs the empty credential payload")
        try check(fixture.methods == ["connect", "users.self", "sessions.create", "sessions.messages.subscribe", "chat.history"] && runtime.verifiedProfileName == "Synthetic person", "personal profile is verified before creating or reading the private session")
        try check(vault.value?.deviceToken == nil && vault.value?.personalEndpoint == connection.personalEndpoint && vault.value?.personalProfileID == fixture.profileID, "personal binding is retained without requiring or retaining a returned device token")
        try check(initial.id == (try original.plan.sessionKey(conversationID: UUID(uuidString: room)!)), "switching to personal transport preserves the same private conversation namespace")
        var complete = false, recovered = false
        transport.eventHandler = { event in
            switch event {
            case .finished(let state, _): complete = state == "completed"
            case .recovery(_, let state, let text): recovered = state == "completed" && text == fixture.replyText
            default: break
            }
        }
        try await transport.send(text: "Synthetic personal test", requestID: "personal-test", attachments: [], capabilities: "none")
        try await wait { complete }
        let saved = transport.identity!
        fixture.issueDeviceToken = true
        _ = try await transport.connect(saved, capabilities: "none")
        try check(recovered && fixture.sends == 1 && fixture.connectParams.allSatisfy { ($0["auth"] as? [String: Any])?.isEmpty == true }, "personal reconnect recovers the completed reply without resend or bearer-token promotion")
        try check(vault.value?.deviceToken == nil, "an unsolicited device token never replaces the personal identity binding")
        let sessionRequests = fixture.requests.filter { $0["method"] as? String != "connect" && $0["method"] as? String != "users.self" }
        try check(sessionRequests.allSatisfy { $0["expectedProfileId"] as? String == "synthetic-person-a" }, "every session and chat request is bound to the verified personal profile")
        let restored = try RemoteOpenClawRuntime(connection: connection, tunnel: RemoteMemoryTunnel(), store: vault)
        restored.authorize(gatewayToken: nil)
        let prepared = try await restored.prepare(owner: UUID())
        try check(prepared.0.id == deviceIdentity.id && prepared.1.isEmpty && restored.expectedProfileID == "synthetic-person-a", "fresh personal runtime restores the existing identity and profile binding without a token")
        restored.revoke()
        let methodCount = fixture.methods.count, writes = vault.writes
        fixture.profileID = "synthetic-person-b"
        let changed = await rejection { _ = try await transport.connect(saved, capabilities: "none") }
        try check(changed.hasPrefix("users.self:") && fixture.methods.dropFirst(methodCount) == ["connect", "users.self"] && fixture.sends == 1 && vault.writes == writes, "changed Tailscale person is refused before session access with no resend or credential replacement")
        fixture.enforceProfileBinding = false
        let unexpected = await rejection { _ = try await transport.connect(saved, capabilities: "none") }
        try check(unexpected.contains("PROFILE_CHANGED"), "client also rejects changed identity if a server ignores the request profile precondition")
        fixture.profileID = "gateway-owner"
        let owner = await rejection { _ = try await transport.connect(saved, capabilities: "none") }
        try check(owner.contains("VERIFIED_PROFILE_REQUIRED"), "shared owner cannot masquerade as a personal profile")
        fixture.profileID = "synthetic-person-a"
        for method in ["token", "device-token", "none", "trusted-proxy"] {
            fixture.authMethod = method
            let count = fixture.methods.count
            let refused = await rejection { _ = try await transport.connect(saved, capabilities: "none") }
            try check(refused.contains("PERSONAL_AUTH_REQUIRED") && fixture.methods.dropFirst(count) == ["connect"], "Tailscale mode refuses fallback authentication method " + method)
        }
        fixture.authMethod = "tailscale"; fixture.capabilities = []
        let unavailable = await rejection { _ = try await transport.connect(saved, capabilities: "none") }
        try check(unavailable.contains("PROFILE_BINDING_UNAVAILABLE"), "missing profile-binding contract fails before any personal action")
        fixture.capabilities = ["profile-binding-v1"]; fixture.granted = ["operator.sessions.write", "operator.admin"]
        let broader = await rejection { _ = try await transport.connect(saved, capabilities: "none") }
        try check(broader.contains("GRANTED_SCOPE_MISMATCH"), "identity ingress cannot silently expand the requested narrow scope")
        fixture.granted = OpenClawDeviceIdentity.scopes; fixture.failMethod = "users.self"
        let beforeProfileDenial = fixture.methods.count
        let profileDenied = await rejection { _ = try await transport.connect(saved, capabilities: "none") }
        try check(profileDenied.hasPrefix("users.self: FORBIDDEN") && fixture.methods.dropFirst(beforeProfileDenial) == ["connect", "users.self"] && !profileDenied.contains("RAW_SECRET"), "profile refusal stops setup with only the sanitized method and code")
        fixture.failMethod = nil
        for changedConnection in [original, { var c = connection; c.personalEndpoint = "wss://other.synthetic.ts.net/"; return c }()] {
            let denied = try RemoteOpenClawRuntime(connection: changedConnection, tunnel: RemoteMemoryTunnel(), store: vault)
            denied.authorize(gatewayToken: nil)
            let error = await rejection { _ = try await denied.prepare(owner: UUID()) }
            try check(error.contains("CREDENTIAL_BINDING_MISMATCH"), "personal credential binding rejects downgrade or different origin")
            denied.revoke()
        }
        let deterministic = try OpenClawDeviceIdentity(raw: Data(SHA256.hash(data: Data("Silkwire synthetic signing fixture".utf8))))
        let wire = try deterministic.device(nonce: fixture.nonce, signedAt: 1793836800123, token: "")
        let crosscheck = ["deviceId": deterministic.id, "publicKey": wire["publicKey"] as! String, "signature": wire["signature"] as! String,
                          "payload": deterministic.payload(nonce: fixture.nonce, signedAt: 1793836800123, token: "")]
        try JSONSerialization.data(withJSONObject: crosscheck).write(to: URL(fileURLWithPath: "output/tests/remote-personal-signature-crosscheck.json"))
    }
    static func personalProfileFences() async throws {
        for recipient in [nil, "synthetic-other-person"] as [String?] {
            let fixture = RemoteGatewayFixture(), vault = RemoteMemoryVault()
            fixture.authMethod = "tailscale"; fixture.capabilities = ["profile-binding-v1"]; fixture.mode = "pending"
            var connection = record(); connection.personalEndpoint = "wss://mini.synthetic.ts.net/"
            let runtime = try RemoteOpenClawRuntime(connection: connection, tunnel: RemoteMemoryTunnel(), store: vault)
            let transport = try NativeOpenClawTransport(conversationID: UUID().uuidString, remote: runtime, socketFactory: fixture.socket)
            defer { transport.close(); runtime.revoke() }
            runtime.authorize(gatewayToken: nil)
            _ = try await transport.connect(nil, capabilities: "none")
            var disconnected = "", rendered = "", recovered = false
            transport.eventHandler = { event in
                switch event {
                case .delta(let text), .replace(let text): rendered += text
                case .disconnected(let message, _): disconnected = message
                case .recovery(_, let state, let text): recovered = state == "completed" && text == fixture.replyText
                default: break
                }
            }
            try await transport.send(text: "Synthetic profile-fence test", requestID: "profile-fence", attachments: [], capabilities: "none")
            let originalRun = transport.identity!.runId!
            var frame: [String: Any] = ["type": "event", "event": "chat", "seq": 999, "payload": ["sessionKey": fixture.session, "runId": originalRun, "seq": 1, "state": "delta", "deltaText": "WRONG_PERSON_MUST_NOT_RENDER"]]
            if let recipient { frame["recipientProfileId"] = recipient }
            fixture.sockets.last!.deliver(frame)
            try await wait { !disconnected.isEmpty }
            try check(disconnected.contains("PROFILE_BINDING_MISMATCH") && rendered.isEmpty && transport.identity?.runId == originalRun && fixture.sends == 1 && fixture.sockets.count == 1, "missing or changed event recipient stops before rendering and preserves the original run")
            fixture.active = false; fixture.completed = true
            _ = try await transport.connect(transport.identity, capabilities: "none")
            try check(recovered && fixture.sends == 1, "explicit reconnect to the original person recovers the fenced run without replay")
        }
        for execution in ["not_started", "may_have_executed"] {
            let fixture = RemoteGatewayFixture(), vault = RemoteMemoryVault()
            fixture.authMethod = "tailscale"; fixture.capabilities = ["profile-binding-v1"]
            var connection = record(); connection.personalEndpoint = "wss://mini.synthetic.ts.net/"
            let runtime = try RemoteOpenClawRuntime(connection: connection, tunnel: RemoteMemoryTunnel(), store: vault)
            let transport = try NativeOpenClawTransport(conversationID: UUID().uuidString, remote: runtime, socketFactory: fixture.socket)
            defer { transport.close(); runtime.revoke() }
            runtime.authorize(gatewayToken: nil)
            _ = try await transport.connect(nil, capabilities: "none")
            fixture.failMethod = "chat.send"
            fixture.failure = ["code": "FORBIDDEN", "message": "RAW_SECRET_MUST_STAY_HIDDEN", "details": ["reason": "EXPECTED_PROFILE_MISMATCH", "execution": execution]]
            var failed = false
            transport.eventHandler = { if case .finished = $0 { failed = true } }
            let error = await rejection { try await transport.send(text: "Synthetic profile change", requestID: "profile-change", attachments: [], capabilities: "none") }
            try check(error.contains("PROFILE_CHANGED") && !error.contains("RAW_SECRET") && transport.identity?.runId != nil && !failed && fixture.methods.filter { $0 == "chat.send" }.count == 1, "profile mismatch preserves pending run without claiming rollback: " + execution)
        }
    }
    static func signingVector() async throws {
        let vector = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: "Tests/Fixtures/remote-openclaw-v3.json"))) as! [String: String]
        let identity = try OpenClawDeviceIdentity(raw: Data(SHA256.hash(data: Data("Silkwire synthetic signing fixture".utf8))))
        let wire = try identity.device(nonce: "synthetic-server-challenge", signedAt: 1793836800123, token: "synthetic-not-a-credential")
        try check(identity.id == vector["deviceId"] && wire["publicKey"] as? String == vector["publicKey"], "device fingerprint and raw base64url key match OpenClaw/Node reference")
        try check(identity.payload(nonce: "synthetic-server-challenge", signedAt: 1793836800123, token: "synthetic-not-a-credential") == vector["payload"], "v3 signing payload exactly matches real OpenClaw 2026.11.1 reference")
        try check(identity.key.publicKey.isValidSignature(decodeBase64URL(vector["signature"]!), for: Data(vector["payload"]!.utf8)), "Node reference signature verifies in CryptoKit")
        let output: [String: String] = ["publicKey": wire["publicKey"] as! String, "signature": wire["signature"] as! String, "payload": vector["payload"]!]
        try JSONSerialization.data(withJSONObject: output).write(to: URL(fileURLWithPath: "output/tests/remote-signature-crosscheck.json"))
    }
    static func tunnels() async throws {
        let plan = try record().plan
        var launchCount = 0, children: [Process] = []
        let tunnel = RemoteOpenClawTunnel(plan: plan, privateKeyPath: "/synthetic/key", knownHostsPath: "/synthetic/hosts", launch: { args in
            guard args.contains("StrictHostKeyChecking=yes") else { throw nativeFailure("Missing strict checking") }
            let child = Process(); child.executableURL = URL(fileURLWithPath: "/bin/sleep"); child.arguments = ["60"]
            try child.run(); launchCount += 1; children.append(child); return child
        }, probe: { _ in true }, portAvailable: { _ in true }, listenerOwned: { _, _ in true })
        defer { tunnel.stop() }
        try await tunnel.start(); try await tunnel.start()
        let healthy = await tunnel.healthy()
        try check(launchCount == 1 && healthy, "tunnel starts once and health-checks its owned child")
        tunnel.stop(); try await wait { children.allSatisfy { !$0.isRunning } }
        try check(children.count == 1 && !children[0].isRunning, "clean tunnel stop reaps only its owned child")
        try await tunnel.start()
        try check(launchCount == 2, "tunnel can reconnect after stop")
        tunnel.stop()
        try await wait { children.allSatisfy { !$0.isRunning } }
        try await tunnel.start(); children.last!.terminate()
        try await wait { !children.last!.isRunning }
        let deadHealthy = await tunnel.healthy()
        try check(!deadHealthy, "a reachable port cannot make an exited SSH child healthy")
        try await tunnel.start()
        try check(launchCount == 4, "an exited child is replaced on reconnect")
        tunnel.stop()
        let occupied = RemoteOpenClawTunnel(plan: plan, privateKeyPath: "/synthetic/key", knownHostsPath: "/synthetic/hosts", launch: { _ in launchCount += 1; throw nativeFailure("Must not launch") }, probe: { _ in true }, portAvailable: { _ in false })
        let error = await rejection { try await occupied.start() }
        try check(error.contains("LOCAL_PORT_IN_USE") && launchCount == 4, "occupied local port cannot attach to somebody else's tunnel")
    }
    static func roomIntegration() async throws {
        let original = RemoteOpenClawCatalog.records
        defer { RemoteOpenClawCatalog.records = original }
        let first = RemoteOpenClawConnection(name: "Hedy", host: "", user: "", localPort: 0, privateKeyPath: "", knownHostsPath: "", personalEndpoint: "wss://mini.synthetic.ts.net/")
        let second = RemoteOpenClawConnection(name: "Second remote", host: "", user: "", localPort: 0, privateKeyPath: "", knownHostsPath: "", personalEndpoint: "wss://second.synthetic.ts.net/")
        RemoteOpenClawCatalog.records = []
        let firstFixture = RemoteGatewayFixture(), secondFixture = RemoteGatewayFixture()
        for fixture in [firstFixture, secondFixture] {
            fixture.authMethod = "tailscale"; fixture.issueDeviceToken = false
            fixture.capabilities = ["profile-binding-v1"]; fixture.enforceProfileBinding = true
        }
        secondFixture.replyText = "Second remote synthetic reply"
        let firstRuntime = try RemoteOpenClawRuntime(connection: first, tunnel: RemoteMemoryTunnel(), store: RemoteMemoryVault())
        let secondRuntime = try RemoteOpenClawRuntime(connection: second, tunnel: RemoteMemoryTunnel(), store: RemoteMemoryVault())
        firstRuntime.authorize(gatewayToken: nil); secondRuntime.authorize(gatewayToken: nil)
        defer { firstRuntime.revoke(); secondRuntime.revoke() }
        var firstProject = Project(); firstProject.name = "Hedy fixture"
        var secondProject = Project(); secondProject.name = "Second fixture"
        var eveProject = Project(); eveProject.name = "Eve fixture"; eveProject.participants = ["eve"]
        var firstRoom = Conversation(); firstRoom.projectID = firstProject.id; firstRoom.focusedAgent = first.agent; firstRoom.recipient = first.agent
        var secondRoom = Conversation(); secondRoom.projectID = secondProject.id; secondRoom.focusedAgent = second.agent; secondRoom.recipient = second.agent
        firstRoom.remoteParticipants = [first.agent]; secondRoom.remoteParticipants = [second.agent]
        var eveRoom = Conversation(); eveRoom.projectID = eveProject.id; eveRoom.focusedAgent = "eve"
        eveRoom.messages = [Message(author: "Eve", text: "Unrelated synthetic history", state: "completed")]
        let directory = SilkwireTemporary.directory.appendingPathComponent("synthetic-remote-room-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try RemoteOpenClawCatalog.add(first, to: directory); try RemoteOpenClawCatalog.add(second, to: directory)
        var workspace = ConversationWorkspace(activeID: firstRoom.id, conversations: [firstRoom, secondRoom, eveRoom], projects: [firstProject, secondProject, eveProject])
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: directory.appendingPathComponent("workspace.json"))
        let sandbox = WorkspaceEnvironment(staging: true, library: directory)
        let store = ConversationStore(directory: directory, transportFactory: { agent, room in
            if agent == first.agent { return try! NativeOpenClawTransport(conversationID: room, remote: firstRuntime, socketFactory: firstFixture.socket) }
            if agent == second.agent { return try! NativeOpenClawTransport(conversationID: room, remote: secondRuntime, socketFactory: secondFixture.socket) }
            return UnavailableRemoteTestTransport(agent: agent)
        }, environment: sandbox, workspaceSandbox: sandbox)
        defer { store.shutdown() }
        try check(store.storageError == nil, "synthetic multi-connection library opens with distinct catalog seats")
        store.connect()
        try await wait { !store.connecting && store.seats[first.agent]?.state == "connected" }
        store.conversation.draft = "Synthetic room-routing test"; store.send()
        try await wait { !store.busy && store.conversation.messages.contains { $0.author == "Hedy" && $0.state == "completed" } }
        try check(firstFixture.sends == 1 && secondFixture.sends == 0 && store.conversation.identities[first.agent]?.lastCompletedRunID != nil, "Silkwire's actual conversation store routes Hedy and retains completed run identity")
        let count = store.conversation.messages.count
        store.disconnect(); store.connect()
        try await wait { !store.connecting && store.conversation.messages.contains { $0.detail == "Recovered the original reply." } }
        try check(firstFixture.sends == 1 && store.conversation.messages.count == count, "actual room reconnect recovers the same saved reply without a second send or transcript row")
        try check(store.conversations.first { $0.id == eveRoom.id }?.messages.first?.text == "Unrelated synthetic history" && store.conversations.first { $0.id == secondRoom.id }?.messages.isEmpty == true, "Hedy's conversation leaves Eve and another remote conversation untouched")
        store.disconnect()
        try check(store.selectConversation(secondRoom.id, reconnect: false), "another configured remote conversation can be selected")
        store.connect(); try await wait { !store.connecting && store.seats[second.agent]?.state == "connected" }
        store.conversation.draft = "Synthetic second teammate"; store.send()
        try await wait { !store.busy && store.conversation.messages.contains { $0.author == second.name && $0.state == "completed" } }
        try check(secondFixture.sends == 1 && firstFixture.sends == 1 && firstFixture.session != secondFixture.session, "second remote chats through settings and the same transport, with separate sessions")
        try check([firstFixture, secondFixture].allSatisfy { $0.connectParams.allSatisfy { ($0["auth"] as? [String: Any])?.isEmpty == true && ($0["scopes"] as? [String]) == ["operator.sessions.write"] } }, "both normal Staging teammates use personal identity with exact narrow scope and no shared token")
    }

    static func listenerOwnership() async throws {
        let listener = Process(), pipe = Pipe()
        listener.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        listener.arguments = ["-c", "import socket,time; s=socket.socket(); s.bind(('127.0.0.1',0)); s.listen(); print(s.getsockname()[1],flush=True); time.sleep(60)"]
        listener.standardOutput = pipe; listener.standardError = FileHandle.nullDevice
        try listener.run()
        defer { if listener.isRunning { listener.terminate() } }
        let line = pipe.fileHandleForReading.availableData
        guard let text = String(data: line, encoding: .utf8), let port = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { throw nativeFailure("Synthetic listener did not report its port") }
        let owned = await RemoteOpenClawTunnel.ownsListener(pid: listener.processIdentifier, port: port)
        let other = await RemoteOpenClawTunnel.ownsListener(pid: getpid(), port: port)
        try check(owned && !other, "real loopback listener is accepted only for the owning child PID")
        try check(!RemoteOpenClawTunnel.canBind(port), "real occupied port cannot be claimed")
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
