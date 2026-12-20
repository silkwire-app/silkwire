import Foundation
import AppKit

// focused-update-1, part 5: @ handoffs never fail silently. Through the real store, NativeRoom
// and follow-up planner, with scripted teammates; synthetic library only. Lines between
// HEAD-ONLY BEGIN and HEAD-ONLY END use the one-click send added on this branch; the base run
// strips them (logs/scripts/strip-head-only.sh), so ffecc9c fails on behaviour.

@MainActor final class HandoffTeammate: NativeAgentTransport {
    let agent: String
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [String] = []
    var reply: (String) -> String = { _ in "Agreed." }
    init(_ agent: String) { self.agent = agent }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text)
        let answer = reply(text)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(5))
            self?.eventHandler?(.delta(answer)); self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func drop() { eventHandler?(.disconnected(message: "Synthetic drop.", uncertain: false)) }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic transport") }
}

@main struct HandoffDeliveryTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        var failures = 0
        func check(_ ok: Bool, _ label: String) { print((ok ? "PASS " : "FAIL ") + label); if !ok { failures += 1 } }
        var storeRef: ConversationStore?
        func wait(_ label: String, seconds: Double = 30, _ predicate: () -> Bool) async throws {
            guard let store = storeRef else { return }
            let deadline = Date().addingTimeInterval(seconds)
            while !predicate() {
                guard Date() < deadline else {
                    for m in store.conversation.messages.suffix(14) { print("   DUMP \(m.author) [\(m.state)] \(m.detail ?? "") :: \(m.text.prefix(70).replacingOccurrences(of: "\n", with: " "))") }
                    print("   DUMP status=\(store.status) busy=\(store.busy) rounds rest=\(String(describing: store.conversation.rounds?.rest)) used=\(store.conversation.rounds?.used ?? -1)/\(store.conversation.rounds?.allowance ?? -1) inv=\(store.conversation.rounds?.invitations?.map(\.to) ?? [])")
                    print("FAIL timed out: " + label); failures += 1
                    return
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let oldGrok = GrokSeat.current, oldBrief = AgentBriefing.folderOverride
        defer { GrokSeat.activate(oldGrok); AgentBriefing.folderOverride = oldBrief }
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("HandoffDelivery-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        AgentBriefing.folderOverride = root.appendingPathComponent("About You")
        var preferences = WorkspacePreferences(); preferences.grok.created = true; preferences.grok.name = "Grok"; preferences.localOpenClawDisplayName = "Eve"
        var project = Project(); project.name = "Synthetic handoffs"; project.participants = ["claude", "codex", "eve", "grok"]
        var team = Conversation(); team.projectID = project.id; team.title = "Collaboration"; team.recipient = "claude,codex,eve,grok"
        var small = Conversation(); small.projectID = project.id; small.title = "Small room"; small.roomMembers = ["claude", "codex", "eve"]; small.recipient = "claude"
        try JSONEncoder().encode(ConversationWorkspace(activeID: team.id, conversations: [team, small], projects: [project], preferences: preferences)).write(to: library.appendingPathComponent("workspace.json"))
        var transports: [String: HandoffTeammate] = [:]
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in
            let t = HandoffTeammate(agent); transports[agent] = t; return t
        }, sqlite: false)
        guard store.storageError == nil else { print("FAIL: library"); exit(1) }
        storeRef = store
        await store.start()
        let everyone = ["claude", "codex", "eve", "grok"]
        try await wait("room connects") { !store.connecting && everyone.allSatisfy { store.seats[$0]?.state == "connected" } }

        // Claude's exact case: a fenced code block, then "@Codex @Eve @Grok" on its own line.
        let claudesReply = """
        Here's the patch for the dock:

        ```swift
        // TODO: ask @Eve about the spacing, and ping @Claude later
        let dock = Dock(color: .teal)
        ```

        @Codex @Eve @Grok
        """
        let handed = "handed you the floor"
        func handoffs(_ agent: String) -> Int { transports[agent]?.prompts.filter { $0.contains(handed) }.count ?? 0 }
        func counts() -> [String: Int] { Dictionary(uniqueKeysWithValues: everyone.map { ($0, handoffs($0)) }) }
        func lastReply(_ name: String) -> Message? { store.conversation.messages.last { $0.author == name && $0.state == "completed" } }
        /// What the message says it didn't reach, read from its saved form (works on every version).
        func missed(_ message: Message?) -> String {
            guard let message, let data = try? JSONEncoder().encode(message), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let list = object["missedHandoffs"] as? [[String: Any]] else { return "" }
            return list.map { "\($0["seat"] ?? "")=\($0["reason"] ?? "")" }.sorted().joined(separator: "; ")
        }
        func send(_ text: String, to recipients: String) {
            store.conversation.recipient = recipients; store.conversation.draft = text; store.send()
        }
        func reset() { for t in transports.values { t.reply = { $0.contains(handed) ? "Noted, thanks." : "Agreed." } } }

        // 1. A normal message to the whole room.
        reset()
        transports["claude"]?.reply = { $0.contains(handed) ? "Noted." : claudesReply }
        var before = counts()
        send("Please review the dock patch.", to: "claude,codex,eve,grok")
        try await wait("first case settles") { !store.busy && everyone.dropFirst().allSatisfy { handoffs($0) == (before[$0] ?? 0) + 1 } }
        try await Task.sleep(for: .milliseconds(300))
        var after = counts()
        check(after["codex"] == before["codex"]! + 1 && after["eve"] == before["eve"]! + 1 && after["grok"] == before["grok"]! + 1,
              "each @ after the fence queues exactly one follow-up (Codex, Eve, Grok: \(after["codex"]! - before["codex"]!), \(after["eve"]! - before["eve"]!), \(after["grok"]! - before["grok"]!))")
        check(after["claude"] == before["claude"], "the @Claude inside the fence is ignored")
        check(lastReply("Claude").map { Set(($0.handoffNames ?? [:]).keys) == ["codex", "eve", "grok"] } == true, "the reply shows the three handoffs")
        check(missed(lastReply("Claude")).isEmpty, "nothing is listed as not reached")

        // 2. The same message as the asker's reply to a stripe-click answer.
        reset()
        transports["claude"]?.reply = { prompt in
            if prompt.contains(JasonAsks.answerLine("Teal", number: 1)) { return claudesReply }   // the click's line (Questions polish)
            if prompt.contains(handed) { return "Noted." }
            return "Which color should the dock be?\n<<ASK_JASON {\"question\":\"Teal or grey for the dock?\",\"choices\":[\"Teal\",\"Grey\"]}>>"
        }
        send("Claude, what do you need from me?", to: "claude")
        try await wait("Claude's question") { !store.busy && store.conversation.messages.contains { $0.ask?.isOpen == true } }
        let ask = store.conversation.messages.last { $0.ask?.isOpen == true }!.id
        before = counts()
        store.answerAsk(ask, with: "Teal", in: store.conversation.id)
        try await wait("stripe case settles", seconds: 20) { !store.busy && store.conversation.messages.last?.author != "Jason" && store.conversation.messages.contains { $0.author == "Claude" && $0.text.contains("@Codex @Eve @Grok") } }
        try await Task.sleep(for: .milliseconds(500))
        try await wait("stripe follow-ups", seconds: 5) { !store.busy }
        after = counts()
        check(after["codex"] == before["codex"]! + 1 && after["eve"] == before["eve"]! + 1 && after["grok"] == before["grok"]! + 1,
              "after a stripe answer, the asker's @s bring each named member in once (Codex, Eve, Grok: \(after["codex"]! - before["codex"]!), \(after["eve"]! - before["eve"]!), \(after["grok"]! - before["grok"]!))")
        check(after["claude"] == before["claude"], "the stripe case ignores the @ inside the fence too")
        check(store.conversation.recipient == "claude", "Jason's selected chips for his next message are unchanged (still: \(store.conversation.recipient))")
        let answerOrder = store.conversation.messages.filter { $0.author != "Jason" && $0.author != "Silkwire" }.suffix(4).map(\.author)
        check(answerOrder.first == "Claude", "the answer went to the asker first (then: \(answerOrder.joined(separator: ", ")))")

        // 3. One member disconnected: the others still get their @s; the missing one is named.
        reset()
        transports["grok"]?.drop()
        try await wait("Grok disconnected") { store.seats["grok"]?.state == "disconnected" }
        transports["claude"]?.reply = { $0.contains(handed) ? "Noted." : claudesReply }
        before = counts()
        send("Once more, please, everyone.", to: "claude,codex,eve,grok")
        try await wait("disconnected case settles") { !store.busy && handoffs("eve") == before["eve"]! + 1 && handoffs("codex") == before["codex"]! + 1 }
        try await Task.sleep(for: .milliseconds(300))
        after = counts()
        let withDrop = lastReply("Claude")
        check(after["codex"] == before["codex"]! + 1 && after["eve"] == before["eve"]! + 1, "a disconnected Grok doesn't block the @s to Codex and Eve")
        check(after["grok"] == before["grok"], "nothing is sent to disconnected Grok")
        check(missed(withDrop).contains("grok=disconnected in this room"), "the message names Grok and why (\(missed(withDrop)))")
        let jasonsMessage = store.conversation.messages.last { $0.author == "Jason" }
        check(missed(jasonsMessage) == "grok=disconnected in this room", "Jason's own message reached the others and names Grok (\(missed(jasonsMessage)))")
        // HEAD-ONLY BEGIN
        check(!store.canSendMissedHandoff(room: store.conversation.id, message: withDrop!.id, seat: "grok"), "the send to Grok waits until he is connected")
        store.retryTeammate("grok", in: store.conversation.id)
        try await wait("Grok reconnects") { store.seats["grok"]?.state == "connected" }
        let grokBefore = handoffs("grok"), chipsBefore = store.conversation.recipient
        check(store.canSendMissedHandoff(room: store.conversation.id, message: withDrop!.id, seat: "grok"), "once Grok is back, the one-click send is offered")
        store.sendMissedHandoff(room: store.conversation.id, message: withDrop!.id, seat: "grok")
        try await wait("one-click send to Grok") { !store.busy && handoffs("grok") == grokBefore + 1 }
        check(handoffs("grok") == grokBefore + 1, "one click sends it on to Grok only")
        check(store.conversation.recipient == chipsBefore, "the one-click send leaves Jason's chips alone")
        // HEAD-ONLY END

        // 4. Turn limit reached: every @ that can't run is named, with the reason.
        reset()
        store.setConversationRounds(1, room: store.conversation.id)
        transports["claude"]?.reply = { $0.contains(handed) ? "Noted." : claudesReply }
        before = counts()
        send("Everyone, one round only.", to: "claude,codex,eve,grok")
        try await wait("limit case settles") { !store.busy && store.conversation.messages.filter { $0.state == "queued" || $0.state == "streaming" }.isEmpty }
        try await Task.sleep(for: .milliseconds(400))
        after = counts()
        let limited = lastReply("Claude")
        check(after == before, "with one round, the first round uses every turn")
        check(missed(limited) == "codex=turn limit reached; eve=turn limit reached; grok=turn limit reached", "the message names Codex, Eve and Grok: turn limit reached (\(missed(limited)))")
        // HEAD-ONLY BEGIN
        let codexBefore = handoffs("codex")
        store.sendMissedHandoff(room: store.conversation.id, message: limited!.id, seat: "codex")
        try await wait("one-click send to Codex") { !store.busy && handoffs("codex") == codexBefore + 1 }
        check(handoffs("codex") == codexBefore + 1 && handoffs("eve") == after["eve"], "the one-click send reaches Codex only")
        // HEAD-ONLY END
        store.setConversationRounds(2, room: store.conversation.id)

        // 5. Named but not on this message, and named but not in the room: both are shown.
        store.selectConversation(small.id)
        try await wait("small room connects") { store.conversation.id == small.id && !store.connecting && ["claude", "codex", "eve"].allSatisfy { store.seats[$0]?.state == "connected" } }
        reset()
        transports["claude"]?.reply = { $0.contains(handed) ? "Noted." : "Done. @Codex please check, and @Grok too." }
        before = counts()
        send("Claude, just you.", to: "claude")
        try await wait("small room settles") { !store.busy }
        try await Task.sleep(for: .milliseconds(300))
        let notOn = lastReply("Claude")
        check(counts() == before, "nothing is sent outside this message's recipients or outside the room")
        check(missed(notOn) == "codex=wasn't on this message; grok=isn't in this room", "the message names Codex (not on this message) and Grok (not in this room) (\(missed(notOn)))")

        store.shutdown()
        print(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
