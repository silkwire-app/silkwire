import Foundation
import AppKit
import CoreGraphics

// focused-update-1, part 2: brief size before and after, per teammate. One short, text-only
// message in a large synthetic Staging room set up like Jason's: a granted source folder with
// trusted Staging, computer control on, Alexandria (with Decisions), room search, note
// replacement, 4,200 messages (the latest 200 supplied). Scripted teammates that declare
// capability delivery, as all four real local transports do. Nothing reaches a provider or the
// Mac. Only APIs on ffecc9c are used, so the same file measures both versions.

@MainActor final class MeasureSeat: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var deliversCapabilities: Bool { true }
    var sent: [(text: String, capabilities: String)] = []
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        sent.append((text, capabilities))
        eventHandler?(.delta("Sounds good.")); eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic transport") }
}

@MainActor final class MeasureScreen: ComputerDriving {
    var backendName = "synthetic"
    var lastSyntheticEvent = Date.distantPast
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget(appName: "TextEdit", bundleID: nil, windowTitle: nil) }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot { throw nativeFailure("not used") }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] { [:] }
}

@main struct SlimBriefMeasureTests {
    static func history(_ count: Int, size: Int, authors: [String]) -> [[String: String]] {
        (0..<count).map { index in
            let author = authors[index % authors.count]
            let body = "Synthetic \(author) message \(index) about the Silkwire greeting app, its build, the review notes and next steps. "
            return ["author": author, "text": String(String(repeating: body, count: max(1, size / body.count)).prefix(size)), "state": author == "Jason" ? "sent" : "completed"]
        }
    }
    @MainActor static func main() async throws {
        setbuf(stdout, nil); _ = NSApplication.shared
        let version = ProcessInfo.processInfo.environment["BRIEF_VERSION"] ?? "this build"
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("SlimBriefMeasure-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let oldGrok = GrokSeat.current, oldBrief = AgentBriefing.folderOverride
        defer { GrokSeat.activate(oldGrok); AgentBriefing.folderOverride = oldBrief }
        var grok = GrokTeammatePreferences(); grok.created = true; grok.name = "Grok"; GrokSeat.activate(grok)
        AgentBriefing.folderOverride = root.appendingPathComponent("About You")
        let stage = WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("Staging"))
        let source = stage.sources.appendingPathComponent("silkwire")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try "synthetic".write(to: source.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)

        // A library store, only to build the saved-notes block the app sends (memorySelection).
        let library = root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        var project = Project(); project.name = "Synthetic Silkwire"; project.participants = ["claude", "codex", "eve", "grok"]
        project.memory = (0..<12).map { MemoryNote(kind: "decision", text: "Synthetic decision \($0): keep greetings short and review every build.", author: "Claude") }
        let room = Conversation()
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project])
        workspace.conversations[0].projectID = project.id
        try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
        let store = ConversationStore(directory: library, transportFactory: { _, _ in MeasureSeat() }, sqlite: false)
        for (title, body) in [("Decisions", "Decision: the Staging dock stays TEAL."), ("North Star", "A team room that never blocks the conversation.")] {
            _ = store.saveLibraryPage(id: UUID(), section: LibrarySection.shared.rawValue, title: title, body: body, baseRevision: nil)
        }
        let message = "Thanks, that works."
        let memory = store.memorySelection(query: message).text
        let pages = store.libraryPages
        store.shutdown()

        var seats: [String: MeasureSeat] = [:]
        var events: [[String: Any]] = []
        let center = ComputerControlCenter(root: root.appendingPathComponent("Computer Control"), driver: MeasureScreen(), live: false, initialIdle: 3600)
        let nativeRoom = NativeRoom(emit: { events.append($0) }, factory: { agent, _ in let s = MeasureSeat(); seats[agent] = s; return s },
                                    trustedStorage: stage.library.appendingPathComponent("Team Workspaces"), trustedSandbox: stage, computer: center)
        nativeRoom.libraryProvider = { $0 == project.id ? pages : nil }
        let roomID = UUID()
        nativeRoom.roomHistoryProvider = { _ in nil }
        nativeRoom.memoryReplacer = { _, _, _ in [:] }
        let team = ["claude", "codex", "eve", "grok"]
        let brief = String(String(repeating: "Synthetic Project brief: build and review the greeting app together, with owners, review rules and release steps. ", count: 30).prefix(2_000))
        await nativeRoom.dispatch(["action": "connect", "conversationID": roomID.uuidString.lowercased(), "projectID": project.id.uuidString.lowercased(), "participants": team,
                                   "projectBrief": brief, "projectFolders": [["id": "silkwire", "name": "Silkwire source", "root": source.path]], "trustedFolderIDs": ["silkwire"]])
        let end = Date().addingTimeInterval(20)
        while !team.allSatisfy({ agent in events.contains { $0["type"] as? String == "connection" && $0["agent"] as? String == agent && $0["state"] as? String == "connected" } }), Date() < end {
            try await Task.sleep(for: .milliseconds(10))
        }
        let request = UUID().uuidString
        await nativeRoom.dispatch(["action": "send", "requestId": request, "text": message, "targets": team, "projectMemory": memory,
                                   "history": history(200, size: 1_400, authors: ["Jason", "Claude", "Codex", "Eve", "Grok"]), "historyTotal": 4_200])
        let settle = Date().addingTimeInterval(30)
        while !events.contains(where: { $0["type"] as? String == "settled" && $0["requestId"] as? String == request }), Date() < settle { try await Task.sleep(for: .milliseconds(10)) }
        nativeRoom.close()

        var rows: [[String: Any]] = []
        for agent in team {
            guard let first = seats[agent]?.sent.first else { print("MISSING \(agent): nothing was sent"); continue }
            let context = events.last { $0["type"] as? String == "context" && $0["agent"] as? String == agent && $0["requestId"] as? String == request }
            let components = context?["components"] as? [String: Int] ?? [:]
            let total = first.text.utf16.count + first.capabilities.utf16.count
            print("BRIEF \(version) \(agent): snapshot \(first.capabilities.utf16.count) chars + prompt \(first.text.utf16.count) chars = \(total) chars; components \(components.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
            rows.append(["agent": agent, "snapshot": first.capabilities.utf16.count, "prompt": first.text.utf16.count, "total": total, "components": components])
        }
        if let out = ProcessInfo.processInfo.environment["BRIEF_JSON"] {
            try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: out))
        }
        exit(rows.count == team.count ? 0 : 1)
    }
}
