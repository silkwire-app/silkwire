import Darwin
import Foundation

// OpenRouter chat 1: an OpenRouter teammate talks in its room. A local fake OpenRouter server
// (in-process: the sealed test sandbox allows no network, loopback included) answers each request
// from a script. Dummy keys only; no real key, account, Keychain or live library.
//
// Checked: a reply arrives in the room with the tokens and cost OpenRouter reported; the request
// carries the room context and no web-search option; errors leave a quiet notice and keep the
// message; a timeout or a dropped connection shows "Delivery not confirmed" with exactly one request
// until an explicit Retry; quitting mid-request resends nothing; Cancel during setup saves nothing.

private final class FakeOpenRouter: URLProtocol {
    enum Behavior {
        case reply(status: Int, json: String)
        /// The request is received, then the connection fails with this code.
        case fail(URLError.Code)
        /// Headers arrive, then the connection drops mid-body.
        case headersThenDrop
        /// Nothing comes back until `release()` (or the request's own timeout fires).
        case hold
    }
    struct Request { let path: String; let method: String; let body: Data; let authorization: String? }
    static let lock = NSLock()
    nonisolated(unsafe) static var requests: [Request] = []
    nonisolated(unsafe) static var script: [Behavior] = []
    nonisolated(unsafe) static var fallback = Behavior.reply(status: 200, json: ok())
    nonisolated(unsafe) static var held: [(FakeOpenRouter, Thread)] = []
    static let key = "sk-or-v1-chat-fixture-" + UUID().uuidString
    static var chats: [Request] { lock.lock(); defer { lock.unlock() }; return requests.filter { $0.path == "/api/v1/chat/completions" } }
    static func ok(_ text: String = "Hello from the fake server.", model: String = "example/resolved",
                   usage: String = #"{"prompt_tokens":12,"completion_tokens":34,"cost":0.00042}"#) -> String {
        #"{"id":"gen-fixture","model":"\#(model)","choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"\#(text)"}}],"usage":\#(usage)}"#
    }
    static func next(_ behaviors: Behavior...) { lock.lock(); script = behaviors; lock.unlock() }
    static func release() {
        lock.lock(); let waiting = held; held = []; lock.unlock()
        for (stub, thread) in waiting { stub.perform(#selector(deliverHeld), on: thread, with: nil, waitUntilDone: false, modes: [RunLoop.Mode.default.rawValue]) }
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
        Self.lock.lock()
        Self.requests.append(Request(path: request.url!.path, method: request.httpMethod ?? "", body: body, authorization: request.value(forHTTPHeaderField: "Authorization")))
        let path = request.url!.path
        let behavior: Behavior
        switch path {
        case "/api/v1/models/user":
            behavior = .reply(status: 200, json: #"{"data":[{"id":"example/writer","name":"Writer","architecture":{"input_modalities":["text"],"output_modalities":["text"]}}]}"#)
        case "/api/v1/key": behavior = .reply(status: 200, json: #"{"data":{"limit":5,"usage":0.01}}"#)
        default: behavior = Self.script.isEmpty ? Self.fallback : Self.script.removeFirst()
        }
        if case .hold = behavior { Self.held.append((self, Thread.current)) }
        Self.lock.unlock()
        switch behavior {
        case .reply(let status, let json): respond(status: status, json: json)
        case .fail(let code): client?.urlProtocol(self, didFailWithError: URLError(code))
        case .headersThenDrop:
            client?.urlProtocol(self, didReceive: response(200), cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"id":"gen-fixture","choi"#.utf8))
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        case .hold: break
        }
    }
    @objc private func deliverHeld() { respond(status: 200, json: Self.ok("Held reply.")) }
    private func response(_ status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
    }
    private func respond(status: Int, json: String) {
        client?.urlProtocol(self, didReceive: response(status), cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {
        Self.lock.lock(); Self.held.removeAll { $0.0 === self }; Self.lock.unlock()
    }
}

@main struct OpenRouterChatTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let fm = FileManager.default
        guard let isolated = ProcessInfo.processInfo.environment["SILKWIRE_ISOLATED_ROOT"] else { throw nativeFailure("Sealed root required.") }
        let root = SilkwireTemporary.directory.appendingPathComponent("router-chat-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeOpenRouter.self]
        var keys: [UUID: String] = [:]
        var writes = 0
        let client = OpenRouterClient(session: URLSession(configuration: config), read: { id in
            guard let key = keys[id] else { throw nativeFailure("Enter this teammate’s OpenRouter key in Settings.") }; return key
        }, write: { keys[$0] = $1; writes += 1 })
        let key = FakeOpenRouter.key

        let directory = root.appendingPathComponent("library", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        let library = directory.resolvingSymlinksInPath()
        let env = WorkspaceEnvironment(staging: true, library: library)
        AgentBriefing.folderOverride = root.appendingPathComponent("About You")
        defer { AgentBriefing.folderOverride = nil }
        var profile = UserProfile(); profile.preferredName = "about-you-canary"; profile.shareIntroduction = true
        try AgentBriefing.save(profile)
        try "team-brief-canary".write(to: AgentBriefing.briefURL, atomically: true, encoding: .utf8)
        var nativeConnections = 0
        func opened() throws -> ConversationStore {
            let store = ConversationStore(directory: library, transportFactory: { agent, _ in
                nativeConnections += 1; return UnavailableRemoteTestTransport(agent: agent)
            }, environment: env, workspaceSandbox: env, sqlite: true)
            if let error = store.storageError { throw nativeFailure("Synthetic library startup: " + error) }
            store.openRouter = client; return store
        }
        var store: ConversationStore! = try opened()
        func reopen() async throws {
            store.shutdown(); store = nil
            let lock = library.appendingPathComponent(".conversation.lock")
            let deadline = ContinuousClock.now.advanced(by: .seconds(20))
            while true {
                let fd = Darwin.open(lock.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { throw nativeFailure("Missing synthetic library lock.") }
                let free = flock(fd, LOCK_EX | LOCK_NB) == 0
                Darwin.close(fd)
                if free { break }
                guard ContinuousClock.now < deadline else { throw nativeFailure("Synthetic store did not release its lock.") }
                try await Task.sleep(for: .milliseconds(10))
            }
            store = try opened()
        }
        /// Waits for the room's request to end (with a deadline), then lets pending callbacks run.
        func settled(_ room: UUID, seconds: Int = 10) async -> Bool {
            let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
            while store.openRouterTurns[room] != nil, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
            for _ in 0..<20 { await Task.yield(); try? await Task.sleep(for: .milliseconds(2)) }
            return store.openRouterTurns[room] == nil
        }
        func messages(_ room: UUID) -> [Message] { store.savedConversation(room)?.messages ?? [] }
        func body(_ request: FakeOpenRouter.Request) -> NSDictionary? { try? JSONSerialization.jsonObject(with: request.body) as? NSDictionary }
        func calls(_ name: String) -> Int { let n = FakeOpenRouter.chats.count; print("REQUESTS \(name): \(n)"); return n }

        var project = Project(); project.name = "Synthetic guide"; project.brief = "private-project-canary"
        check(store.createProject(project, conversationTitle: "Collaboration", reconnect: false), "synthetic project")
        try AgentBriefing.setShared(true, project: project.id)
        store.conversation.messages = [Message(author: ReplyScroll.userAuthor, text: "another-room-canary", state: "completed")]
        check(store.save(), "another room saved")
        let ordinaryRoom = store.conversation.id

        // ---- Cancel during setup saves nothing ----
        // The setup sheet browses, checks and reads key usage with the typed key before Save. Cancel
        // only closes the sheet: no seat, no key, no room, and the key is nowhere in the library.
        do {
            let roomsBefore = store.conversations.count
            let models = try await client.models(key: key)
            _ = try await client.checkSetup(model: models.first?.id ?? "example/writer", key: key)
            _ = try? await client.keyUsage(key: key)
            check((store.preferences.openRouterSeats ?? []).isEmpty && keys.isEmpty && writes == 0 && store.conversations.count == roomsBefore,
                  "Cancel during setup (after Browse and Check) saves no seat, no key and no room")
            check(store.save(), "library saved after the canceled setup")
            check(try !libraryMentions(key, in: library), "the canceled setup's key is nowhere in the library")
            let setup = FakeOpenRouter.chats.last.flatMap(body)
            check(setup != nil && Set((setup?.allKeys as? [String]) ?? []) == ["model", "messages", "max_tokens"], "the setup Check request carries no web plugin either")
        }

        // A seat saved as Settings saves it (dummy key in the injected store, never the Keychain).
        let seat = OpenRouterSeat(name: "Guide writer", job: "job-canary", model: "example/writer")
        try store.saveOpenRouterSetup(seat, replacementKey: key, createRoom: true)
        let room = store.conversation.id
        check(store.conversation.focusedAgent == seat.agent && keys[seat.id] == key, "teammate saved with its one-on-one room")
        check(store.sendBlockedReason == nil && OpenRouterSeat.sendingOff == OpenRouterSeat.chatStatus && !OpenRouterSeat.chatStatus.contains("off"),
              "the status line no longer says chat is off")

        // ---- 1. A reply arrives in the room ----
        let before = FakeOpenRouter.chats.count
        store.setDraft("first-question-canary", for: room)
        check(store.canSubmit && store.canSendOpenRouter(room), "Send is on with a draft")
        store.send()
        check(messages(room).last?.state == "sending" && store.savedConversation(room)?.draft == "", "the message shows as sending and the draft clears")
        check(await settled(room), "the request finished")
        var list = messages(room)
        check(list.count == 2 && list[0].text == "first-question-canary" && list[0].state == "sent", "the person's message is marked sent")
        check(list.last?.author == seat.agent && list.last?.text == "Hello from the fake server." && list.last?.state == "completed", "the reply arrives in the room")
        let receipt = list.last?.openRouterReceipt
        check(receipt?.model == "example/resolved" && receipt?.usage?.prompt_tokens == 12 && receipt?.usage?.completion_tokens == 34 && receipt?.usage?.cost == Decimal(string: "0.00042"),
              "the reply records the tokens and cost OpenRouter reported")
        check(receipt?.costAndUsage == "12 input tokens · 34 output tokens · $0.00042", "shown under the reply as \(receipt?.costAndUsage ?? "nil")")
        check(calls("1 reply") == before + 1, "exactly one request")

        // ---- 2. The request: room context, no web-search option ----
        do {
            let wire = FakeOpenRouter.chats.last!
            let sent = body(wire)
            let fields = Set((sent?.allKeys as? [String]) ?? [])
            check(wire.method == "POST" && fields == ["model", "messages", "usage"], "request fields are exactly model, messages, usage: \(fields.sorted())")
            check((sent?["usage"] as? NSDictionary) == ["include": true], "usage accounting asked for, nothing else")
            check(sent?["model"] as? String == "example/writer", "the seat's model, not an :online variant")
            let raw = String(decoding: wire.body, as: UTF8.self)
            // Beta 16 polish: "tools" is checked as a request field, not as a word. The room's
            // guidance text ("…or name internal tools…") may say it; a tools field may not exist.
            check(!raw.contains("plugins") && !raw.contains("web_search") && !raw.contains(":online") && !fields.contains("tools") && !fields.contains("tool_choice") && !raw.contains("\"tools\":"),
                  "no web plugin, web_search_options, :online or tools field in the request")
            check(wire.authorization == "Bearer " + key && !raw.contains(key), "the key travels only in the authorization header")
            check(!["another-room-canary", "about-you-canary", "team-brief-canary", "private-project-canary"].contains(where: raw.contains), "nothing from other rooms, About You, the team brief or the project")
            store.setDraft("second-question-canary", for: room)
            store.send(in: room)
            _ = await settled(room)
            let lines = (body(FakeOpenRouter.chats.last!)?["messages"] as? [[String: String]]) ?? []
            check(lines.map { $0["role"] ?? "" } == ["system", "user", "assistant", "user"]
                  && lines[0]["content"]?.contains("Guide writer") == true && lines[0]["content"]?.contains("job-canary") == true
                  && lines[1]["content"] == "first-question-canary" && lines[2]["content"] == "Hello from the fake server." && lines[3]["content"] == "second-question-canary",
                  "the second request carries the room so far: who the teammate is, the first exchange, the new message")
        }

        // ---- 3. Errors: a quiet notice, nothing lost, the room keeps working ----
        for (status, words) in [(401, "rejected this key"), (402, "needs more credit"), (404, "model is unavailable"), (503, "model is unavailable"), (429, "busy")] {
            let start = FakeOpenRouter.chats.count, count = messages(room).count
            FakeOpenRouter.next(.reply(status: status, json: #"{"error":{"message":"provider-detail-canary \#(key)"}}"#))
            store.setDraft("error-\(status)-canary", for: room)
            store.send(in: room)
            _ = await settled(room)
            let mine = messages(room).last
            let notice = store.openRouterNotices[room] ?? ""
            check(calls("3 HTTP \(status)") == start + 1, "HTTP \(status): exactly one request")
            check(messages(room).count == count + 1 && mine?.text == "error-\(status)-canary" && mine?.state == "failed" && mine?.detail?.contains(words) == true,
                  "HTTP \(status): the message is kept, marked not delivered, with \"\(words)\"; no reply added")
            if let failed = mine, let failedRoom = store.savedConversation(room) {
                let retryIDs = failedRoom.messages.compactMap { failedRoom.openRouterRetryMessageID(for: $0) }
                check(retryIDs.last == failed.id && failedRoom.backgroundJobChoices(for: failed).isEmpty,
                      "Retry is attached to the failed OpenRouter prompt’s own message ID")
            }
            check(notice.contains(words) && notice.contains("kept") && !notice.contains("provider-detail-canary") && !notice.contains(key), "HTTP \(status): quiet notice \"\(notice)\"")
        }
        do {
            FakeOpenRouter.next(.reply(status: 200, json: #"{"error":{"code":502,"message":"upstream-canary"}}"#))
            store.setDraft("error-in-body-canary", for: room); store.send(in: room); _ = await settled(room)
            check(messages(room).last?.state == "failed" && store.openRouterNotices[room]?.contains("could not complete") == true, "an error object in a 200 answer is a notice too")
            FakeOpenRouter.next(.reply(status: 200, json: FakeOpenRouter.ok("", usage: #"{"prompt_tokens":5,"completion_tokens":0,"cost":0.00001}"#)))
            store.setDraft("empty-reply-canary", for: room); store.send(in: room); _ = await settled(room)
            check(messages(room).last?.state == "failed" && messages(room).last?.detail?.contains("$0.00001") == true, "an empty reply is a notice that still shows its cost")
            let start = FakeOpenRouter.chats.count
            store.setDraft("after-errors-canary", for: room); store.send(in: room); _ = await settled(room)
            check(messages(room).last?.author == seat.agent && messages(room).last?.state == "completed" && store.openRouterNotices[room] == nil && calls("3 after errors") == start + 1,
                  "after the errors the room keeps working: the next message gets a reply and the notice clears")
            let context = (body(FakeOpenRouter.chats.last!)?["messages"] as? [[String: String]]) ?? []
            check(!context.contains { ($0["content"] ?? "").contains("error-") || ($0["content"] ?? "").contains("empty-reply") },
                  "undelivered messages are not sent as context")
            FakeOpenRouter.next(.reply(status: 200, json: FakeOpenRouter.ok("Leaked \(key) here", model: key, usage: "{}")))
            store.setDraft("echo-canary", for: room); store.send(in: room); _ = await settled(room)
            let echoed = messages(room).last
            check(echoed?.text == "Leaked [redacted] here" && echoed?.openRouterReceipt?.model == nil && echoed?.openRouterReceipt?.costAndUsage == "Cost not reported",
                  "a key echoed by the server is redacted; an unreported cost says so")
        }

        // ---- 4. Timeout and dropped connections: "Delivery not confirmed", one request until Retry ----
        var unconfirmedID: UUID?
        for (name, behavior) in [("timeout", FakeOpenRouter.Behavior.fail(.timedOut)), ("connection lost", .fail(.networkConnectionLost)), ("dropped mid-answer", .headersThenDrop)] {
            let start = FakeOpenRouter.chats.count
            FakeOpenRouter.next(behavior)
            store.setDraft("unconfirmed-\(name)-canary", for: room)
            store.send(in: room)
            _ = await settled(room)
            let mine = messages(room).last
            check(mine?.text == "unconfirmed-\(name)-canary" && mine?.state == "unconfirmed" && mine?.detail?.contains("Nothing was resent") == true,
                  "\(name): the message is kept as unconfirmed")
            check(store.openRouterNotices[room]?.hasPrefix("Delivery not confirmed") == true, "\(name): the room says \"Delivery not confirmed\"")
            try? await Task.sleep(for: .milliseconds(300))
            check(calls("4 \(name), after waiting") == start + 1, "\(name): exactly one request, none resent while waiting")
            unconfirmedID = mine?.id
        }
        // The real timer: the server never answers and the request's own timeout fires.
        do {
            client.replyTimeout = 1
            let start = FakeOpenRouter.chats.count
            FakeOpenRouter.next(.hold)
            store.setDraft("real-timeout-canary", for: room)
            store.send(in: room)
            check(await settled(room, seconds: 15), "the request's own timeout ended it")
            client.replyTimeout = 180
            check(messages(room).last?.state == "unconfirmed" && store.openRouterNotices[room]?.hasPrefix("Delivery not confirmed") == true && calls("4 real timeout") == start + 1,
                  "real timeout: unconfirmed, \"Delivery not confirmed\", exactly one request")
            FakeOpenRouter.release()
            _ = await settled(room)
            check(calls("4 real timeout, late answer released") == start + 1 && messages(room).last?.state == "unconfirmed", "a late answer after the timeout adds nothing and sends nothing")
            unconfirmedID = messages(room).last?.id
        }
        // Restart keeps it unconfirmed and sends nothing; only Retry sends it again, once.
        do {
            let start = FakeOpenRouter.chats.count
            try await reopen()
            _ = store.selectConversation(room, reconnect: true)
            for _ in 0..<20 { await Task.yield(); try? await Task.sleep(for: .milliseconds(5)) }
            check(messages(room).first { $0.id == unconfirmedID }?.state == "unconfirmed" && calls("4 after restart") == start && nativeConnections == 0,
                  "after a restart the message is still unconfirmed and nothing was sent")
            guard let savedRoom = store.savedConversation(room), let savedRow = savedRoom.messages.first(where: { $0.id == unconfirmedID }),
                  let retryID = savedRoom.openRouterRetryMessageID(for: savedRow) else { throw nativeFailure("Retry was missing from the original message.") }
            store.sendOpenRouter(in: room, retrying: retryID)
            _ = await settled(room)
            let row = messages(room).firstIndex { $0.id == unconfirmedID }
            check(calls("4 explicit Retry") == start + 1, "Retry sends exactly one request")
            check(row.map { messages(room)[$0].state == "sent" && messages(room)[$0 + 1].author == seat.agent } == true, "after Retry the message is sent and its reply follows it")
            let resent = (body(FakeOpenRouter.chats.last!)?["messages"] as? [[String: String]])?.last?["content"]
            check(resent == "real-timeout-canary", "Retry sent the same message")
            store.sendOpenRouter(in: room, retrying: unconfirmedID)
            _ = await settled(room)
            check(calls("4 Retry on a delivered message") == start + 1, "Retry on a delivered message sends nothing")
        }

        // ---- 5. One request per room; quitting mid-request resends nothing ----
        do {
            let start = FakeOpenRouter.chats.count
            FakeOpenRouter.next(.hold)
            store.setDraft("held-canary", for: room)
            store.send(in: room)
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while FakeOpenRouter.chats.count == start, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
            store.setDraft("while-held-canary", for: room)
            check(!store.canSendOpenRouter(room) && store.openRouterBlockedReason(room)?.contains("Waiting for the reply") == true, "while a reply is pending, Send waits and says so")
            store.send(in: room)
            check(calls("5 second send while held") == start + 1 && store.savedConversation(room)?.draft == "while-held-canary", "a second send while one is pending makes no request and keeps the draft")
            try await reopen()
            _ = store.selectConversation(room, reconnect: true)
            FakeOpenRouter.release()
            for _ in 0..<40 { await Task.yield(); try? await Task.sleep(for: .milliseconds(5)) }
            let held = messages(room).first { $0.text == "held-canary" }
            let heldDetail = held?.detail?.lowercased() ?? ""
            check(held?.state == "unconfirmed" && (heldDetail.contains("nothing resent") || heldDetail.contains("nothing was resent")),
                  "quitting mid-request leaves it unconfirmed after the restart (\(held?.detail ?? "no detail"))")
            check(calls("5 after quit and restart") == start + 1 && store.savedConversation(room)?.draft == "while-held-canary", "nothing resent after the restart; the newer draft is kept")
        }

        // Switching rooms while a reply is pending: it lands in its own room.
        do {
            let start = FakeOpenRouter.chats.count
            store.setDraft("", for: room)
            FakeOpenRouter.next(.hold)
            store.setDraft("switch-canary", for: room)
            store.send(in: room)
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while FakeOpenRouter.chats.count == start, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
            let ordinaryBefore = store.savedConversation(ordinaryRoom)?.messages
            _ = store.selectConversation(ordinaryRoom, reconnect: false)
            FakeOpenRouter.release()
            _ = await settled(room)
            let row = messages(room).firstIndex { $0.text == "switch-canary" }
            check(row.map { messages(room)[$0].state == "sent" && messages(room)[$0 + 1].text == "Held reply." } == true
                  && store.savedConversation(ordinaryRoom)?.messages == ordinaryBefore && calls("5 switched rooms") == start + 1,
                  "after switching rooms the reply lands in its own room, once; the other room is untouched")
            _ = store.selectConversation(room, reconnect: true)
        }

        // ---- 6. Things that never send ----
        do {
            let start = FakeOpenRouter.chats.count
            store.updateConversation(room) { $0.draftAttachments = [Attachment(name: "notes.txt", mimeType: "text/plain", data: Data("attached".utf8))] }
            store.setDraft("with-attachment", for: room)
            store.send(in: room)
            check(store.openRouterNotices[room] == OpenRouterTurn.fileRefusalNotice, "a text file gets a notice: pictures go, files don't")
            store.updateConversation(room) { $0.draftAttachments = [] }
            var online = OpenRouterSeat(name: "Online", job: "j", model: "example/writer:online")
            try store.saveOpenRouterSeat(online, createRoom: true); keys[online.id] = key
            let onlineRoom = store.conversation.id
            store.setDraft("online-canary", for: onlineRoom)
            store.send(in: onlineRoom)
            check(store.openRouterNotices[onlineRoom]?.contains("direct text chat model") == true, "an :online model is refused before sending")
            online.model = "openrouter/auto"; try store.saveOpenRouterSeat(online, createRoom: false)
            store.send(in: onlineRoom)
            keys[seat.id] = nil
            store.setDraft("no-key-canary", for: room)
            store.send(in: room)
            check(store.openRouterNotices[room]?.contains("Enter this teammate") == true && store.savedConversation(room)?.draft == "no-key-canary", "a missing key is a notice and the draft stays")
            keys[seat.id] = key
            _ = store.selectConversation(ordinaryRoom, reconnect: false)
            check(calls("6 never-send cases") == start && nativeConnections == 0, "none of these made a request or opened a connection")
        }

        // Two disposable histories, one teammate and the same display title. Only the room ID distinguishes them.
        do {
            let marie = OpenRouterSeat(name: "Marie", job: "sidebar fixture", model: "example/writer")
            try store.saveOpenRouterSeat(marie, createRoom: true)
            let first = store.conversation.id
            let second = ordinaryRoom
            check(first != second, "Marie fixtures have distinct room IDs")
            for (id, marker) in [(first, "violet-history"), (second, "amber-history")] {
                store.updateConversation(id) { chat in
                    chat.title = "Marie"; chat.focusedAgent = marie.agent; chat.recipient = marie.agent
                    chat.messages = [Message(author: ReplyScroll.userAuthor, text: marker, state: "completed")]
                }
            }
            check(store.save(), "two Marie histories saved")
            try await reopen()
            for (id, marker) in [(second, "amber-history"), (first, "violet-history"), (second, "amber-history")] {
                check(store.selectConversation(id, reconnect: false) && store.conversation.id == id && store.conversation.focusedAgent == marie.agent && store.conversation.messages.map(\.text) == [marker], "selecting Marie by room ID opens only \(marker)")
            }
        }
        store.shutdown(); store = nil
        let scanned = try scan(URL(fileURLWithPath: isolated, isDirectory: true), for: key)
        check(scanned > 1, "all \(scanned) written files scanned: no key")
        print("OpenRouterChatTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }

    static func libraryMentions(_ key: String, in folder: URL) throws -> Bool { try scan(folder, for: key, throwing: false) < 0 }
    /// Counts regular files under `folder`; a file holding `needle` fails (or returns -1 when not throwing).
    static func scan(_ folder: URL, for needle: String, throwing: Bool = true) throws -> Int {
        var count = 0, scanError: Error?
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey], errorHandler: { _, error in scanError = error; return false }) else {
            throw nativeFailure("Could not enumerate files.")
        }
        for case let file as URL in files {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            if try Data(contentsOf: file, options: .mappedIfSafe).range(of: Data(needle.utf8)) != nil {
                if throwing { throw nativeFailure("Credential in written file.") }
                return -1
            }
            count += 1
        }
        if let scanError { throw scanError }
        return count
    }
}
