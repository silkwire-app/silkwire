import Foundation
import AppKit

// Codex's review of stage 3a (cdaa06f): a remote teammate is listed under a Project when she
// is in any of its rooms, but her "Connected" line was read from the main room's seats only.
// Hedy is in a side room, connected there, and not in the main room: the sidebar must still
// say she is connected, read across every room with a live session (connectionStates).
//
//  1. Hedy is connected in the side room (a column beside the open room).
//  2. The main room has no Hedy: its own seats don't have her connected.
//  3. Her sidebar line, from every live room, says Connected.
//  4. With the side room's column closed and idle, no live room has her: Not connected.
//  5. The sidebar row reads her line from every live room (source check: SilkwireApp.swift
//     isn't in the test core).
//
// Synthetic transports, a synthetic connection record and a fixture library under TMPDIR
// only. Nothing is sent and no real teammate is reached.

@MainActor private final class RTTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ previous: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        identity = previous ?? ProviderIdentity(id: "synthetic-remote-sidebar-" + UUID().uuidString.prefix(8), started: false); return identity!
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {}
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic only") }
}

@main struct RemoteTeammateSidebarTests {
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
            let kind = sql ? "SQLite" : "JSON"
            let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RemoteTeammateSidebar-" + UUID().uuidString)
            var store: ConversationStore?
            do {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                RemoteOpenClawCatalog.records = []
                let hedy = RemoteOpenClawConnection(name: "Hedy", host: "", user: "", localPort: 0, privateKeyPath: "", knownHostsPath: "", personalEndpoint: "wss://hedy.synthetic.ts.net/")
                try RemoteOpenClawCatalog.add(hedy, to: root)
                var project = Project(); project.name = "Synthetic Project"; project.participants = ["eve", "claude", "codex"]
                var main = Conversation(); main.title = "Main room"; main.projectID = project.id; main.recipient = "eve,claude,codex"
                main.messages = [Message(author: "Jason", text: "Main room earlier line.", state: "sent")]
                var side = Conversation(); side.title = "Side room with Hedy"; side.projectID = project.id; side.recipient = hedy.agent
                side.remoteParticipants = [hedy.agent]
                side.messages = [Message(author: "Jason", text: "Side room earlier line.", state: "sent")]
                var workspace = ConversationWorkspace(activeID: main.id, conversations: [main, side], projects: [project]); workspace.environment = "staging"
                try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
                let environment = WorkspaceEnvironment(staging: true, library: root)
                let s = ConversationStore(directory: root, transportFactory: { _, _ in RTTransport() }, environment: environment, workspaceSandbox: environment, sqlite: sql)
                store = s
                s.completionHandler = { _ in }; s.builderCompletionHandler = {}
                guard s.storageError == nil else { throw nativeFailure(s.storageError!) }
                check(RemoteOpenClawCatalog.records.map(\.agent) == [hedy.agent], kind + ": the synthetic Hedy record is loaded")
                s.setBackgroundRoom(true)

                // The main room, without Hedy, connects; the side room with Hedy is a column.
                if s.openRoomState.needsConnection { s.connect() }
                try await wait("main room ready") { !s.connecting && !s.openRoomState.needsConnection }
                s.showPanes([side.id])
                try await wait("side room ready") { s.paneStates[side.id].map { !$0.connecting && !$0.needsConnection } == true }
                for _ in 0..<30 { try? await Task.sleep(for: .milliseconds(10)) }
                check(s.conversation.id == main.id && s.savedConversation(side.id)?.remoteParticipants == [hedy.agent], kind + ": Hedy is in the side room only; the main room is open")
                let states = s.connectionStates(of: hedy.agent)
                check(states.dropFirst().contains("connected"), kind + ": Hedy is connected in the side room's live session: " + states.joined(separator: ","))
                check(s.seats[hedy.agent]?.state != "connected", kind + ": the main room's own seats don't have Hedy connected (the old reading said Not connected)")
                check(TeammateConnection.label(states) == "Connected", kind + ": her sidebar line, read across every live room, says Connected")

                // Close the side column: an idle room out of sight has no live session.
                s.showPanes([])
                try await wait("side session settled") { !s.connectionStates(of: hedy.agent).contains("connected") }
                check(TeammateConnection.label(s.connectionStates(of: hedy.agent)) == "Not connected", kind + ": with no live room holding her, it says Not connected")
            } catch { check(false, kind + " fixture error: " + error.localizedDescription) }
            if let store { store.completionHandler = nil; store.shutdown(); _ = await store.saveDurably() }
            store = nil
            RemoteOpenClawCatalog.records = []
            try? FileManager.default.removeItem(at: root)
        }
        let app = (try? String(contentsOfFile: "Sources/Silkwire/SilkwireApp.swift", encoding: .utf8)) ?? ""
        check(app.contains("sidebarParticipant(remote.agent, name: remote.name, project: project.id)") &&
              app.contains("store.sidebarConnectionDetails(agent, project: project)"), "remote teammates use the same per-room sidebar menu")
        check(!app.contains("store.seats[remote.agent]"), "it is no longer read from the main room's seats")
        print("RemoteTeammateSidebarTests: \(checks) checks, \(failures) failures; synthetic transports and a synthetic connection record only")
        exit(failures == 0 && checks > 0 ? 0 : 1)
    }
}
