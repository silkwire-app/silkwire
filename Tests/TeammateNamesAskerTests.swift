import Darwin
import Foundation
import SwiftUI
import Vision

// teammate-names-1, round 3 (Beta 15): an answer to a question is never routed on a guess.
// Silkwire stores a question under its asker's display name. A library saved before Beta 15 may
// hold two teammates with one name; then neither the answer buttons nor a typed answer may send
// to either of them automatically. The answer stays as Jason's draft, with a plain note, and
// goes only to the teammate he chooses. A question whose asker is known by teammate ID, or whose
// name only one teammate ever had, routes as before.
//
// Disposable data only: a copy of the reviewed 0c8efa2 fixture library (Marie, an OpenRouter
// teammate, and a shared Collaboration room), with a second OpenRouter "Marie" on the same model
// and job written straight into it, as an older library could hold. A fake OpenRouter answers in
// process; the other teammates are synthetic transports; keys are dummies in memory.
//
// Each stage is a NEW PROCESS of this executable on the same library (the store never releases a
// library's lock inside one process): "seed" writes the older room, "one" answers the older
// questions, then renames one Marie, and "two" is the restart.

private final class FakeOpenRouter: URLProtocol {
    static let lock = NSLock()
    nonisolated(unsafe) static var bodies: [String] = []
    static var chats: [String] { lock.lock(); defer { lock.unlock() }; return bodies }
    static func ok(_ text: String) -> String {
        let object: [String: Any] = ["id": "gen-fixture", "model": "moonshotai/kimi-k2.5-0905",
                                     "choices": [["finish_reason": "stop", "message": ["role": "assistant", "content": text]]],
                                     "usage": ["prompt_tokens": 12, "completion_tokens": 34, "cost": 0.00042]]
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
        Self.lock.lock()
        var text = "router-reply-canary"
        if request.url?.path == "/api/v1/chat/completions" {
            let raw = String(decoding: body, as: UTF8.self)
            Self.bodies.append(raw)
            if let range = raw.range(of: #"openrouter-[0-9a-f-]{36}"#, options: .regularExpression) { text = "router-reply-from-" + raw[range].suffix(6) }
        }
        Self.lock.unlock()
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.ok(text).utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Every other teammate: answers each prompt shortly after, and records what it was sent.
@MainActor private final class MateTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String
    var prompts: [String] = []
    var answer: String
    init(_ agent: String) { self.agent = agent; answer = "\(agent)-reply-canary" }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: "fixture-" + agent, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text)
        let words = answer
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(15))
            self?.eventHandler?(.delta(words))
            self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: "Stopped")) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

private enum IDs {
    static let marieID = UUID(uuidString: "65B9B717-ABB4-4840-BF8E-B59EB7801FF6")!
    static let marie = "openrouter-65b9b717-abb4-4840-bf8e-b59eb7801ff6"
    static let twinID = UUID(uuidString: "0D0D0D0D-0000-4000-8000-00000000BEEF")!
    static let twin = "openrouter-0d0d0d0d-0000-4000-8000-00000000beef"
    static let collab = UUID(uuidString: "7D58D687-26B0-499A-A059-68186BC33761")!
    /// The older questions written into the room by "seed".
    static let colorAsk = UUID(uuidString: "A5C00001-0000-4000-8000-0000000000A1")!
    static let sizeAsk = UUID(uuidString: "A5C00002-0000-4000-8000-0000000000A2")!
    static let claudeAsk = UUID(uuidString: "A5C00003-0000-4000-8000-0000000000A3")!
}

