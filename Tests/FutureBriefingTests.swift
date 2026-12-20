import Foundation

// Synthetic Project -> production memory selector -> NativeRoom -> fake transport.
// The first two scenarios match the base-compatible harness saved in the handoff.
// Additional safety checks below exercise the fixed selector's APIs.
@MainActor final class FutureBriefingTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [String] = []
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false)
        self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text)
        eventHandler?(.delta("Synthetic answer")); eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic only") }
}

@main struct FutureBriefingTests {
    static var checks = 0
    static func check(_ pass: Bool, _ message: String) {
        precondition(pass, message); checks += 1; print("PASS " + message)
    }
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let baseline = ProcessInfo.processInfo.environment["FUTURE_BRIEFING_EXPECT_MISSING"] == "1"
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Future-Briefing-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        let futureID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let body = try FutureMarkdown.encode(FuturePage(preamble: FutureMarkdown.heading + "\n## North Stars\nFUTURE-NORTH-STAR Keep teammates oriented.\n", items: [FutureItem(title: "FUTURE-CARD Deliver the agreed next step", details: String(repeating: "Synthetic planning detail. ", count: 43) + "FUTURE-END")]))
        var plans: [LibraryPage] = []
        _ = Alexandria.save(&plans, id: futureID, section: LibrarySection.shared.rawValue, title: FutureStore.pageTitle, body: body, author: "Jason", baseRevision: nil, now: now)
        let newest = MemoryNote(kind: "build", text: "NOTES-STILL-INCLUDED Newest synthetic note.", author: "Eve", createdAt: now)
        let crowd = (0..<30).map { MemoryNote(kind: "build", text: "OLDER-NOTE-\($0) " + String(repeating: "older detail ", count: 20), author: "Claude", createdAt: now.addingTimeInterval(Double($0 - 100))) } + [newest]
        var transports: [String: FutureBriefingTransport] = [:], events: [[String: Any]] = []
        let stage = WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("sandbox"))
        let room = NativeRoom(emit: { events.append($0) }, factory: { agent, _ in let t = FutureBriefingTransport(); transports[agent] = t; return t }, trustedStorage: stage.library.appendingPathComponent("Team Workspaces"), trustedSandbox: stage)
        await room.dispatch(["action": "connect", "conversationID": UUID().uuidString.lowercased(), "participants": agents, "projectBrief": "Synthetic Future briefing Project."])
        check(events.contains { $0["type"] as? String == "ready" }, "fake teammates connect")

        @MainActor func fixture(_ name: String, notes: [MemoryNote], pages: [LibraryPage], expectFuture: Bool, corrected: MemoryNote? = nil) async throws {
            let library = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
            var project = Project(); project.name = "Synthetic " + name; project.memory = notes
            project.library = try ProjectMemory.updatedPages(pages, notes: notes, roomID: nil, requestID: "synthetic", now: now)
            var conversation = Conversation(); conversation.projectID = project.id
            try JSONEncoder().encode(ConversationWorkspace(activeID: conversation.id, conversations: [conversation], projects: [project])).write(to: library.appendingPathComponent("workspace.json"))
            let store = ConversationStore(directory: library, transportFactory: { _, _ in preconditionFailure("Only NativeRoom's fake transports may be used") }, environment: .init(staging: true, library: library), workspaceSandbox: stage)
            check(store.storageError == nil, name + " opens a synthetic Project")
            let selected = store.memorySelection(query: "Hello teammates", now: now)
            if !baseline {
                check(!selected.text.contains("No curated notes in this window"), "empty generated prose consumes no capsule space")
                check(store.alexandriaMemoryContext(now: now, excluding: Set(notes.map(\.id))).isEmpty, "generated summaries do not duplicate removable saved-note entries")
            }
            check(selected.text.utf16.count <= 4_000, name + " briefing stays within 4000 UTF-16 units (\(selected.text.utf16.count))")
            for agent in agents {
                let request = UUID().uuidString
                await room.dispatch(["action": "send", "requestId": request, "targets": [agent], "text": "Hello teammates", "projectMemory": selected.text, "projectMemoryManifest": selected.manifest.json, "history": [[String: String]]()])
                for _ in 0..<800 {
                    if events.contains(where: { $0["type"] as? String == "settled" && $0["requestId"] as? String == request }) { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                check(events.contains { $0["type"] as? String == "settled" && $0["requestId"] as? String == request }, name + " " + agent + " settles")
                let prompt = transports[agent]!.prompts.last!
                print("MEASURE | \(name) | \(agent) | capsule=\(selected.text.utf16.count) | prompt=\(prompt.utf16.count) | future=\(prompt.contains("FUTURE-END")) | notes=\(selected.manifest.notes.count)")
                check(prompt.contains("FUTURE-END") == expectFuture, name + " Future " + (expectFuture ? "present" : "missing") + " in actual " + agent + " prompt")
                if !notes.isEmpty { check(prompt.contains(newest.text), name + " notes still reach " + agent) }
                if let corrected {
                    check(prompt.contains(corrected.text) && selected.manifest.notes.contains(corrected.id), "correction survives Future reservation for " + agent)
                    check(!prompt.contains("SUPERSEDED-FACT"), "superseded content stays out for " + agent)
                }
                if !baseline && name == "oversized" {
                    check(prompt.contains("Future is incomplete") && prompt.contains(Alexandria.pageLink(id: futureID)), "oversized Future has a plain warning and lookup link for " + agent)
                    check(!prompt.contains("<<UPDATE_FUTURE"), "incomplete Future cannot invite replacing the unseen plan")
                }
                if let path = ProcessInfo.processInfo.environment["FUTURE_BRIEFING_EVIDENCE"] {
                    try prompt.write(to: URL(fileURLWithPath: path).appendingPathComponent(name + "-" + agent + ".prompt.txt"), atomically: true, encoding: .utf8)
                    try selected.text.write(to: URL(fileURLWithPath: path).appendingPathComponent(name + ".capsule.txt"), atomically: true, encoding: .utf8)
                }
            }
            store.disconnect()
        }
        print("MEASURE | base-compatible fixture | Future body=\(body.utf16.count) | mode=\(baseline ? "base" : "head")")
        try await fixture("empty-briefing-pages", notes: [], pages: plans, expectFuture: !baseline)
        try await fixture("crowded-notes", notes: crowd, pages: plans, expectFuture: !baseline)
        if !baseline {
            var original = MemoryNote(kind: "decision", text: "SUPERSEDED-FACT", author: "Claude", createdAt: now.addingTimeInterval(-200))
            let correction = MemoryNote(kind: "decision", text: "CORRECTION-SAFEGUARD Use the user's corrected plan.", author: "Jason", createdAt: now.addingTimeInterval(-150), claim: .jasonDecision, corrects: original.id)
            original.outdatedAt = now; original.replacedBy = correction.id
            try await fixture("correction", notes: [original, correction] + crowd, pages: plans, expectFuture: true, corrected: correction)
            var huge = plans; huge[0].body += String(repeating: "\nOVERSIZED-DETAIL 🪐", count: 1000)
            try await fixture("oversized", notes: crowd, pages: huge, expectFuture: false)
            var read = NativeProjectReadRequest(action: AlexandriaReader.readAction)
            read.pageID = futureID.uuidString; read.lineCount = 100
            let lookup = try AlexandriaReader.perform(read, pages: huge)
            check(lookup["state"] as? String == "read" && (lookup["text"] as? String)?.contains("FUTURE-NORTH-STAR") == true, "oversized Future's lookup reference returns actual plan text")
            check(try AlexandriaReader.perform(read, pages: [])["state"] as? String == "missing", "lookup cannot cross Projects")

            // Future must not cost even one correction under saturation. Measure the
            // counterfactual without Future, including the compact-guidance edge case.
            var usedCompactGuidance = false
            for count in 1...12 {
                let corrections = (0..<count).map { MemoryNote(kind: "decision", text: "CORRECTION-\($0) " + String(repeating: "corrected detail ", count: 27), author: "Jason", createdAt: now.addingTimeInterval(Double($0)), claim: .jasonDecision, corrects: UUID()) }
                let without = MemoryCapsule.select(notes: corrections, pinned: [], recalled: [])
                let with = MemoryCapsule.select(notes: corrections, pinned: [], recalled: [], future: huge)
                check(Set(without.manifest.notes).isSubset(of: Set(with.manifest.notes)), "Future displaces no corrections with \(count) corrections")
                check(with.text.utf16.count <= 4_000 && with.text.contains("Future is incomplete") && with.text.contains(Alexandria.pageLink(id: futureID)), "saturated corrections retain a bounded Future warning and lookup (\(count))")
                check(with.text.contains("Only the user") && with.text.contains("One-on-one") || with.text.contains(TeamMemory.howTo), "save guidance preserves authority and private-note safeguards (\(count))")
                usedCompactGuidance = usedCompactGuidance || with.text.contains(FutureBriefing.compactSaveGuidance)
            }
            check(usedCompactGuidance, "saturation exercises compact guidance instead of dropping corrections")
        }
        room.close()
        print("PASS FutureBriefingTests: \(checks) checks; all teammates synthetic")
    }
}
