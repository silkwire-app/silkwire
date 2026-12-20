import Foundation
import AppKit

// Combined Stage 3, test 4a. An ordinary message (not an answer) stopped while it is being
// sent must behave exactly as on base 5985b0f: the same status, the same memory-delivery
// report, the same message states, and nothing resent.
//
// The expected values below were observed by running this same file, unchanged apart from
// these constants, on 5985b0f (see the combined-stage3 receipt). It uses only APIs that
// exist on 5985b0f, so it can be run there again.
//
// Synthetic transports and temporary JSON/SQLite libraries only. Nothing is sent.

@MainActor private final class OSTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    /// Times send was entered (the provider boundary), and times it got past its delay.
    var entered = 0, received = 0
    var delay = 0
    func connect(_ previous: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = previous ?? ProviderIdentity(id: "ordinary-stop-" + UUID().uuidString.prefix(8), started: false); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        entered += 1
        if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
        received += 1
        // The reply itself stays open until Stop; nothing is emitted here.
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: "Stopped by Jason")) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic only") }
}

@main struct OrdinaryStopDuringSendTests {
    // Observed on 5985b0f (JSON and SQLite alike).
    static let baseStatus = [
        "stop": "Turn ended. Stopped, failed and unconfirmed replies are labelled below.",
        "stopTeammate": "Turn ended. Stopped, failed and unconfirmed replies are labelled below.",
    ]
    static let baseInput = ["stop": "sent|", "stopTeammate": "sent|"]
    static let baseReply = ["stop": "interrupted|Stopped by Jason", "stopTeammate": "interrupted|Stopped by Jason"]
    static let baseMemory = ["stop": ["claude:accepted"], "stopTeammate": ["claude:accepted"]]

    @MainActor static func main() async {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS: " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        func wait(_ label: String, _ predicate: () -> Bool) async throws {
            for _ in 0..<800 { if predicate() { return }; try await Task.sleep(for: .milliseconds(10)) }
            throw nativeFailure("Fixture timeout: " + label)
        }
        for sql in [false, true] {
            for how in ["stop", "stopTeammate"] {
                let kind = (sql ? "SQLite" : "JSON") + ", " + how
                let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("OrdinaryStop-" + UUID().uuidString)
                var store: ConversationStore?
                do {
                    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                    var project = Project(); project.name = "Synthetic Project"; project.participants = ["eve", "claude", "codex"]
                    project.memory = [MemoryNote(kind: "decision", text: "A synthetic decision the send carries", author: "Jason", createdAt: Date(timeIntervalSince1970: 1_800_000_000))]
                    var room = Conversation(); room.projectID = project.id; room.recipient = "claude"; room.conversationRounds = 1
                    var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project]); workspace.environment = "staging"
                    try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
                    let environment = WorkspaceEnvironment(staging: true, library: root)
                    var made: [String: OSTransport] = [:]
                    let s = ConversationStore(directory: root, transportFactory: { agent, _ in let t = OSTransport(); made[agent] = t; return t },
                                              environment: environment, workspaceSandbox: environment, sqlite: sql)
                    store = s
                    s.completionHandler = { _ in }; s.builderCompletionHandler = {}
                    guard s.storageError == nil else { throw nativeFailure(s.storageError!) }
                    await s.start()
                    try await wait("connected") { !s.connecting && project.participants.allSatisfy { s.seats[$0]?.state == "connected" } }
                    let claude = made["claude"]!
                    claude.delay = 400
                    s.conversation.recipient = "claude"; s.conversation.draft = "An ordinary message, stopped while it is being sent"
                    s.send()
                    try await wait("send entered") { claude.entered == 1 }
                    // Stop while the provider call is still under way.
                    if how == "stop" { s.stop() } else { s.stopTeammate("claude") }
                    try await wait("turn settled") { !s.busy && !s.stopping }
                    try await Task.sleep(for: .milliseconds(700)) // the send itself returns meanwhile
                    let input = s.conversation.messages.last { $0.author == "Jason" }
                    let request = input?.requestId ?? ""
                    let reply = s.conversation.messages.last { $0.author == "Claude" && $0.requestId == request }
                    let inputLine = (input?.state ?? "-") + "|" + (input?.detail ?? "")
                    let replyLine = (reply?.state ?? "-") + "|" + (reply?.detail ?? "")
                    let memory = (s.conversation.memoryDeliveries ?? []).filter { $0.requestID == request }.map { $0.agent + ":" + $0.outcome }
                    print("OBSERVED \(kind): status=\(s.status.debugDescription) input=\(inputLine.debugDescription) reply=\(replyLine.debugDescription) memory=\(memory) entered=\(claude.entered) received=\(claude.received)")
                    check(s.status == baseStatus[how]!, kind + ": the status is the same as on 5985b0f (\(s.status))")
                    check(inputLine == baseInput[how]!, kind + ": the message's state is the same as on 5985b0f (\(inputLine))")
                    check(replyLine == baseReply[how]!, kind + ": Claude's reply is labelled the same as on 5985b0f (\(replyLine))")
                    check(memory == baseMemory[how]!, kind + ": the memory-delivery report is the same as on 5985b0f (\(memory))")
                    check(claude.entered == 1 && made.filter { $0.key != "claude" }.allSatisfy { $0.value.entered == 0 }, kind + ": it reached the provider once, and only Claude")
                    // Nothing is resent: not later, and not by pressing Send on an empty composer.
                    s.send()
                    try await Task.sleep(for: .milliseconds(300))
                    check(claude.entered == 1 && made.values.map(\.entered).reduce(0, +) == 1, kind + ": nothing is resent")
                    check(s.conversation.draft.isEmpty, kind + ": the sent words don't come back to the composer")
                } catch { check(false, kind + " fixture error: " + error.localizedDescription) }
                if let store { store.completionHandler = nil; store.shutdown(); _ = await store.saveDurably() }
                store = nil
                try? FileManager.default.removeItem(at: root)
            }
        }
        print("OrdinaryStopDuringSendTests: \(checks) checks, \(failures) failures; synthetic transports and fixture libraries only")
        exit(failures == 0 && checks > 0 ? 0 : 1)
    }
}
