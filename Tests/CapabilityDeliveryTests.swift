import Foundation

@MainActor final class DeliveryTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let deliversCapabilities: Bool
    var responses: [String] = []
    var prompts: [String] = []
    var delivered: [String] = []
    init(delivers: Bool) { deliversCapabilities = delivers }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text); delivered.append(capabilities)
        eventHandler?(.delta(responses.isEmpty ? "Fixture answer" : responses.removeFirst()))
        eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Fixture") }
}

@main struct CapabilityDeliveryTests {
    static var failures = 0
    static func check(_ passed: Bool, _ name: String) {
        print((passed ? "PASS " : "FAIL ") + name)
        if !passed { failures += 1 }
    }
    static let trustedOffer = "CURRENT TRUSTED STAGING CAPABILITIES"
    static let folderOffer = "CURRENT PROJECT CAPABILITIES"
    static let message = String(repeating: "Jason's real message. ", count: 50)

    @MainActor static func run(delivers: Bool, trusted: Bool, responses: [String] = []) async throws -> (transport: DeliveryTransport, events: [[String: Any]]) {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("silkwire-capability-delivery-" + UUID().uuidString)
        let stage = WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("Staging"))
        let source = stage.sources.appendingPathComponent("fixture")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try "fixture".write(to: source.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: root) }
        let roomID = UUID().uuidString.lowercased()
        let transport = DeliveryTransport(delivers: delivers); transport.responses = responses
        var events: [[String: Any]] = []
        let room = NativeRoom(emit: { events.append($0) }, factory: { _, _ in transport }, trustedStorage: stage.library.appendingPathComponent("Team Workspaces"), trustedSandbox: stage)
        var connect: [String: Any] = ["action": "connect", "conversationID": roomID, "participants": ["codex"], "projectBrief": "Fixture brief", "projectFolders": [["id": "source", "name": "Staging source", "root": source.path]]]
        if trusted { connect["trustedFolderIDs"] = ["source"] }
        await room.dispatch(connect)
        let request = UUID().uuidString
        await room.dispatch(["action": "send", "requestId": request, "text": message, "targets": ["codex"]])
        for _ in 0..<500 {
            if events.contains(where: { $0["type"] as? String == "settled" && $0["requestId"] as? String == request }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        room.close()
        return (transport, events)
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let plain = try await run(delivers: false, trusted: true)
        let oldPrompt = plain.transport.prompts.first ?? ""
        check(oldPrompt.contains(trustedOffer) && !oldPrompt.contains(NativeRoom.capabilitiesDelivered), "a transport that doesn't declare delivery keeps the full text in its prompt")

        let delivered = try await run(delivers: true, trusted: true, responses: [#"<<READ_PROJECT {"action":"list","folderId":"source","path":""}>>"#, "Done"])
        let transport = delivered.transport
        check(transport.prompts.count == 2 && transport.delivered.count == 2, "the reader request and its follow-up both reached the teammate")
        check(!delivered.events.contains { $0["type"] as? String == "rejected" }, "the message is accepted")
        let first = transport.prompts.first ?? "", followUp = transport.prompts.last ?? ""
        check(first.contains(message), "Jason's message is intact")
        check(first.contains(NativeRoom.capabilitiesDelivered), "the prompt points to the delivered snapshot")
        check(!NativeRoom.capabilitiesDelivered.lowercased().contains("system") && !NativeRoom.capabilitiesDelivered.lowercased().contains("developer"), "the pointer names no delivery level, which differs by teammate")
        for (label, prompt) in [("first prompt", first), ("follow-up", followUp)] {
            check(!prompt.contains(trustedOffer) && !prompt.contains(folderOffer) && !prompt.contains("COMPUTER CONTROL"), "the \(label) doesn't repeat the capability text")
        }
        check(followUp.contains("PROJECT READER RESULT") && followUp.contains(NativeRoom.capabilitiesDelivered), "the follow-up keeps its result and the pointer")
        for (index, snapshot) in transport.delivered.enumerated() {
            check(snapshot.contains(trustedOffer) && snapshot.contains(folderOffer) && snapshot.contains("WORK_PROJECT") && snapshot.contains("UNTRUSTED DATA"), "send \(index + 1) still delivers the full rules")
        }
        // focused-update-1: the snapshot is the slim briefing (tools as one line each), so the pointer
        // now saves less than the old 5,000+; it still keeps the snapshot out of the prompt.
        check(first.utf16.count < oldPrompt.utf16.count, "the prompt is really smaller")
        print("Prompt characters before \(oldPrompt.utf16.count), after \(first.utf16.count), capability text delivered once \(transport.delivered[0].utf16.count)")
        print("Room for history and messages under the 32,000 limit before \(ContextBudget.promptCap - oldPrompt.utf16.count), after \(ContextBudget.promptCap - first.utf16.count)")

        let revoked = try await run(delivers: true, trusted: false)
        check(revoked.transport.delivered.first?.contains(trustedOffer) == false && revoked.transport.prompts.first?.contains(trustedOffer) == false, "an ungranted permission appears nowhere")
        check(revoked.transport.prompts.first?.contains(NativeRoom.capabilitiesDelivered) == true, "the pointer itself grants nothing and names no capability")

        let claude = NativeClaudeTransport(), codex = NativeCodexTransport()
        check(claude.deliversCapabilities && codex.deliversCapabilities, "Claude and Codex declare delivery")
        claude.close(); codex.close()
        guard failures == 0 else { print("\(failures) checks failed"); exit(1) }
        print("PASS capabilities reach each teammate once, fresh on every send")
    }
}
