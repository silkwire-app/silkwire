import Foundation
import AppKit

// No provider accounts: each fixture records the send boundary locally.
@MainActor final class OutcomeTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var received: [String] = []
    var hold = false
    var afterReceipt: (() -> Void)?
    var throwAfterReceipt = false
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = ProviderIdentity(id: "outcome-fixture", started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        received.append(requestID)
        afterReceipt?()
        if throwAfterReceipt { throw nativeFailure("Fixture lost acknowledgement after receiving the answer") }
        if !hold {
            eventHandler?(.delta("Fixture reply"))
            eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: "Stopped by Jason")) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

@main struct AnswerDeliveryOutcomeTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0
        func check(_ value: Bool, _ label: String) throws {
            guard value else { throw nativeFailure("FAIL: " + label) }
            checks += 1; print("PASS: " + label)
        }
        func wait(_ label: String, _ predicate: () -> Bool) async throws {
            for _ in 0..<1000 {
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(5))
            }
            throw nativeFailure("Timed out: " + label)
        }

        // Bad optional answer metadata must not hide an otherwise readable room.
        var original = Conversation(); original.draft = "Keep my words"; original.recipient = "eve,codex"
        original.draftAskID = UUID(); original.messages = [Message(author: "Claude", text: "Keep the transcript", state: "completed")]
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as! [String: Any]
        for bad: Any in ["not-a-UUID", 42, ["unexpected": "object"], ["array"]] {
            json["draftAskID"] = bad
            let decoded = try JSONDecoder().decode(Conversation.self, from: JSONSerialization.data(withJSONObject: json))
            try check(decoded.draftAskID == nil && decoded.id == original.id && decoded.draft == original.draft && decoded.recipient == original.recipient && decoded.messages.map(\.text) == original.messages.map(\.text), "malformed draftAskID is ignored without losing room contents: \(bad)")
        }

        // Exercise the native early guard, halted branch, post-send guard and thrown send.
        // Hooks act synchronously at lifecycle events, avoiding timing-dependent races.
        for scenario in ["confirmed", "dropped before dispatch", "halted before dispatch", "closed after send", "throw after receipt"] {
            var events: [[String: Any]] = []
            var hook: (([String: Any]) -> Void)?
            let transport = OutcomeTransport()
            var room: NativeRoom!
            room = NativeRoom(emit: { event in events.append(event); hook?(event) }, factory: { _, _ in transport })
            await room.dispatch(["action": "connect", "conversationID": UUID().uuidString, "participants": ["claude"], "projectFolders": [[String: String]]()])
            try await wait("native connection") { events.contains { $0["type"] as? String == "connection" && $0["state"] as? String == "connected" } }
            let request = UUID().uuidString.lowercased()
            if scenario == "dropped before dispatch" {
                hook = { event in if event["type"] as? String == "started" { room.close() } }
            } else if scenario == "halted before dispatch" {
                hook = { event in
                    if event["type"] as? String == "started" {
                        // Enqueued before dispatch's Task; Stop marks the run before send.
                        Task { @MainActor in await room.dispatch(["action": "stop", "agent": "claude"]) }
                    }
                }
            } else if scenario == "closed after send" { transport.afterReceipt = { room.close() } }
            else if scenario == "throw after receipt" { transport.throwAfterReceipt = true }
            await room.dispatch(["action": "send", "requestId": request, "text": "Answer once", "targets": ["claude"], "answerDelivery": true])
            try await wait("terminal receipt") { events.contains { $0["type"] as? String == "answerDelivery" && $0["requestId"] as? String == request } }
            hook = nil; room.close()
            // Drain the already-enqueued dispatch and stop tasks before counting outcomes.
            for _ in 0..<5 { await Task.yield() }
            let outcomes = events.filter { $0["type"] as? String == "answerDelivery" && $0["requestId"] as? String == request }
            let expected = scenario == "confirmed" ? "confirmed" : scenario.contains("before dispatch") ? "notSent" : "unconfirmed"
            try check(outcomes.count == 1 && outcomes[0]["outcome"] as? String == expected, scenario + " emits exactly one " + expected + " receipt, including cleanup")
            try check(transport.received.count == (expected == "notSent" ? 0 : 1), scenario + " crosses the send boundary at most once")
            transport.afterReceipt = nil; room = nil
        }

        for sql in [false, true] {
            let label = sql ? "SQLite" : "JSON"
            let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("AnswerOutcome-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            var project = Project(); project.participants = ["eve", "claude", "codex"]
            var conversation = Conversation(); conversation.projectID = project.id; conversation.recipient = "eve,claude,codex"; conversation.conversationRounds = 1
            var workspace = ConversationWorkspace(activeID: conversation.id, conversations: [conversation], projects: [project]); workspace.environment = "staging"
            try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
            let environment = WorkspaceEnvironment(staging: true, library: root)
            var transports: [String: OutcomeTransport] = [:]
            let store = ConversationStore(directory: root, transportFactory: { agent, _ in let t = OutcomeTransport(); transports[agent] = t; return t }, environment: environment, workspaceSandbox: environment, sqlite: sql)
            store.completionHandler = { _ in }; store.builderCompletionHandler = {}
            await store.start()
            try await wait("store connected") { !store.connecting && project.participants.allSatisfy { store.seats[$0]?.state == "connected" } }
            let selected = store.conversation.recipient, claude = transports["claude"]!
            func question() -> UUID {
                var message = Message(author: "Claude", text: "A question", state: "completed")
                message.ask = JasonAsk(question: "Choose?", choices: ["Yes", "No"])
                store.conversation.messages.append(message); return message.id
            }
            func open(_ id: UUID) -> Bool { store.conversation.messages.first { $0.id == id }?.ask?.isOpen == true }
            func input() -> Message? { store.conversation.messages.last { $0.author == "Jason" } }

            let confirmed = question()
            store.answerAsk(confirmed, with: "Yes")
            try await wait("confirmed store answer") { !store.busy && !open(confirmed) }
            try check(input()?.state == "sent" && input()?.detail == "Delivered to Claude." && claude.received.count == 1 && transports["eve"]!.received.isEmpty && transports["codex"]!.received.isEmpty, label + ": confirmed answer settles its question and visibly records delivery only to Claude")
            try check(store.conversation.recipient == selected, label + ": confirmed answer leaves every chip unchanged")

            // A rejection may carry a legacy promise about the draft. Only the store can
            // know if restoration succeeded, and a newer question draft must win.
            let rejected = question(), newerQuestion = question()
            store.answerAskInOwnWords(rejected); store.conversation.draft += "Rejected answer"
            store.send()
            let rejectedRequest = input()!.requestId!
            store.answerAskInOwnWords(newerQuestion); store.conversation.draft += "Newer answer"
            let newerWords = store.conversation.draft
            store.receive(try JSONSerialization.data(withJSONObject: ["type": "rejected", "requestId": rejectedRequest, "message": "Fixture admission refused. Your draft is kept."]), generation: store.sessionTokenForTesting)
            let rejectedInput = store.conversation.messages.first { $0.author == "Jason" && $0.requestId == rejectedRequest }!
            try check(!store.busy && open(rejected) && rejectedInput.state == "failed" && store.conversation.draft == newerWords && store.conversation.draftAskID == newerQuestion && store.conversation.recipient == selected, label + ": rejection before admission preserves the newer answer and leaves the rejected question open")
            try check(store.status.contains("Your answer to Claude wasn't delivered") && store.status.contains("Fixture admission refused") && !store.status.lowercased().contains("your draft is kept") && store.conversation.messages.filter { $0.requestId == rejectedRequest }.allSatisfy { $0.detail?.lowercased().contains("your draft is kept") != true }, label + ": rejected answer removes stale draft promises from the status and transcript")
            store.conversation.draft = ""; store.conversation.draftAskID = nil

            // Hold a preceding reply so the answer is accepted but provably never sent.
            for newerDraft in [false, true] {
                claude.hold = true
                store.conversation.recipient = "claude"
                store.conversation.draft = "Hold a preceding reply"
                store.send()
                let preceding = claude.received.count
                try await wait("preceding send") { claude.received.count == preceding + 1 }
                store.conversation.recipient = selected
                let stopped = question()
                store.answerAskInOwnWords(stopped); store.conversation.draft += "Do not lose this answer"
                let kept = store.conversation.draft
                store.conversation.draftAttachments = [Attachment(name: "answer.txt", mimeType: "text/plain", data: Data("Answer attachment".utf8))]
                store.send()
                try await wait("answer waiting before send") { store.conversation.messages.contains { $0.author == "Claude" && $0.detail?.hasPrefix("Waiting") == true } }
                let request = input()!.requestId!
                var newer: UUID?
                if newerDraft {
                    newer = question(); store.answerAskInOwnWords(newer!)
                    // Identical words are still a different draft if they answer a newer question.
                    store.conversation.draft = kept
                }
                let beforeStop = claude.received.count, nextWords = store.conversation.draft
                store.stopTeammate("claude")
                try await wait("stopped answer settled") { !store.busy }
                let result = store.conversation.messages.first { $0.author == "Jason" && $0.requestId == request }!
                try check(result.state == "failed" && result.detail?.contains("Your answer to Claude wasn't delivered") == true && result.detail?.contains("Stopped") == true && open(stopped) && claude.received.count == beforeStop, label + ": cancelled waiting answer is visibly not delivered, stays open, and is never sent")
                if newerDraft {
                    try check(store.conversation.draft == nextWords && store.conversation.draftAskID == newer && store.conversation.draftAttachments.isEmpty && result.detail?.contains("newer draft is unchanged") == true && result.detail?.contains("Your draft is kept") == false && result.detail?.contains("draft was restored") == false, label + ": declined restoration preserves the newer target and does not claim the failed draft was kept")
                } else {
                    try check(store.conversation.draft == kept && store.conversation.draftAskID == stopped && store.conversation.draftAttachments.first?.name == "answer.txt" && result.detail?.contains("draft was restored") == true, label + ": proven unsent answer restores its text, attachment and question target")
                }
                try check(store.conversation.recipient == selected, label + ": cancelled answer leaves every chip unchanged")
                store.conversation.draft = ""; store.conversation.draftAskID = nil; store.conversation.draftAttachments = []
            }
            claude.hold = false; claude.throwAfterReceipt = true
            let uncertain = question(), beforeThrow = claude.received.count
            store.answerAskInOwnWords(uncertain); store.conversation.draft += "May already be received"
            store.send()
            try await wait("unconfirmed answer") { !store.busy && input()?.state == "unconfirmed" }
            try check(open(uncertain) && store.status.contains("Delivery to Claude unconfirmed") && store.status.contains("lost acknowledgement") && store.conversation.draft.isEmpty && store.conversation.draftAskID == nil && claude.received.count == beforeThrow + 1, label + ": throw after receipt keeps the question open with named uncertainty and never restores the possibly delivered draft")
            store.send()
            for _ in 0..<5 { await Task.yield() }
            try check(claude.received.count == beforeThrow + 1 && store.conversation.recipient == selected, label + ": no automatic or empty-composer retry duplicates the answer or changes chips")

            // Disconnect from within send, before it returns: post-send confirmation is stale.
            store.disconnect()
            store.connect()
            try await wait("new synthetic session") { !store.connecting && store.seats["claude"]?.state == "connected" }
            let closing = question(), current = transports["claude"]!
            current.afterReceipt = { store.disconnect() }
            store.answerAskInOwnWords(closing); store.conversation.draft += "Connection changes during send"
            store.send()
            try await wait("closed during send") { !store.busy && input()?.state == "unconfirmed" }
            try check(open(closing) && current.received.count == 1 && input()?.detail?.contains("Delivery to Claude unconfirmed") == true && store.conversation.draft.isEmpty && store.conversation.draftAskID == nil && store.conversation.recipient == selected && store.status.contains("Delivery to Claude unconfirmed"), label + ": close after send starts has one unconfirmed visible outcome, open question and no draft replay")
            current.afterReceipt = nil
            store.shutdown(); _ = await store.saveDurably()
            try FileManager.default.removeItem(at: root)
        }
        print("PASS: \(checks) answer delivery outcome checks")
    }
}
