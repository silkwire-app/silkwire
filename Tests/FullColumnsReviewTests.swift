import Foundation
import AppKit

// Independent focused regressions for 6209285. Synthetic transports and TMPDIR only.
// A failing assertion is retained as a failure, not skipped or re-labelled.
@MainActor private final class TraceColumnTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String
    let roomID: String
    var requests: [String] = []
    var closed = false
    init(_ agent: String, _ roomID: String) { self.agent = agent; self.roomID = roomID }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let result = saved ?? ProviderIdentity(id: "trace-columns-" + UUID().uuidString, started: false)
        identity = result; return result
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { requests.append(requestID) }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: "Synthetic stop")) }
    func stopPrevious() async throws {}
    func close() { closed = true }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic transport") }
}

@main struct FullColumnsReviewTests {
    @MainActor static func main() async {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ condition: Bool, _ label: String) {
            checks += 1
            if condition { print("PASS: " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        func wait(_ label: String, _ predicate: () -> Bool) async throws {
            for _ in 0..<800 {
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw nativeFailure("Fixture timeout: " + label)
        }
        _ = NSApplication.shared
        for sql in [false, true] {
            for working in [false, true] {
                let tag = (sql ? "SQLite" : "JSON") + (working ? " working" : " idle")
                let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("TraceColumns-" + UUID().uuidString)
                var store: ConversationStore?
                do {
                    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                    var project = Project(); project.name = "Synthetic review"; project.participants = ["claude", "eve"]
                    var a = Conversation(); a.title = "Claude only"; a.projectID = project.id; a.focusedAgent = "claude"; a.recipient = "claude"
                    var b = Conversation(); b.title = "Eve only"; b.projectID = project.id; b.focusedAgent = "eve"; b.recipient = "eve"
                    var workspace = ConversationWorkspace(activeID: a.id, conversations: [a, b], projects: [project]); workspace.environment = "staging"
                    try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
                    final class Box { var transports: [TraceColumnTransport] = [] }
                    let box = Box(), environment = WorkspaceEnvironment(staging: true, library: root)
                    let s = ConversationStore(directory: root, transportFactory: { agent, id in
                        let transport = TraceColumnTransport(agent, id); box.transports.append(transport); return transport
                    }, environment: environment, workspaceSandbox: environment, sqlite: sql)
                    store = s; s.completionHandler = { _ in }; s.builderCompletionHandler = {}
                    guard s.storageError == nil else { throw nativeFailure(s.storageError!) }
                    s.setBackgroundRoom(true); s.connect()
                    try await wait(tag + " primary connection") { !s.connecting && !s.openRoomState.needsConnection }
                    s.showPanes([b.id])
                    try await wait(tag + " side connection") { s.paneStates[b.id].map { !$0.connecting && !$0.needsConnection } == true }
                    guard let transport = box.transports.last(where: { $0.agent == "eve" && !$0.closed }) else { throw nativeFailure("Missing Eve transport") }
                    check(TeammateConnection.label(s.connectionStates(of: "eve")) == "Connected", tag + ": visible connected Eve reported connected")
                    if working {
                        s.setDraft("Synthetic held reply", for: b.id); s.send(in: b.id)
                        try await wait(tag + " side dispatch") { !transport.requests.isEmpty }
                    }
                    s.setDraft("Keep this unsent draft", for: b.id)
                    s.showPanes([])
                    for _ in 0..<30 { try await Task.sleep(for: .milliseconds(10)) }
                    // Idle closure is allowed: test the label against the observed transport,
                    // rather than assuming hiding an idle room must keep it connected.
                    print("OBSERVED: " + tag + ": hidden transport closed = \(transport.closed)")
                    if working { check(!transport.closed, tag + ": hiding a working column preserves connection") }
                    check(s.savedConversation(b.id)?.draft == "Keep this unsent draft", tag + ": hidden draft preserved")
                    if working { check(s.backgroundRoomActivities.contains { $0.id == b.id }, tag + ": hidden reply continues in background") }
                    let expected = transport.closed ? "Not connected" : "Connected"
                    check(TeammateConnection.label(s.connectionStates(of: "eve")) == expected, tag + ": off-screen label matches actual transport (" + expected + ")")
                } catch { check(false, tag + ": fixture failure " + error.localizedDescription) }
                if let store { store.completionHandler = nil; store.shutdown(); _ = await store.saveDurably() }
                store = nil
                try? FileManager.default.removeItem(at: root)
            }
        }
        // Source-level integration gate, explicitly NOT a mounted SwiftUI test.
        do {
            let app = try String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)
            guard let start = app.range(of: ".onChange(of: store.conversation.id)"), let end = app[start.upperBound...].range(of: "#if SILKWIRE_TESTING") else { throw nativeFailure("Room-switch handler not located") }
            let handler = String(app[start.lowerBound..<end.lowerBound])
            check(!handler.contains("followPaused = false"), "wiring: switching primary must preserve destination room's paused reading state")
            check(!handler.contains("showTeamSettings = false"), "wiring: switching primary must preserve destination room's open settings panel")
        } catch { check(false, "Source gate could not run: " + error.localizedDescription) }
        print("FullColumnsReviewTests: \(checks) checks, \(failures) failures; no live providers or mounted column view")
        if failures > 0 { exit(1) }
    }
}
