import Foundation

// Pretend teammates for read first: each records the prompt it was given, so the test
// can prove what it could actually read before it wrote.
@MainActor final class ReadFirstTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [String] = []
    let agent: String
    var reply: String
    var hang = false
    init(_ agent: String, reply: String) { self.agent = agent; self.reply = reply }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = ProviderIdentity(id: "fixture-" + agent, started: false)
        self.identity = value
        return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text)
        let words = reply, stuck = hang
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(40))
            guard let self, !stuck else { return }
            self.eventHandler?(.delta(words))
            self.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: "Stopped by Jason")) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

@main struct ReadFirstTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0
        func check(_ value: Bool, _ label: String) throws {
            guard value else { throw nativeFailure("FAIL: " + label) }
            checks += 1; print("PASS " + label)
        }
        func wait(_ predicate: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(10)
            while !predicate() {
                guard Date() < deadline else { throw nativeFailure("Fixture timed out") }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        var events: [[String: Any]] = [], transports: [String: ReadFirstTransport] = [:]
        let plan = ["eve": "Eve unique view", "claude": "PASS", "codex": "Codex unique view"]
        let room = NativeRoom(emit: { events.append($0) }, factory: { agent, _ in
            let transport = ReadFirstTransport(agent, reply: plan[agent] ?? "Reply"); transports[agent] = transport; return transport
        })
        defer { room.close() }
        await room.dispatch(["action": "connect", "conversationID": UUID().uuidString.lowercased(), "participants": ["eve", "claude", "codex"], "projectFolders": [[String: String]]()])
        try await wait { transports.count == 3 && events.filter { $0["type"] as? String == "connection" && $0["state"] as? String == "connected" }.count >= 3 }

        func of(_ id: String) -> [[String: Any]] { events.filter { $0["requestId"] as? String == id } }
        func settled(_ id: String) -> Bool { of(id).contains { $0["type"] as? String == "settled" } }
        func started(_ id: String) -> [String] { of(id).filter { $0["type"] as? String == "started" }.compactMap { $0["agent"] as? String } }
        func send(_ order: [String], readFirst: Bool = true, extra: [String: Any] = [:]) async -> String {
            let id = UUID().uuidString
            var value: [String: Any] = ["action": "send", "requestId": id, "text": "Synthetic read first task", "targets": order, "history": [[String: String]](), "historyTotal": 0, "openFloor": true, "readFirst": readFirst]
            value.merge(extra) { _, new in new }
            await room.dispatch(value)
            return id
        }
        func section(_ prompt: String) -> String {
            guard let start = prompt.range(of: "EARLIER TEAMMATE REPLIES TO THIS REQUEST"),
                  let end = prompt.range(of: NativeRoom.currentRequestLabel, range: start.upperBound..<prompt.endIndex) else { return "" }
            return String(prompt[start.lowerBound..<end.lowerBound])
        }

        // 1. Each teammate reads everyone who already spoke.
        let order = ["eve", "claude", "codex"]
        let turn = await send(order)
        try check(of(turn).first?["readFirst"] as? Bool == true, "room confirms read first")
        try check(started(turn) == ["eve"], "only the first teammate starts")
        try await wait { settled(turn) }
        try check(started(turn) == order, "teammates start in order")
        let first = transports["eve"]!.prompts.last!, second = transports["claude"]!.prompts.last!, third = transports["codex"]!.prompts.last!
        try check(first.contains("READ FIRST") && first.contains("None finished yet"), "the first teammate knows nobody has spoken")
        try check(!first.contains("replying at the same time"), "nobody is told teammates are replying at once")
        try check(section(second).contains("Eve unique view"), "the second teammate reads the first reply")
        try check(section(third).contains("Eve unique view"), "the third teammate reads the first reply")
        try check(!section(third).contains("\"PASS\""), "a pass stays silent and is not passed along")
        try check(third.contains("PASS") && third.contains("Add only what is new"), "teammates are told to add only what is new")

        // 2. A teammate who goes quiet does not hold up the room.
        NativeRoom.readFirstPatience = 0.2
        transports["eve"]!.hang = true
        let slow = await send(order)
        try await wait { started(slow).contains("codex") }
        try check(started(slow) == order, "patience passes the turn along in order")
        try check(transports["claude"]!.prompts.last!.contains("None finished yet"), "a teammate who overtakes knows the earlier reply is not in")
        try check(!settled(slow), "the turn stays open for the slow teammate")
        await room.dispatch(["action": "stop"])
        try await wait { settled(slow) }
        try check(true, "stop ends a turn waiting on a slow teammate")
        NativeRoom.readFirstPatience = 90

        // 3. Stop means nobody further speaks.
        let countBefore = transports["codex"]!.prompts.count
        let stopped = await send(order)
        try await wait { started(stopped).count == 1 }
        await room.dispatch(["action": "stop"])
        try await wait { settled(stopped) }
        try await Task.sleep(for: .milliseconds(150))
        try check(transports["codex"]!.prompts.count == countBefore, "stop keeps later teammates from starting")
        let cancelled = of(stopped).filter { $0["type"] as? String == "finished" && $0["status"] as? String == "cancelled" }.compactMap { $0["agent"] as? String }
        try check(Set(cancelled) == ["claude", "codex"], "teammates who never started are marked cancelled")
        transports["eve"]!.hang = false

        // 4. Stopping one waiting teammate skips only them.
        transports["eve"]!.hang = true
        let skip = await send(order)
        try await wait { started(skip).count == 1 }
        await room.dispatch(["action": "stop", "agent": "claude"])
        await room.dispatch(["action": "stop", "agent": "eve"])
        try await wait { settled(skip) }
        try check(started(skip) == ["eve", "codex"], "a stopped waiting teammate is skipped and the next one goes")
        transports["eve"]!.hang = false

        // 5. Everyone-at-once stays available.
        let together = await send(order, readFirst: false)
        try check(Set(started(together)) == Set(order), "with read first off everyone starts at once")
        try await wait { settled(together) }

        // 6. Replies to this message outrank old receipts.
        try check(NativeRoom.replyBudget(fixedSize: 29_000, hasReplies: true) >= 2_400, "a nearly full room still leaves space for replies")
        try check(NativeRoom.replyBudget(fixedSize: 29_000, hasReplies: false) == 1_200, "with no replies the budget is unchanged")
        try check(NativeRoom.replyBudget(fixedSize: 20_000, hasReplies: true) == 6_000, "the reply budget keeps its ceiling")
        try check(NativeRoom.replyBudget(fixedSize: 31_900, hasReplies: true) == 0, "a full room admits replies cannot fit rather than overflow")
        let receipts = (0..<8).map { _ in ["id": UUID().uuidString, "text": String(repeating: "Receipt line. ", count: 400), "state": "completed"] }
        let crowded = await send(order, extra: ["buildArtifacts": receipts, "projectMemory": String(repeating: "Saved note. ", count: 330)])
        try await wait { settled(crowded) }
        let crowdedPrompt = transports["codex"]!.prompts.last!
        try check(section(crowdedPrompt).contains("Eve unique view"), "a crowded room still shows the replies to this message")
        try check(crowdedPrompt.utf16.count <= ContextBudget.promptCap, "a crowded prompt still fits")

        // 7. Settings.
        let old = try JSONDecoder().decode(WorkspacePreferences.self, from: Data("{\"openFloor\":true}".utf8))
        try check(old.readFirst && old.openFloor, "read first is on for an existing open-floor library")
        let saved = try JSONDecoder().decode(WorkspacePreferences.self, from: JSONEncoder().encode({ () -> WorkspacePreferences in var p = WorkspacePreferences(); p.readFirst = false; return p }()))
        try check(!saved.readFirst, "turning read first off is remembered")
        print("ALL \(checks) CHECKS PASSED")
    }
}
