import Foundation

@MainActor private final class IdentityTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [String] = []
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        identity = saved ?? ProviderIdentity(id: UUID().uuidString, started: false)
        return identity!
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text)
        eventHandler?(.delta("Synthetic reply"))
        eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic transport") }
}

@main struct LocalOpenClawIdentityTests {
    static var checks = 0
    static func check(_ value: Bool, _ label: String) throws {
        guard value else { throw nativeFailure("FAIL: " + label) }
        checks += 1; print("PASS: " + label)
    }
    @MainActor static func checkPrompts(_ history: [[String: String]]) async throws {
        var transports: [String: IdentityTransport] = [:]
        var settled = false
        let room = NativeRoom(emit: { event in
            if event["type"] as? String == "settled" { settled = true }
        }, factory: { agent, _ in
            let transport = IdentityTransport(); transports[agent] = transport; return transport
        })
        defer { room.close() }
        await room.dispatch(["action": "connect", "conversationID": UUID().uuidString, "participants": ["claude", "codex"]])
        await room.dispatch(["action": "send", "requestId": UUID().uuidString,
                             "text": "Review the prior discussion", "targets": ["claude", "codex"], "history": history])
        for _ in 0..<300 {
            if settled { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try check(settled, "synthetic teammates finish without real provider connections")
        for agent in ["claude", "codex"] {
            let prompt = transports[agent]?.prompts.first ?? ""
            try check(prompt.contains("LEGACY_EVE_HISTORY_719"), "saved Eve history reaches " + agent + " prompt")
            try check(!prompt.contains("UNRECOGNIZED_AUTHOR_719"), "history author allowlist still excludes unrelated authors for " + agent)
        }
    }
    @MainActor static func main() async throws {
        let files = FileManager.default
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("LocalSeatIdentity-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let initial = WorkspacePreferences()
        defer { LocalOpenClawSeat.activate(initial); try? files.removeItem(at: root) }
        func environment(_ folder: URL) -> WorkspaceEnvironment { WorkspaceEnvironment(staging: false, library: folder) }
        func store(_ folder: URL, sqlite: Bool = false) -> ConversationStore {
            let env = environment(folder)
            return ConversationStore(directory: folder, environment: env, workspaceSandbox: env, sqlite: sqlite)
        }
        // Encode an actual pre-setting library, including its existing transcript.
        var project = Project(); project.name = "Existing library"
        var conversation = Conversation(); conversation.projectID = project.id
        conversation.messages = [Message(author: "Jason", text: "Prior request", state: "sent"),
                                 Message(author: "Eve", text: "LEGACY_EVE_HISTORY_719", state: "completed")]
        let snapshot = ConversationWorkspace(activeID: conversation.id, conversations: [conversation], projects: [project])
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as! [String: Any]
        var oldPreferences = object["preferences"] as! [String: Any]
        oldPreferences.removeValue(forKey: "localOpenClawDisplayName")
        oldPreferences.removeValue(forKey: "localOpenClawAuthorAliases")
        object["preferences"] = oldPreferences
        let existing = root.appendingPathComponent("existing")
        try files.createDirectory(at: existing, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object).write(to: existing.appendingPathComponent("workspace.json"))
        do {
            let opened = store(existing)
            try check(opened.storageError == nil && names["eve"] == "Eve", "existing library keeps the Eve seat label")
            try check(opened.preferences.localOpenClawDisplayName == "Eve", "missing old preference migrates to Eve")
            try check(opened.conversation.messages == conversation.messages, "migration preserves saved authors and transcript content")
            let history = opened.conversation.messages.map { ["author": $0.author, "text": $0.text, "state": $0.state] }
                + [["author": "Unknown", "text": "UNRECOGNIZED_AUTHOR_719", "state": "completed"]]
            try await checkPrompts(history)
        }
        do {
            let reopened = store(existing)
            try check(reopened.storageError == nil && names["eve"] == "Eve", "migrated Eve setting survives reopen")
        }
        let fresh = root.appendingPathComponent("fresh")
        do {
            let opened = store(fresh)
            try check(opened.storageError == nil && names["eve"] == "Your teammate", "fresh library calls the unnamed seat “Your teammate”")
            try check(opened.preferences.localOpenClawDisplayName == "Your teammate", "fresh seat name is a saved preference")
            // Legacy history must also survive the allowlist when the active name is neutral.
            try await checkPrompts([["author": "Eve", "text": "LEGACY_EVE_HISTORY_719", "state": "completed"],
                                    ["author": "Unknown", "text": "UNRECOGNIZED_AUTHOR_719", "state": "completed"]])
            try check(opened.setLocalOpenClawDisplayName("Trace"), "entered local seat name saves")
            try check(names["eve"] == "Trace", "entered seat name is used verbatim")
            try check(!opened.setLocalOpenClawDisplayName("Claude"), "duplicate provider name is refused without relabeling")
        }
        do {
            let reopened = store(fresh)
            try check(reopened.storageError == nil && names["eve"] == "Trace", "entered seat name survives library reopen")
            try check(reopened.setLocalOpenClawDisplayName("Hedy"), "a second configured name saves")
        }
        do {
            let reopened = store(fresh)
            try check(reopened.storageError == nil && names["eve"] == "Hedy", "configured name stays saved")
            try check(LocalOpenClawSeat.authorAliases.isSuperset(of: ["Eve", "OpenClaw", "Your teammate", "Trace", "Hedy"]), "legacy, unnamed and prior configured authors survive renames")
            for author in ["Eve", "OpenClaw", "Your teammate", "Trace", "Hedy"] {
                let reply = Message(author: author, text: "Answer\n<<ASK_JASON {\"question\":\"Choose?\",\"choices\":[]}>>", state: "completed")
                try check(reply.forDisplay.author == author && !reply.forDisplay.text.contains("<<ASK_JASON"), "forDisplay preserves author and hides markers: " + author)
                for theme in [ThemePalette.midnight, .parchment] {
                    try check(theme.identity(author) == theme.identity("OpenClaw"), "local seat theme alias remains recognized: " + author)
                    try check(theme.chipFill(author) == theme.chipFill("OpenClaw"), "local seat chip background remains recognized: " + author)
                }
            }
            try check(reopened.preferences.localOpenClawAuthorAliases.contains("Trace"), "previous name is stored with the library")
        }
        let freshAgain = root.appendingPathComponent("another-fresh")
        do {
            let opened = store(freshAgain)
            try check(opened.storageError == nil && names["eve"] == "Your teammate", "one library's custom name never becomes another library's default")
        }
        // Older single-conversation libraries and v1 workspaces did not contain preferences.
        let legacy = root.appendingPathComponent("legacy")
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        try JSONEncoder().encode(conversation).write(to: legacy.appendingPathComponent("conversation.json"))
        do {
            let opened = store(legacy)
            try check(opened.storageError == nil && names["eve"] == "Eve", "legacy conversation-only library keeps Eve")
        }
        object["version"] = 1; object.removeValue(forKey: "preferences")
        let v1 = try JSONDecoder().decode(ConversationWorkspace.self, from: JSONSerialization.data(withJSONObject: object))
        try check(v1.preferences.localOpenClawDisplayName == "Eve", "v1 workspace without preferences keeps Eve")
        object["preferences"] = NSNull()
        let v1Null = try JSONDecoder().decode(ConversationWorkspace.self, from: JSONSerialization.data(withJSONObject: object))
        try check(v1Null.preferences.localOpenClawDisplayName == "Eve", "v1 workspace with null preferences keeps Eve")
        // The existing JSON-to-SQLite importer must carry the setting without a schema fork.
        let sqlite = root.appendingPathComponent("sqlite")
        do {
            let opened = store(sqlite, sqlite: true)
            try check(opened.storageError == nil && opened.savesToSQLite && opened.setLocalOpenClawDisplayName("Glyph"), "SQLite library saves a chosen seat name")
        }
        do {
            let reopened = store(sqlite, sqlite: true)
            try check(reopened.storageError == nil && names["eve"] == "Glyph", "SQLite reopen preserves the chosen seat name")
        }
        print("PASS: \(checks) local seat identity and migration checks")
    }
}
