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

@main struct MemoryTrustedCapacityTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("memory-capacity-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let stage = WorkspaceEnvironment(staging: true, library: root)
        let source = stage.sources.appendingPathComponent("fixture")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        var events: [[String: Any]] = [], t: ReviewTransport!
        let room = NativeRoom(emit: { events.append($0) }, factory: { _, _ in t = ReviewTransport(); return t }, trustedStorage: root.appendingPathComponent("Workspaces"), trustedSandbox: stage, webPolicy: .init(hosts: []))
        await room.dispatch(["action":"connect", "conversationID":UUID().uuidString, "participants":["codex"], "projectBrief":"Synthetic brief", "projectFolders":[["id":"source","name":"Fixture","root":source.path]], "trustedFolderIDs":["source"]])
        for memorySize in [0, 4000] {
            var lower = 1, upper = 24000, largest = 0
            while lower <= upper {
                let length = (lower + upper) / 2
                let id = UUID().uuidString
                await room.dispatch(["action":"send", "requestId":id, "text":String(repeating:"x", count:length), "targets":["codex"], "projectMemory":String(repeating:"m", count:memorySize)])
                for _ in 0..<500 {
                    if events.contains(where: { ["rejected","settled"].contains($0["type"] as? String ?? "") && $0["requestId"] as? String == id }) { break }
                    try await Task.sleep(for: .milliseconds(2))
                }
                if events.contains(where: { $0["type"] as? String == "rejected" && $0["requestId"] as? String == id }) { upper = length - 1 }
                else { largest = length; lower = length + 1 }
            }
            print("CAPACITY | trusted folder | memory=\(memorySize) | exact largest accepted=\(largest)")
        }
        room.close()
    }
}