@main struct TeammateNamesAskerTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let env = ProcessInfo.processInfo.environment
        if let stage = env["ASKER_STAGE"] { try await child(stage); exit(0) }
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let files = FileManager.default
        let temporary = realpath(SilkwireTemporary.directory.path, nil).map { p in defer { free(p) }; return String(cString: p) } ?? SilkwireTemporary.directory.path
        let base = URL(fileURLWithPath: temporary, isDirectory: true).appendingPathComponent("teammate-names-asker-" + UUID().uuidString)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        let reopen = try makeReopenRoot(base)
        let library = reopen.root.appendingPathComponent("tmp/Library", isDirectory: true)
        try files.copyItem(at: URL(fileURLWithPath: files.currentDirectoryPath).appendingPathComponent("Tests/Fixtures/openrouter-0c8efa2-library"), to: library)

        // An older library: a second OpenRouter teammate called "Marie", same provider, model and
        // job as the first, written straight into its settings (the store refuses to make one now).
        let database = try LibraryDatabase(url: LibraryLayout.singleDatabaseURL(library.appendingPathComponent("SQLite Library", isDirectory: true)))
        guard var saved = try database.meta("workspace") as? [String: Any], var prefs = saved["preferences"] as? [String: Any],
              var seats = prefs["openRouterSeats"] as? [[String: Any]], var copy = seats.first else { throw nativeFailure("No OpenRouter teammate in the fixture's settings.") }
        copy["id"] = IDs.twinID.uuidString; copy["name"] = "Marie"; seats.append(copy)
        prefs["openRouterSeats"] = seats; saved["preferences"] = prefs
        try database.setMeta("workspace", saved)
        check(seats.count == 2 && seats.allSatisfy { $0["name"] as? String == "Marie" } && seats[0]["model"] as? String == seats[1]["model"] as? String
              && seats[0]["job"] as? String == seats[1]["job"] as? String,
              "older library written: two OpenRouter teammates called Marie, same provider, model (\(seats[0]["model"] ?? "?")) and job")

        for stage in ["seed", "one", "two"] {
            let run = try runChild(stage, library: library, reopen: reopen)
            let c = run.result["checks"] as? Int ?? 0, f = run.result["failures"] as? Int ?? -1
            checks += c; failures += max(f, 0)
            check(run.status == 0 && f == 0 && c > 0, "stage \(stage) ran as its own process (pid \(run.result["pid"] ?? "?"), parent \(getpid()), exit \(run.status)): \(c) checks, \(f) failures")
        }
        print("\nTeammateNamesAskerTests: \(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: One process on the library

    @MainActor static func child(_ stage: String) async throws {
        let env = ProcessInfo.processInfo.environment
        let library = URL(fileURLWithPath: env["ASKER_LIBRARY"]!, isDirectory: true)
        var checks = 0, failures = 0
        var result: [String: Any] = ["pid": getpid(), "stage": stage]
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS [\(stage)] " + label) } else { failures += 1; print("FAIL: [\(stage)] " + label) }
        }
        func finish() {
            result["checks"] = checks; result["failures"] = failures
            try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]).write(to: URL(fileURLWithPath: env["ASKER_OUT"]!))
        }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        AgentBriefing.folderOverride = library.appendingPathComponent("About You", isDirectory: true)
        SetupModel.folderOverride = library.appendingPathComponent("Setup", isDirectory: true)
        try? BetaNameDisclosure.acknowledge(AgentBriefing.systemFolder)
        var profile = UserProfile(); profile.preferredName = "Robin"; profile.shareIntroduction = true
        try AgentBriefing.save(profile); UserIdentity.invalidate()

        let keys: [UUID: String] = [IDs.marieID: "sk-or-v1-asker-dummy-marie", IDs.twinID: "sk-or-v1-asker-dummy-twin"]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeOpenRouter.self]
        let client = OpenRouterClient(session: URLSession(configuration: config), read: { id in
            guard let value = keys[id] else { throw nativeFailure("Enter this teammate’s OpenRouter key in Settings.") }; return value
        }, write: { _, _ in })
        var mates: [String: MateTransport] = [:]
        let environment = WorkspaceEnvironment(staging: true, library: library)
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in let mate = MateTransport(agent); mates[agent] = mate; return mate },
                                      environment: environment, workspaceSandbox: environment, sqlite: true)
        store.openRouter = client
        store.completionHandler = { _ in }; store.builderCompletionHandler = {}
        defer { store.shutdown(); store.persistenceQueue.sync {}; finish() }
        check(store.storageError == nil, "opens the disposable library (\(store.storageError ?? "no error"))")
        guard store.storageError == nil else { return }

        func waitFor(_ label: String, seconds: Double = 15, _ predicate: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while !predicate() {
                guard Date() < deadline else { print("TIMED OUT: " + label); return false }
                try? await Task.sleep(for: .milliseconds(10))
            }
            for _ in 0..<10 { await Task.yield(); try? await Task.sleep(for: .milliseconds(2)) }
            return true
        }
        func roomIdle(_ label: String) async -> Bool {
            await waitFor(label, seconds: 20) {
                !store.busy && !store.conversation.messages.contains { ["sending", "streaming", "queued", "waiting", "pending"].contains($0.state) }
            }
        }
        /// Seat IDs each OpenRouter request since `start` was for.
        func routerSeats(since start: Int) -> [String] {
            FakeOpenRouter.chats.dropFirst(start).map { raw in raw.range(of: #"openrouter-[0-9a-f-]{36}"#, options: .regularExpression).map { String(raw[$0]) } ?? "?" }
        }
        func question(_ id: UUID) -> Message? { store.conversation.messages.first { $0.id == id } }
        func opening(_ id: UUID) -> String { question(id).flatMap { m in m.ask.map { JasonAsks.opening(author: m.author, question: $0.question) } } ?? "?" }
        let note = AskAskers.note("Marie")
        /// The shared room, open and connected. A library reopens on the room it was left in;
        /// selecting it again changes nothing, so it is connected explicitly.
        func openRoom() async -> Bool {
            guard store.conversation.id == IDs.collab || store.selectConversation(IDs.collab, reconnect: true) else { return false }
            if !store.participants.allSatisfy({ store.seats[$0]?.state == "connected" }) { store.connect() }
            return store.conversation.id == IDs.collab
        }

        switch stage {
        case "seed":
            // The older room: both Maries are members, each from its own day, and "Marie" asked two
            // questions before Beta 15 (no teammate ID was recorded then). A question from Claude,
            // a name only Claude ever had, is there too.
            check(names[IDs.marie] == "Marie" && names[IDs.twin] == "Marie" && OpenRouterSeats.seat(IDs.marie)?.model == OpenRouterSeats.seat(IDs.twin)?.model,
                  "two OpenRouter teammates called Marie, same model, load as they are; nobody renamed")
            check(store.selectConversation(IDs.collab, reconnect: false), "the shared room opens")
            let earlier = store.conversation.messages.map(\.id)
            let day = 86_400.0, now = Date()
            store.conversation.openRouterMembers = [
                OpenRouterRoomMember(agent: IDs.marie, sharing: .fromNow, cutoff: now.addingTimeInterval(-9 * day), addedAt: now.addingTimeInterval(-9 * day), approved: nil, earlier: earlier),
                OpenRouterRoomMember(agent: IDs.twin, sharing: .fromNow, cutoff: now.addingTimeInterval(-4 * day), addedAt: now.addingTimeInterval(-4 * day), approved: nil, earlier: earlier),
            ]
            func older(_ id: UUID, _ author: String, _ question: String, _ choices: [String], ago: Double) -> Message {
                var m = Message(author: author, text: "An older question.", state: "completed", requestId: UUID().uuidString)
                m.id = id; m.createdAt = now.addingTimeInterval(-ago); m.ask = JasonAsk(question: question, choices: choices)
                return m
            }
            store.conversation.messages += [
                older(IDs.colorAsk, "Marie", "Which color?", ["Red", "Blue"], ago: 3 * day),
                older(IDs.sizeAsk, "Marie", "Which size?", ["Small", "Large"], ago: 3 * day - 60),
                older(IDs.claudeAsk, "Claude", "Which day?", ["Monday", "Friday"], ago: 2 * day),
            ]
            check(store.save(), "the older room is saved with both Maries and the three older questions")
            check(question(IDs.colorAsk)?.ask?.askerID == nil && question(IDs.claudeAsk)?.ask?.askerID == nil, "the older questions carry no teammate ID, as before Beta 15")

        case "one":
            check(store.preferences.sharedTeammateNames == ["marie"], "Silkwire remembers that 'marie' is shared (\(store.preferences.sharedTeammateNames ?? []))")
            check(await openRoom(), "the shared room opens")
            let team = store.participants
            check(team.contains(IDs.marie) && team.contains(IDs.twin) && team.contains("claude"), "both Maries and Claude are in the room (\(team.map { names[$0] ?? $0 }))")
            check(await waitFor("team connected") { team.allSatisfy { store.seats[$0]?.state == "connected" } },
                  "every seat is connected, so nothing below is held back by a connection (\(team.map { "\(names[$0] ?? $0)=\(store.seats[$0]?.state ?? "none")" }))")
            guard let color = question(IDs.colorAsk), let size = question(IDs.sizeAsk) else { check(false, "the older questions are in the room"); return }
            check(store.askerUnclear(color) && store.askerUnclear(size), "a question from 'Marie' is unclear: two teammates answer to that name")
            // Control: the room really sends. An ordinary message to one Marie reaches her, so the
            // "nothing sent" checks below can't pass because nothing could be sent.
            let controlStart = FakeOpenRouter.chats.count
            store.conversation.recipient = IDs.marie; store.setDraft("control-canary", for: IDs.collab); store.send()
            check(await roomIdle("control"), "control: an ordinary message is sent")
            check(routerSeats(since: controlStart) == [IDs.marie], "control: it reaches the one Marie it was sent to; the connection is live (\(routerSeats(since: controlStart)))")
            store.setDraft("", for: IDs.collab)

            // The answer buttons: the click Jason makes, then the wait any Undo would take.
            let routerStart = FakeOpenRouter.chats.count
            store.clickChoice(IDs.colorAsk, choice: "Blue", in: IDs.collab)
            try? await Task.sleep(for: .milliseconds(Int((QuestionClicks.undoSeconds + 1.5) * 1000)))
            check(FakeOpenRouter.chats.count == routerStart && store.answerRequest(for: IDs.colorAsk) == nil && !store.questionClicks.isPending(IDs.colorAsk),
                  "button: neither Marie receives anything, now or after the Undo time (\(routerSeats(since: routerStart)))")
            check(store.conversation.draft == opening(IDs.colorAsk) + "2. Blue" && store.conversation.draftAskID == IDs.colorAsk,
                  "button: the answer is kept as the draft, tied to its question (\(store.conversation.draft))")
            check(store.status == note && store.openRoomState.answerProblem == note, "button: the plain note says Silkwire can't tell which teammate asked (\(store.status))")
            check(question(IDs.colorAsk)?.ask?.isOpen == true && !store.conversation.messages.contains { $0.answersAsk == IDs.colorAsk }, "button: the question stays open; no answer line in the room")
            let choices = store.draftAnswerChoices
            check(Set(choices.map(\.agent)) == [IDs.marie, IDs.twin] && Set(choices.map(\.label)).count == 2 && choices.allSatisfy { $0.label.contains("OpenRouter") && $0.label.contains("added") },
                  "the choice offers both Maries, each named apart by provider, model and when added (\(choices.map(\.label)))")
            // The store's own answer call (a committed click, the answer chip): the same refusal.
            store.answerAsk(IDs.colorAsk, with: "Red")
            check(FakeOpenRouter.chats.count == routerStart && store.answerRequest(for: IDs.colorAsk) == nil, "a direct answer call sends nothing either")
            // Send pressed on the kept draft: still nothing; the draft stays.
            let kept = store.conversation.draft
            check(!store.canSend, "Send is unavailable for the kept answer")
            store.send()
            check(FakeOpenRouter.chats.count == routerStart && store.conversation.draft == kept && store.status == note, "Send on the kept answer sends nothing; the draft stays")
            store.setDraft("", for: IDs.collab)

            // The typed answer: Write an answer, words, Send.
            store.answerAskInOwnWords(IDs.sizeAsk)
            store.setDraft(opening(IDs.sizeAsk) + "Medium, please.", for: IDs.collab)
            check(store.draftAnswerAuthor == "Marie" && store.status == note, "typed: Write an answer opens the draft with the plain note")
            store.send()
            try? await Task.sleep(for: .milliseconds(800))
            check(FakeOpenRouter.chats.count == routerStart && store.conversation.draft == opening(IDs.sizeAsk) + "Medium, please." && question(IDs.sizeAsk)?.ask?.isOpen == true,
                  "typed: Send sends to neither Marie; the words stay as the draft; the question stays open (\(routerSeats(since: routerStart)))")
            check(!store.conversation.messages.contains { $0.author == ReplyScroll.userAuthor && $0.text.contains("Medium, please.") }, "typed: nothing from Jason reaches the room")
            check((mates["claude"]?.prompts ?? []).allSatisfy { !$0.contains("Medium, please.") && !$0.contains("2. Blue") }, "and nobody else got it as an ordinary message")
            store.setDraft("", for: IDs.collab)

            // The note, as drawn under the composer.
            store.answerAskInOwnWords(IDs.colorAsk)
            let shown = renderNotice(store, author: "Marie")
            result["noticeRead"] = shown
            check(shown.contains("can't tell which teammate") && shown.contains("Send only to Marie"), "drawn: the note and a 'Send only to' choice for each Marie (read: \(shown.prefix(300)))")
            store.setDraft("", for: IDs.collab)

            // Rename one Marie (unique name, through her Settings sheet).
            let sheet = OpenRouterSetupModel(store: store, existing: store.openRouterSeat(IDs.twin))
            sheet.name = "Maren"
            check(sheet.save(createRoom: false) && names[IDs.twin] == "Maren" && names[IDs.marie] == "Marie", "one Marie is renamed Maren; the other keeps Marie")
            check(store.askerUnclear(question(IDs.colorAsk)!), "after the rename, the older question is still unclear (in this process)")

        case "two":
            check(names[IDs.twin] == "Maren" && names[IDs.marie] == "Marie" && store.preferences.sharedTeammateNames == ["marie"],
                  "restart: Maren and Marie as saved; 'marie' is still remembered as shared")
            check(await openRoom(), "the shared room opens")
            let team = store.participants
            check(await waitFor("team connected") { team.allSatisfy { store.seats[$0]?.state == "connected" } }, "every seat is connected")
            guard let color = question(IDs.colorAsk), question(IDs.sizeAsk) != nil else { check(false, "the older questions are still there, open"); return }
            check(color.ask?.isOpen == true && store.askerUnclear(color), "the older question from 'Marie' is still unclear after the rename and a restart")

            let routerStart = FakeOpenRouter.chats.count
            store.clickChoice(IDs.colorAsk, choice: "Blue", in: IDs.collab)
            try? await Task.sleep(for: .milliseconds(Int((QuestionClicks.undoSeconds + 1.5) * 1000)))
            check(FakeOpenRouter.chats.count == routerStart && store.answerRequest(for: IDs.colorAsk) == nil, "after the rename, button: nothing sent to Marie or Maren")
            check(store.conversation.draft == opening(IDs.colorAsk) + "2. Blue" && store.status == note, "after the rename, button: kept as the draft with the note")
            store.setDraft("", for: IDs.collab)
            store.answerAskInOwnWords(IDs.sizeAsk)
            store.setDraft(opening(IDs.sizeAsk) + "Large.", for: IDs.collab)
            store.send()
            try? await Task.sleep(for: .milliseconds(800))
            check(FakeOpenRouter.chats.count == routerStart && store.conversation.draft == opening(IDs.sizeAsk) + "Large." && store.status == note,
                  "after the rename, typed: nothing sent; the words stay as the draft")
            // Jason's choice: only that teammate receives the answer.
            let choices = store.draftAnswerChoices
            check(choices.map(\.agent).sorted() == [IDs.marie, IDs.twin].sorted() && choices.first { $0.agent == IDs.twin }?.label.hasPrefix("Maren") == true,
                  "the choice still offers both, now named Marie and Maren (\(choices.map(\.label)))")
            let claudeBefore = mates["claude"]?.prompts.count ?? 0
            store.sendAnswer(to: IDs.marie, in: IDs.collab)
            check(await roomIdle("chosen answer"), "the chosen answer is delivered")
            let sent = routerSeats(since: routerStart)
            check(sent == [IDs.marie] && FakeOpenRouter.chats.last?.contains("Large.") == true, "only the chosen Marie receives it; Maren gets nothing (\(sent))")
            check((mates["claude"]?.prompts.count ?? 0) == claudeBefore, "nobody else receives it")
            check(question(IDs.sizeAsk)?.ask?.isOpen == false && store.conversation.messages.contains { $0.answersAsk == IDs.sizeAsk && $0.author == ReplyScroll.userAuthor },
                  "the question closes, answered by Jason's message tied to it")
            store.setDraft("", for: IDs.collab)

            // Questions from names only one teammate ever had route exactly as before.
            let claudeStart = mates["claude"]?.prompts.count ?? 0, routerBefore = FakeOpenRouter.chats.count
            store.answerAsk(IDs.claudeAsk, with: "Friday")
            check(await roomIdle("older Claude answer"), "an older question from Claude (no teammate ID): answered")
            check(mates["claude"]?.prompts.count == claudeStart + 1 && mates["claude"]?.prompts.last?.contains("2. Friday") == true && FakeOpenRouter.chats.count == routerBefore,
                  "it reaches Claude only, as before")
            mates["claude"]?.answer = "One more.\n<<ASK_JASON {\"question\":\"Which time?\",\"choices\":[\"Noon\",\"Dusk\"]}>>"
            store.conversation.recipient = "claude"; store.setDraft("ask-canary", for: IDs.collab); store.send()
            check(await roomIdle("Claude asked"), "Claude asks a new question")
            mates["claude"]?.answer = "claude-reply-canary"
            let fresh = store.conversation.messages.last { $0.ask?.isOpen == true && $0.author == names["claude"] }
            check(fresh?.ask?.askerID == "claude", "a new question records its asker's teammate ID (\(fresh?.ask?.askerID ?? "none"))")
            if let fresh {
                let start = mates["claude"]?.prompts.count ?? 0
                store.clickChoice(fresh.id, choice: "Dusk", in: IDs.collab)
                check(await waitFor("click committed", seconds: QuestionClicks.undoSeconds + 5) { store.answerRequest(for: fresh.id) != nil || mates["claude"]?.prompts.count == start + 1 }, "the button starts the answer after its Undo, as before")
                check(await roomIdle("new Claude answer"), "answered")
                check(mates["claude"]?.prompts.count == start + 1 && mates["claude"]?.prompts.last?.contains("2. Dusk") == true && FakeOpenRouter.chats.count == routerBefore,
                      "it reaches Claude only, as before")
            }
            // A question known by teammate ID routes by that ID, whatever the name now reads.
            var stamped = Message(author: "Marie", text: "Asked as Marie.", state: "completed", requestId: UUID().uuidString)
            stamped.ask = JasonAsk(question: "Which hour?", choices: ["Nine", "Ten"], askerID: IDs.marie)
            store.conversation.messages.append(stamped)
            check(!store.askerUnclear(stamped), "a question with its asker's teammate ID is never unclear, though 'Marie' is shared")
            let routerID = FakeOpenRouter.chats.count
            store.answerAsk(stamped.id, with: "Ten")
            check(await roomIdle("ID answer"), "answered")
            check(routerSeats(since: routerID) == [IDs.marie], "it reaches that teammate by ID only (\(routerSeats(since: routerID)))")
        default:
            check(false, "unknown stage \(stage)")
        }
    }

    /// The composer's answer notice for this room, drawn offscreen and read back.
    @MainActor static func renderNotice(_ store: ConversationStore, author: String) -> String {
        let state = store.openRoomState
        let view = NSHostingView(rootView: DraftAnswerNotice(author: author, problem: state.answerProblem, choices: state.answerChoices)
            .padding(16).frame(width: 640, alignment: .leading).background(Color(nsColor: .windowBackgroundColor)))
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 220)
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 640, height: 220), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view; window.orderBack(nil)
        for _ in 0..<6 { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        view.layoutSubtreeIfNeeded(); view.display()
        var read = ""
        if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            if let shots = ProcessInfo.processInfo.environment["SILKWIRE_TEAMMATE_NAMES_SHOTS"], let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: shots).appendingPathComponent("05-answer-kept-choose-teammate.png"))
            }
            if let image = rep.cgImage {
                let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
                try? VNImageRequestHandler(cgImage: image).perform([request])
                read = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
            }
        }
        window.contentView = nil; window.orderOut(nil)
        return read
    }

    // MARK: New processes on the same library (as TeammateNamesShotsTests)

    static func makeReopenRoot(_ base: URL) throws -> (root: URL, token: String) {
        let files = FileManager.default, root = base.appendingPathComponent("reopen"), token = UUID().uuidString
        for place in [root, root.appendingPathComponent("Home"), root.appendingPathComponent("tmp")] {
            try files.createDirectory(at: place, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        guard files.createFile(atPath: root.appendingPathComponent(TestIsolation.markerName).path, contents: Data(TestIsolation.marker(token: token).utf8), attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        return (root, token)
    }
    @MainActor static func runChild(_ stage: String, library: URL, reopen: (root: URL, token: String)) throws -> (status: Int32, result: [String: Any]) {
        let files = FileManager.default
        let childRoot = reopen.root
        let token = UUID().uuidString
        try Data(TestIsolation.marker(token: token).utf8).write(to: childRoot.appendingPathComponent(TestIsolation.markerName))
        let out = childRoot.appendingPathComponent("tmp/child-\(stage).json")
        let allowed: Set<String> = [TestIsolation.markerName, "Home", "tmp"]
        for entry in (try files.contentsOfDirectory(atPath: childRoot.path)) where !allowed.contains(entry) {
            try files.moveItem(at: childRoot.appendingPathComponent(entry), to: childRoot.appendingPathComponent("tmp/left-before-\(stage)-" + entry))
        }
        var environment = ProcessInfo.processInfo.environment
        environment["ASKER_STAGE"] = stage
        environment["ASKER_LIBRARY"] = library.path
        environment["ASKER_OUT"] = out.path
        if environment["SILKWIRE_ISOLATED_ROOT"] != nil {
            environment["SILKWIRE_ISOLATED_ROOT"] = childRoot.path; environment["SILKWIRE_ISOLATED_TOKEN"] = token
            environment["HOME"] = childRoot.appendingPathComponent("Home").path; environment["CFFIXED_USER_HOME"] = environment["HOME"]
            environment["TMPDIR"] = childRoot.appendingPathComponent("tmp").path + "/"; environment["SILKWIRE_DEV_DATA"] = childRoot.appendingPathComponent("Library").path
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
        process.environment = environment
        let pipe = Pipe(); process.standardOutput = pipe; process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        print("---- child \(stage) (pid \(process.processIdentifier)) ----\n" + String(decoding: output, as: UTF8.self) + "---- end child \(stage), exit \(process.terminationStatus) ----")
        let result = (try? Data(contentsOf: out)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        return (process.terminationStatus, result)
    }
}
