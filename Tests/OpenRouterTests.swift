import Darwin
import Foundation

// In-process HTTP server. The injected URLSession handles every URL through this protocol.
private final class RouterStub: URLProtocol {
    struct Request { let path: String; let method: String; let body: Data; let authOnly: Bool }
    static let lock = NSLock()
    static var requests: [Request] = []
    static let key = "sk-or-v1-round3-fixture-" + UUID().uuidString
    static var status = 200
    enum Mode { case clean, searching, unreported, echoed, unlimited }
    static var mode = Mode.clean
    static var captured: [Request] { lock.lock(); defer { lock.unlock() }; return requests }
    static var chats: [Request] { captured.filter { $0.path == "/api/v1/chat/completions" } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 2048)
            while true {
                let count = stream.read(&bytes, maxLength: bytes.count)
                if count <= 0 { break }
                body.append(contentsOf: bytes.prefix(count))
            }
        }
        let url = request.url!
        let otherHeaders = request.allHTTPHeaderFields?.filter { $0.key.lowercased() != "authorization" } ?? [:]
        let authOnly = request.value(forHTTPHeaderField: "Authorization") == "Bearer " + Self.key
            && !url.absoluteString.contains(Self.key) && !otherHeaders.contains { $0.value.contains(Self.key) }
            && body.range(of: Data(Self.key.utf8)) == nil
        Self.lock.lock()
        Self.requests.append(Request(path: url.path, method: request.httpMethod ?? "", body: body, authOnly: authOnly))
        Self.lock.unlock()
        let response = HTTPURLResponse(url: url, statusCode: Self.status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let json: String
        switch (Self.status, url.path) {
        case (200, "/api/v1/models/user"):
            json = #"{"data":[{"id":"example/writer","name":"Writer","architecture":{"input_modalities":["text"],"output_modalities":["text"]}},{"id":"example/image","name":"Image","architecture":{"input_modalities":["text"],"output_modalities":["image"]}}]}"#
        case (200, "/api/v1/key"):
            let limit = Self.mode == .unlimited ? "null" : "5"
            json = #"{"data":{"limit":\#(limit),"usage":0.0123,"label":"\#(Self.key)"}}"#
        case (200, "/api/v1/chat/completions"):
            let model = Self.mode == .echoed ? Self.key : "example/resolved"
            let usage = Self.mode == .unreported ? "{}" :
                #"{"server_tool_use":{"web_search_requests":\#(Self.mode == .searching ? 2 : 0)},"cost":0.0004}"#
            json = #"{"model":"\#(model)","choices":[{"finish_reason":"stop","message":{"content":"\#(Self.key)"}}],"usage":\#(usage)}"#
        default: json = Self.key
        }
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main struct OpenRouterTests {
    @MainActor static func main() async throws {
        defer { fflush(stdout) }
        let fm = FileManager.default
        let root = SilkwireTemporary.directory.appendingPathComponent("router-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var count = 0
        func check(_ yes: Bool, _ label: String) throws {
            guard yes else { throw nativeFailure("FAILED: " + label) }
            count += 1; print("PASS " + label)
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RouterStub.self]
        var keys: [UUID: String] = [:]
        let client = OpenRouterClient(session: URLSession(configuration: config), read: { id in
            guard let key = keys[id] else { throw nativeFailure("No synthetic key.") }; return key
        }, write: { keys[$0] = $1 })
        RouterStub.status = 401
        do { _ = try await client.models(key: RouterStub.key); throw nativeFailure("Expected a rejected key.") }
        catch { try check(OpenRouterClient.problem(error).contains("rejected"), "plain rejected-key message") }
        RouterStub.status = 200
        let models = try await client.models(key: RouterStub.key)
        try check(models.map(\.id) == ["example/writer"], "catalog lists text models only")
        let directory = root.appendingPathComponent("library", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        let library = directory.resolvingSymlinksInPath()
        let env = WorkspaceEnvironment(staging: true, library: library)
        AgentBriefing.folderOverride = root.appendingPathComponent("About You")
        defer { AgentBriefing.folderOverride = nil }
        var profile = UserProfile(); profile.preferredName = "about-you-canary"; profile.shareIntroduction = true
        try AgentBriefing.save(profile)
        try "team-brief-canary".write(to: AgentBriefing.briefURL, atomically: true, encoding: .utf8)
        var nativeConnections = 0
        func opened() throws -> ConversationStore {
            let store = ConversationStore(directory: library, transportFactory: { agent, _ in
                nativeConnections += 1; return UnavailableRemoteTestTransport(agent: agent)
            }, environment: env, workspaceSandbox: env, sqlite: true)
            if let error = store.storageError { throw nativeFailure("Synthetic library startup: " + error) }
            store.openRouter = client; return store
        }
        var store: ConversationStore! = try opened()
        func reopen() async throws {
            store.shutdown()
            store = nil
            // A real quit releases the lock. Queued callbacks in this single-process
            // fixture can briefly retain the old store after shutdown.
            let lock = library.appendingPathComponent(".conversation.lock")
            let deadline = ContinuousClock.now.advanced(by: .seconds(20))
            while true {
                let fd = Darwin.open(lock.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { throw nativeFailure("Missing synthetic library lock.") }
                let available = flock(fd, LOCK_EX | LOCK_NB) == 0
                Darwin.close(fd)
                if available { break }
                guard ContinuousClock.now < deadline else { throw nativeFailure("Synthetic store did not release its lock.") }
                try await Task.sleep(for: .milliseconds(10))
            }
            store = try opened()
        }
        var project = Project(); project.name = "Synthetic guide"; project.brief = "private-project-canary"
        try check(store.createProject(project, conversationTitle: "Collaboration", reconnect: false), "synthetic project")
        try AgentBriefing.setShared(true, project: project.id)
        store.conversation.messages = [Message(author: ReplyScroll.userAuthor, text: "another-room-canary", state: "completed")]
        try check(store.save(), "other room saved")
        let ordinaryRoom = store.conversation.id
        let first = OpenRouterSeat(name: "Guide writer", job: "job-canary", model: models[0].id)
        let second = OpenRouterSeat(name: "Guide editor", job: "editor-canary", model: models[0].id)
        let beforeSave = RouterStub.captured.count
        try store.saveOpenRouterSetup(first, replacementKey: RouterStub.key, createRoom: true)
        let roomA = store.conversation.id
        try store.saveOpenRouterSetup(second, replacementKey: RouterStub.key, createRoom: true)
        let roomB = store.conversation.id
        try store.saveOpenRouterSetup(second, replacementKey: "", createRoom: false)
        try check(keys.count == 2 && RouterStub.captured.count == beforeSave, "save, edit and room creation send no requests")
        try check(OpenRouterKeychainAccess(bundleIdentifier: "app.silkwire.staging", preview: false).service == "app.silkwire.openrouter.staging.v1", "Staging has a dedicated service name")
        var unsafe = first
        unsafe.job = RouterStub.key
        do {
            try store.saveOpenRouterSetup(unsafe, replacementKey: RouterStub.key, createRoom: false)
            throw nativeFailure("Expected rejection.")
        } catch { try check(OpenRouterClient.problem(error).contains("API key field"), "a key in teammate metadata cannot be saved") }

        let prompt = Message(author: ReplyScroll.userAuthor, text: "history-canary", state: "completed")
        var legacy = Message(author: first.agent, text: "Existing partial answer", state: "streaming")
        legacy.openRouterReceipt = OpenRouterReceipt(model: "legacy/model", promptID: prompt.id)
        let stopped = Message(author: first.agent, text: "Earlier interrupted answer", state: "interrupted")
        store.updateConversation(roomA) { $0.messages = [prompt, stopped, legacy] }
        let draftA = "  draft-canary A\n"
        let draftB = "draft-canary B"
        store.setDraft(draftA, for: roomA)
        store.setDraft(draftB, for: roomB)
        store.setDraft(RouterStub.key, for: roomB)
        try check(store.conversation.draft == draftB, "pasting a credential preserves the previous draft")
        // OpenRouter chat 1: room sending is on (OpenRouterChatTests). A legacy reply has no Retry:
        // Retry belongs to the person's own undelivered message.
        store.sendOpenRouter(in: roomA, retrying: legacy.id)
        store.sendOpenRouter(in: roomA, retrying: stopped.id)
        try check(RouterStub.chats.isEmpty, "retrying a legacy interrupted reply sends nothing")
        let clean = try await client.checkSetup(model: first.model, key: RouterStub.key)
        try check(clean.searchCount == 0 && clean.model == "example/resolved" && clean.label.contains("$0.0004"), "manual check reports zero searches, resolved model and charge")
        try check(RouterStub.chats.count == 1 && RouterStub.captured.count == beforeSave + 1, "manual Check made exactly one request")
        let wire = RouterStub.chats[0]
        let expected: NSDictionary = ["model":first.model, "messages":[["role":"user", "content":"Reply with the word ready."]], "max_tokens":4]
        let body = try JSONSerialization.jsonObject(with: wire.body) as? NSDictionary
        try check(wire.method == "POST" && body == expected, "exact fixed sentence and token cap on the wire; no web plugin")

        RouterStub.mode = .searching
        let newDraft = "Next room message after Check."
        store.setDraft(newDraft, for: roomB)
        _ = store.selectConversation(ordinaryRoom, reconnect: false)
        store.setDraft("Ordinary room draft.", for: ordinaryRoom)
        store.send()
        _ = store.selectConversation(roomA, reconnect: true)
        store.connect()
        try check(store.sendBlockedReason == nil && store.canSubmit, "an OpenRouter room with a draft can send")
        try check(store.save(), "blocked drafts saved locally")
        try await reopen()
        _ = store.selectConversation(roomA, reconnect: true)
        store.sendOpenRouter(in: roomA, retrying: legacy.id)
        try store.saveOpenRouterSetup(first, replacementKey: RouterStub.key, createRoom: false)
        let restored = store.savedConversation(roomA)?.messages ?? []
        try check(restored.count == 3 && Array(restored.prefix(2)) == [prompt, stopped],
                  "restart retains original prompt and interrupted answer without adding a retry")
        let last = restored.last
        try check(last?.id == legacy.id && last?.author == legacy.author && last?.text == legacy.text &&
                  last?.openRouterReceipt == legacy.openRouterReceipt && last?.state == "unconfirmed",
                  "Staging recovers a stale streaming reply as unconfirmed with its text, identity and receipt")
        try check(store.savedConversation(roomA)?.draft == draftA && store.savedConversation(roomB)?.draft == newDraft &&
                  store.savedConversation(roomB)?.messages.isEmpty == true,
                  "retry, switch, restart and key replacement preserve both drafts and send no transcript entry")
        try check(store.roomParticipants.isEmpty && store.backgroundJobRoom(roomA) == nil && nativeConnections == 0,
                  "no native transport or background job route")
        try check(RouterStub.captured.count == beforeSave + 1 && RouterStub.chats.count == 1,
                  "no room request without a Send; nothing replays after a restart")

        let searched = try await client.checkSetup(model: first.model, key: RouterStub.key)
        try check(searched.searchCount == 2, "only another manual check reaches the changed server")
        RouterStub.mode = .unreported
        let missing = try await client.checkSetup(model: first.model, key: RouterStub.key)
        try check(missing.label.contains("Cost not reported") && missing.label.contains("Search count not reported"), "missing cost and count remain unknown")
        RouterStub.mode = .echoed
        let hostile = try await client.checkSetup(model: first.model, key: RouterStub.key)
        try check(hostile.model == nil && !hostile.label.contains(RouterStub.key), "key echoed by server never reaches check result")
        RouterStub.status = 401
        do { _ = try await client.checkSetup(model: first.model, key: RouterStub.key); throw nativeFailure("Expected rejection.") }
        catch { try check(OpenRouterClient.problem(error).contains("rejected") && !OpenRouterClient.problem(error).contains(RouterStub.key), "hostile error remains private") }
        RouterStub.status = 200
        let credit = try await client.keyUsage(key: RouterStub.key)
        try check(credit.label == "Limit $5 · used $0.0123", "setup reports current key credit limit and usage")
        RouterStub.mode = .unlimited
        let unlimited = try await client.keyUsage(key: RouterStub.key)
        try check(unlimited.label == "No key limit · used $0.0123", "null key limit is unlimited")
        try check(RouterStub.captured.allSatisfy { $0.authOnly && ($0.path == "/api/v1/chat/completions" || ($0.method == "GET" && $0.body.isEmpty)) },
                  "every request carries the key only in the authorization header")
        try check(!store.conversation.markdown.contains(RouterStub.key), "transcript has no key")
        store.shutdown()
        store = nil
        guard let isolated = ProcessInfo.processInfo.environment["SILKWIRE_ISOLATED_ROOT"] else { throw nativeFailure("Sealed root required.") }
        let artifacts = URL(fileURLWithPath: isolated, isDirectory: true)
        try wire.body.write(to: artifacts.appendingPathComponent("recorded-check-request.json"))
        // Include SQLite, WAL, preferences, receipts, exports, temporary data and test evidence.
        // Enumeration and read errors fail the suite. The handoff runner also checks the closed logs.
        let inspected = try scanArtifacts(at: artifacts)
        try check(inspected > 1, "all \(inspected) written synthetic files scanned for the exact fake key")
        print("OpenRouterTests: \(count) checks, 0 failures")
    }

    static func scanArtifacts(at artifacts: URL) throws -> Int {
        let fm = FileManager.default
        var scanError: Error?
        guard let files = fm.enumerator(at: artifacts, includingPropertiesForKeys: [.isRegularFileKey], errorHandler: { _, error in
            scanError = error; return false
        }) else { throw nativeFailure("Could not enumerate sealed artifacts.") }
        var inspected = 0
        for case let file as URL in files {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
            guard bytes.range(of: Data(RouterStub.key.utf8)) == nil else { throw nativeFailure("Credential in written artifact.") }
            inspected += 1
        }
        if let scanError { throw scanError }
        return inspected
    }
}
