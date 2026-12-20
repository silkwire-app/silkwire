import Foundation
import AppKit

/// A slow in-process executor behind the REAL durable host/runner. It never spawns
/// a process or invokes a provider. Each start/end is appended to a private audit.
@MainActor final class AgentTestJobExecutor {
    let audit: URL
    private(set) var started: [UUID] = []
    private(set) var active = Set<UUID>()
    private(set) var joining = Set<UUID>()
    var joinHeld = Set<UUID>()
    var outcomes: [UUID: String] = [:]
    init(audit: URL) { self.audit = audit }
    private func log(_ event: String, _ id: UUID) {
        let value: [String: Any] = ["event": event, "job": id.uuidString, "pid": ProcessInfo.processInfo.processIdentifier, "time": Date().timeIntervalSince1970]
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return }
        if !FileManager.default.fileExists(atPath: audit.path) { FileManager.default.createFile(atPath: audit.path, contents: nil) }
        guard let file = try? FileHandle(forWritingTo: audit) else { return }
        defer { try? file.close() }
        _ = try? file.seekToEnd(); try? file.write(contentsOf: data + Data([10]))
    }
    func execute(_ context: BackgroundWorkContext) async throws -> BackgroundWorkStep {
        let id = context.item.id
        started.append(id); active.insert(id); log("executor-start", id)
        defer { active.remove(id); log("executor-end", id) }
        while outcomes[id] == nil {
            guard context.mayPerformOperation() else { throw CancellationError() }
            try? await Task.sleep(for: .milliseconds(30))
        }
        guard context.mayPerformOperation() else { throw CancellationError() }
        // A rehearsal can end one step and leave the job running into its next one.
        if let outcome = outcomes[id], outcome.hasPrefix("checkpoint:") {
            outcomes[id] = nil
            return .checkpoint(String(outcome.dropFirst("checkpoint:".count)))
        }
        return .completed(checkpoint: "synthetic executor returned", summary: outcomes[id]!)
    }
    func join(_ context: BackgroundWorkContext) async -> HostPhysicalExit {
        let id = context.item.id
        joining.insert(id); defer { joining.remove(id) }
        while joinHeld.contains(id) { try? await Task.sleep(for: .milliseconds(30)) }
        return .verified(evidence: "The synthetic in-process executor returned; it created no child process.")
    }
    var evidence: [String: Any] {
        ["starts": started.map(\.uuidString), "active": active.map(\.uuidString), "joining": joining.map(\.uuidString), "audit": audit.path]
    }
}

