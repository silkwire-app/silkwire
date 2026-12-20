import Foundation
import AppKit

// Independent review of e838fce. Synthetic libraries/transports only.
// The companion-question check is a source-wiring assertion, not a GUI-click test.
@MainActor private final class PaneReviewTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let roomID: String
    var requests: [String] = []
    var stops = 0
    init(_ roomID: String) { self.roomID = roomID }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: UUID().uuidString, started: false)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { requests.append(requestID) }
    func stop() async throws { stops += 1; eventHandler?(.finished(status: "interrupted", message: "Synthetic stop")) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic inspection") }
}

@MainActor private final class PaneReviewFixture {
    final class Transports { var values: [PaneReviewTransport] = [] }
    let root: URL
    let transports = Transports()
    let a: UUID, b: UUID, c: UUID, question: UUID
    var store: ConversationStore!
    init(sql: Bool) throws {
        root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("PaneReview-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var rooms: [Conversation] = [], projects: [Project] = []
        var ask = Message(author: "Claude", text: "Please choose.", state: "completed")
        ask.ask = JasonAsk(question: "Which route?", choices: ["Left", "Right"])
        question = ask.id
        for title in ["A", "B", "C"] {
            var project = Project(); project.name = "Synthetic " + title; project.participants = ["claude"]
            var room = Conversation(); room.title = title; room.projectID = project.id; room.recipient = "claude"
            if title == "C" { room.messages = [ask] }
            projects.append(project); rooms.append(room)
        }
        a = rooms[0].id; b = rooms[1].id; c = rooms[2].id
        var workspace = ConversationWorkspace(activeID: a, conversations: rooms, projects: projects)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        let environment = WorkspaceEnvironment(staging: true, library: root), box = transports
        store = ConversationStore(directory: root, transportFactory: { _, id in
            let transport = PaneReviewTransport(id); box.values.append(transport); return transport
        }, environment: environment, workspaceSandbox: environment, sqlite: sql)
        store.completionHandler = { _ in }; store.builderCompletionHandler = {}
        store.setBackgroundRoom(true)
    }
    func wait(_ label: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<600 { if predicate() { return }; try await Task.sleep(for: .milliseconds(10)) }
        throw nativeFailure("Timeout: " + label)
    }
    func sent(_ room: UUID) -> Int { transports.values.filter { $0.roomID == room.uuidString.lowercased() }.reduce(0) { $0 + $1.requests.count } }
    func full() async throws {
        store.workingRoomLimitSetting = 2 // the waiting path, with the limit lowered from five to two
        store.connect()
        try await wait("A connected") { !self.store.connecting && self.store.seats["claude"]?.state == "connected" }
        store.showPanes([b])
        try await wait("B connected") { self.store.paneStates[self.b]?.needsConnection == false && self.store.paneStates[self.b]?.connecting == false }
        store.conversation.draft = "A working"; store.send()
        try await wait("A dispatched") { self.sent(self.a) == 1 }
        store.setDraft("B working", for: b); store.send(in: b)
        try await wait("B dispatched") { self.sent(self.b) == 1 }
        guard store.selectConversation(c) else { throw nativeFailure("C could not open") }
        try await wait("C connected") { !self.store.connecting && self.store.seats["claude"]?.state == "connected" }
    }
    func close() async {
        store.shutdown(); _ = await store.saveDurably(); store = nil
        try? FileManager.default.removeItem(at: root)
    }
}

@main struct LivePanesReviewTests {
    @MainActor static func main() async {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ condition: Bool, _ label: String) {
            checks += 1
            if !condition { failures += 1 }
            print((condition ? "PASS: " : "FAIL: ") + label)
        }
        for sql in [false, true] {
            for answerAtCapacity in [false, true] {
                var fixture: PaneReviewFixture?
                let label = (sql ? "SQLite" : "JSON") + (answerAtCapacity ? " question" : " draft")
                do {
                    let f = try PaneReviewFixture(sql: sql); fixture = f
                    try await f.full()
                    check(f.store.roomCapacityNotice != nil && !f.store.canSubmit, label + ": two existing rooms fill capacity")
                    let count = f.store.conversation.messages.count
                    if answerAtCapacity {
                        f.store.answerAsk(f.question, with: "Left")
                        try await Task.sleep(for: .milliseconds(500))
                        print("OBSERVED: " + label + ": C transport sends=\(f.sent(f.c)); new C messages=\(f.store.conversation.messages.count - count); C busy=\(f.store.busy)")
                        check(f.sent(f.c) == 0 && f.store.conversation.messages.count == count, label + ": answering a question must not start a third working room")
                        check(f.store.savedConversation(f.a)?.messages.contains { $0.text == "A working" } == true && f.sent(f.b) == 1, label + ": existing rooms retain their requests")
                    } else {
                        f.store.conversation.draft = "C draft kept"; f.store.send()
                        check(f.store.conversation.draft == "C draft kept" && f.store.conversation.messages.count == count && f.sent(f.c) == 0, label + ": blocked Send reserves nothing and keeps draft")
                        f.store.stopBackgroundRoom(f.a)
                        try await f.wait("capacity released") { selfCapacity(f.store) }
                        try await Task.sleep(for: .milliseconds(300))
                        check(f.sent(f.c) == 0 && f.store.conversation.draft == "C draft kept", label + ": releasing capacity does not secretly send the draft")
                        check(f.transports.values.filter { $0.roomID == f.b.uuidString.lowercased() }.allSatisfy { $0.stops == 0 }, label + ": stopping A does not stop B")
                        f.store.send()
                        try await f.wait("explicit C send") { f.sent(f.c) == 1 }
                        check(f.store.conversation.draft.isEmpty && f.sent(f.c) == 1, label + ": explicit Send is required once capacity frees")
                    }
                } catch { check(false, label + ": fixture error " + error.localizedDescription) }
                if let fixture { await fixture.close() }
            }
        }
        do {
            let source = try String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)
            guard let start = source.range(of: "private func companionSilo("), let end = source.range(of: "private func focusedPaneRoom()", range: start.upperBound..<source.endIndex) else { throw nativeFailure("Companion source boundaries changed; inspect manually") }
            let companion = String(source[start.lowerBound..<end.lowerBound])
            check(companion.contains("askActions:"), "source wiring: a fully live companion supplies question actions instead of the read-only default")
        } catch { check(false, "source wiring fixture: " + error.localizedDescription) }
        print("LivePanesReviewTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
    @MainActor private static func selfCapacity(_ store: ConversationStore) -> Bool { store.roomCapacityNotice == nil }
}
