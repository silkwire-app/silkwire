import Foundation

// Extra coverage beside the UNCHANGED RoomComputerWiringReviewTests: every host
// effect, either room as sender, and the process-launch boundary after async hops.
// All screen actions are synthetic. Shell/file probes use disposable local markers.
@MainActor private final class StopBoundaryDriver: ComputerDriving {
    var backendName = "synthetic-stop-boundary"
    var lastSyntheticEvent = Date.distantPast
    var starts = 0
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget(appName: request.action == .click ? "stop-boundary-ask" : "TextEdit") }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot { throw nativeFailure("No real screen") }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] {
        starts += 1; return ["performed": "synthetic"]
    }
}

@MainActor private final class StopBoundaryTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var replies: [String] = []
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        identity = saved ?? ProviderIdentity(id: UUID().uuidString, started: false); return identity!
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        let reply = replies.isEmpty ? "Synthetic result." : replies.removeFirst()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(5))
            self?.eventHandler?(.delta(reply)); self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic inspection") }
}

@main struct RoomComputerStopBoundaryTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS: " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RoomComputerStopBoundary-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = UUID(), b = UUID()
        func key(_ id: UUID) -> String { id.uuidString.lowercased() }
        func request(_ value: [String: Any]) throws -> ComputerRequest { try ComputerRequest.validate(value) }
        func center() -> (ComputerControlCenter, StopBoundaryDriver) {
            let driver = StopBoundaryDriver()
            let c = ComputerControlCenter(root: root.appendingPathComponent(UUID().uuidString), driver: driver, live: false, initialIdle: 3600)
            c.update { $0.rules.append(AskFirstRule(id: "boundary", title: "Boundary marker", phrases: ["stop-boundary-ask", "Click at"])) }
            return (c, driver)
        }
        func waitForApproval(_ c: ComputerControlCenter) async throws -> String {
            for _ in 0..<500 {
                if let id = c.pending.first?.id { return id }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw nativeFailure("Stop-boundary fixture missed approval")
        }
        for (room, other, side) in [(a, b, "A"), (b, a, "B")] {
            for stop in ["room Stop", "teammate Stop", "banner Stop"] {
                for effect in ["write", "read", "shell", "click"] {
                    let (c, driver) = center()
                    defer { c.shutdown() }
                    let file = root.appendingPathComponent("stop-boundary-ask-" + UUID().uuidString)
                    if effect == "read" { try Data("private synthetic content".utf8).write(to: file) }
                    let args: [String: Any]
                    switch effect {
                    case "write": args = ["action": "write", "path": file.path, "content": "marker"]
                    case "read": args = ["action": "read", "path": file.path]
                    case "shell": args = ["action": "shell", "command": "printf marker > '" + file.path + "'", "cwd": root.path]
                    default: args = ["action": "click", "x": 12, "y": 12]
                    }
                    let action = try request(args), id = UUID().uuidString
                    let work = Task { @MainActor in
                        await c.perform(action, agent: "claude", conversationID: key(room), requestID: id, projectRoots: [root.path], progress: { _ in })
                    }
                    let approval = try await waitForApproval(c)
                    c.resolve(approval, allow: true)
                    switch stop {
                    case "room Stop": c.stopTasks(conversationID: key(room))
                    case "teammate Stop": c.stopTasks(conversationID: key(room), agent: "claude")
                    default: c.stopDriving()
                    }
                    let outcome = await work.value
                    let label = "\(side) \(effect), Allow then \(stop)"
                    check(outcome.result["ok"] as? Bool == false && outcome.result["approvedByJason"] == nil, label + ": reports stopped without approved success")
                    check(effect == "read" ? outcome.result["text"] == nil : (!FileManager.default.fileExists(atPath: file.path) && driver.starts == 0),
                          label + ": effect never starts")
                    check(c.runs.current.isEmpty && c.pending.isEmpty && c.roomWheel == .none, label + ": pending marks and wheel drain")
                    // Ending one exact reply never tombstones the same request string in
                    // another room, even when the same teammate performs it there.
                    let otherFile = root.appendingPathComponent("other-" + UUID().uuidString)
                    let otherResult = await c.perform(try request(["action": "write", "path": otherFile.path, "content": "other room"]), agent: "claude", conversationID: key(other), requestID: id, projectRoots: [root.path], progress: { _ in })
                    check(otherResult.result["ok"] as? Bool == true && FileManager.default.fileExists(atPath: otherFile.path), label + ": other room can act on its own reply")
                    c.runEnded(agent: "claude", conversationID: key(other), requestID: id)
                }
            }
            do {
                let (c, _) = center(); defer { c.shutdown() }
                let id = UUID().uuidString, file = root.appendingPathComponent("late-" + UUID().uuidString)
                c.runEnded(agent: "claude", conversationID: key(room), requestID: id)
                let outcome = await c.perform(try request(["action": "write", "path": file.path, "content": "late"]), agent: "claude", conversationID: key(room), requestID: id, projectRoots: [root.path], progress: { _ in })
                check(outcome.result["ok"] as? Bool == false && !FileManager.default.fileExists(atPath: file.path), "\(side): end before first action is retained at host boundary")
                let otherFile = root.appendingPathComponent("new-room-" + UUID().uuidString)
                let otherResult = await c.perform(try request(["action": "write", "path": otherFile.path, "content": "other"]), agent: "claude", conversationID: key(other), requestID: id, projectRoots: [root.path], progress: { _ in })
                check(otherResult.result["ok"] as? Bool == true, "\(side): unseen ended key is scoped to its own room")
                c.runEnded(agent: "claude", conversationID: key(other), requestID: id)
            }
            do {
                let (c, _) = center(); defer { c.shutdown() }
                let id = UUID().uuidString, file = root.appendingPathComponent("progress-" + UUID().uuidString)
                var ended = false
                let outcome = await c.perform(try request(["action": "write", "path": file.path, "content": "late"]), agent: "claude", conversationID: key(room), requestID: id, projectRoots: [root.path], progress: { _ in
                    ended = true; c.runEnded(agent: "claude", conversationID: key(room), requestID: id)
                })
                check(ended && outcome.result["ok"] as? Bool == false && !FileManager.default.fileExists(atPath: file.path), "\(side): final progress callback can end reply before effect starts")
            }
            do {
                let (c, _) = center(); defer { c.shutdown() }
                let id = UUID().uuidString, file = root.appendingPathComponent("spawn-" + UUID().uuidString)
                let run = RoomRunKey(room: room, agent: "claude", request: id)
                c.runs.begin(run)
                let shell = try request(["action": "shell", "command": "printf late > '" + file.path + "'", "cwd": root.path])
                var atLaunch = false, stopped = false
                do {
                    _ = try await HostLane.shell(shell, logDirectory: root.appendingPathComponent("Shell"), beforeLaunch: {
                        atLaunch = true
                        c.runEnded(agent: "claude", conversationID: key(room), requestID: id)
                        guard c.runs.isActive(run) else { throw CancellationError() }
                    })
                } catch is CancellationError { stopped = true }
                check(atLaunch && stopped && !FileManager.default.fileExists(atPath: file.path), "\(side): shell revalidates at actual process launch after its executor hop")
            }
        }
        // Production Store Stop is synchronous before its transport command is queued.
        // No Stop handler is replaced; test both buttons with either room on screen.
        for (room, other, side) in [(a, b, "A"), (b, a, "B")] {
            for teammate in [false, true] {
                let (c, _) = center(); defer { c.shutdown() }
                let library = root.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
                var project = Project(); project.participants = ["claude"]
                var sender = Conversation(); sender.id = room; sender.projectID = project.id; sender.recipient = "claude"
                var hidden = Conversation(); hidden.id = other; hidden.projectID = project.id
                try JSONEncoder().encode(ConversationWorkspace(activeID: room, conversations: [sender, hidden], projects: [project])).write(to: library.appendingPathComponent("workspace.json"))
                let environment = WorkspaceEnvironment(staging: false, library: library)
                var transports: [String: StopBoundaryTransport] = [:]
                let store = ConversationStore(directory: library, transportFactory: { agent, _ in
                    let fake = StopBoundaryTransport(); transports[agent] = fake; return fake
                }, environment: environment, workspaceSandbox: environment, computer: c, sqlite: false)
                defer { store.disconnect(persist: false) }
                store.connect()
                for _ in 0..<500 {
                    if !store.connecting && store.seats["claude"]?.state == "connected" { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                guard !store.connecting && store.seats["claude"]?.state == "connected" else { throw nativeFailure("Store Stop fixture did not connect") }
                let file = root.appendingPathComponent("stop-boundary-ask-store-" + UUID().uuidString)
                let args = ["action": "write", "path": file.path, "content": "marker"]
                transports["claude"]?.replies = ["<<COMPUTER " + (try nativeJSON(args)) + ">>", "Synthetic result."]
                store.conversation.draft = "Write the local marker."
                store.send()
                let approval = try await waitForApproval(c)
                c.resolve(approval, allow: true)
                if teammate { store.stopTeammate("claude") } else { store.stop() }
                let label = "\(side) real store \(teammate ? "teammate Stop" : "room Stop")"
                check(!FileManager.default.fileExists(atPath: file.path), label + ": Stop precedes marker")
                for _ in 0..<1000 {
                    if !store.busy && c.runs.current.isEmpty { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                guard !store.busy && c.runs.current.isEmpty else { throw nativeFailure("Store Stop fixture did not settle") }
                check(!FileManager.default.fileExists(atPath: file.path), label + ": approved write never starts after Stop")
                check(store.conversation.id == room && store.savedConversation(other)?.messages.isEmpty == true,
                      label + ": other room is untouched")
            }
        }
        print("RoomComputerStopBoundaryTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
