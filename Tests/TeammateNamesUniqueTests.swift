import Darwin
import Foundation
import SwiftUI
import Vision

// teammate-names-1, round 2 (Beta 15): one name check for every teammate in the library,
// whatever the provider, enforced where the name is saved. Silkwire still places an incoming
// reply and routes an answer to its asker by display name, so two teammates may never share one.
//
// Disposable data only: a copy of the reviewed 0c8efa2 fixture library (Marie, an OpenRouter
// teammate, and a shared Collaboration room). A fake OpenRouter answers in process; the other
// teammates are synthetic transports; keys are dummies in memory. Nothing live, no Keychain.

private final class FakeOpenRouter: URLProtocol {
    static let lock = NSLock()
    nonisolated(unsafe) static var bodies: [Data] = []
    nonisolated(unsafe) static var replies: [String] = []
    static var chats: [Data] { lock.lock(); defer { lock.unlock() }; return bodies }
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
            Self.bodies.append(body)
            // Each request says which seat's system line it carried, so a reply can be traced.
            let raw = String(decoding: body, as: UTF8.self)
            if let range = raw.range(of: #"openrouter-[0-9a-f-]{36}"#, options: .regularExpression) { text = "router-reply-from-" + raw[range].suffix(6) }
            if !Self.replies.isEmpty { text = Self.replies.removeFirst() }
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

@main struct TeammateNamesUniqueTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        var notes: [String] = []
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        func note(_ text: String) { notes.append(text); print("NOTE " + text) }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let fm = FileManager.default
        let temporary = realpath(SilkwireTemporary.directory.path, nil).map { p in defer { free(p) }; return String(cString: p) } ?? SilkwireTemporary.directory.path
        let root = URL(fileURLWithPath: temporary, isDirectory: true).appendingPathComponent("teammate-names-unique-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let fixture = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("Tests/Fixtures/openrouter-0c8efa2-library")
        let library = root.appendingPathComponent("library", isDirectory: true)
        try fm.copyItem(at: fixture, to: library)

        // The person is Robin (shared), so their name is one of the reserved ones.
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true)
        defer { AgentBriefing.folderOverride = nil }
        try? BetaNameDisclosure.acknowledge(AgentBriefing.systemFolder)
        var profile = UserProfile(); profile.preferredName = "Robin"; profile.shareIntroduction = true
        try AgentBriefing.save(profile); UserIdentity.invalidate()

        let marieID = UUID(uuidString: "65B9B717-ABB4-4840-BF8E-B59EB7801FF6")!
        let marie = "openrouter-65b9b717-abb4-4840-bf8e-b59eb7801ff6"
        let collab = UUID(uuidString: "7D58D687-26B0-499A-A059-68186BC33761")!
        var keys: [UUID: String] = [marieID: "sk-or-v1-names-unique-dummy-" + UUID().uuidString]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeOpenRouter.self]
        let client = OpenRouterClient(session: URLSession(configuration: config), read: { id in
            guard let value = keys[id] else { throw nativeFailure("Enter this teammate’s OpenRouter key in Settings.") }; return value
        }, write: { keys[$0] = $1 })
        var mates: [String: MateTransport] = [:]
        func open(_ directory: URL) -> ConversationStore {
            let env = WorkspaceEnvironment(staging: true, library: directory)
            let made = ConversationStore(directory: directory, transportFactory: { agent, _ in let mate = MateTransport(agent); mates[agent] = mate; return mate },
                                         environment: env, workspaceSandbox: env, sqlite: true)
            made.openRouter = client
            made.completionHandler = { _ in }; made.builderCompletionHandler = {}
            return made
        }
        var store = open(library)
        guard store.storageError == nil else { throw nativeFailure("Fixture library startup: " + (store.storageError ?? "")) }
        check(UserIdentity.name == "Robin" && store.openRouterSeat(marie)?.name == "Marie", "disposable library: the person is Robin; Marie is an OpenRouter teammate")

