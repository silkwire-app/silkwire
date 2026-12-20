import Foundation

// eve-busy-1: every other rule. The real store, room and OpenClaw transport against a pretend
// gateway in this process, with the waits shortened (OpenClawPatience). EveBusyTests runs the two
// main cases on real time. Nothing connects to OpenClaw; no real library, config or credential is read.

@MainActor final class RulesGateway {
    enum Answer { case now, held, never, refuse([String: Any]), session(String), wrongPolicy, drop }
    enum Delivery { case complete, lostReply, lostNoReply, lostBriefly, refuse([String: Any]), open }
    final class Socket: NativeGatewaySocket {
        let gateway: RulesGateway, number: Int
        var frames: [URLSessionWebSocketTask.Message] = [], waiter: CheckedContinuation<URLSessionWebSocketTask.Message, Error>?, closed = false
        init(_ gateway: RulesGateway, _ number: Int) { self.gateway = gateway; self.number = number }
        func resume() { if !gateway.gone { deliver(["type": "event", "event": "connect.challenge", "payload": ["nonce": "pretend-nonce", "ts": 1_793_836_800_123]]) } else { drop() } }
        func receive() async throws -> URLSessionWebSocketTask.Message {
            if !frames.isEmpty { return frames.removeFirst() }
            if closed { throw nativeFailure("Pretend socket closed") }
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
        func refuse(_ id: String, _ error: [String: Any]) { deliver(["type": "res", "id": id, "ok": false, "error": error]) }
        func drop() { closed = true; let w = waiter; waiter = nil; w?.resume(throwing: nativeFailure("Pretend close")) }
        func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) { drop() }
    }
    let remote: Bool
    init(remote: Bool = false) { self.remote = remote }
    var sockets: [Socket] = [], gone = false
    /// How the next checks are answered, in order; then `answer`.
    var answers: [Answer] = [], answer = Answer.now
    var checks: [(socket: Int, key: String, session: String?)] = [], held: [(socket: Socket, id: String, payload: [String: Any])] = []
    var delivery = Delivery.complete, toolsExposed = false, replyText = "Hello from pretend Eve", historySilent = false
    /// What each message was answered with, so one message's reply can't pass for another's.
    var texts: [String: String] = [:]
    var delivered: [(run: String, key: String, text: String)] = [], finished: Set<String> = [], running: Set<String> = []
    var session = "pretend-session"
    func socket(_ url: URL) -> any NativeGatewaySocket { let s = Socket(self, sockets.count + 1); sockets.append(s); return s }
    func release() { let all = held; held = []; for h in all { h.socket.reply(h.id, h.payload) } }
    private func message(_ run: String) -> [String: Any] { ["role": "assistant", "content": texts[run] ?? replyText, "stopReason": "stop", "__openclaw": ["id": run, "runId": run]] }
    func handle(_ socket: Socket, _ frame: [String: Any]) {
        let id = frame["id"] as! String, params = frame["params"] as? [String: Any] ?? [:], key = params["key"] as? String ?? params["sessionKey"] as? String ?? ""
        switch frame["method"] as! String {
        case "connect":
            let scopes = remote ? OpenClawDeviceIdentity.scopes : ["operator.read", "operator.write", "operator.admin"]
            socket.reply(id, ["type": "hello-ok", "protocol": 4, "auth": ["role": "operator", "scopes": scopes, "method": "token", "deviceToken": "pretend-device-token"], "policy": ["tickIntervalMs": 600_000]])
        case "sessions.create": socket.reply(id, ["ok": true, "key": key, "sessionId": session])
        case "sessions.messages.subscribe": socket.reply(id, ["key": key, "subscribed": true])
        case "sessions.patch":
            checks.append((socket.number, key, params["expectedSessionId"] as? String))
            func payload(_ session: String, deny: [String] = ["*"]) -> [String: Any] { ["ok": true, "key": key, "entry": ["sessionId": session, "permissionMode": "read-only", "inheritedToolDeny": deny]] }
            switch answers.isEmpty ? answer : answers.removeFirst() {
            case .now: socket.reply(id, payload(session))
            case .held: held.append((socket, id, payload(session)))
            case .never: break
            case .refuse(let error): socket.refuse(id, error)
            case .session(let other): socket.reply(id, payload(other))
            case .wrongPolicy: socket.reply(id, payload(session, deny: []))
            case .drop: socket.drop()
            }
        case "tools.effective": socket.reply(id, ["agentId": "main", "groups": toolsExposed ? [["tools": [["id": "exec"]]]] : [[String: Any]]()])
        case "chat.history":
            if historySilent { return }
            socket.reply(id, ["sessionKey": key, "sessionInfo": ["hasActiveRun": !running.isEmpty, "activeRunIds": Array(running)], "messages": delivered.filter { $0.key == key && finished.contains($0.run) }.map { message($0.run) }])
        case "chat.message.get": socket.reply(id, ["ok": true, "message": message(params["messageId"] as! String)])
        case "agent", "chat.send":
            let run = params["idempotencyKey"] as! String
            if case .refuse(let error) = delivery { socket.refuse(id, error); return }
            delivered.append((run, key, params["message"] as? String ?? ""))
            switch delivery {
            case .complete:
                finished.insert(run); socket.reply(id, ["runId": run])
                socket.deliver(["type": "event", "event": "chat", "payload": ["sessionKey": key, "runId": run, "seq": 1, "state": "final"]])
            case .lostReply: finished.insert(run); gone = true; socket.drop()
            case .lostNoReply: gone = true; socket.drop()
            case .lostBriefly: socket.drop()
            case .open: socket.reply(id, ["runId": run])
            case .refuse: break
            }
        default: socket.reply(id, [:])
        }
    }
}
/// Claude, answering at once.
@MainActor final class QuickClaude: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?, identity: ProviderIdentity?, sends = 0
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity { let v = ProviderIdentity(id: "pretend-claude"); identity = v; return v }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        sends += 1
        Task { self.eventHandler?(.delta("Hello from pretend Claude")); self.eventHandler?(.finished(status: "completed", message: nil)) }
    }
    func stop() async throws {}; func stopPrevious() async throws {}; func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Pretend only") }
}
@MainActor final class PretendVault: OpenClawCredentialStore {
    var value: OpenClawCredentials?
    func load() throws -> OpenClawCredentials? { value }
    func save(_ value: OpenClawCredentials) throws { self.value = value }
}
@MainActor final class PretendTunnel: OpenClawTunnel { var delay = 0.0, starts = 0, stops = 0
    func start() async throws { starts += 1; if delay > 0 { try? await Task.sleep(for: .seconds(delay)) } }
    func healthy() async -> Bool { true }; func stop() { stops += 1 } }

