import Foundation

@MainActor final class ReviewTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [String] = []
    var responses: [String] = []
    var hold = false
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text)
        if hold { return }
        complete(responses.isEmpty ? "Synthetic answer" : responses.removeFirst())
    }
    func complete(_ reply: String) { eventHandler?(.delta(reply)); eventHandler?(.finished(status: "completed", message: nil)) }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}
@MainActor final class ReviewComputer: ComputerHost {
    func capabilities(for agent: String, conversationID: String) -> String { "SYNTHETIC COMPUTER" }
    func perform(_ request: ComputerRequest, agent: String, conversationID: String, requestID: String, projectRoots: [String], progress: @escaping (String) -> Void) async -> ComputerOutcome { ComputerOutcome(result: ["ok": true, "synthetic": true], image: nil) }
    func runEnded(agent: String, conversationID: String, requestID: String) {}
}

@main struct MemoryAdversarialTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var failures = 0
        func check(_ ok: Bool, _ name: String, _ detail: String = "") { print("REVIEW | \(ok ? "PASS" : "FAIL") | \(name) | \(detail)"); if !ok { failures += 1 } }
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("memory-review-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // Never read the real About You profile: note entries name the user by profile name.
        AgentBriefing.folderOverride = root.appendingPathComponent("Synthetic About You"); AgentBriefing.usePreferencesBackstop = false
        let store = ConversationStore(directory: root.appendingPathComponent("Store"))
        func save(_ title: String, _ text: String, _ section: LibrarySection = .shared) {
            guard case .saved = store.saveLibraryPage(id: UUID(), section: section.rawValue, title: title, body: text, baseRevision: nil, author: "Jason") else { preconditionFailure("Cannot save synthetic fixture") }
        }
        save("Memory / Knowledge / archived", "ARCHIVE-SENTINEL zephyr archived routing decision")
        check(ProjectMemory.recall(store.libraryPages, query: "zephyr").contains("ARCHIVE-SENTINEL"), "source-record-is-recallable")
        check(store.memoryCapsule(query: "zephyr", notes: []).contains("ARCHIVE-SENTINEL"), "capsule-recalls-archived-record")
        save("API guide", "SHORT-SENTINEL API DNS iOS MIT")
        check(!MemoryCapsule.queryTerms("部署 設定").isEmpty, "uncased-short-query-terms")
        for term in ["DNS", "API", "iOS", "MIT", "dns", "api", "ios", "mit"] {
            check(store.memoryCapsule(query: term, notes: []).contains("Matches this request: API guide"), "topic-selection-\(term)")
        }
        check(MemoryCapsule.score(["api"], in: "capital") == 0, "no-short-substring-false-match")
        save("Private vault", "VAULT-SECRET zephyr", .vaults)
        check(!store.memoryCapsule(query: "zephyr", notes: []).contains("VAULT-SECRET"), "vault-body-excluded")
        save("Memory / Protected", "PROTECTED-SECRET zephyr")
        check(!store.memoryCapsule(query: "zephyr", notes: []).contains("PROTECTED-SECRET"), "protected-record-filter")
        // Valid, maximum-size pages in the two supported pin slots.
        save("North Star", String(repeating: "界🙂", count: 3000) + "PIN-TAIL-SENTINEL")
        save("Decisions", String(repeating: "p", count: 10000) + "DECISION-TAIL-SENTINEL")
        let pinned = store.memoryCapsule(query: "unrelated", notes: [])
        check(pinned.utf16.count <= 4000 && pinned.contains("excerpt only"), "huge-pins-explicitly-excerpted", "size=\(pinned.utf16.count)")
        save("Routing A", "routing " + String(repeating: "a", count: 2000))
        save("Routing B", "routing " + String(repeating: "b", count: 2000))
        let latest = MemoryNote(kind: "build", text: "LATEST-SENTINEL " + String(repeating: "z", count: 480), author: "Jason")
        let packed = store.memoryCapsule(query: "routing", notes: [latest])
        check(packed.contains("LATEST-SENTINEL") || packed.contains("1 other saved note"), "omitted-newest-note-counted-with-unrelated-recall", "size=\(packed.utf16.count), newest=\(packed.contains("LATEST-SENTINEL")), claims-no-notes=\(packed.contains("No saved notes yet"))")
        let huge = MemoryNote(kind: "decision", text: String(repeating: "🙂", count: 10000), author: "Jason")
        let hugeCapsule = MemoryCapsule.compose(notes: [huge], pinned: [], recalled: [])
        check(hugeCapsule.utf16.count <= 4000 && hugeCapsule.contains("1 other saved note"), "legacy-oversize-note-counted")
        var badBudget = 0, maximum = 0, badWhole = 0
        // Entries carry the label a teammate reads (first-day tidy fix 3: "the user" while the name isn't shared).
        for count in 1...300 {
            let notes = (0..<count).map { n in MemoryNote(kind: n % 3 == 0 ? "decision" : "build", text: "entry \(n) " + String(repeating: n % 2 == 0 ? "界" : "🙂", count: 30 + n % 200) + " END", author: "Jason", createdAt: Date(timeIntervalSince1970: Double(n))) }
            let text = MemoryCapsule.compose(notes: notes, pinned: Array(store.libraryPages.filter { ["North Star", "Decisions"].contains($0.title) }), recalled: [], extras: [String(repeating: "e", count: count)])
            maximum = max(maximum, text.utf16.count)
            if text.utf16.count > 4000 { badBudget += 1 }
            if text.split(separator: "\n").filter({ $0.hasPrefix("- [") }).contains(where: { !$0.contains("END (" + MemoryNames.promptLabel("Jason")) }) { badWhole += 1 }
        }
        let clean = ConversationStore(directory: root.appendingPathComponent("Clean"))
        guard case .saved = clean.saveLibraryPage(id: UUID(), section: "shared", title: "Future", body: "FUTURE-PROTECTED-SENTINEL", baseRevision: nil, author: "Jason") else { throw nativeFailure("Future fixture failed") }
        let futureCapsule = clean.memoryCapsule(query: "unrelated", notes: [])
        print("REVIEW | OBSERVED | write-protected-Future-in-continuity | included=\(futureCapsule.contains("FUTURE-PROTECTED-SENTINEL")); write protection is not a privacy boundary")
        let budgetStore = ConversationStore(directory: root.appendingPathComponent("BudgetOnly"))
        var productionOverflow: (Int, Int, Int)?
        outer: for number in 1...20 {
            for length in 5...490 {
                let notes = (0..<number).map { n in MemoryNote(kind: n % 2 == 0 ? "decision" : "build", text: String(repeating: "x", count: length), author: "Jason", createdAt: Date(timeIntervalSince1970: Double(n))) }
                let actual = budgetStore.memoryCapsule(query: "unrelated", notes: notes)
                if actual.utf16.count > 4000 { productionOverflow = (number, length, actual.utf16.count); break outer }
            }
        }
        check(productionOverflow == nil, "production-capsule-within-budget", "first overflow (notes, text length, capsule length)=\(String(describing: productionOverflow))")
        check(badBudget == 0 && badWhole == 0, "unicode-whole-entry-budget-sweep", "300 fixtures; maximum=\(maximum), overflow=\(badBudget), partial=\(badWhole)")

        let stage = WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("Staging"))
        let source = stage.sources.appendingPathComponent("fixture")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("synthetic reader output".utf8).write(to: source.appendingPathComponent("known.txt"))
        var events: [[String: Any]] = [], transports: [String: ReviewTransport] = [:]
        let room = NativeRoom(emit: { events.append($0) }, factory: { agent, _ in let t = ReviewTransport(); transports[agent] = t; return t }, trustedStorage: stage.library.appendingPathComponent("Team Workspaces"), trustedSandbox: stage, computer: ReviewComputer())
        await room.dispatch(["action":"connect", "conversationID":UUID().uuidString, "participants":["codex"], "projectFolders":[["id":"source", "name":"Fixture", "root":source.path]], "trustedFolderIDs":["source"]])
        let transport = transports["codex"]!
        func wait(_ predicate: () -> Bool) async throws {
            for _ in 0..<1000 { if predicate() { return }; try await Task.sleep(for: .milliseconds(5)) }
            throw nativeFailure("Review timed out")
        }
        func send(_ text: String, memory: String, waitBusy: Bool = false) async -> String {
            let id = UUID().uuidString
            await room.dispatch(["action":"send", "requestId":id, "text":text, "targets":["codex"], "projectMemory":memory, "waitForBusy":waitBusy])
            return id
        }
        let paths = [
            ("project", #"<<READ_PROJECT {"action":"read","folderId":"source","path":"known.txt"}>>"#, "PROJECT READER RESULT"),
            ("web", #"<<INSPECT_WEB {"url":"https://synthetic.invalid/"}>>"#, "WEB INSPECTION RESULT"),
            ("computer", #"<<COMPUTER {"action":"screenshot"}>>"#, "COMPUTER RESULT"),
            ("workspace", #"<<WORK_PROJECT {"action":"read","path":"known.txt"}>>"#, "TRUSTED STAGING HOST RESULT")
        ]
        for (name, marker, resultLabel) in paths {
            transport.responses = [marker, "Synthetic done"]
            let before = transport.prompts.count
            let id = await send("Exercise \(name)", memory: "ORIGINAL-MEMORY-SENTINEL")
            try await wait { events.contains { $0["type"] as? String == "settled" && $0["requestId"] as? String == id } }
            let prompts = Array(transport.prompts.dropFirst(before))
            check(prompts.count == 2 && prompts[1].contains(resultLabel) && prompts[1].contains("ORIGINAL-MEMORY-SENTINEL"), "\(name)-continuation-memory", "prompts=\(prompts.count); refused web/workspace requests exercise error follow-ups, no browser/network/workspace execution")
        }
        // Hold an active reply, then queue a new request with different query-selected memory.
        transport.hold = true
        let before = transport.prompts.count
        let first = await send("First request", memory: "TURN-A-REQUIRED-MEMORY")
        try await wait { transport.prompts.count > before }
        let second = await send("Queued request", memory: "TURN-B-REQUIRED-MEMORY", waitBusy: true)
        check(events.contains { $0["type"] as? String == "accepted" && $0["requestId"] as? String == second }, "queued-turn-accepted")
        transport.hold = false
        transport.complete(#"<<READ_PROJECT {"action":"read","folderId":"source","path":"known.txt"}>>"#)
        try await wait { events.contains { $0["type"] as? String == "settled" && $0["requestId"] as? String == first } }
        try await wait { events.contains { $0["type"] as? String == "settled" && $0["requestId"] as? String == second } }
        let follow = transport.prompts.dropFirst(before).first { $0.contains("PROJECT READER RESULT") } ?? ""
        check(follow.contains("TURN-A-REQUIRED-MEMORY") && !follow.contains("TURN-B-REQUIRED-MEMORY"), "active-turn-retains-own-memory-after-queue", "A=\(follow.contains("TURN-A-REQUIRED-MEMORY")), B=\(follow.contains("TURN-B-REQUIRED-MEMORY"))")
        transport.hold = true
        let rejectedBefore = transport.prompts.count
        let active = await send("Active request before rejected send", memory: "ACCEPTED-TURN-MEMORY")
        try await wait { transport.prompts.count > rejectedBefore }
        let rejected = await send(String(repeating: "x", count: 24000), memory: "REJECTED-TURN-MEMORY", waitBusy: true)
        check(events.contains { $0["type"] as? String == "rejected" && $0["requestId"] as? String == rejected }, "overbudget-turn-rejected")
        transport.hold = false
        transport.complete(#"<<READ_PROJECT {"action":"read","folderId":"source","path":"known.txt"}>>"#)
        try await wait { events.contains { $0["type"] as? String == "settled" && $0["requestId"] as? String == active } }
        let rejectedFollow = transport.prompts.dropFirst(rejectedBefore).first { $0.contains("PROJECT READER RESULT") } ?? ""
        check(rejectedFollow.contains("ACCEPTED-TURN-MEMORY") && !rejectedFollow.contains("REJECTED-TURN-MEMORY"), "rejected-send-preserves-active-memory")
        room.close()
        print("REVIEW SUMMARY | failures=\(failures)")
        if failures > 0 { exit(1) }
    }
}
