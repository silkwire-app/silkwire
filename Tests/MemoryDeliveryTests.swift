import Foundation

// Stage 0 baseline for the memory build plan. It records what a saved memory
// actually does at the transport boundary on today's code. A FAIL row is a
// measurement, not a test failure: this suite only crashes when the harness
// itself is invalid. Synthetic fixtures only; no provider is contacted.
@MainActor final class MemoryDeliveryTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [String] = []
    var responses: [String] = []
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text)
        let reply = responses.isEmpty ? "Fixture answer" : responses.removeFirst()
        eventHandler?(.delta(reply)); eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

@main struct MemoryDeliveryTests {
    static var passed = 0, failed = 0, failedRows: [String] = []
    static func row(_ id: String, _ pass: Bool, _ detail: String) {
        if pass { passed += 1 } else { failed += 1; failedRows.append(id) }
        print("BASELINE | \(id) | \(pass ? "PASS" : "FAIL") | \(detail)")
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("silkwire-memory-baseline-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let stage = WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("Staging"))
        let source = stage.sources.appendingPathComponent("fixture")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("Synthetic file.\n".utf8).write(to: source.appendingPathComponent("known.txt"))

        // Project memory as a long-running Project really looks: 290 notes, a
        // standing decision at the old end, plus a pinned page and a topic page.
        let store = ConversationStore(directory: root.appendingPathComponent("Store"))
        let start = Date().addingTimeInterval(-40 * 86_400)
        var notes = [MemoryNote(kind: "decision", text: "LICENSE-SENTINEL The Project license is Apache 2.0.", author: "Jason", createdAt: start)]
        for number in 1..<289 {
            notes.append(MemoryNote(kind: "build", text: "Routine status note \(number): " + String(repeating: "candidate checked and receipt saved. ", count: 4), author: "Claude", createdAt: start.addingTimeInterval(Double(number) * 3_600)))
        }
        notes.append(MemoryNote(kind: "build", text: "NEWEST-SENTINEL The newest saved status.", author: "Claude", createdAt: Date()))
        _ = store.saveLibraryPage(id: UUID(), section: LibrarySection.shared.rawValue, title: "Decisions", body: "# Decisions\n\nPINNED-SENTINEL Deployments always need a fresh go-ahead from Jason.\n", baseRevision: nil, author: "Jason")
        _ = store.saveLibraryPage(id: UUID(), section: LibrarySection.shared.rawValue, title: "Release checklist", body: "# Release checklist\n\nRECALL-SENTINEL Steps for shipping a release candidate.\n", baseRevision: nil, author: "Claude")
        precondition(store.refreshProjectMemory(adding: notes, persist: false), "Fixture memory must refresh")

        // The same call the send payload makes in ConversationStore.
        func payload(_ text: String) -> String { store.memoryCapsule(query: text, notes: notes) }
        let question = "What does the release checklist say about shipping?"
        let memory = payload(question)
        for sentinel in ["LICENSE-SENTINEL", "NEWEST-SENTINEL", "PINNED-SENTINEL", "RECALL-SENTINEL"] {
            precondition(memory.contains(sentinel), "Fixture must place \(sentinel) in the joined payload before delivery")
        }
        print("MEASURE | joined-payload-characters | \(memory.utf16.count)")
        print("MEASURE | team-note-section-characters | \(TeamMemory.render(notes).utf16.count)")

        let storage = stage.library.appendingPathComponent("Team Workspaces"), roomID = UUID().uuidString.lowercased()
        var events: [[String: Any]] = [], transports: [String: MemoryDeliveryTransport] = [:]
        let room = NativeRoom(emit: { events.append($0) }, factory: { agent, _ in let value = MemoryDeliveryTransport(); transports[agent] = value; return value }, trustedStorage: storage, trustedSandbox: stage)
        await room.dispatch(["action": "connect", "conversationID": roomID, "participants": agents, "projectBrief": "Synthetic Project.", "projectFolders": [["id": "source", "name": "Staging source", "root": source.path]], "trustedFolderIDs": ["source"]])
        precondition(events.contains { $0["type"] as? String == "ready" }, "Room must connect")

        func send(_ agent: String, _ fields: [String: Any]) async throws -> [String: Int] {
            let request = UUID().uuidString
            var value: [String: Any] = ["action": "send", "requestId": request, "targets": [agent]]
            value.merge(fields) { _, new in new }
            await room.dispatch(value)
            for _ in 0..<800 {
                if events.contains(where: { $0["type"] as? String == "settled" && $0["requestId"] as? String == request }) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            precondition(events.contains { $0["type"] as? String == "settled" && $0["requestId"] as? String == request }, "Turn must settle")
            precondition(!events.contains { $0["type"] as? String == "rejected" && $0["requestId"] as? String == request }, "Turn must not be rejected")
            return events.last { $0["type"] as? String == "context" }?["components"] as? [String: Int] ?? [:]
        }

        // A normal turn: short room, no attachment.
        for agent in agents {
            let components = try await send(agent, ["text": question, "projectMemory": memory, "history": [[String: String]](), "historyTotal": 0])
            let prompt = transports[agent]!.prompts.last!
            print("MEASURE | normal-turn-\(agent) | prompt \(prompt.utf16.count) | \(components.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
            row("newest-note-\(agent)", prompt.contains("NEWEST-SENTINEL"), "the newest saved note reaches the transport")
            row("old-decision-\(agent)", prompt.contains("LICENSE-SENTINEL"), "a standing decision older than 288 notes reaches the transport")
            row("pinned-page-\(agent)", prompt.contains("PINNED-SENTINEL"), "the pinned Decisions page reaches the transport")
            row("topic-recall-\(agent)", prompt.contains("RECALL-SENTINEL"), "a page matching the question reaches the transport")
            row("save-instructions-\(agent)", prompt.contains("To save a lasting note"), "instructions for saving a note reach the transport")
        }

        // Pressure: a long room plus a 12,000-character attachment.
        let history = (0..<200).map { ["author": "Codex", "text": "History \($0) " + String(repeating: "quoted detail ", count: 300), "state": "completed"] }
        let attachment = ["name": "required.txt", "mimeType": "text/plain", "data": Data(String(repeating: "attached ", count: 1_333).utf8).base64EncodedString()]
        let pressured = try await send("codex", ["text": question, "projectMemory": memory, "history": history, "historyTotal": history.count, "attachments": [attachment]])
        let pressure = transports["codex"]!.prompts.last!
        print("MEASURE | pressure-turn-codex | prompt \(pressure.utf16.count) | \(pressured.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
        row("old-decision-under-pressure", pressure.contains("LICENSE-SENTINEL"), "a standing decision survives a long room and an attachment")
        row("pinned-page-under-pressure", pressure.contains("PINNED-SENTINEL"), "a pinned page survives a long room and an attachment")
        row("newest-note-under-pressure", pressure.contains("NEWEST-SENTINEL"), "the newest note survives a long room and an attachment")
        row("memory-size-under-pressure", (pressured["savedNotes"] ?? 0) >= 2_000, "at least 2,000 characters of memory survive; delivered \(pressured["savedNotes"] ?? 0)")

        // A tool continuation: the follow-up prompt after a Project read.
        transports["codex"]!.responses = ["<<READ_PROJECT {\"action\":\"read\",\"folderId\":\"source\",\"path\":\"known.txt\"}>>"]
        let before = transports["codex"]!.prompts.count
        _ = try await send("codex", ["text": question, "projectMemory": memory, "history": [[String: String]](), "historyTotal": 0])
        let sent = Array(transports["codex"]!.prompts.dropFirst(before))
        precondition(sent.count == 2, "Fixture must produce one continuation; saw \(sent.count) prompts")
        precondition(sent[1].contains("PROJECT READER RESULT"), "Second prompt must be the reader continuation")
        row("continuation-carries-memory", sent[1].contains("NEWEST-SENTINEL"), "the newest note is present in a tool continuation; prompt \(sent[1].utf16.count)")
        room.close()

        // Selection rules, directly.
        let crowd = (0..<400).map { MemoryNote(kind: $0 % 3 == 0 ? "decision" : "build", text: "Whole entry \($0) " + String(repeating: "detail ", count: 60) + "END", author: "Claude", createdAt: start.addingTimeInterval(Double($0))) }
        let crowded = MemoryCapsule.compose(notes: crowd, pinned: [], recalled: [])
        row("capsule-within-budget", crowded.utf16.count <= TeamMemory.deliveredLimit, "the capsule stays within its budget; \(crowded.utf16.count) characters")
        row("capsule-whole-entries", crowded.split(separator: "\n").filter { $0.hasPrefix("- [") }.allSatisfy { $0.contains("END (Claude") }, "no note is cut in half")
        row("capsule-counts-omissions", crowded.contains("not shown here for length"), "notes that did not fit are counted")
        row("capsule-keeps-save-instructions", crowded.contains("To save a lasting note"), "save instructions survive a crowded Project")
        row("short-term-whole-word", MemoryCapsule.score(["api"], in: "our capital plan") == 0 && MemoryCapsule.score(["api"], in: "the API docs") == 1, "short terms match whole words only")
        row("small-words-ignored", MemoryCapsule.queryTerms("can we do it").isEmpty, "ordinary small words are not search terms")

        // Recall and retention rules, measured directly.
        var short: [LibraryPage] = []
        _ = Alexandria.save(&short, id: UUID(), section: LibrarySection.shared.rawValue, title: "Memory / Knowledge / license", body: "We chose the MIT option for DNS and API docs on iOS.", author: "Jason", baseRevision: nil, now: Date())
        row("short-word-recall", !ProjectMemory.recall(short, query: "MIT DNS API iOS").isEmpty, "terms under four letters can match a note")
        let decisions = (0..<300).map { MemoryNote(kind: "decision", text: "Decision \($0)", author: "Jason", createdAt: start.addingTimeInterval(Double($0))) }
        let merged = TeamMemory.merge(decisions, adding: [MemoryNote(kind: "decision", text: "Decision 300", author: "Jason")])
        row("note-list-keeps-oldest-decision", merged.contains { $0.id == decisions[0].id }, "the delivered note list keeps the oldest decision after note 301")
        let pages = try ProjectMemory.updatedPages([], notes: decisions, roomID: nil, requestID: nil)
        row("alexandria-keeps-evicted-decision", pages.contains { $0.id == decisions[0].id }, "a successfully preserved decision has its own Alexandria page")

        print("BASELINE-SUMMARY | passed \(passed) | failed \(failed)")
        precondition(failedRows.isEmpty, "Failed rows: \(failedRows)")
        print("PASS every delivery row")
    }
}