/// Private app demonstration only. Uses real host services and ledgers with a
/// synthetic executor, never the application registry or a native command adapter.
@MainActor enum AgentTestRoomDemo {
    static var hosts: [UUID: HostBackgroundJobService] = [:]
    static var executors: [UUID: AgentTestJobExecutor] = [:]
    private static var opening: [UUID: Task<Void, Error>] = [:]
    private static var coordinators: [String: HostExecutionCoordinator] = [:]
    static func prepareLedger(_ root: URL) throws -> URL {
        let ledger = root.appendingPathComponent("ledger")
        try FileManager.default.createDirectory(at: ledger, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return ledger
    }
    static func host(_ room: UUID, environment: WorkspaceEnvironment) throws -> HostBackgroundJobService {
        guard environment.agentTest, let host = hosts[room] else { throw nativeFailure("Opened private synthetic session required") }
        return host
    }
    static func open(_ room: UUID, environment: WorkspaceEnvironment) async throws {
        guard environment.agentTest else { throw nativeFailure("Private synthetic session required") }
        if hosts[room] != nil { return }
        if let task = opening[room] { try await task.value; return }
        let task = Task { @MainActor in
            let root = environment.library.appendingPathComponent("Synthetic Jobs/" + room.uuidString)
            let workspace = root.appendingPathComponent("executor")
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
            let coordinator: HostExecutionCoordinator
            if let existing = coordinators[environment.library.path] { coordinator = existing }
            else {
                coordinator = HostExecutionCoordinator(directory: environment.library.appendingPathComponent("Synthetic Jobs/ownership"))
                coordinators[environment.library.path] = coordinator
            }
            let executor = AgentTestJobExecutor(audit: root.appendingPathComponent("executor-audit.jsonl"))
            let storage = try await BackgroundWorkStorageSession.open(directory: try prepareLedger(root), projectID: room, conversationID: room)
            let execution = HostBackgroundExecution(coordinator: coordinator, resolve: { scope in
                guard scope.conversationID == room, scope.workspaceID == room, scope.agentID == "codex" else { throw BackgroundWorkError.invalidInput }
                return HostAuthorizedWorkspace(executionRoot: workspace, conflictRoot: workspace)
            }, cancel: { _ in }, join: { await executor.join($0) })
            let service = try await HostBackgroundJobService.open(storage: storage, execution: execution,
                authorize: { $0.conversationID == room && $0.workspaceID == room && $0.agentID == "codex" },
                execute: { try await executor.execute($0) })
            executors[room] = executor; hosts[room] = service
        }
        opening[room] = task
        do { try await task.value; opening[room] = nil }
        catch { opening[room] = nil; throw error }
    }
    static func wiring(_ environment: WorkspaceEnvironment) -> BackgroundJobDesk.Wiring {
        .init(host: { try host($0, environment: environment) }, scope: { conversation, workspace, agent in
            .init(projectID: conversation, conversationID: conversation, workspaceID: workspace, agentID: agent, sourceRevision: String(repeating: "a", count: 40))
        }, open: { try await open($0, environment: environment) }, attach: { store in
            for room in store.conversations where !(room.backgroundJobs ?? []).isEmpty { try? await open(room.id, environment: environment) }
        })
    }
    private static func attachment(_ value: Attachment) -> [String: Any] {
        ["id": value.id.uuidString, "name": value.name, "bytes": value.data.count, "sha256": StagingInstaller.sha(value.data)]
    }
    static func snapshot(_ store: ConversationStore) -> [[String: Any]] {
        store.conversations.compactMap { store.savedConversation($0.id) }.map { room in
            let state = store.columnState(room.id)
            let data = (try? JSONEncoder().encode(room)) ?? Data()
            let messages: [[String: Any]] = room.messages.map { message in
                ["id": message.id.uuidString, "author": message.author, "text": message.text, "state": message.state,
                 "requestID": message.requestId ?? "", "attachments": (message.attachments ?? []).map(attachment)]
            }
            let jobs: [[String: Any]] = (room.backgroundJobs ?? []).map { card in
                ["id": card.id.uuidString, "phase": card.phase.rawValue, "label": card.stateLabel, "title": card.title,
                 "stopRequested": card.stopRequested, "resultID": card.resultID?.uuidString ?? "", "acknowledged": card.resultAcknowledged]
            }
            let busy = room.id == store.conversation.id ? store.busy : store.backgroundRoomActivities.contains { $0.id == room.id } || state?.busy == true
            return ["id": room.id.uuidString, "title": room.title, "draft": room.draft,
                    "attachments": room.draftAttachments.map(attachment), "messages": messages,
                    "identities": room.identities.mapValues { $0.id }, "busy": busy,
                    "canSend": state?.canSend ?? false, "status": state?.status ?? "", "waits": state?.waits ?? "", "jobs": jobs, "executor": executors[room.id]?.evidence ?? [:],
                    // Serialized room bytes are a reproducible per-room size, not heap attribution.
                    "serializedBytes": data.count]
        }
    }
    static func perform(_ request: [String: Any], store: ConversationStore) throws -> [String: Any] {
        guard store.environment.agentTest else { throw nativeFailure("Private test only") }
        let operation = request["operation"] as? String ?? ""
        if operation == "configure" {
            if request["setupProject"] as? Bool == true {
                var project = Project(); project.name = "Synthetic two-room app proof"; project.participants = ["codex", "claude"]
                guard store.createProject(project, conversationTitle: "Synthetic demo setup") else { throw nativeFailure("Cannot prepare synthetic Project") }
            }
            store.setBackgroundRoom(true)
            if let limit = request["workingRoomLimit"] as? Int, (1...5).contains(limit) { store.workingRoomLimitSetting = limit }
            if let delays = request["connectDelayMs"] as? [String: Int] { AgentTestTransport.connectDelayMs = delays.filter { (0...10_000).contains($0.value) } }
            return ["workingRoomLimit": store.workingRoomLimit]
        }
        if operation == "create" {
            guard let title = request["title"] as? String, let members = request["members"] as? [String], store.createRoom(in: store.conversation.projectID, name: title, members: members) else { throw nativeFailure("Cannot create demo room") }
            return ["room": store.conversation.id.uuidString]
        }
        if operation == "seedRooms" {
            // Rooms in the sidebar that are not open anywhere (no column, no switch).
            guard let titles = request["titles"] as? [String], let members = request["members"] as? [String], !titles.isEmpty else { throw nativeFailure("titles and members required") }
            return ["rooms": try store.seedRoomsForAgentTest(titles: titles, members: members, drafts: request["drafts"] as? Bool == true).map(\.uuidString)]
        }
        if operation == "panes" {
            store.showPanes((request["rooms"] as? [String] ?? []).compactMap(UUID.init(uuidString:)))
            return [:]
        }
        guard let value = request["room"] as? String, let room = UUID(uuidString: value), store.savedConversation(room) != nil else { throw nativeFailure("Known demo room required") }
        switch operation {
        case "attach":
            let text = request["text"] as? String ?? "synthetic attachment"
            try store.addAttachment(Attachment(name: request["name"] as? String ?? "demo.txt", mimeType: "text/plain", data: Data(text.utf8)), to: room)
        case "stopReply": store.stop(in: room)
        case "disconnect":
            guard room == store.conversation.id, store.canChangeConversation else { throw nativeFailure("Open an idle room to disconnect its teammate") }
            store.disconnectAgent(request["agent"] as? String ?? "codex")
        case "stream", "finish", "fail":
            AgentTestTransport.demoEvent(room: room.uuidString.lowercased(), operation: operation, text: request["text"] as? String ?? " synthetic chunk")
        case "submitJob":
            guard let desk = store.jobDesk else { throw nativeFailure("No synthetic job desk") }
            let title = request["title"] as? String ?? "Synthetic slow job"
            Task {
                _ = await desk.submit(conversationID: room, agent: "codex", workspaceID: room, args: ["action": "run", "command": title], originRequestID: UUID().uuidString.lowercased())

            }
        case "stopJob":
            guard room == store.conversation.id, let value = request["job"] as? String, let job = UUID(uuidString: value) else { throw nativeFailure("Open the owning room for its job Stop") }
            executors[room]?.joinHeld.insert(job)
            store.stopBackgroundJob(job)
        case "completeJob", "endJob":
            guard let value = request["job"] as? String, let job = UUID(uuidString: value) else { throw nativeFailure("Job required") }
            guard let executor = executors[room] else { throw nativeFailure("No private executor") }
            if operation == "completeJob" { executor.outcomes[job] = request["text"] as? String ?? "Synthetic result" }
            else { executor.joinHeld.remove(job) }
        default: throw nativeFailure("Unknown room demonstration operation")
        }
        return [:]
    }
}
