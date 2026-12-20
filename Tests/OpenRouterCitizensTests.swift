import Darwin
import Foundation
import SwiftUI

// openrouter-citizens: OpenRouter teammates are full teammates (Jason, Dec 6). They sit in the
// Agents list and Teammates, keep their one-on-one, and can be added to shared rooms, where they
// get a turn only when invited (or handed the floor), see only what the add sheet said, and stay
// text only. A fake OpenRouter (in-process URLProtocol: the sealed sandbox has no network) answers;
// the other teammates are synthetic transports. Dummy keys only; no Keychain, no live library.
//
// The library comes from 0c8efa2 itself (Tests/Fixtures/openrouter-0c8efa2-library, made by
// OpenRouterFixtureMakerTests at 0c8efa2): Marie, an OpenRouter teammate on moonshotai/kimi-k2.5,
// with her one-on-one, and a shared Collaboration room with dated history.

private final class FakeOpenRouter: URLProtocol {
    enum Behavior {
        case reply(status: Int, json: String)
        case fail(URLError.Code)
        case hold
    }
    struct Request { let path: String; let body: Data; let authorization: String? }
    static let lock = NSLock()
    nonisolated(unsafe) static var requests: [Request] = []
    nonisolated(unsafe) static var script: [Behavior] = []
    nonisolated(unsafe) static var held: [(FakeOpenRouter, Thread)] = []
    static var chats: [Request] { lock.lock(); defer { lock.unlock() }; return requests.filter { $0.path == "/api/v1/chat/completions" } }
    /// A reply with `text`, built as real JSON so any characters survive.
    static func ok(_ text: String = "Hello from the fake server.") -> String {
        let object: [String: Any] = ["id": "gen-fixture", "model": "moonshotai/kimi-k2.5-0905",
                                     "choices": [["finish_reason": "stop", "message": ["role": "assistant", "content": text]]],
                                     "usage": ["prompt_tokens": 12, "completion_tokens": 34, "cost": 0.00042]]
        return String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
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
        Self.requests.append(Request(path: request.url!.path, body: body, authorization: request.value(forHTTPHeaderField: "Authorization")))
        let behavior = Self.script.isEmpty ? Behavior.reply(status: 200, json: Self.ok()) : Self.script.removeFirst()
        if case .hold = behavior { Self.held.append((self, Thread.current)) }
        Self.lock.unlock()
        switch behavior {
        case .reply(let status, let json): respond(status: status, json: json)
        case .fail(let code): client?.urlProtocol(self, didFailWithError: URLError(code))
        case .hold: break
        }
    }
    @objc private func deliverHeld() { respond(status: 200, json: Self.ok("Held reply.")) }
    private func respond(status: Int, json: String) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { Self.lock.lock(); Self.held.removeAll { $0.0 === self }; Self.lock.unlock() }
}

/// Every other teammate: answers each prompt after `delay`, and records what it was sent.
@MainActor private final class MateTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String
    var prompts: [String] = []
    var answer: String
    var delay = 15
    var holdReply = false
    private var heldReply: String?
    init(_ agent: String) { self.agent = agent; answer = "\(agent)-reply-canary" }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: "fixture-" + agent, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text)
        if holdReply {
            heldReply = answer
            return
        }
        let words = answer, wait = delay
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(wait))
            self?.finish(words)
        }
    }
    func releaseReply() {
        guard let words = heldReply else { return }
        heldReply = nil
        holdReply = false
        finish(words)
    }
    private func finish(_ words: String) {
        eventHandler?(.delta(words))
        eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: "Stopped")) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

