import Foundation

@MainActor private final class PolishTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    static var sends = 0
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-polish-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { Self.sends += 1 }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic only") }
}

@main struct PassFivePolishTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let files = FileManager.default
        let base = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("PassFivePolish-" + UUID().uuidString)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        let oldBrief = AgentBriefing.folderOverride, oldSetup = SetupModel.folderOverride
        AgentBriefing.folderOverride = base.appendingPathComponent("About")
        SetupModel.folderOverride = base.appendingPathComponent("Setup")
        defer { AgentBriefing.folderOverride = oldBrief; SetupModel.folderOverride = oldSetup }
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1; print((value ? "PASS " : "FAIL ") + label)
            if !value { failures += 1 }
        }
        for sql in [false, true] {
            let root = base.appendingPathComponent(sql ? "SQLite" : "JSON")
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            let environment = WorkspaceEnvironment(staging: true, library: root)
            func open() -> ConversationStore {
                ConversationStore(directory: root, transportFactory: { _, _ in PolishTransport() }, environment: environment, workspaceSandbox: environment, sqlite: sql)
            }
            var store: ConversationStore! = open()
            check(store.storageError == nil && store.isBootstrapRoom(store.conversation), "fresh library presents an empty state, not a default room (SQLite: \(sql))")
            check(store.targets.isEmpty && store.conversations.filter { !store.isBootstrapRoom($0) }.isEmpty, "bootstrap has no recipients or presentable rooms")
            let anchorID = store.conversation.id
            check(store.save(), "fresh empty state saved")
            weak var previousOwner = store
            store.disconnect(); store = nil
            for _ in 0..<100 {
                if previousOwner == nil { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            check(previousOwner == nil, "original owner releases the library lock before restart")
            store = open()
            check(store.storageError == nil && store.conversation.id == anchorID && store.isBootstrapRoom(store.conversation), "restart preserves the empty state without inventing another room")
            var touched = store.conversation; touched.draft = "Keep my draft"
            check(!store.isBootstrapRoom(touched), "an unsent draft is not hidden")
            touched = store.conversation; touched.messages = [Message(author: "You", text: "Keep my history", state: "sent")]
            check(!store.isBootstrapRoom(touched), "a used room is not hidden")
            touched = store.conversation; touched.identities["codex"] = ProviderIdentity(id: "synthetic-existing")
            check(!store.isBootstrapRoom(touched), "a saved provider session is not hidden")
            touched = store.conversation; touched.roomMembers = ["codex"]
            check(!store.isBootstrapRoom(touched), "an explicitly created room is not hidden")
            touched = store.conversation; touched.title = "My ideas"
            check(!store.isBootstrapRoom(touched), "a renamed room is not hidden")
            var project = Project(); project.name = "My Project"; project.participants = ["codex"]
            check(store.createProject(project, conversationTitle: "Get started", reconnect: false, focusedAgent: "codex"), "a person can choose the same name for a real room")
            check(!store.isBootstrapRoom(store.conversation), "a user-created Get started room remains visible")
            let realID = store.conversation.id
            store.conversation.draft = "Preserve this draft"
            check(store.save(), "real room saved")
            check(store.retireUnusedPlaceholder(keeping: project.id), "setup can retire only the untouched automatic placeholder")
            check(store.savedConversation(anchorID) == nil && store.savedConversation(realID)?.draft == "Preserve this draft", "retirement keeps the real room and its draft")
            check(store.conversations.count == 1 && !store.isBootstrapRoom(store.conversation), "first real Project leaves no ghost room behind")
            store.disconnect(); store = nil
        }
        // Exercise the real setup cleanup and then reopen each storage backend.
        // Snapshot the entire inactive room, not just its draft text.
        let attachment = Attachment(name: "keep.txt", mimeType: "text/plain", data: Data("Keep attachment".utf8))
        let cases: [(String, (inout Conversation) -> Void)] = [
            ("draft", { $0.draft = "Keep my unsent text" }),
            ("whitespace draft", { $0.draft = " \n " }),
            ("draft attachment", { $0.draftAttachments = [attachment] }),
            ("queued text", { $0.queuedText = "Keep my queued addition" }),
            ("queued attachment", { $0.queuedAttachments = [attachment] }),
            ("renamed room", { $0.title = "My ideas" }),
            ("provider session", { $0.identities["codex"] = ProviderIdentity(id: "synthetic-keep") }),
            ("explicit membership", { $0.roomMembers = ["codex"] }),
            ("focused teammate", { $0.focusedAgent = "codex" }),
            ("draft question", { $0.draftAskID = UUID() }),
            ("remote membership", { $0.remoteParticipants = ["synthetic-remote"] }),
            ("round preference", { $0.conversationRounds = 2 }),
            ("archive link", { $0.archiveRoomID = UUID() }),
            ("archived room", { $0.archived = true }),
            ("unread room", { $0.unread = true }),
            ("selected recipient", { $0.recipient = "codex" }),
            ("message history", { $0.messages = [Message(author: "You", text: "Keep history", state: "sent")] })
        ]
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        for sql in [false, true] {
            for (index, item) in cases.enumerated() {
                let root = base.appendingPathComponent("Preservation-\(sql)-\(index)")
                try files.createDirectory(at: root, withIntermediateDirectories: true)
                let environment = WorkspaceEnvironment(staging: true, library: root)
                func open() -> ConversationStore {
                    ConversationStore(directory: root, transportFactory: { _, _ in PolishTransport() }, environment: environment, workspaceSandbox: environment, sqlite: sql)
                }
                var store: ConversationStore! = open()
                let originalID = store.conversation.id, placeholderID = store.conversation.projectID!
                item.1(&store.conversation)
                check(store.save(), "save fixture: \(item.0), SQLite: \(sql)")
                var real = Project(); real.name = "Setup Project"; real.participants = ["codex"]
                check(store.createProject(real, conversationTitle: "Real room", reconnect: false, focusedAgent: "codex"), "setup creates real Project: \(item.0)")
                let before = try encoder.encode(store.savedConversation(originalID))
                check(!store.retireUnusedPlaceholder(keeping: real.id), "cleanup refuses used placeholder: \(item.0), SQLite: \(sql)")
                check(store.projects.contains { $0.id == placeholderID } && store.savedConversation(originalID) != nil, "cleanup retains room and Project: \(item.0)")
                weak var previousOwner = store
                store.disconnect(); store = nil
                for _ in 0..<100 {
                    if previousOwner == nil { break }
                    try await Task.sleep(for: .milliseconds(20))
                }
                check(previousOwner == nil, "preservation fixture releases library lock")
                store = open()
                let after = try encoder.encode(store.savedConversation(originalID))
                check(store.storageError == nil && before == after && store.projects.contains { $0.id == placeholderID }, "all saved room state survives cleanup and restart: \(item.0), SQLite: \(sql)")
                store.disconnect(); store = nil
            }
        }
        check(PolishTransport.sends == 0, "empty state and room setup send no provider turns")
        let app = try String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)
        check(app.contains("Text(\"ROOMS\")") && !app.contains("Text(\"CONVERSATIONS\")"), "sidebar heading renamed (source wiring, not visual proof)")
        check(app.contains("Open floor: nobody needs a turn to talk") && !app.contains("Real room:"), "open-floor wording corrected")
        check(app.contains("CommandGroup(replacing: .sidebar)") && !app.contains("CommandMenu(\"View\")"), "sidebar command uses the native View menu (source wiring, not visual proof)")
        check(app.contains("if store.isBootstrapRoom(store.conversation) { emptyRoomsView }") && app.components(separatedBy: "!store.isBootstrapRoom($0)").count - 1 >= 2, "empty state and deck/column filters are wired")
        print("PassFivePolishTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