        func waitFor(_ label: String, seconds: Int = 15, _ predicate: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
            while !predicate() {
                guard ContinuousClock.now < deadline else { print("TIMED OUT: " + label); return false }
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
        func say(_ text: String, to recipient: String) {
            store.conversation.recipient = recipient
            store.setDraft(text, for: store.conversation.id)
            store.send()
        }
        func encoded<T: Encodable>(_ value: T) -> [String: Any] { (try? nativeEncoded(value)) ?? [:] }
        func json(_ value: Any) -> String { (try? nativeJSON(value)) ?? "?" }
        func rooms(titles: Bool = true) -> [String] {
            (store.conversations.filter { $0.id != store.conversation.id } + [store.conversation]).map { room in
                var all = encoded(room); if !titles { all["title"] = nil }
                return json(all)
            }.sorted()
        }
        /// Everything Silkwire keeps, for "nothing saved" after a refusal.
        func everything() -> String { json(encoded(store.preferences)) + "|" + rooms().joined(separator: "|") + "|" + json(RemoteOpenClawCatalog.records.map(\.name)) + "|" + keys.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ",") }
        /// Everything but names: chats, permissions, routing, models, jobs and accounts.
        func allButNames() -> String {
            var prefs = encoded(store.preferences)
            for key in ["seatNames", "grok", "openRouterSeats", "localOpenClawDisplayName", "localOpenClawAuthorAliases"] { prefs[key] = nil }
            var grok = encoded(store.preferences.grok); grok["name"] = nil; grok["authorAliases"] = nil; grok["created"] = nil
            let seats = (store.preferences.openRouterSeats ?? []).filter { $0.id == marieID }.map { "\($0.id) \($0.job) \($0.model) \($0.inputs.map { json(encoded($0)) } ?? "-")" }
            return json(prefs) + "|" + json(grok) + "|" + seats.joined(separator: ",") + "|" + rooms(titles: false).joined(separator: "|") + "|" + (keys[marieID] ?? "?")
        }
        func routerSheet(_ name: String, existing: OpenRouterSeat? = nil) -> OpenRouterSetupModel {
            let sheet = OpenRouterSetupModel(store: store, existing: existing)
            if existing == nil { sheet.key = "sk-or-v1-names-unique-dummy-" + UUID().uuidString; sheet.selected = "openai/gpt-5" }
            sheet.name = name; sheet.job = existing?.job ?? "Answers questions."
            return sheet
        }

        // ================= Unique names save, for every provider =================
        let before = allButNames()
        let roomTitlesBefore = Dictionary(uniqueKeysWithValues: (store.conversations.filter { $0.id != store.conversation.id } + [store.conversation]).map { ($0.id, $0.title) })
        let lioraSheet = routerSheet("  Liora ")
        check(lioraSheet.save(createRoom: false) && lioraSheet.nameProblem.isEmpty, "Settings › Add teammate (OpenRouter's sheet): a new teammate 'Liora' saves")
        guard let liora = store.preferences.openRouterSeats?.first(where: { $0.name == "Liora" }) else { throw nativeFailure("Liora was not saved.") }
        check(liora.name == "Liora" && keys[liora.id] != nil, "saved trimmed, as 'Liora', with her own key")
        check(store.renameTeammate("claude", to: "Steve") && names["claude"] == "Steve", "Claude: 'Steve' saves")
        check(store.createGrokTeammate(name: "Ace") && names["grok"] == "Ace", "Grok: 'Ace' saves")
        check(store.setLocalOpenClawDisplayName("Evie") && names["eve"] == "Evie", "the local OpenClaw teammate: 'Evie' saves")
        let marieSheet = routerSheet("Marigold", existing: store.openRouterSeat(marie))
        check(marieSheet.save(createRoom: false) && store.openRouterSeat(marie)?.name == "Marigold" && store.openRouterSeat(marie)?.authorAliases == ["Marie"],
              "Settings › Marie's sheet: 'Marigold' saves; 'Marie' stays her earlier name")
        let hedy = RemoteOpenClawConnection(name: "Hedy", host: "", user: "", localPort: 0, privateKeyPath: "", knownHostsPath: "", personalEndpoint: "wss://hedy.synthetic.ts.net/")
        do { try RemoteOpenClawCatalog.add(hedy, to: library); check(names[hedy.agent] == "Hedy", "a remote teammate: 'Hedy' saves") }
        catch { check(false, "a remote teammate: 'Hedy' saves (\(error.localizedDescription))") }
        let after = allButNames()
        check(after == before, "unique names change only names: chats, members, recipients, messages, permissions, routing, models, jobs and Marie's key identical")
        if after != before { print("BEFORE " + before.prefix(3000)); print("AFTER  " + after.prefix(3000)) }
        let retitled = (store.conversations.filter { $0.id != store.conversation.id } + [store.conversation]).filter { roomTitlesBefore[$0.id] != $0.title }.map { "\(roomTitlesBefore[$0.id] ?? "?") → \($0.title)" }
        check(retitled.allSatisfy { $0.hasSuffix("· one on one") }, "titles: only Silkwire's own one-on-one titles follow a rename, as Settings always did (\(retitled))")
        check(TeammateAuthors.agent(for: "Marie") == marie && TeammateAuthors.label("Marie") == "Marigold", "Marie's older room messages stay hers and read as Marigold")

        // ================= Refused: every name, every save path =================
        // Each path, the seat it saves for, and what it reports. A name that is the path's own
        // (its current or earlier name) isn't a collision for it, so those pairs are skipped.
        let refusals: [(name: String, expected: ConversationStore.SeatNameCheck)] = [
            ("Liora", .inUse), ("liora ", .inUse), (" LIORA", .inUse), ("hedy", .inUse), ("evie", .inUse), ("ACE", .inUse), ("marigold", .inUse),
            ("Robin", .yours), (" robin ", .yours),
            ("Silkwire", .silkwire), ("silkwire ", .silkwire), ("Builder", .silkwire), ("builder", .silkwire),
            ("Marie", .usedBefore), ("claude", .usedBefore), ("Grok", .usedBefore), ("Eve", .usedBefore),
        ]
        var nextGhost = UUID()
        let paths: [(label: String, seat: String, run: (String) -> (saved: Bool, reason: String?))] = [
            ("Settings › Claude's name", "claude", { n in let ok = store.renameTeammate("claude", to: n); return (ok, ok ? nil : store.nameRefusal(n, for: "claude")) }),
            ("Settings › Grok's name", "grok", { n in let ok = store.renameGrokTeammate(n); return (ok, ok ? nil : store.nameRefusal(n, for: "grok")) }),
            ("the local OpenClaw name", "eve", { n in (store.setLocalOpenClawDisplayName(n), ConversationStore.checkSeatName(n, for: "eve").problem) }),
            ("Settings › Add teammate (OpenRouter sheet)", "openrouter-new", { n in let s = routerSheet(n); let ok = s.save(createRoom: false); return (ok, s.nameProblem) }),
            ("Settings › Liora's sheet (rename)", liora.agent, { n in let s = routerSheet(n, existing: store.openRouterSeat(liora.agent)); let ok = s.save(createRoom: false); return (ok, s.nameProblem) }),
            ("setup's card for a new OpenRouter teammate", "openrouter-new", { n in (false, SetupNames.verdict(n, agent: "openrouter", fallback: "OpenRouter", others: [:]).problem) }),
            ("setup's card for Claude", "claude", { n in (false, SetupNames.verdict(n, agent: "claude", fallback: "Claude", others: [:]).problem) }),
            ("setup applying a name to Liora", liora.agent, { n in (store.applySetupName(n, to: liora.agent), ConversationStore.checkSeatName(n, for: liora.agent).problem) }),
            ("direct save of a new OpenRouter teammate (no field)", "openrouter-new", { n in
                nextGhost = UUID()
                do { try store.saveOpenRouterSeat(OpenRouterSeat(id: nextGhost, name: n, job: "Answers questions.", model: "openai/gpt-5"), createRoom: false); return (true, nil) }
                catch { return (false, error.localizedDescription) } }),
            ("direct save renaming Liora (no field)", liora.agent, { n in
                var seat = store.openRouterSeat(liora.agent)!; seat.name = n
                do { try store.saveOpenRouterSeat(seat, createRoom: false); return (true, nil) } catch { return (false, error.localizedDescription) } }),
            ("direct OpenRouter setup save with a key (no field)", "openrouter-new", { n in
                do { try store.saveOpenRouterSetup(OpenRouterSeat(name: n, job: "Answers questions.", model: "openai/gpt-5"), replacementKey: "sk-or-v1-names-unique-dummy-ghost", createRoom: false); return (true, nil) }
                catch { return (false, error.localizedDescription) } }),
            ("a remote teammate's record (no field)", "remote-new", { n in
                do { try RemoteOpenClawCatalog.add(RemoteOpenClawConnection(name: n, host: "", user: "", localPort: 0, privateKeyPath: "", knownHostsPath: "", personalEndpoint: "wss://ghost.synthetic.ts.net/"), to: library); return (true, nil) }
                catch { return (false, error.localizedDescription) } }),
        ]
        let own: [String: Set<String>] = ["claude": ["claude"], "grok": ["ace", "grok"], "eve": ["evie", "eve"], liora.agent: ["liora"]]
        for path in paths {
            var wrong: [String] = [], tried = 0
            for (name, expected) in refusals {
                let trimmed = name.trimmingCharacters(in: .whitespaces).lowercased()
                if own[path.seat]?.contains(trimmed) == true { continue }
                if path.seat == "eve", expected == .usedBefore, trimmed == "eve" { continue }
                tried += 1
                let state = everything()
                let result = path.run(name)
                if result.saved || result.reason != expected.problem || everything() != state { wrong.append("\(name): saved \(result.saved), reason \(result.reason ?? "none")") }
            }
            check(wrong.isEmpty && tried >= 13, "\(path.label): \(tried) names refused, each with its plain reason, nothing saved\(wrong.isEmpty ? "" : " — " + wrong.joined(separator: "; "))")
        }
        check(keys.count == 2 && store.preferences.openRouterSeats?.count == 2 && RemoteOpenClawCatalog.records.count == 1, "after every refusal: still two OpenRouter teammates, two keys, one remote record")
        check(ConversationStore.checkSeatName("Li\nora", for: "openrouter-new") == .lineBreak && ConversationStore.checkSeatName(String(repeating: "x", count: 41), for: "openrouter-new") == .tooLong
              && ConversationStore.checkSeatName(String(repeating: "x", count: 40), for: "openrouter-new") == .ok(String(repeating: "x", count: 40)),
              "OpenRouter gets the same line-break and 1–40 character rules (40 fits, 41 doesn't)")
        let lineBreakSheet = routerSheet("Li\nora")
        check(!lineBreakSheet.save(createRoom: false) && lineBreakSheet.nameProblem == ConversationStore.SeatNameCheck.lineBreak.problem, "OpenRouter's sheet: a pasted line break is refused on the field")
        let longSheet = routerSheet(String(repeating: "x", count: 41))
        check(!longSheet.save(createRoom: false) && longSheet.nameProblem == ConversationStore.SeatNameCheck.tooLong.problem, "OpenRouter's sheet: 41 characters refused (was 80)")

        // The reason on the field, as drawn: OpenRouter's sheet, offscreen, read back.
        do {
            let sheet = routerSheet("liora ")
            _ = sheet.save(createRoom: false)
            let view = NSHostingView(rootView: OpenRouterSetupView(store: store, model: sheet, createRoom: false, done: {}))
            view.frame = NSRect(x: 0, y: 0, width: 480, height: 560)
            let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 480, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = view; window.orderBack(nil)
            for _ in 0..<6 { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
            view.layoutSubtreeIfNeeded(); view.display()
            var read = ""
            if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                if let shots = ProcessInfo.processInfo.environment["SILKWIRE_TEAMMATE_NAMES_SHOTS"], let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: shots).appendingPathComponent("04-openrouter-sheet-name-refused.png"))
                }
                if let image = rep.cgImage {
                    let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate; request.usesLanguageCorrection = false
                    try? VNImageRequestHandler(cgImage: image).perform([request])
                    read = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                }
            }
            window.contentView = nil; window.orderOut(nil)
            check(read.contains("Another teammate is already called that"), "the sheet shows the plain reason under the name field (read: \(read.prefix(400)))")
        }

        // ================= A room member can't take another member's name; routing holds =================
        check(store.selectConversation(collab, reconnect: true), "the shared room opens")
        let builtIn = store.participants
        check(await waitFor("team connected") { builtIn.allSatisfy { store.seats[$0]?.state == "connected" } }, "the room's team is connected (\(builtIn.map { "\($0)=\(store.seats[$0]?.state ?? "none")" }))")
        try store.setOpenRouterRoomMember(marie, included: true, sharing: .fromNow)
        let memberTemplate = encoded(store.conversation.openRouterMembers?.first { $0.agent == marie })
        let team = store.participants
        check(team.contains("claude") && team.contains(marie), "Steve (Claude) and Marigold (OpenRouter) are both members (\(team.map { names[$0] ?? $0 }))")
        check(await waitFor("Marigold connected") { store.seats[marie]?.state == "connected" }, "Marigold's seat in the room is connected (\(store.seats[marie]?.state ?? "none"))")
        let roomBefore = everything()
        let steveRefused = store.renameTeammate("claude", to: "marigold")
        check(!steveRefused && store.nameRefusal("marigold", for: "claude") == ConversationStore.SeatNameCheck.inUse.problem, "renaming Steve to another member's name 'marigold' is refused with its reason")
        let marigoldSheet = routerSheet("STEVE", existing: store.openRouterSeat(marie))
        check(!marigoldSheet.save(createRoom: false) && marigoldSheet.nameProblem == ConversationStore.SeatNameCheck.inUse.problem, "renaming Marigold to 'STEVE' is refused on her sheet's name field")
        check(!store.applySetupName("Steve", to: marie), "and through setup's apply")
        let other = team.first { !["claude", marie].contains($0) }
        if let other { check(!store.renameTeammate(other == "codex" ? "codex" : "claude", to: other == "codex" ? "Steve" : names[other]!), "a third member can't take Steve's name either") }
        check(everything() == roomBefore && names["claude"] == "Steve" && names[marie] == "Marigold", "nothing saved: Steve and Marigold keep their names")

        // Replies: one message to both; each reply lands under its own teammate.
        do {
            let start = FakeOpenRouter.chats.count
            say("route-both-canary", to: "claude," + marie)
            check(await roomIdle("both replied"), "both replied")
            let request = store.conversation.messages.last { $0.author == ReplyScroll.userAuthor && $0.text == "route-both-canary" }?.requestId
            let replies = store.conversation.messages.filter { $0.requestId == request && $0.author != ReplyScroll.userAuthor }
            let steve = replies.filter { $0.author == "Steve" }, marigold = replies.filter { $0.author == "Marigold" }
            check(steve.count == 1 && steve.first?.text == "claude-reply-canary" && steve.first?.state == "completed", "Steve's reply lands once, under Steve, with Claude's words (\(steve.map(\.text)))")
            check(marigold.count == 1 && marigold.first?.text == "router-reply-from-" + String(marie.suffix(6)) && marigold.first?.state == "completed",
                  "Marigold's reply lands once, under Marigold, with her own words (\(marigold.map(\.text)))")
            check(steve.first.flatMap { TeammateAuthors.agent(for: $0.author) } == "claude" && marigold.first.flatMap { TeammateAuthors.agent(for: $0.author) } == marie && FakeOpenRouter.chats.count == start + 1,
                  "each reply maps back to its own seat; one OpenRouter request")
        }
        // Answers: Steve asks; the answer goes to Steve only. Then Steve is renamed (unique), and
        // an answer to the question he asked under his old name still reaches him.
        do {
            mates["claude"]?.answer = "Which one?\n<<ASK_JASON {\"question\":\"Which color?\",\"choices\":[\"Red\",\"Blue\"]}>>"
            say("ask-canary", to: "claude")
            check(await roomIdle("Steve asked"), "Steve asked")
            mates["claude"]?.answer = "claude-reply-canary"
            let asks = store.conversation.messages.filter { $0.ask?.isOpen == true }
            check(asks.count == 1 && asks.first?.author == "Steve", "Steve's question is open in the room, under Steve (\(asks.map(\.author)))")
            let routerStart = FakeOpenRouter.chats.count, claudeStart = mates["claude"]?.prompts.count ?? 0
            if let ask = asks.first {
                store.answerAsk(ask.id, with: "Blue")
                check(await roomIdle("answer 1"), "answer sent")
                check(mates["claude"]?.prompts.count == claudeStart + 1 && mates["claude"]?.prompts.last?.contains("2. Blue") == true && FakeOpenRouter.chats.count == routerStart,
                      "the answer '2. Blue' reaches Steve only (Marigold: no request)")
            }
            mates["claude"]?.answer = "Again?\n<<ASK_JASON {\"question\":\"Which size?\",\"choices\":[\"Small\",\"Large\"]}>>"
            say("ask-again-canary", to: "claude")
            _ = await roomIdle("Steve asked again")
            mates["claude"]?.answer = "claude-reply-canary"
            let second = store.conversation.messages.last { $0.ask?.isOpen == true }
            check(store.renameTeammate("claude", to: "Sterling") && names["claude"] == "Sterling", "while idle, Steve is renamed to a unique name: Sterling")
            check(second?.author == "Steve" && TeammateAuthors.agent(for: "Steve") == "claude" && TeammateAuthors.label("Steve") == "Sterling", "his question, asked as Steve, still maps to him and reads as Sterling")
            let start2 = mates["claude"]?.prompts.count ?? 0, routerStart2 = FakeOpenRouter.chats.count
            if let second {
                store.answerAsk(second.id, with: "Large")
                check(await roomIdle("answer 2"), "answer sent after the rename")
                check(mates["claude"]?.prompts.count == start2 + 1 && mates["claude"]?.prompts.last?.contains("2. Large") == true && FakeOpenRouter.chats.count == routerStart2,
                      "after the rename, the answer still reaches him only")
            }
            check(ConversationStore.checkSeatName("Steve", for: marie) == .usedBefore, "and 'Steve' is now his earlier name: nobody else may take it")
            say("route-after-canary", to: "claude," + marie)
            _ = await roomIdle("both replied after")
            let request = store.conversation.messages.last { $0.text == "route-after-canary" }?.requestId
            let replies = store.conversation.messages.filter { $0.requestId == request && $0.author != ReplyScroll.userAuthor }
            check(replies.map(\.author).sorted() == ["Marigold", "Sterling"] && replies.allSatisfy { $0.state == "completed" }, "afterwards, replies still land one each, under Sterling and Marigold (\(replies.map(\.author)))")
        }
        check(ConversationStore.duplicateTeammateNames().isEmpty, "this library has no duplicate names")
        store.shutdown(); store.persistenceQueue.sync {}

        // ================= An older library that already has two teammates with one name =================
        // Written directly into a second copy of the fixture, before it is opened: Marie, and a
        // second OpenRouter teammate also called "Marie" (the store itself can't make one now).
        let older = root.appendingPathComponent("older-library", isDirectory: true)
        try fm.copyItem(at: fixture, to: older)
        let twinID = UUID(uuidString: "0D0D0D0D-0000-4000-8000-00000000BEEF")!, twin = "openrouter-0d0d0d0d-0000-4000-8000-00000000beef"
        do {
            let database = try LibraryDatabase(url: LibraryLayout.singleDatabaseURL(older.appendingPathComponent("SQLite Library", isDirectory: true)))
            guard var saved = try database.meta("workspace") as? [String: Any], var prefs = saved["preferences"] as? [String: Any],
                  var seats = prefs["openRouterSeats"] as? [[String: Any]], var copy = seats.first else { throw nativeFailure("No OpenRouter teammate in the fixture's settings.") }
            copy["id"] = twinID.uuidString; copy["name"] = "Marie"; copy["job"] = "twin-job-canary"; seats.append(copy)
            prefs["openRouterSeats"] = seats; saved["preferences"] = prefs
            try database.setMeta("workspace", saved)
            // Both already members of the shared room, as an older library could hold them.
            for row in try database.rows("SELECT id, body FROM conversations") where (row[0] as? String)?.caseInsensitiveCompare(collab.uuidString) == .orderedSame {
                guard let text = row[1] as? String, var body = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { continue }
                var first = memberTemplate, second = memberTemplate
                first["agent"] = marie; second["agent"] = twin
                body["openRouterMembers"] = [first, second]
                try database.run("UPDATE conversations SET body = ? WHERE id = ?", [String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self), row[0]])
            }
        }
        keys[twinID] = "sk-or-v1-names-unique-dummy-twin"
        RemoteOpenClawCatalog.records = []
        store = open(older)
        check(store.storageError == nil, "the older library opens (\(store.storageError ?? "no error"))")
        let dupes = ConversationStore.duplicateTeammateNames()
        check(dupes == [[marie, twin].sorted()] && store.openRouterSeat(marie)?.name == "Marie" && store.openRouterSeat(twin)?.name == "Marie",
              "found and reported, nobody renamed: \(dupes)")
        note("Older library, two OpenRouter teammates both 'Marie': duplicateTeammateNames() = \(dupes).")
        let mapped = TeammateAuthors.agent(for: "Marie")
        note("TeammateAuthors.agent(for: \"Marie\") in this process = \(mapped == marie ? "the original Marie" : mapped == twin ? "the twin" : mapped ?? "nil") (names.first over a Dictionary: order is per process).")
        check(store.selectConversation(collab, reconnect: true), "older library: the shared room opens")
        check(store.participants.contains(marie) && store.participants.contains(twin), "older library: both teammates called Marie are members of the shared room, as written")
        let connected = await waitFor("older team connected") { store.participants.allSatisfy { store.seats[$0]?.state == "connected" } }
        note("Older library: every seat connected = \(connected) (\(store.participants.map { "\(names[$0] ?? $0)=\(store.seats[$0]?.state ?? "none")" }))")
        let start = FakeOpenRouter.chats.count
        say("older-both-canary", to: marie + "," + twin)
        _ = await roomIdle("older: both asked")
        let sent = store.conversation.messages.last { $0.text == "older-both-canary" }
        let request = sent?.requestId
        let replies = request == nil ? [] : store.conversation.messages.filter { $0.requestId == request && $0.author != ReplyScroll.userAuthor }
        note("Older library: the message was \(sent == nil ? "not sent (\(store.status))" : "sent, state \(sent!.state)"); after it, TeammateAuthors.agent(for: \"Marie\") = \(TeammateAuthors.agent(for: "Marie") == twin ? "the twin" : "the original Marie")")
        for reply in replies { note("Older library reply: author \(reply.author), state \(reply.state), text \(reply.text), maps to \(TeammateAuthors.agent(for: reply.author) == twin ? "the twin" : TeammateAuthors.agent(for: reply.author) == marie ? "the original Marie" : "?")") }
        note("Older library, one message to both Maries: \(FakeOpenRouter.chats.count - start) OpenRouter request(s); room got \(replies.count) reply message(s): "
             + replies.map { "\($0.author)/\($0.state)/\($0.text)" }.joined(separator: " | "))
        check(true, "older library: what routing did with two 'Marie' replies is recorded in NOTES (not graded)")
        do {
            // Silkwire's existing guard (openrouter-citizens): a teammate can't join a room where
            // someone already has its name. It is the only duplicate-name guard there was.
            try store.setOpenRouterRoomMember(marie, included: false)
            try store.setOpenRouterRoomMember(marie, included: true, sharing: .fromNow)
            check(false, "existing guard: re-adding one Marie beside the other is refused")
        } catch { check(error.localizedDescription == "Someone in this room is already called Marie. Rename one of them in Teammates first.", "existing guard: re-adding one Marie beside the other is refused (\(error.localizedDescription))") }
        if !store.participants.contains(marie) { note("Older library: the original Marie had to leave the room to show that guard, and could not rejoin it.") }
        // The way out: rename one of them to a unique name; the other keeps "Marie".
        let twinSheet = routerSheet("Marie", existing: store.openRouterSeat(twin))
        check(twinSheet.save(createRoom: false), "the twin can still be saved under the name it already has (a new job, model or key never trips on it)")
        let renameTwin = routerSheet("Maren", existing: store.openRouterSeat(twin))
        check(renameTwin.save(createRoom: false) && store.openRouterSeat(twin)?.name == "Maren" && store.openRouterSeat(marie)?.name == "Marie" && ConversationStore.duplicateTeammateNames().isEmpty,
              "renaming one of them to a unique name ends the duplicate; the other keeps 'Marie'")
        store.shutdown(); store.persistenceQueue.sync {}

        print("\nNOTES:\n" + notes.map { "  - " + $0 }.joined(separator: "\n"))
        print("\nTeammateNamesUniqueTests: \(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