@main struct OpenRouterCitizensTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let fm = FileManager.default
        guard let isolated = ProcessInfo.processInfo.environment["SILKWIRE_ISOLATED_ROOT"] else { throw nativeFailure("Sealed root required.") }
        let root = SilkwireTemporary.directory.appendingPathComponent("router-citizens-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let fixture = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("Tests/Fixtures/openrouter-0c8efa2-library")
        let directory = root.appendingPathComponent("library", isDirectory: true)
        try fm.copyItem(at: fixture, to: directory)
        let library = directory.resolvingSymlinksInPath()
        let env = WorkspaceEnvironment(staging: true, library: library)
        AgentBriefing.folderOverride = root.appendingPathComponent("About You")
        defer { AgentBriefing.folderOverride = nil }

        // The fixture's ids (printed by the maker at 0c8efa2).
        let marieID = UUID(uuidString: "65B9B717-ABB4-4840-BF8E-B59EB7801FF6")!
        let marie = "openrouter-65b9b717-abb4-4840-bf8e-b59eb7801ff6"
        let collab = UUID(uuidString: "7D58D687-26B0-499A-A059-68186BC33761")!
        let marieRoom = UUID(uuidString: "7241CF83-AD18-483F-B8AF-CD422A7BB841")!
        let historyStart = Date(timeIntervalSince1970: 1_796_000_000)

        // The Keychain entry 0c8efa2 wrote for Marie, as the injected key store. Nothing re-enters it.
        let key = "sk-or-v1-citizens-dummy-" + UUID().uuidString
        var keys: [UUID: String] = [marieID: key]
        var writes = 0
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeOpenRouter.self]
        let client = OpenRouterClient(session: URLSession(configuration: config), read: { id in
            guard let value = keys[id] else { throw nativeFailure("Enter this teammate’s OpenRouter key in Settings.") }; return value
        }, write: { keys[$0] = $1; writes += 1 })

        var mates: [String: MateTransport] = [:]
        var routerFactoryCalls = 0
        var store: ConversationStore! = ConversationStore(directory: library, transportFactory: { agent, _ in
            if OpenRouterSeat.owns(agent) { routerFactoryCalls += 1 }
            let made = MateTransport(agent); mates[agent] = made; return made
        }, environment: env, workspaceSandbox: env, sqlite: true)
        if let error = store.storageError { throw nativeFailure("Fixture library startup: " + error) }
        store.openRouter = client
        store.completionHandler = { _ in }; store.builderCompletionHandler = {}

        func waitFor(_ label: String, seconds: Int = 15, _ predicate: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
            while !predicate() {
                guard ContinuousClock.now < deadline else { print("TIMED OUT: " + label); return false }
                try? await Task.sleep(for: .milliseconds(10))
            }
            for _ in 0..<10 { await Task.yield(); try? await Task.sleep(for: .milliseconds(2)) }
            return true
        }
        func messages(_ room: UUID) -> [Message] { room == store.conversation.id ? store.conversation.messages : store.savedConversation(room)?.messages ?? [] }
        func body(_ request: FakeOpenRouter.Request) -> NSDictionary? { try? JSONSerialization.jsonObject(with: request.body) as? NSDictionary }
        func lines(_ request: FakeOpenRouter.Request?) -> [[String: String]] { request.flatMap { body($0)?["messages"] as? [[String: String]] } ?? [] }
        func calls(_ name: String) -> Int { let n = FakeOpenRouter.chats.count; print("REQUESTS \(name): \(n)"); return n }
        func prompts() -> [String: Int] { mates.mapValues(\.prompts.count) }
        func settledOneOnOne(_ room: UUID) async -> Bool { await waitFor("one-on-one settled") { store.openRouterTurns[room] == nil } }
        /// Waits for the open room's turn to end (nothing pending, nothing streaming).
        func roomIdle(_ label: String, seconds: Int = 15) async -> Bool {
            await waitFor(label, seconds: seconds) {
                !store.busy && !store.conversation.messages.contains { ["sending", "streaming", "queued", "waiting", "pending"].contains($0.state) }
            }
        }
        func say(_ text: String, to recipient: String, attachments: [Attachment] = []) {
            store.conversation.recipient = recipient
            store.conversation.draftAttachments = attachments
            store.setDraft(text, for: store.conversation.id)
            store.send()
        }
        let user = { (text: String) in TeammateAuthors.promptLabel(ReplyScroll.userAuthor) + ": " + text }

        // ================= Upgrade: a library made by 0c8efa2 =================
        let seat = store.openRouterSeat(marie)
        check(seat?.id == marieID && seat?.name == "Marie" && seat?.model == "moonshotai/kimi-k2.5", "Marie loads from the 0c8efa2 library unchanged")
        check(OpenRouterSeats.agents == [marie] && roomAgents.contains(marie) && !agents.contains(marie) && names[marie] == "Marie",
              "she is a room teammate (roomAgents, names) and never in the host-ability list (agents)")
        let projectID = store.savedConversation(collab)?.projectID
        check(projectID != nil && store.openRouterSidebarSeats(projectID!).map(\.agent) == [marie], "Agents list: Marie appears in her Project's sidebar")
        check(store.openRouterSidebarLines(marie, project: projectID!) == ["Text · pictures not checked in Marie · one on one"], "sidebar line: \(store.openRouterSidebarLines(marie, project: projectID!))")
        check(store.openRouterKeyStatus(marie) == .checked && store.openRouterKeyStatus(marie).label == "Key checked", "Teammates: Account reads \"Key checked\" from the existing key")
        check(store.openRouterRooms(marie).map(\.id) == [marieRoom], "Teammates: Rooms lists her one-on-one")
        check(TeammateAuthors.agent(for: marie) == marie && TeammateAuthors.label(marie) == "Marie", "her one-on-one replies (stored under her seat ID) read as Marie")
        check(!OpenRouterSeat.sendingOff.contains("sending is off") && !OpenRouterSeat.sendingOff.contains("web search can be blocked"), "the \"sending is off\" line is gone: \(OpenRouterSeat.sendingOff)")

        check(store.conversation.id == marieRoom || store.selectConversation(marieRoom, reconnect: true), "her one-on-one opens (the room 0c8efa2 left open)")
        check(store.conversation.focusedAgent == marie && store.sendBlockedReason == nil, "one-on-one: focused on Marie, Send allowed")
        do {
            let start = calls("upgrade start")
            store.setDraft("upgrade-question-canary", for: marieRoom)
            store.send()
            check(await settledOneOnOne(marieRoom), "upgrade send finished")
            let list = messages(marieRoom)
            check(list.last?.author == marie && list.last?.text == "Hello from the fake server." && list.last?.state == "completed", "upgrade: a send succeeds in her existing room")
            check(calls("upgrade") == start + 1 && writes == 0 && keys[marieID] == key, "upgrade: exactly one request, no key re-entry (key writes: \(writes))")
            let sent = lines(FakeOpenRouter.chats.last)
            check(sent.map { $0["content"] ?? "" }.dropFirst() == ["marie-earlier-question-canary", "marie-earlier-reply-canary", "upgrade-question-canary"],
                  "upgrade: her history from 0c8efa2 is the context")
            check(FakeOpenRouter.chats.last?.authorization == "Bearer " + key, "upgrade: the same key")
            check(routerFactoryCalls == 0, "the one-on-one stays on the reviewed path (no room transport)")
        }

        // ================= Shared room: the add sheet =================
        check(store.selectConversation(collab, reconnect: true), "the shared room opens")
        let team = store.participants
        check(!team.isEmpty && !team.contains(marie), "before adding, Marie is not in the room (team: \(team))")
        check(await waitFor("team connected") { team.allSatisfy { store.seats[$0]?.state == "connected" } }, "the team is connected")
        check(store.addableOpenRouterTeammates(in: collab) == [marie], "Marie can be added; she is never added by herself")
        // Sheet default (Jason, Dec 6): Recent history.
        let collabBefore = messages(collab)
        let sheet = OpenRouterAddSheet(seat: seat!, roomTitle: "Collaboration", messages: collabBefore, confirm: { _, _ in }, cancel: {})
        check(OpenRouterAddSheet.defaultSharing == .recentHistory && sheet.sharing == .recentHistory, "the add sheet's default is Recent history")
        check(OpenRouterCitizen.sharingTitle(sheet.sharing) == "Recent history", "and it is labelled \"Recent history\"")
        check(OpenRouterCitizen.disclosure(name: "Marie").contains("sent to OpenRouter and to the company hosting") && OpenRouterCitizen.disclosure(name: "Marie").contains("Nothing is shared until you confirm"),
              "the sheet says the text goes to OpenRouter and the model host, nothing until confirm")
        // Cancel: the sheet's Cancel only closes it.
        do {
            let start = calls("cancel start")
            var confirmed = false
            let canceled = OpenRouterAddSheet(seat: seat!, roomTitle: "Collaboration", messages: collabBefore, confirm: { _, _ in confirmed = true }, cancel: {})
            canceled.cancel()
            try? await Task.sleep(for: .milliseconds(200))
            check(!confirmed && store.openRouterMembers(in: collab).isEmpty && !store.participants.contains(marie) && calls("cancel") == start && messages(collab) == collabBefore,
                  "Cancel shares nothing: no member, no request, room unchanged")
        }
        // The exact messages: the newest 40 shareable messages (history-10…history-49), never the
        // Silkwire notice, the failed send or the Builder receipt. The sheet counts these IDs.
        let recent = OpenRouterRoomShare.recent(collabBefore)
        let historyIDs = (10..<50).compactMap { i in collabBefore.first { $0.text == String(format: "history-%02d-canary", i) }?.id }
        check(recent.count == 40 && recent.ids == historyIDs && recent.oldest == historyStart.addingTimeInterval(600),
              "Recent history counts exactly history-10…history-49, from history-10's time: \(recent.oldest.map(OpenRouterCitizen.cutoffLabel) ?? "none") (\(recent.count) messages)")
        print("CUTOFF SHOWN: " + OpenRouterCitizen.cutoffLabel(recent.oldest ?? Date()))
        try store.setOpenRouterRoomMember(marie, included: true, sharing: .recentHistory, approved: recent.ids)
        let member = store.openRouterMembers(in: collab).first
        check(member?.agent == marie && member?.sharing == .recentHistory && member?.approved == recent.ids && member?.cutoff == recent.oldest,
              "confirming saves exactly the messages the sheet counted (by ID), and shows the same cutoff")
        check(member?.earlier == collabBefore.map(\.id), "the join point is every message already in the room, by ID (\(member?.earlier?.count ?? 0))")
        check(store.participants.contains(marie) && store.conversation.recipient != marie, "she joins the room; nothing is addressed to her by itself")
        check(store.openRouterRooms(marie).map(\.id).contains(collab) && store.openRouterSidebarLines(marie, project: projectID!).contains("Text · pictures not checked in Collaboration"), "Teammates Rooms and the sidebar list the shared room")
        check(await waitFor("Marie seat connected") { store.seats[marie]?.state == "connected" }, "her seat in the room is connected (\(store.seats[marie]?.state ?? "none"))")

        // ---- Recent history: the request holds exactly the allowed parts ----
        do {
            let start = calls("recent start"), before = prompts()
            say("recent-question-canary", to: marie)
            check(await roomIdle("recent turn"), "the invited turn finished")
            check(calls("recent") == start + 1 && prompts() == before, "invited only Marie: one OpenRouter request, no other teammate prompted")
            let wire = FakeOpenRouter.chats.last!
            let fields = Set((body(wire)?.allKeys as? [String]) ?? [])
            check(fields == ["model", "messages", "usage"] && body(wire)?["model"] as? String == "moonshotai/kimi-k2.5", "fields are model, messages, usage; the seat's model")
            let raw = String(decoding: wire.body, as: UTF8.self)
            check(!raw.contains(key) && wire.authorization == "Bearer " + key && !raw.contains(":online") && !raw.contains("\"plugins\"") && !raw.contains("\"tools\"") && !raw.contains("web_search"), "key only in the header; no :online, plugins or tools")
            let sent = lines(wire)
            let expectedHistory: [[String: String]] = (10..<50).map { i in
                let text = String(format: "history-%02d-canary", i)
                return ["role": "user", "content": (i % 2 == 0 ? user(text) : "Claude: " + text)]
            }
            check(sent.count == 3 + 40 + 1, "system, brief, rules, 40 history lines, the message: \(sent.count) lines")
            check(sent.count > 3 && sent[0] == ["role": "system", "content": "You are a teammate in a Silkwire room, the teammate named in YOUR IDENTITY.\n" + TeammateIdentity.label + ": {\"name\":\"Marie\",\"seat\":\"" + marie + "\"}\nYour job: fixture-job-canary\n" + SlimBrief.conversationGuidance], "line 1: who she is, her name as identity data (teammate-names-1)")
            check(sent.count > 3 && sent[1] == ["role": "system", "content": "PROJECT BRIEF:\nfixture-brief-canary"], "line 2: the Project brief")
            check(sent.count > 3 && sent[2]["role"] == "system" && sent[2]["content"]!.hasPrefix("ROOM RULES:\n") && sent[2]["content"]!.hasSuffix(OpenRouterTurn.textOnly), "line 3: room rules + text only")
            check(Array(sent.dropFirst(3).dropLast()) == expectedHistory, "the history is exactly history-10…history-49 (the shown cutoff on)")
            check(sent.last == ["role": "user", "content": user("recent-question-canary")], "the last line is the message: \(sent.last ?? [:])")
            check(!["history-09", "silkwire-notice", "failed-send", "builder-receipt", "marie-earlier", "upgrade-question", "about-you", "ALEXANDRIA", "REMEMBER"].contains(where: raw.contains),
                  "nothing older than the cutoff, no notices, failed sends, receipts, one-on-one text, memory or Alexandria")
            let reply = messages(collab).last
            check(reply?.author == "Marie" && reply?.text == "Hello from the fake server." && reply?.state == "completed", "her reply lands in the shared room under her name")
            check(reply?.openRouterReceipt?.model == "moonshotai/kimi-k2.5-0905" && reply?.openRouterReceipt?.costAndUsage == "12 input tokens · 34 output tokens · $0.00042", "the reply shows the model and cost reported")
            check(!messages(marieRoom).contains { $0.text.contains("recent-question") }, "separation: the shared-room exchange is not in her one-on-one")
            // The second turn: her own reply comes back as "assistant".
            say("recent-follow-up-canary", to: marie)
            _ = await roomIdle("recent follow-up")
            let next = lines(FakeOpenRouter.chats.last)
            check(Array(next.suffix(3)) == [["role": "user", "content": user("recent-question-canary")], ["role": "assistant", "content": "Hello from the fake server."],
                                             ["role": "user", "content": user("recent-follow-up-canary")]], "the next turn carries the exchange, her reply as assistant")
            check(next.count == 3 + 42 + 1 && next[3]["content"] == user("history-10-canary"), "the cutoff stays put: history still starts at history-10")
        }

        // ---- Invites: a message for someone else reaches no OpenRouter teammate ----
        do {
            let start = calls("invites start"), before = prompts()
            let other = team.first!
            say("for-someone-else-canary", to: other)
            _ = await roomIdle("other invited")
            check(calls("invite other") == start && prompts()[other] == (before[other] ?? 0) + 1, "invited only \(other): zero OpenRouter requests")
            say("for-everyone-canary", to: "team")
            _ = await roomIdle("everyone")
            check(calls("invite everyone") == start, "\"Everyone\" is the team, not Marie: zero OpenRouter requests")
            check(!store.selectedRecipients.contains(marie), "Everyone does not select her")
            check(mates[marie] == nil && routerFactoryCalls == 0, "her seat never used a provider transport")
        }

        // ---- Handing the floor: the same rule as everyone (only someone on this message) ----
        do {
            let other = team.contains("claude") ? "claude" : team.first!
            let otherName = names[other] ?? other
            mates[other]?.answer = "@Marie could you check the floor-numbers-canary?"
            var start = calls("floor start"), before = prompts()
            say("floor-not-invited-canary", to: other)
            _ = await roomIdle("floor, Marie not on the message", seconds: 20)
            let tagged = messages(collab).last { $0.author == otherName }
            check(calls("floor not invited") == start && prompts()[other] == (before[other] ?? 0) + 1, "@Marie from \(otherName) on a message she wasn't on: zero OpenRouter requests")
            check(tagged?.missedHandoffs?.contains { $0.seat == marie && $0.reason == "wasn't on this message" } == true, "the reply says Marie wasn't on this message, as for anyone")
            start = calls("floor invited start"); before = prompts()
            say("floor-invited-canary", to: other + "," + marie)
            _ = await roomIdle("floor, both invited", seconds: 20)
            mates[other]?.answer = "\(other)-reply-canary"
            let made = FakeOpenRouter.chats.dropFirst(start).map { lines($0).map { $0["content"] ?? "" } }
            print("FLOOR requests=\(made.count) last lines=\(made.map { $0.last ?? "" })")
            check((1...2).contains(made.count) && made.allSatisfy { $0.contains { $0.contains("floor-invited-canary") } }, "invited with \(otherName): her turns carry the message (\(made.count) request(s))")
            check(made.last?.contains { $0.contains(otherName + ": @Marie could you check the floor-numbers-canary?") } == true, "her last turn carries \(otherName)'s handoff to her")
            check(messages(collab).last?.author == "Marie" && messages(collab).last?.state == "completed", "she answers the handoff in reply order")
        }

        // ---- Same model, two teammates: the seat is the teammate ----
        let ada = OpenRouterSeat(name: "Ada", job: "ada-job-canary", model: "moonshotai/kimi-k2.5")
        do {
            keys[ada.id] = key
            try store.saveOpenRouterSeat(ada, createRoom: true)
            let adaRoom = store.conversation.id
            check(store.conversation.focusedAgent == ada.agent, "Ada (same model) has her own one-on-one")
            check(store.selectConversation(collab, reconnect: true), "back to the shared room")
            _ = await waitFor("reconnected") { (team + [marie]).allSatisfy { store.seats[$0]?.state == "connected" } }
            let adaBefore = messages(adaRoom)
            let start = calls("same model start")
            say("same-model-canary", to: marie)
            _ = await roomIdle("same model")
            let replies = messages(collab).filter { $0.text == "Hello from the fake server." && ($0.createdAt ?? .distantPast) > Date().addingTimeInterval(-30) }
            check(calls("same model") == start + 1, "one question to Marie: exactly one request")
            check(messages(collab).last?.author == "Marie" && !messages(collab).contains { $0.author == "Ada" }, "one reply, under Marie's name; nothing from Ada (\(replies.count) recent replies)")
            check(lines(FakeOpenRouter.chats.last).first?["content"]?.contains("Marie") == true && lines(FakeOpenRouter.chats.last).first?["content"]?.contains("ada-job") == false, "the request is Marie's, not Ada's")
            check(messages(adaRoom) == adaBefore && !store.participants.contains(ada.agent), "Ada's room is unchanged and she is not in the shared room")
            check(store.addableOpenRouterTeammates(in: collab) == [ada.agent], "Ada can be added separately")
        }

        // ---- One request per teammate at a time, across rooms ----
        do {
            check(store.selectConversation(marieRoom, reconnect: true), "to her one-on-one")
            let start = calls("line start")
            FakeOpenRouter.next(.hold)
            store.setDraft("held-one-on-one-canary", for: marieRoom); store.send()
            _ = await waitFor("held request") { FakeOpenRouter.chats.count == start + 1 }
            check(store.openRouterBusy[marie] == marieRoom, "her one-on-one request holds her line")
            check(store.selectConversation(collab, reconnect: true), "to the shared room while she is answering")
            _ = await waitFor("reconnected") { (team + [marie]).allSatisfy { store.seats[$0]?.state == "connected" } }
            say("waits-for-her-line-canary", to: marie)
            try? await Task.sleep(for: .milliseconds(600))
            check(calls("line while held") == start + 1, "the shared-room turn waits; no second request while her other one is out")
            FakeOpenRouter.release()
            _ = await roomIdle("line released", seconds: 20)
            check(calls("line released") == start + 2 && messages(collab).last?.author == "Marie", "after her one-on-one reply, the shared-room turn goes, once")
            check(messages(marieRoom).last?.text == "Held reply." && !messages(marieRoom).contains { $0.text.contains("waits-for-her-line") }, "each reply in its own room")
            // And the other way: her one-on-one waits while a shared-room turn is out.
            FakeOpenRouter.next(.hold)
            say("collab-held-canary", to: marie)
            _ = await waitFor("collab held") { FakeOpenRouter.chats.count == start + 3 }
            store.setDraft("one-on-one-while-busy-canary", for: marieRoom)
            store.send(in: marieRoom)
            check(calls("one-on-one while busy") == start + 3 && store.openRouterNotices[marieRoom]?.contains("answering in another room") == true
                  && store.savedConversation(marieRoom)?.draft == "one-on-one-while-busy-canary", "her one-on-one says she is answering elsewhere, sends nothing, keeps the draft")
            FakeOpenRouter.release()
            _ = await roomIdle("collab released")
            store.setDraft("", for: marieRoom)
        }

        // ---- Mixed prose and tool requests keep the explanation and run nothing ----
        do {
            let tools = [
                #"<<READ_PROJECT {"path":"secret.txt"}>>"#, #"<<WORK_PROJECT {"task":"rm"}>>"#, #"<<COMPUTER {"action":"open"}>>"#,
                #"<<INSPECT_WEB {"url":"https://example.com"}>>"#,
            ]
            let otherLines = [
                #"<<REMEMBER {"kind":"decision","text":"marker-memory-canary"}>>"#,
                #"<<ASK_JASON {"question":"marker-ask-canary","choices":["Yes","No"]}>>"#, #"<<ASK_TEAMMATE {"to":"claude","question":"marker-teammate-canary"}>>"#,
                #"<<ANSWER_TEAMMATE {"to":"claude","question":"q"}>>"#, "@handoffs @Claude please take it from here",
            ]
            let example = #"For example, `<<READ_PROJECT {"path":"example.txt"}>>` means a file request."#
            let text = (["Markers follow."] + tools + ["I made no changes.", example] + otherLines).joined(separator: "\n")
            let start = calls("markers start"), before = prompts(), count = messages(collab).count
            let roomsBefore = store.conversations.count
            FakeOpenRouter.next(.reply(status: 200, json: FakeOpenRouter.ok(text)))
            say("markers-canary", to: marie)
            _ = await roomIdle("markers")
            try? await Task.sleep(for: .milliseconds(400))
            _ = await roomIdle("markers after")
            let reply = messages(collab).last
            let prose = ["Markers follow.", "I made no changes.", "For example, `READ_PROJECT request` means a file request."]
            let expected = (prose + otherLines).joined(separator: "\n")
            let stored = reply?.text ?? "", shown = reply?.forDisplay.text ?? ""
            check(calls("markers") == start + 1 && reply?.author == "Marie" && reply?.state == "completed",
                  "Marie replied once without a tool continuation")
            for (surface, words) in [("storage", stored), ("display", shown)] {
                check(words.split(separator: "\n").joined(separator: "\n") == expected,
                      "\(surface) keeps all prose and the readable quoted example, hiding only tool payloads")
            }
            let notice = "No operation ran. A tool request must be valid, allowed and stand alone."
            let notices = messages(collab).dropFirst(count).compactMap { $0.forDisplay.workspaceNotice }
            check(notices.count == 1 && reply?.workspaceNotice?.hasPrefix(notice) == true &&
                  notices[0].components(separatedBy: notice).count == 2 && reply?.detail?.contains(notice) != true,
                  "one separate refusal notice on the reply")
            check(reply?.ask == nil && store.conversation.messages.allSatisfy { $0.ask?.question != "marker-ask-canary" }, "ASK_JASON made no question")
            check(prompts() == before, "ASK_TEAMMATE / ANSWER_TEAMMATE / @Claude handed nothing to anyone")
            check(messages(collab).count == count + 2 && store.conversations.count == roomsBefore, "no extra messages, rooms or tasks: only the question and her reply")
            check(!fm.enumerator(at: library, includingPropertiesForKeys: nil)!.contains { ($0 as? URL)?.lastPathComponent == "secret.txt" }, "no file read or written for READ_PROJECT")
            let notes = try? String(contentsOf: library.appendingPathComponent("SQLite Library/Library.sqlite"), encoding: .isoLatin1)
            check(notes.map { $0.components(separatedBy: "marker-memory-canary").count - 1 } ?? 0 <= 2, "REMEMBER saved no memory note (only the reply text itself)")
        }

        // ---- Refusals and timeouts in the shared room ----
        do {
            let start = calls("attachment start")
            let file = Attachment(name: "notes.txt", mimeType: "text/plain", data: Data("attached".utf8))
            say("with-attachment-canary", to: marie, attachments: [file])
            _ = await roomIdle("attachment")
            let reply = messages(collab).last { $0.author == "Marie" }
            check(calls("attachment") == start, "an attachment: zero requests")
            check(reply?.state == "failed" && reply?.detail?.contains("not files") == true, "her reply says files don't go, nothing sent: \(reply?.state ?? "") \(reply?.detail ?? "")")
            store.conversation.draftAttachments = []
        }
        do {
            let start = calls("timeout start")
            FakeOpenRouter.next(.fail(.timedOut))
            say("timeout-canary", to: marie)
            _ = await roomIdle("timeout")
            try? await Task.sleep(for: .milliseconds(500))
            let reply = messages(collab).last { $0.author == "Marie" }
            check(calls("timeout, after waiting") == start + 1, "a timeout: exactly one request, none resent")
            check(reply?.detail?.contains("Delivery not confirmed") == true && reply?.detail?.contains("Nothing was resent") == true && reply?.state != "completed",
                  "the shared room shows Delivery not confirmed: \(reply?.state ?? "") \(reply?.detail ?? "")")
            client.replyTimeout = 1
            FakeOpenRouter.next(.hold)
            say("real-timeout-canary", to: marie)
            _ = await roomIdle("real timeout", seconds: 20)
            client.replyTimeout = 180
            FakeOpenRouter.release()
            try? await Task.sleep(for: .milliseconds(400))
            let late = messages(collab).last { $0.author == "Marie" }
            check(calls("real timeout") == start + 2 && late?.detail?.contains("Delivery not confirmed") == true && late?.text != "Held reply.",
                  "the request's own timer: Delivery not confirmed, one request, a late answer adds nothing")
        }
        let orla = OpenRouterSeat(name: "Orla", job: "j", model: "moonshotai/kimi-k2.5:online")
        do {
            keys[orla.id] = key
            try store.saveOpenRouterSeat(orla, createRoom: false)
            try store.setOpenRouterRoomMember(orla.agent, included: true, sharing: .fromNow)
            _ = await waitFor("orla joined") { store.seats[orla.agent]?.state == "connected" }
            let start = calls("online start")
            say("online-canary", to: orla.agent)
            _ = await roomIdle("online")
            let reply = messages(collab).last { $0.author == "Orla" }
            check(calls("online") == start && reply?.state == "failed" && reply?.detail?.contains("direct text chat model") == true, ":online is refused in a shared room, zero requests: \(reply?.detail ?? "none")")
            try store.setOpenRouterRoomMember(orla.agent, included: false)
        }

        // ---- Removal: a queued turn never leaves; afterwards she gets nothing ----
        do {
            // Her turn is queued: her line is held by a one-on-one request still out.
            check(store.selectConversation(marieRoom, reconnect: true), "to her one-on-one")
            FakeOpenRouter.next(.hold)
            let held = calls("removal hold start")
            store.setDraft("removal-hold-canary", for: marieRoom); store.send()
            _ = await waitFor("held") { FakeOpenRouter.chats.count == held + 1 }
            check(store.selectConversation(collab, reconnect: true), "to the shared room")
            _ = await waitFor("reconnected") { (team + [marie]).allSatisfy { store.seats[$0]?.state == "connected" } }
            let start = calls("removal start")
            say("queued-for-her-canary", to: marie)
            _ = await waitFor("her turn queued") { store.conversation.messages.contains { $0.author == "Marie" && $0.state != "completed" && $0.state != "failed" } }
            try? await Task.sleep(for: .milliseconds(300))
            check(calls("queued") == start, "her turn is queued, nothing sent yet")
            try store.setOpenRouterRoomMember(marie, included: false)
            check(store.openRouterMembers(in: collab).isEmpty && !store.participants.contains(marie), "removed from the room while her turn waits")
            FakeOpenRouter.release()
            _ = await roomIdle("removal", seconds: 20)
            _ = await waitFor("one-on-one released") { store.openRouterTurns[marieRoom] == nil }
            try? await Task.sleep(for: .milliseconds(400))
            check(calls("removal") == start, "the queued request never left: zero requests")
            let note = messages(collab).last { $0.author == "Marie" }
            print("REMOVAL NOTE: \(note?.state ?? "none") \(note?.detail ?? "")")
            check(note == nil || note?.text != "Hello from the fake server.", "no reply from her after removal")
            check(store.openRouterSeat(marie) != nil && store.openRouterRooms(marie).map(\.id) == [marieRoom], "she is still on the team with her one-on-one")
            say("after-removal-everyone-canary", to: "team")
            _ = await roomIdle("after removal everyone")
            say("after-removal-direct-canary", to: marie)
            _ = await roomIdle("after removal direct")
            check(calls("after removal") == start, "after removal she receives nothing from this room, even if named")
            check(store.selectConversation(marieRoom, reconnect: true), "her one-on-one opens after removal")
            store.setDraft("after-removal-one-on-one-canary", for: marieRoom); store.send()
            _ = await settledOneOnOne(marieRoom)
            check(calls("one-on-one after removal") == start + 1 && messages(marieRoom).last?.state == "completed", "her one-on-one still works")
            let context = lines(FakeOpenRouter.chats.last).map { $0["content"] ?? "" }.joined(separator: "\n")
            check(!["recent-question", "history-", "markers-canary", "Markers follow", "queued-for-her"].contains(where: context.contains), "separation: her one-on-one context has nothing from the shared room")
        }

        // ---- Only messages from now on (the other sheet choice) ----
        do {
            check(store.selectConversation(collab, reconnect: true), "back to the shared room")
            _ = await waitFor("reconnected") { team.allSatisfy { store.seats[$0]?.state == "connected" } }
            let added = Date()
            try store.setOpenRouterRoomMember(marie, included: true, sharing: .fromNow, now: added)
            check(store.openRouterMembers(in: collab).first?.sharing == .fromNow && store.openRouterMembers(in: collab).first?.cutoff == added, "from now on: the cutoff is the moment she was added")
            _ = await waitFor("rejoined") { store.seats[marie]?.state == "connected" }
            let start = calls("from now start")
            say("from-now-canary", to: marie)
            _ = await roomIdle("from now")
            let sent = lines(FakeOpenRouter.chats.last)
            check(calls("from now") == start + 1 && sent.count == 4 && sent.last == ["role": "user", "content": user("from-now-canary")],
                  "from now on: system, brief, rules and the message only (\(sent.count) lines)")
            check(!String(decoding: FakeOpenRouter.chats.last!.body, as: UTF8.self).contains("history-"), "nothing from before she was added")
            say("from-now-second-canary", to: marie)
            _ = await roomIdle("from now 2")
            let second = lines(FakeOpenRouter.chats.last)
            check(Array(second.dropFirst(3)) == [["role": "user", "content": user("from-now-canary")], ["role": "assistant", "content": "Hello from the fake server."],
                                                 ["role": "user", "content": user("from-now-second-canary")]], "the next turn adds only what came after")
        }

        // ---- Codex review: the approved set and join point are IDs, never times ----
        var sameTimeRooms: [UUID] = []
        do {
            let busyTeam = team
            // 1. Two messages share the first approved message's exact time: one the sheet counted,
            //    one it didn't (Recent history stops before the large one, by its character limit).
            check(store.createRoom(in: projectID, name: "Same time", members: busyTeam), "a shared room for the same-time checks")
            let roomA = store.conversation.id; sameTimeRooms.append(roomA)
            _ = await waitFor("same-time team") { busyTeam.allSatisfy { store.seats[$0]?.state == "connected" } }
            let t = historyStart.addingTimeInterval(20_000)
            let outside = Message(author: ReplyScroll.userAuthor, text: "same-time-outside-canary " + String(repeating: "o", count: OpenRouterRoomShare.recentCharacters), state: "sent", createdAt: t)
            let first = Message(author: ReplyScroll.userAuthor, text: "same-time-first-canary", state: "sent", createdAt: t)
            let inside = Message(author: "Claude", text: "same-time-inside-canary", state: "completed", createdAt: t)
            let later = Message(author: ReplyScroll.userAuthor, text: "same-time-later-canary", state: "sent", createdAt: t.addingTimeInterval(60))
            store.conversation.messages = [outside, first, inside, later]
            check(store.save(), "the same-time messages are saved")
            let counted = OpenRouterRoomShare.recent(store.conversation.messages)
            check(counted.ids == [first.id, inside.id, later.id] && counted.oldest == t,
                  "the sheet counts first, inside and later; first is the oldest counted, and outside shares its time but is not counted")
            try store.setOpenRouterRoomMember(marie, included: true, sharing: .recentHistory, approved: counted.ids)
            check(store.openRouterMembers(in: roomA).first?.approved == counted.ids, "the counted IDs are what is saved")
            _ = await waitFor("Marie in same-time room") { store.seats[marie]?.state == "connected" }
            let start = calls("same-time start")
            say("same-time-question-canary", to: marie)
            _ = await roomIdle("same-time turn")
            let wire = FakeOpenRouter.chats.last.map { String(decoding: $0.body, as: UTF8.self) } ?? ""
            let history = lines(FakeOpenRouter.chats.last).filter { $0["role"] != "system" }.dropLast().map { $0["content"] ?? "" }
            check(calls("same-time") == start + 1 && history == [user("same-time-first-canary"), "Claude: same-time-inside-canary", user("same-time-later-canary")],
                  "regression 1: the request carries exactly the messages the sheet counted: \(history.map { String($0.prefix(40)) })")
            check(!wire.contains("same-time-outside-canary"), "regression 1: the message outside the approved set is absent, though it shares the first approved message's time")

            // 2. Empty approved set: a message from before she joined shares the first post-join
            //    message's exact time. It is never sent; no pre-join message is.
            check(store.createRoom(in: projectID, name: "Same time two", members: busyTeam), "a second shared room")
            let roomB = store.conversation.id; sameTimeRooms.append(roomB)
            _ = await waitFor("same-time two team") { busyTeam.allSatisfy { store.seats[$0]?.state == "connected" } }
            let added = Date()
            let t2 = added.addingTimeInterval(5)
            let pre = Message(author: ReplyScroll.userAuthor, text: "pre-join-same-time-canary", state: "sent", createdAt: t2)
            let preOther = Message(author: "Claude", text: "pre-join-other-canary", state: "completed", createdAt: added.addingTimeInterval(-60))
            store.conversation.messages = [preOther, pre]
            check(store.save(), "the pre-join messages are saved")
            try store.setOpenRouterRoomMember(marie, included: true, sharing: .fromNow, now: added)
            let joined = store.openRouterMembers(in: roomB).first
            check(joined?.approved == [] && joined?.earlier == [preOther.id, pre.id], "only messages from now on: nothing approved; the join point holds both earlier messages")
            store.conversation.messages.append(Message(author: ReplyScroll.userAuthor, text: "post-join-first-canary", state: "sent", createdAt: t2))
            check(store.save(), "the first post-join message is saved, at the pre-join message's exact time")
            _ = await waitFor("Marie in second same-time room") { store.seats[marie]?.state == "connected" }
            let startB = calls("empty-set start")
            say("post-join-question-canary", to: marie)
            _ = await roomIdle("empty-set turn")
            let wireB = FakeOpenRouter.chats.last.map { String(decoding: $0.body, as: UTF8.self) } ?? ""
            let historyB = lines(FakeOpenRouter.chats.last).filter { $0["role"] != "system" }.map { $0["content"] ?? "" }
            check(calls("empty-set") == startB + 1 && historyB == [user("post-join-first-canary"), user("post-join-question-canary")],
                  "regression 2: only post-join messages are sent: \(historyB)")
            check(!wireB.contains("pre-join-same-time-canary") && !wireB.contains("pre-join-other-canary"),
                  "regression 2: the pre-join message with the post-join message's exact time is not sent, nor any pre-join message")
        }

        // ---- A reply in flight when Marie joins stays private after it moves ----
        do {
            let agent = team.contains("claude") ? "claude" : team.first!
            let author = names[agent] ?? agent
            let replyText = "late-pre-join-reply-canary"
            check(store.createRoom(in: projectID, name: "Reply in flight", members: team), "a shared room for a reply that finishes after the join")
            let room = store.conversation.id
            check(await waitFor("reply-in-flight teammates connected") { team.allSatisfy { store.seats[$0]?.state == "connected" } }, "the existing teammates are connected")
            guard let mate = mates[agent] else { throw nativeFailure("The original teammate did not connect.") }
            mate.answer = replyText
            mate.holdReply = true
            let before = mate.prompts.count
            say("before-join-question-canary", to: agent)
            check(await waitFor("pre-join reply started") { mate.prompts.count == before + 1 }, "the original teammate started before the join")
            guard let pending = messages(room).last(where: { $0.author == author && $0.text.isEmpty && $0.state == "streaming" }) else {
                throw nativeFailure("The pre-join request had no streaming reply in the room.")
            }

            let offered = OpenRouterRoomShare.recent(messages(room))
            try store.setOpenRouterRoomMember(marie, included: true, sharing: .recentHistory, approved: offered.ids)
            let membership = store.openRouterMembers(in: room).first
            check(membership?.earlier?.contains(pending.id) == true && membership?.approved?.contains(pending.id) == false,
                  "the join remembers the unfinished reply ID and Recent history does not approve it")

            let afterJoin = Message(author: ReplyScroll.userAuthor, text: "after-join-row-canary", state: "sent", createdAt: Date())
            store.conversation.messages.append(afterJoin)
            check(store.save(), "the room has a visible post-join row below the held reply")
            mate.releaseReply()
            check(await roomIdle("pre-join reply finished after join"), "the original teammate finished")
            let finished = messages(room)
            check(finished.last?.id == pending.id && finished.last?.state == "completed" && finished.last?.text == replyText
                  && finished.dropLast().last?.id == afterJoin.id
                  && (finished.last?.createdAt ?? .distantPast) >= (membership?.addedAt ?? .distantFuture),
                  "the same reply finished and the real transcript placed it at the bottom, after the post-join row")

            check(await waitFor("Marie connected after the join") { store.seats[marie]?.state == "connected" }, "Marie can receive a new message")
            let start = calls("late pre-join reply start")
            say("ask-marie-after-join-canary", to: marie)
            check(await roomIdle("Marie answered after the late reply"), "Marie finished the new turn")
            let sent = lines(FakeOpenRouter.chats.last).filter { $0["role"] != "system" }.map { $0["content"] ?? "" }
            check(calls("late pre-join reply") == start + 1
                  && sent == [user("before-join-question-canary"), user("after-join-row-canary"), user("ask-marie-after-join-canary")],
                  "the OpenRouter wire request contains only the approved question and post-join messages: \(sent)")
            check(FakeOpenRouter.chats.last.map { !String(decoding: $0.body, as: UTF8.self).contains(replyText) } == true,
                  "the reply that began before Marie joined was never sent to her after moving to the bottom")
        }

        // ---- Restart: membership and cutoff persist; nothing is resent ----
        do {
            let start = calls("restart start")
            let saved = store.openRouterMembers(in: collab)
            let savedSameTime = sameTimeRooms.map { store.openRouterMembers(in: $0) }
            store.shutdown(); store = nil
            // Wait for the first store to let go of the library lock, as OpenRouterChatTests does.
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
            let again = ConversationStore(directory: library, transportFactory: { agent, _ in MateTransport(agent) }, environment: env, workspaceSandbox: env, sqlite: true)
            again.openRouter = client
            let loaded = again.openRouterMembers(in: collab)
            check(again.storageError == nil && loaded == saved && again.conversations.count > 1 && again.openRouterSeat(ada.agent) != nil, "after a restart: membership and its cutoff are kept")
            check(sameTimeRooms.map { again.openRouterMembers(in: $0) } == savedSameTime && savedSameTime.allSatisfy { $0.first?.earlier != nil && $0.first?.approved != nil },
                  "after a restart: the approved IDs and the join point are kept")
            try? await Task.sleep(for: .milliseconds(300))
            check(calls("after restart") == start, "nothing is sent on restart")
            again.shutdown()
        }

        try? await Task.sleep(for: .milliseconds(300))
        check(writes == 0, "no key was ever written by Silkwire (key writes: \(writes))")
        let scanned = try scan(URL(fileURLWithPath: isolated, isDirectory: true), for: key)
        check(scanned > 1, "all \(scanned) written files scanned: the dummy key is in none")
        print("OpenRouterCitizensTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }

    static func scan(_ folder: URL, for needle: String) throws -> Int {
        var count = 0
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else { throw nativeFailure("Could not enumerate files.") }
        for case let file as URL in files {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            if try Data(contentsOf: file, options: .mappedIfSafe).range(of: Data(needle.utf8)) != nil { throw nativeFailure("Credential in written file: " + file.lastPathComponent) }
            count += 1
        }
        return count
    }
}