@main struct EveBusyRulesTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var passed = 0, total = 0, scene = ""
        func check(_ value: Bool, _ label: String) { total += 1; if value { passed += 1 }; print((value ? "PASS: " : "FAIL: ") + scene + ": " + label) }
        func wait(_ seconds: Double = 10, _ done: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while !done() { guard Date() < end else { return false }; try? await Task.sleep(for: .milliseconds(5)) }
            return true
        }
        func pause(_ seconds: Double = 0.3) async { try? await Task.sleep(for: .seconds(seconds)) }
        let files = FileManager.default
        let root = try NativeTemporaryDirectory.canonical(SilkwireTemporary.directory).appendingPathComponent("EveBusyRules-" + UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        ConnectionLog.folderOverride = root.appendingPathComponent("log"); defer { ConnectionLog.folderOverride = nil }
        func log() -> String { (try? String(contentsOf: ConnectionLog.url, encoding: .utf8)) ?? "" }
        func resetLog() { try? files.removeItem(at: ConnectionLog.url) }

        final class Stage {
            let store: ConversationStore, gateway: RulesGateway, claude: QuickClaude, group: UUID, alone: UUID
            init(_ s: ConversationStore, _ g: RulesGateway, _ c: QuickClaude, _ group: UUID, _ alone: UUID) { store = s; gateway = g; claude = c; self.group = group; self.alone = alone }
            @MainActor func reply(_ who: String = "Eve", in room: UUID? = nil) -> Message? { store.savedConversation(room ?? group)?.messages.last { $0.author == who } }
            @MainActor func say(_ text: String) { store.conversation.draft = text; store.send() }
            @MainActor var eve: String { store.roomSeat("eve", in: group)?.state ?? "none" }
            @MainActor func action() -> TeammateSendProblem.Action? { reply().flatMap { store.sendProblemAction($0, in: group) } }
            @MainActor func press() { if let r = reply(), let a = action() { store.resolveSendProblem(r.id, a, in: group) } }
        }
        var quick = OpenClawPatience(); quick.noticeAfter = 0.15; quick.firstWait = 0.5; quick.secondWait = 1.5; quick.lateWatch = 5; quick.confirmWithin = 0.5; quick.pollEvery = 0.1
        quick.replyingReconnects = [0.05, 0.1]; quick.idleReconnects = [0.05, 0.1, 0.2]
        func stage(_ name: String, team: [String] = ["eve"], openFloor: Bool = true, patience: OpenClawPatience? = nil) async throws -> Stage {
            scene = name; resetLog()
            let gateway = RulesGateway(), claude = QuickClaude(), waits = patience ?? quick
            let library = root.appendingPathComponent(UUID().uuidString); try files.createDirectory(at: library, withIntermediateDirectories: true)
            let config = library.appendingPathComponent("pretend-openclaw.json")
            try JSONSerialization.data(withJSONObject: ["gateway": ["mode": "local", "port": 1, "auth": ["mode": "token", "token": "pretend-not-a-credential"]]]).write(to: config)
            var project = Project(); project.name = "Pretend"; project.participants = team
            var room = Conversation(); room.projectID = project.id; room.title = "Group room"; room.roomMembers = team; room.recipient = "team"
            var alone = Conversation(); alone.projectID = project.id; alone.title = "Eve alone"; alone.focusedAgent = "eve"; alone.recipient = "eve"
            var preferences = WorkspacePreferences(); preferences.localOpenClawDisplayName = "Eve"; preferences.openFloor = openFloor; preferences.readFirst = false; preferences.backgroundRoom = true
            var workspace = ConversationWorkspace(activeID: room.id, conversations: [room, alone], projects: [project], preferences: preferences); workspace.environment = "staging"
            try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
            let env = WorkspaceEnvironment(staging: true, library: library)
            let store = ConversationStore(directory: library, transportFactory: { agent, id in
                if agent == "claude" { return claude }
                let eve = NativeEveTransport(conversationID: id, configurationURL: config, staging: true, socketFactory: gateway.socket); eve.patience = waits; return eve
            }, environment: env, workspaceSandbox: env)
            let made = Stage(store, gateway, claude, room.id, alone.id)
            store.connect()
            let up = await wait { !store.connecting && team.allSatisfy { store.seats[$0]?.state == "connected" } }
            if !up { check(false, "starts connected") }
            return made
        }
        func ended(_ s: Stage) async -> Bool { await wait(15) { !s.store.roomIsBusy(s.group) && !["queued", "streaming", nil].contains(s.reply()?.state) } }
        let forbidden: [String: Any] = ["code": "FORBIDDEN", "message": "PRIVATE-GATEWAY-WORDS"]
        let changed: [String: Any] = ["code": "INVALID_REQUEST", "message": "PRIVATE-GATEWAY-WORDS", "details": ["reason": "session-changed"]]

        // 1. A late answer from the old connection never counts.
        do {
            let s = try await stage("late answer"); defer { s.store.shutdown() }
            let before = s.gateway.checks.count
            s.gateway.answers = [.held, .held]
            s.say("PRIVATE-MESSAGE-WORDS")
            check(await wait { s.gateway.checks.count == before + 2 }, "after the wait it reconnects once and asks again")
            let old = s.gateway.checks[before], new = s.gateway.checks[before + 1]
            check(old.socket == 1 && new.socket == 2 && new.key == old.key && new.session == "pretend-session" && old.session == "pretend-session", "the new question is on the new connection, for the same room and session")
            let late = s.gateway.held.removeFirst(); late.socket.reply(late.id, late.payload)
            await pause()
            check(s.gateway.delivered.isEmpty && s.reply()?.state == "streaming", "the old connection's answer sends nothing")
            s.gateway.release()
            check(await ended(s) && s.reply()?.state == "completed" && s.gateway.delivered.count == 1, "the fresh answer sends the message, once (\(s.gateway.delivered.count), \(s.reply()?.detail ?? ""))")
            check(s.reply()?.sendProblem == nil && s.eve == "connected", "no problem is left on the reply")
            let lines = log()
            check(lines.contains("late-answer room=\(s.group.uuidString.lowercased()) to sessions.patch came after") && lines.contains("ignored"), "the log says when the late answer came and that it was ignored")
            check(lines.contains("sessions.patch TIMEOUT after") && lines.contains("reconnecting once") && lines.contains("new check passed; sending"), "the log says the step, the wait and what Silkwire did next")
            check(!lines.contains("PRIVATE") && !lines.contains("pretend-not-a-credential"), "the log has no message text or token")
        }
        do {
            let s = try await stage("late answer, no fresh one"); defer { s.store.shutdown() }
            s.gateway.answers = [.held, .never]
            s.say("Hello")
            _ = await wait { s.gateway.sockets.count == 2 && s.gateway.checks.last?.socket == 2 }
            s.gateway.release()
            check(await ended(s) && s.gateway.delivered.isEmpty && s.reply()?.sendProblem?.kind == .busy && s.eve == "disconnected", "nothing is sent, and it ends as too busy")
            check(s.gateway.sockets.count == 2, "it reconnected by itself only once")
        }

        // 2. Pressing the button never sends; "Send to Eve" is its own click, and works once.
        do {
            let s = try await stage("too busy"); defer { s.store.shutdown() }
            s.gateway.answer = .never; s.say("Good morning")
            check(await ended(s) && s.reply()?.state == "failed", "it ends")
            check(s.reply()?.sendProblem?.summary == "OpenClaw was too busy to answer. Your message wasn't sent to Eve." && s.reply()?.sendProblem?.stateLabel == "Not sent", "the words")
            check(s.reply()?.sendProblem?.details.hasPrefix("sessions.patch: TIMEOUT") == true, "the raw reason is under Details (\(s.reply()?.sendProblem?.details ?? ""))")
            check(s.action() == .reconnect && s.reply()!.sendProblem!.label(.reconnect) == "Reconnect Eve", "Reconnect Eve is offered")
            var detail = try await NativeEveTransport(conversationID: UUID().uuidString, configurationURL: root, staging: true).connectionDetail(); detail.agent = "eve"
            s.store.connectionDetails = [detail]
            check(!s.store.accountMarker("eve").needsAttention, "a dropped room isn't shown as an account problem, so the Team panel keeps its own Retry")
            let failedReply = s.reply()!.id
            s.gateway.answer = .now; s.press(); s.press()
            check(await wait { s.eve == "connected" }, "Reconnect Eve works")
            check(log().contains("none yet to sessions.patch; stopped listening"), "the log says it stopped listening for the old answer")
            await pause()
            check(s.gateway.delivered.isEmpty, "reconnecting sent nothing")
            check(s.action() == .send && s.reply()!.sendProblem!.label(.send) == "Send to Eve", "then Send to Eve is offered")
            s.store.resolveSendProblem(failedReply, .send, in: s.group); s.store.resolveSendProblem(failedReply, .send, in: s.group)
            check(await ended(s) && s.reply()?.state == "completed" && s.gateway.delivered.count == 1, "two clicks send it once (\(s.gateway.delivered.count))")
            check(s.gateway.delivered.first?.text.contains("Good morning") == true, "it is the same message")
            let first = s.store.conversation.messages.first { $0.id == failedReply }!
            check(first.sendProblem?.sentAgain == true && s.store.sendProblemAction(first, in: s.group) == nil, "the old reply offers nothing more")
        }

        // 3. Handed over, then the connection went before OpenClaw confirmed it.
        for finished in [true, false] {
            let s = try await stage(finished ? "unconfirmed, she replied" : "unconfirmed, no reply"); defer { s.store.shutdown() }
            s.gateway.delivery = finished ? .lostReply : .lostNoReply
            s.say("Did you get this?")
            check(await ended(s) && s.gateway.delivered.count == 1 && s.eve == "disconnected", "Eve got it once, then the connection was lost")
            check(s.reply()?.sendProblem?.summary == "Delivery couldn't be confirmed. Eve may have received your message." && s.reply()?.state == "unconfirmed", "the words (\(s.reply()?.detail ?? ""))")
            check(s.reply()?.sendProblem?.stateLabel == "Delivery not confirmed" && s.reply()?.sendProblem?.summary.contains("sent") == false, "it never says Not sent")
            check(s.action() == .checkForReply, "Check for reply is offered")
            let reply = s.reply()!.id
            s.store.resolveSendProblem(reply, .send, in: s.group)
            s.gateway.gone = false; s.gateway.delivery = .complete; s.press()
            check(await wait { s.eve == "connected" }, "checking reconnects")
            await pause()
            check(s.gateway.delivered.count == 1, "checking never sends it again")
            if finished { check(s.reply()?.state == "completed" && s.reply()?.text == s.gateway.replyText && s.reply()?.sendProblem == nil, "her reply is found") }
            else { check(s.reply()?.state == "unconfirmed" && s.action() == .checkForReply && s.reply()?.sendProblem?.checked == true, "no reply: it says so, keeps Check for reply, and never offers Send to Eve (\(s.reply()?.sendProblem?.summary ?? ""))") }
        }

        do {
            let s = try await stage("unconfirmed, OpenClaw is back"); defer { s.store.shutdown() }
            s.gateway.delivery = .lostBriefly; s.say("Did you get this?")
            check(await ended(s) && s.reply()?.state == "unconfirmed" && s.reply()?.sendProblem?.kind == .unconfirmed && s.action() == .checkForReply, "it reconnects, finds no trace, and says so instead of waiting for good (\(s.reply()?.state ?? ""): \(s.reply()?.detail ?? ""))")
            s.gateway.finished.insert(s.gateway.delivered[0].run); s.press()
            check(await wait { s.reply()?.state == "completed" } && s.gateway.delivered.count == 1, "a reply that came later is found by Check for reply, with nothing sent again")
        }
        do {
            let s = try await stage("unconfirmed, but running"); defer { s.store.shutdown() }
            s.gateway.delivery = .lostBriefly; s.say("Think hard")
            _ = await wait { s.gateway.delivered.count == 1 }
            let run = s.gateway.delivered[0].run; s.gateway.running = [run]
            await pause(1.2)
            check(s.reply()?.state == "streaming" && s.eve == "connected", "she is working on it, so it keeps waiting")
            s.gateway.running = []; s.gateway.finished.insert(run)
            check(await ended(s) && s.reply()?.state == "completed" && s.gateway.delivered.count == 1, "and her reply arrives")
        }

        // 3b. Check for reply belongs to the message that was clicked, whatever was said since.
        func frozen(_ m: Message?) -> String { let e = JSONEncoder(); e.outputFormatting = .sortedKeys; return m.flatMap { try? e.encode($0) }.map { String(decoding: $0, as: UTF8.self) } ?? "none" }
        /// Eve's replies in the order the messages were sent. On screen, a reply found late sits below what came since.
        func shown(_ s: Stage) -> [Message] { s.store.savedConversation(s.group)!.messages.filter { $0.author == "Eve" } }
        func replies(_ s: Stage) -> [Message] {
            let asked = s.store.savedConversation(s.group)!.messages.filter { $0.author == "Jason" }.compactMap(\.requestId)
            return asked.compactMap { request in shown(s).first { $0.requestId == request } }
        }
        /// A is handed over and never confirmed; Eve is reconnected from her chip; B is asked and answered.
        func unconfirmedThenAnswered(_ name: String, team: [String] = ["eve"]) async throws -> Stage {
            let s = try await stage(name, team: team)
            s.gateway.delivery = .lostNoReply; s.say("Message A"); _ = await ended(s)
            s.gateway.gone = false; s.gateway.delivery = .complete; s.gateway.replyText = "The answer to B"
            s.store.retryTeammate("eve", in: s.group); _ = await wait { s.eve == "connected" }; await pause(0.1)
            s.say("Message B"); _ = await ended(s)
            let all = replies(s)
            check(all.count == 2 && all[0].state == "unconfirmed" && all[1].state == "completed" && all[1].text == "The answer to B" && s.gateway.delivered.count == 2, "A is unconfirmed, and Eve has answered B since")
            return s
        }
        func pressA(_ s: Stage) { if let a = replies(s).first { s.store.resolveSendProblem(a.id, .checkForReply, in: s.group) } }
        do {
            let s = try await unconfirmedThenAnswered("clicked A, B is newer"); defer { s.store.shutdown() }
            let b = frozen(replies(s)[1])
            check(s.eve == "connected" && s.store.sendProblemAction(replies(s)[0], in: s.group) == .checkForReply, "A keeps Check for reply while Eve is connected")
            pressA(s); await pause(0.5)
            check(replies(s)[0].state == "unconfirmed" && replies(s)[0].text.isEmpty && s.store.sendProblemAction(replies(s)[0], in: s.group) == .checkForReply, "nothing found: A stays unconfirmed and can be checked again (\(replies(s)[0].text))")
            check(replies(s)[0].sendProblem?.summary.contains("found no finished reply") == true, "and it says so (\(replies(s)[0].sendProblem?.summary ?? ""))")
            let runA = s.gateway.delivered[0].run; s.gateway.texts[runA] = "The answer to A"; s.gateway.finished.insert(runA)
            pressA(s)
            check(await wait(3) { replies(s)[0].state == "completed" } && replies(s)[0].text == "The answer to A" && replies(s)[0].sendProblem == nil, "checked again, A gets its own reply (\(replies(s)[0].text))")
            check(frozen(replies(s)[1]) == b, "B didn't change")
            check(shown(s).map(\.text) == ["The answer to B", "The answer to A"], "A's late reply is shown below B, where new words go")
            check(s.gateway.delivered.count == 2 && s.eve == "connected", "and neither was sent again")
        }
        do {
            let s = try await unconfirmedThenAnswered("clicked A while disconnected"); defer { s.store.shutdown() }
            let b = frozen(replies(s)[1]), runA = s.gateway.delivered[0].run; s.gateway.texts[runA] = "The answer to A"; s.gateway.finished.insert(runA)
            s.gateway.gone = true; s.gateway.sockets.last!.drop(); _ = await wait { s.eve == "disconnected" }; s.gateway.gone = false
            pressA(s)
            check(await wait { replies(s)[0].state == "completed" } && replies(s)[0].text == "The answer to A" && s.eve == "connected", "it reconnects her, then finds A's own reply")
            check(frozen(replies(s)[1]) == b && s.gateway.delivered.count == 2, "B didn't change, and neither was sent again")
        }
        do {
            let s = try await unconfirmedThenAnswered("Claude reconnects while A's check waits for Eve", team: ["eve", "claude"]); defer { s.store.shutdown() }
            let runA = s.gateway.delivered[0].run; s.gateway.texts[runA] = "The answer to A"; s.gateway.finished.insert(runA)
            s.gateway.gone = true; s.gateway.sockets.last!.drop(); _ = await wait { s.eve == "disconnected" }; s.gateway.gone = false
            s.claude.eventHandler?(.disconnected(message: "Pretend disconnect", uncertain: false)); _ = await wait { s.store.roomSeat("claude", in: s.group)?.state == "disconnected" }
            s.gateway.answers = [.held]; pressA(s); _ = await wait { !s.gateway.held.isEmpty }
            // Hedy's connection looks up her latest finished reply again as it connects. During a check, that leaves B alone.
            let b = frozen(replies(s)[1])
            s.store.receive(try JSONSerialization.data(withJSONObject: ["type": "recovery", "agent": "eve", "requestId": replies(s)[1].requestId!, "status": "completed", "text": "Rewritten B"]), generation: s.store.sessionTokenForTesting)
            check(frozen(replies(s)[1]) == b, "recovering B meanwhile doesn't change it")
            s.store.retryTeammate("claude", in: s.group)
            check(await wait { s.store.roomSeat("claude", in: s.group)?.state == "connected" } && s.eve == "connecting", "Claude is back first, Eve is still connecting")
            s.gateway.release()
            check(await wait { replies(s)[0].state == "completed" } && replies(s)[0].text == "The answer to A", "A's check still runs once Eve is back")
            check(s.gateway.delivered.count == 2, "nothing is sent again")
        }
        do {
            let s = try await unconfirmedThenAnswered("clicked A while Eve is busy"); defer { s.store.shutdown() }
            let runA = s.gateway.delivered[0].run; s.gateway.texts[runA] = "The answer to A"; s.gateway.finished.insert(runA)
            s.gateway.delivery = .open; s.say("Message C"); _ = await wait { s.gateway.delivered.count == 3 }
            s.gateway.running = [s.gateway.delivered[2].run]
            pressA(s)
            check(await wait(3) { replies(s)[0].state == "completed" } && replies(s)[0].text == "The answer to A", "A gets its own reply")
            check(replies(s).last?.state == "streaming" && s.eve == "connected", "and the reply she is writing isn't interrupted")
        }
        do {
            let s = try await unconfirmedThenAnswered("the check gets no answer"); defer { s.store.shutdown() }
            s.gateway.historySilent = true; pressA(s)
            check(await wait(3) { replies(s)[0].sendProblem?.summary.contains("didn't answer when Silkwire checked") == true }, "it says OpenClaw didn't answer, not that there is no reply")
            check(s.eve == "connected" && s.store.sendProblemAction(replies(s)[0], in: s.group) == .checkForReply && s.gateway.delivered.count == 2, "she stays connected, the button stays, nothing is sent")
        }
        do {
            let s = try await unconfirmedThenAnswered("after a new session"); defer { s.store.shutdown() }
            let runA = s.gateway.delivered[0].run; s.gateway.texts[runA] = "The answer to A"; s.gateway.finished.insert(runA)
            s.store.startNewSession("eve", in: s.group) { _ in }
            _ = await wait { s.eve != "connected" }; _ = await wait { s.eve == "connected" }
            pressA(s)
            check(await wait(3) { replies(s)[0].state == "completed" } && replies(s)[0].text == "The answer to A", "A's reply is found in the session it was sent to")
        }

        // 3c. A recovered PASS is the quiet receipt, as when it arrives in time.
        for (name, text, passes) in [("PASS", "PASS", true), ("pass with a period", "Pass.\n", true), ("a real reply", "Clear skies tonight.", false), ("a reply that mentions PASS", "I'd PASS on Friday. Saturday is better.", false)] {
            let s = try await stage("recovered " + name); defer { s.store.shutdown() }
            s.gateway.delivery = .lostReply; s.gateway.replyText = text; s.say("Anything to add?"); _ = await ended(s)
            s.gateway.gone = false; s.press()
            check(await wait { s.reply()?.state == "completed" }, "it is found")
            let m = s.reply()!
            if passes { check(m.text == ConversationStore.passedText && m.detail == "Passed" && m.unread == nil && m.sendProblem == nil, "it is a Passed receipt, not a message saying PASS (\(m.text), \(m.detail ?? ""))") }
            else { check(m.text == text && m.detail == "Recovered the original reply.", "it shows as she wrote it (\(m.text))") }
            check(s.gateway.delivered.count == 1, "nothing is sent again")
        }

        do {
            let s = try await unconfirmedThenAnswered("A's reply was a PASS, Eve connected"); defer { s.store.shutdown() }
            let b = frozen(replies(s)[1]), runA = s.gateway.delivered[0].run; s.gateway.texts[runA] = "PASS"; s.gateway.finished.insert(runA)
            pressA(s); _ = await wait(3) { replies(s)[0].state == "completed" }
            check(replies(s)[0].isExplicitPass && s.store.status == "Eve passed: nothing new to add.", "it is a Passed receipt and the room says she passed (\(s.store.status))")
            check(frozen(replies(s)[1]) == b && s.gateway.delivered.count == 2, "B didn't change, and nothing is sent")
        }

        // 4. Refusals: never asked twice, nothing sent, and a new session only when OpenClaw says so.
        let refusals: [(String, RulesGateway.Answer, TeammateSendProblem.Kind, TeammateSendProblem.Action, String)] = [
            ("refused", .refuse(forbidden), .refused, .openSettings, "OpenClaw refused the request. Your message wasn't sent to Eve."),
            ("signed out", .refuse(["code": "UNAUTHORIZED", "message": "PRIVATE-GATEWAY-WORDS"]), .signedOut, .openSettings, "Eve is signed out of OpenClaw. Your message wasn't sent to her."),
            ("wrong policy", .wrongPolicy, .policyNotConfirmed, .openSettings, "OpenClaw didn't confirm that Eve's tools are off. Your message wasn't sent to her."),
            ("session gone", .refuse(changed), .needsNewSession, .newSession, "Eve needs a new session in this room. Room history still comes with each message."),
            ("different session", .session("someone-elses-session"), .needsNewSession, .newSession, "Eve needs a new session in this room. Room history still comes with each message."),
        ]
        for (name, answer, kind, action, words) in refusals {
            let s = try await stage(name); defer { s.store.shutdown() }
            let before = s.gateway.checks.count
            s.gateway.answer = answer; s.say("Hello")
            check(await ended(s) && s.gateway.delivered.isEmpty && s.gateway.checks.count == before + 1 && s.gateway.sockets.count == 1, "asked once, nothing sent")
            check(s.eve == "disconnected" && s.reply()?.sendProblem?.kind == kind && s.reply()?.sendProblem?.summary == words, "she is disconnected and it says why (\(s.reply()?.sendProblem?.summary ?? s.reply()?.detail ?? "nothing"))")
            check(s.action() == action, "one button (\(String(describing: s.action())))")
            check(!String(decoding: try JSONEncoder().encode(s.reply()!), as: UTF8.self).contains("PRIVATE") && !log().contains("PRIVATE"), "OpenClaw's own error text is shown and logged nowhere")
            guard name == "session gone" else { continue }
            let oldKey = s.gateway.checks.last!.key
            s.gateway.answer = .now; s.gateway.session = "new-session"; s.press()
            check(await wait { s.eve == "connected" } && s.gateway.checks.last!.key != oldKey, "New session starts her fresh in this room")
            await pause()
            let problem = s.store.conversation.messages.last { $0.sendProblem != nil }!
            check(s.gateway.delivered.isEmpty && s.store.sendProblemAction(problem, in: s.group) == .send, "nothing was sent; Send to Eve is offered")
            s.store.resolveSendProblem(problem.id, .send, in: s.group)
            check(await ended(s) && s.gateway.delivered.count == 1 && s.gateway.delivered[0].key != oldKey, "and reaches the new session once")
        }
        do {
            let s = try await stage("tools on"); defer { s.store.shutdown() }
            s.gateway.toolsExposed = true; s.say("Hello")
            check(await ended(s) && s.gateway.delivered.isEmpty && s.reply()?.sendProblem?.kind == .policyNotConfirmed, "nothing is sent while any tool is on")
        }
        do {
            let s = try await stage("refused at hand-over"); defer { s.store.shutdown() }
            s.gateway.delivery = .refuse(forbidden); s.say("Hello")
            check(await ended(s) && s.reply()?.sendProblem?.kind == .refused && s.reply()?.sendProblem?.neverLeft == false, "a refused message is said plainly (\(s.reply()?.detail ?? ""))")
            check(s.reply()?.providerFailure == nil && s.action() == .openSettings, "and Send to Eve isn't offered, because it did leave this Mac")
        }

        // 5. The connection drops in the middle of the check.
        do {
            let s = try await stage("dropped mid-check"); defer { s.store.shutdown() }
            s.gateway.answers = [.drop]; s.say("Hello")
            check(await ended(s) && s.reply()?.state == "completed" && s.gateway.delivered.count == 1 && s.gateway.sockets.count == 2, "one reconnect, a fresh check, sent once")
        }
        do {
            let s = try await stage("dropped and gone"); defer { s.store.shutdown() }
            s.gateway.answers = [.drop]; s.gateway.gone = true; s.say("Hello")
            check(await ended(s) && s.gateway.delivered.isEmpty && s.reply()?.sendProblem?.summary == "Eve isn't connected in this room. Your message wasn't sent to her." && s.action() == .reconnect && s.eve == "disconnected", "says she isn't connected (\(s.reply()?.detail ?? ""))")
        }

        // 6. Stop while waiting, before and during the reconnect.
        for during in [false, true] {
            let s = try await stage(during ? "Stop during the reconnect" : "Stop while waiting"); defer { s.store.shutdown() }
            s.gateway.answers = during ? [.held, .held] : [.held]
            s.say("Never mind")
            _ = await wait { s.gateway.held.count == (during ? 2 : 1) }
            s.store.stop()
            check(await ended(s) && s.reply()?.state == "interrupted" && s.reply()?.detail == "Stopped before anything was sent to Eve.", "it stops at once (\(s.reply()?.state ?? ""): \(s.reply()?.detail ?? ""))")
            s.gateway.release(); await pause(0.8)
            check(s.gateway.delivered.isEmpty && s.eve == "connected", "a later answer sends nothing, and she stays connected")
            s.say("Now this")
            check(await ended(s) && s.reply()?.state == "completed" && s.gateway.delivered.count == 1 && s.gateway.delivered[0].text.contains("Now this"), "the next message goes through")
        }
        do {
            let s = try await stage("room closed while waiting"); defer { s.store.shutdown() }
            s.gateway.answers = [.held]; s.say("Hello")
            _ = await wait { s.gateway.held.count == 1 }
            s.store.disconnect()
            s.gateway.release(); await pause(1)
            check(s.gateway.delivered.isEmpty && s.gateway.sockets.count == 1, "nothing is sent and nothing reconnects")
        }

        // 7. Nobody else waits for her.
        for openFloor in [true, false] {
            let s = try await stage(openFloor ? "others, all at once" : "others, in turn", team: ["eve", "claude"], openFloor: openFloor); defer { s.store.shutdown() }
            s.gateway.answer = .never; s.say("Hello both")
            if openFloor { check(await wait(0.45) { s.reply("Claude")?.state == "completed" } && s.reply()?.state == "streaming", "Claude answers while Eve is still waiting") }
            check(await ended(s) && s.reply("Claude")?.state == "completed" && s.claude.sends == 1, "Claude's reply is untouched")
            check(s.store.roomSeat("claude", in: s.group)?.state == "connected" && s.eve == "disconnected", "only Eve is marked disconnected")
        }
        do {
            var slow = quick; slow.firstWait = 4
            let s = try await stage("her other room", patience: slow); defer { s.store.shutdown() }
            s.gateway.answers = [.held, .now]; s.say("In the group")
            _ = await wait { s.gateway.held.count == 1 }
            check(s.store.selectConversation(s.alone), "the one-on-one opens while the group waits")
            _ = await wait { s.store.seats["eve"]?.state == "connected" && !s.store.connecting }
            s.say("In private")
            check(await wait(3) { s.reply(in: s.alone)?.state == "completed" } && s.gateway.delivered.count == 1, "she answers there meanwhile (\(s.reply(in: s.alone)?.detail ?? ""))")
            s.gateway.answer = .never
            for h in s.gateway.held { h.socket.drop() }
            check(await wait(8) { s.reply()?.sendProblem != nil } && s.reply()?.sendProblem?.kind == .busy, "the group's failure is on the group's reply (\(s.reply()?.detail ?? "none"))")
            let rooms = s.store.teammateRooms("eve")
            check(rooms.first { $0.id == s.group }?.marker == .notConnected && rooms.first { $0.id == s.alone }?.marker == .ready, "Settings shows each room as it is")
            let sent = s.gateway.delivered.count
            s.gateway.answer = .now
            check(s.store.selectConversation(s.group) && s.reply()?.sendProblem?.kind == .busy, "going back, the reply still says why")
            check(await wait { s.eve == "connected" }, "opening the room reconnects her, as always"); await pause()
            check(s.gateway.delivered.count == sent && s.action() == .send, "and sends nothing by itself; Send to Eve is offered")
        }

        // 8. A second message already waiting behind the one that failed.
        do {
            let s = try await stage("message behind it"); defer { s.store.shutdown() }
            s.gateway.answer = .never; s.say("First"); await pause(0.2); s.say("Second")
            check(await ended(s), "both end")
            let mine = s.store.conversation.messages.filter { $0.author == "Eve" }
            check(mine.count == 2 && mine[0].sendProblem?.kind == .busy && mine[1].sendProblem?.kind == .notConnected, "each says why")
            s.gateway.answer = .now; s.press()
            _ = await wait { s.eve == "connected" }; await pause(0.5)
            check(s.gateway.delivered.isEmpty, "Reconnect Eve sends neither of them")
        }

        // 9. She already has the message; only a later step's result didn't go.
        do {
            let s = try await stage("partway"); defer { s.store.shutdown() }
            s.gateway.replyText = "<<READ_PROJECT {\"action\":\"manual\",\"tool\":\"files\",\"extra\":1}>>"
            s.gateway.answers = [.now]; s.gateway.answer = .never; s.say("Look something up")
            check(await ended(s) && s.gateway.delivered.count == 1 && s.reply()?.sendProblem?.partway == true, "the failure is on the second step")
            check(s.reply()?.sendProblem?.summary == "OpenClaw was too busy to answer. Eve has your message, but the result meant for her wasn't sent.", "the words (\(s.reply()?.detail ?? ""))")
            s.gateway.answer = .now; s.press(); _ = await wait { s.eve == "connected" }
            check(s.action() == nil, "Send to Eve isn't offered for a message she has")
        }

        do {
            scene = "a teammate's handoff"
            let event: [String: Any] = ["sendProblem": ["kind": "busy", "name": "Eve", "details": "sessions.patch: TIMEOUT", "neverLeft": true]]
            let handoff = TeammateSendProblem.fromEvent(event, input: Message(author: "Claude", text: "Over to you", state: "sent"))
            let mine = TeammateSendProblem.fromEvent(event, input: Message(author: ReplyScroll.userAuthor, text: "Hello", state: "sent"))
            check(handoff?.summary == "OpenClaw was too busy to answer. This message wasn't sent to Eve." && handoff?.action(seat: "connected") == nil && handoff?.action(seat: "disconnected") == .reconnect, "it isn't called yours, and Send to Eve isn't offered")
            check(mine?.action(seat: "connected") == .send, "your own message is still yours to send")
        }

        // 10. Hedy: the same code for a remote OpenClaw. She has no Staging check, so a message is
        // held only when her connection is down.
        let tunnel = PretendTunnel()
        func hedy(_ name: String) async throws -> (NativeOpenClawTransport, RulesGateway, RemoteOpenClawRuntime) {
            scene = "Hedy, " + name; resetLog()
            let gateway = RulesGateway(remote: true)
            let runtime = try RemoteOpenClawRuntime(connection: RemoteOpenClawConnection(name: "Hedy", host: "10.23.42.213", user: "openclaw", localPort: 18790, privateKeyPath: "/synthetic/ssh-key", knownHostsPath: "/synthetic/known-hosts"), tunnel: tunnel, store: PretendVault())
            runtime.authorize(gatewayToken: "pretend-not-a-credential")
            let transport = try NativeOpenClawTransport(conversationID: UUID().uuidString, remote: runtime, socketFactory: gateway.socket); transport.patience = quick
            _ = try await transport.connect(nil, capabilities: "none")
            return (transport, gateway, runtime)
        }
        func failure(_ t: NativeOpenClawTransport) async -> TeammateSendFailure? {
            do { try await t.send(text: "PRIVATE-MESSAGE-WORDS", requestID: UUID().uuidString, attachments: [], capabilities: "none"); return nil } catch { return error as? TeammateSendFailure }
        }
        do {
            let (t, g, runtime) = try await hedy("connection dropped while idle"); defer { t.close(); runtime.revoke() }
            var slow = quick; slow.idleReconnects = [30]; t.patience = slow
            g.sockets.last!.drop(); await pause(0.1)
            let problem = await failure(t)
            check(problem == nil && g.delivered.count == 1 && g.sockets.count == 2, "a message reconnects her at once and goes out once (\(problem?.problem.details ?? ""))")
        }
        do {
            let (t, g, runtime) = try await hedy("already reconnecting"); defer { t.close(); runtime.revoke() }
            var now = quick; now.idleReconnects = [0, 0, 0]; t.patience = now
            tunnel.delay = 0.3; let stops = tunnel.stops
            g.sockets.last!.drop(); await pause(0.1)
            let problem = await failure(t); await pause()
            check(problem == nil && g.delivered.count == 1 && tunnel.stops == stops, "the message takes over that reconnect and its tunnel stays up (\(tunnel.stops - stops) stops, \(problem?.problem.details ?? "sent"))")
            tunnel.delay = 0
        }
        do {
            let (t, g, runtime) = try await hedy("gateway gone"); defer { t.close(); runtime.revoke() }
            var slow = quick; slow.idleReconnects = [30]; t.patience = slow
            g.gone = true; g.sockets.last!.drop(); await pause(0.1)
            let problem = await failure(t)
            check(problem?.closed == true && g.delivered.isEmpty && problem?.problem.summary == "Hedy isn't connected in this room. Your message wasn't sent to her.", "nothing is sent and it says so (\(problem?.problem.summary ?? "nothing"))")
            check(problem?.problem.action(seat: "disconnected") == .reconnect && problem?.problem.label(.reconnect) == "Reconnect Hedy", "Reconnect Hedy")
        }
        do {
            let (t, g, runtime) = try await hedy("refused"); defer { t.close(); runtime.revoke() }
            var events: [String] = []
            t.eventHandler = { if case .finished(let status, _) = $0 { events.append(status) }; if case .disconnected = $0 { events.append("disconnected") } }
            g.delivery = .refuse(forbidden)
            let problem = await failure(t)
            check(problem?.problem.kind == .refused && problem?.problem.neverLeft == false && events == ["failed", "disconnected"], "ended, disconnected, and never offered again (\(events))")
            check(!log().contains("PRIVATE") && problem?.problem.details == "chat.send: FORBIDDEN", "only the fixed code is kept")
        }
        do {
            let (t, g, runtime) = try await hedy("unconfirmed"); defer { t.close(); runtime.revoke() }
            var message = ""
            t.eventHandler = { if case .disconnected(let text, let uncertain) = $0, uncertain { message = text } }
            g.delivery = .lostNoReply
            let problem = await failure(t)
            check(await wait { !message.isEmpty } && problem == nil && message == "Delivery couldn't be confirmed. Hedy may have received your message." && t.sendProblem?.kind == .unconfirmed && g.delivered.count == 1, "the words (\(message))")
        }
        do { // round two API
            let (t, g, runtime) = try await hedy("two messages, one reply each"); defer { t.close(); runtime.revoke() }
            g.delivery = .lostBriefly; _ = await failure(t); let runA = g.delivered[0].run
            _ = await wait { g.sockets.count == 2 }; await pause()
            t.close(); g.delivery = .complete; _ = try await t.connect(t.identity, capabilities: "none")
            _ = await failure(t); let runB = g.delivered[1].run; await pause()
            g.texts = [runA: "The answer to A", runB: "The answer to B"]
            check(try await t.finishedReply(runID: runA, sessionEpoch: 0) == nil, "A has no reply, and B's isn't given for it")
            g.finished.insert(runA)
            let a = try await t.finishedReply(runID: runA, sessionEpoch: 0), b = try await t.finishedReply(runID: runB, sessionEpoch: 0)
            check(a == "The answer to A" && b == "The answer to B" && g.delivered.count == 2, "each gets its own, and nothing is sent")
        } // end round two API
        print("\(passed)/\(total) Eve busy rule checks passed")
        exit(passed == total ? 0 : 1)
    }
}
