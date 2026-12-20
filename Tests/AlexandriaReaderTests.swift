import Foundation

// Teammates search and read Alexandria by request. Synthetic pages only; no provider is contacted.
@MainActor final class AlexandriaReaderTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [String] = []
    var capabilities: [String] = []
    var responses: [String] = []
    var onSend: ((Int) -> Void)?
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text); self.capabilities.append(capabilities)
        onSend?(prompts.count)
        let reply = responses.isEmpty ? "Fixture answer" : responses.removeFirst()
        eventHandler?(.delta(reply)); eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

@main struct AlexandriaReaderTests {
    static var checks = 0, failures = 0
    static func check(_ pass: Bool, _ label: String) {
        checks += 1
        if !pass { failures += 1 }
        print((pass ? "PASS " : "FAIL ") + label)
    }
    static func request(_ action: String, query: String? = nil, pageID: String? = nil, start: Int = 1, count: Int = 100) -> NativeProjectReadRequest {
        var value = NativeProjectReadRequest(action: action, query: query); value.pageID = pageID; value.startLine = start; value.lineCount = count
        return value
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var pages: [LibraryPage] = []
        let wiki = UUID(), record = UUID(), vault = UUID(), future = UUID(), long = UUID()
        func page(_ id: UUID, _ section: LibrarySection, _ title: String, _ body: String) {
            precondition({ if case .saved = Alexandria.save(&pages, id: id, section: section.rawValue, title: title, body: body, author: "Jason", baseRevision: nil) { return true }; return false }(), "Fixture page must save: " + title)
        }
        page(wiki, .shared, "Zeppelin supplier", "Overview line\nWe chose the zeppelin supplier in March.")
        page(record, .shared, ProjectMemory.knowledgePrefix + "2026-11 / " + record.uuidString, "# [decision] Keep the zeppelin hangar")
        page(vault, .vaults, "Private vault note", "The zeppelin vault secret")
        page(future, .shared, AlexandriaAgentWrite.futureTitle, "Zeppelin dreams")
        page(long, .shared, "Long page", (1...1_000).map { "Line \($0)" }.joined(separator: "\n"))
        page(UUID(), .shared, ProjectMemory.recentTitle, "Recent zeppelin briefing")

        let found = try AlexandriaReader.perform(request(AlexandriaReader.searchAction, query: "zeppelin"), pages: pages)
        let results = found["results"] as? [[String: Any]] ?? []
        let ids = Set(results.compactMap { $0["pageId"] as? String })
        check(found["state"] as? String == "found" && ids == [wiki.uuidString, record.uuidString], "search finds wiki pages and saved records")
        check(!ids.contains(vault.uuidString) && !ids.contains(future.uuidString), "search leaves out vaults and pages kept by their own tools")
        check(results.first { $0["pageId"] as? String == wiki.uuidString }?["excerpt"] as? String == "We chose the zeppelin supplier in March.", "the excerpt shows the matching line")
        let empty = try AlexandriaReader.perform(request(AlexandriaReader.searchAction, query: "walrus"), pages: pages)
        check(empty["state"] as? String == "noMatch" && (empty["results"] as? [Any])?.isEmpty == true, "no match is reported as no match")
        check(try AlexandriaReader.perform(request(AlexandriaReader.searchAction, query: ""), pages: pages)["state"] as? String == "noMatch", "an empty search finds nothing")
        let many = (0..<30).map { _ -> LibraryPage in var copy = pages[0]; copy.id = UUID(); return copy }
        let capped = try AlexandriaReader.perform(request(AlexandriaReader.searchAction, query: "zeppelin"), pages: many)
        check((capped["results"] as? [Any])?.count == AlexandriaReader.resultLimit && capped["totalMatches"] as? Int == 30, "results are capped and the full count is reported")
        do { _ = try AlexandriaReader.perform(request(AlexandriaReader.searchAction, query: "zeppelin"), pages: nil); check(false, "unavailable is an error") }
        catch { check(error.localizedDescription.contains("unavailable"), "unavailable is an error, not an empty result") }

        let opened = try AlexandriaReader.perform(request(AlexandriaReader.readAction, pageID: wiki.uuidString), pages: pages)
        check(opened["state"] as? String == "read" && (opened["text"] as? String)?.contains("zeppelin supplier") == true && opened["revision"] as? Int == 1, "a page opens with its revision")
        check(try AlexandriaReader.perform(request(AlexandriaReader.readAction, pageID: record.uuidString), pages: pages)["state"] as? String == "read", "a saved record opens")
        check(try AlexandriaReader.perform(request(AlexandriaReader.readAction, pageID: vault.uuidString), pages: pages)["state"] as? String == "denied", "a vault page is denied")
        let futureRead = try AlexandriaReader.perform(request(AlexandriaReader.readAction, pageID: future.uuidString), pages: pages)
        check(futureRead["state"] as? String == "read" && futureRead["text"] as? String == "Zeppelin dreams", "an explicit Future lookup reads the current Project's plan")
        check(try AlexandriaReader.perform(request(AlexandriaReader.readAction, pageID: future.uuidString), pages: [])["state"] as? String == "missing", "a Future ID cannot reach another Project's plan")
        check((try AlexandriaReader.perform(request(AlexandriaReader.readAction, pageID: vault.uuidString), pages: pages)["text"]) == nil, "a denied read carries no text")
        check(try AlexandriaReader.perform(request(AlexandriaReader.readAction, pageID: UUID().uuidString), pages: pages)["state"] as? String == "missing", "an unknown ID is missing")
        check(try AlexandriaReader.perform(request(AlexandriaReader.readAction, pageID: "not-an-id"), pages: pages)["state"] as? String == "missing", "a malformed ID is missing")
        let first = try AlexandriaReader.perform(request(AlexandriaReader.readAction, pageID: long.uuidString, count: 5_000), pages: pages)
        check((first["text"] as? String)?.components(separatedBy: "\n").count == AlexandriaReader.lineLimit && first["nextLine"] as? Int == 401 && first["totalLines"] as? Int == 1_000, "reads are bounded and say where to continue")
        let last = try AlexandriaReader.perform(request(AlexandriaReader.readAction, pageID: long.uuidString, start: 999), pages: pages)
        check(last["text"] as? String == "Line 999\nLine 1000" && last["nextLine"] == nil, "the last page ends cleanly")
        check((try AlexandriaReader.perform(request(AlexandriaReader.readAction, pageID: long.uuidString, start: 5_000), pages: pages)["text"]) as? String == "", "reading past the end is empty, not a crash")

        // Through a real room with no connected folders.
        var events: [[String: Any]] = [], transport: AlexandriaReaderTransport?
        var served: [LibraryPage]? = pages
        var asked: [UUID] = []
        let project = UUID(), roomID = UUID().uuidString.lowercased()
        let room = NativeRoom(emit: { events.append($0) }, factory: { _, _ in let value = AlexandriaReaderTransport(); transport = value; return value })
        room.libraryProvider = { id in asked.append(id); return served }
        await room.dispatch(["action": "connect", "conversationID": roomID, "participants": ["codex"], "projectBrief": "Synthetic Project.", "projectID": project.uuidString])
        precondition(events.contains { $0["type"] as? String == "ready" }, "Room must connect")
        func send(_ text: String) async throws {
            let id = UUID().uuidString
            await room.dispatch(["action": "send", "requestId": id, "targets": ["codex"], "text": text, "projectMemory": "MEMORY-SENTINEL", "history": [[String: String]](), "historyTotal": 0])
            for _ in 0..<800 {
                if events.contains(where: { $0["type"] as? String == "settled" && $0["requestId"] as? String == id }) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            precondition(events.contains { $0["type"] as? String == "settled" && $0["requestId"] as? String == id }, "Turn must settle")
        }
        transport?.responses = ["<<READ_PROJECT {\"action\":\"alexandria_search\",\"query\":\"zeppelin\"}>>", "<<READ_PROJECT {\"action\":\"alexandria_read\",\"pageId\":\"\(wiki.uuidString)\"}>>", "<<READ_PROJECT {\"action\":\"alexandria_read\",\"pageId\":\"\(wiki.uuidString)\"}>>"]
        // Forget happens between the agent's request and the next one.
        transport?.onSend = { count in if count == 3 { served = served?.filter { $0.id != wiki } } }
        try await send("Who is our supplier?")
        let prompts = transport?.prompts ?? []
        check(prompts.count == 4, "the room runs search, read and a follow-up; saw \(prompts.count) prompts")
        check((transport?.capabilities.first ?? "").contains("alexandria_search") || prompts.first?.contains("alexandria_search") == true, "teammates are told how to search")
        check(prompts.count > 1 && prompts[1].contains("Zeppelin supplier") && prompts[1].contains("PROJECT READER RESULT"), "search results reach the teammate")
        check(prompts.count > 2 && prompts[2].contains("We chose the zeppelin supplier in March."), "the opened page reaches the teammate")
        check(prompts.count > 3 && prompts[3].contains("missing") && !prompts[3].contains("We chose the zeppelin supplier"), "a page removed mid-turn is not served from an older copy")
        check(prompts.dropFirst().allSatisfy { $0.contains("MEMORY-SENTINEL") }, "required memory stays on every follow-up")
        check(!asked.isEmpty && asked.allSatisfy { $0 == project }, "the room only asks for its own Project's pages")
        check(events.contains { $0["message"] as? String == "Searching Alexandria…" } && !events.contains { $0["type"] as? String == "projectAccess" }, "activity names Alexandria, not a Project folder")
        served = nil
        transport?.responses = ["<<READ_PROJECT {\"action\":\"alexandria_search\",\"query\":\"zeppelin\"}>>"]
        let before = transport?.prompts.count ?? 0
        try await send("Search again.")
        check(transport?.prompts.dropFirst(before).last?.contains("unavailable") == true, "an unavailable library is reported to the teammate")
        room.close()

        print("AlexandriaReaderTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
