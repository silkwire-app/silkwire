import Foundation
import AppKit

// The whole trip, in a disposable copy of the app (Scripts/agent-test.py --scenario build-trip):
// a room starts a real build, Silkwire closes and reopens, and the result comes back. Only the
// speaker and the screen are scripted. The store, saved library, private workspace, job host,
// ledger, sandbox, Builder and the build itself are the ones the app uses. The private copy, its
// library and its source are one folder inside ~/Projects; nothing outside it is written.

/// A teammate that follows a fixed plan and logs every prompt it is given, across reopenings.
@MainActor final class BuildTripTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String
    private var steps: [String] = []
    init(agent: String) { self.agent = agent }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-build-trip-" + agent + "-" + UUID().uuidString, started: false); identity = value; return value
    }
    private static func marker(_ name: String, _ value: [String: Any]) -> String { "<<" + name + " " + ((try? nativeJSON(value)) ?? "{}") + ">>" }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        // Only a new turn carries a request; a tool's result continues the turn it belongs to.
        let toolResult = !text.contains(NativeRoom.currentRequestHeader)
        let current = text.range(of: NativeRoom.currentRequestHeader, options: .backwards).map { String(text[$0.upperBound...]) } ?? text
        var output = "Scripted teammate: nothing to do."
        var kind = "tool result"
        if toolResult { output = steps.isEmpty ? "Scripted teammate: done for now." : steps.removeFirst() }
        else if current.contains("Host result (quoted data") {
            kind = "job result"
            // A teammate that wrongly tries the very same build again: Silkwire has to say no.
            if BuildTrip.plan?.retries == true, let plan = BuildTrip.plan { output = Self.marker("WORK_PROJECT", ["action": "run", "command": plan.command]); steps = ["Scripted teammate: I read the result."] }
            else { output = Self.marker("COMPUTER", ["action": "task", "state": "done", "note": "The build is in."]); steps = ["Scripted teammate: I read the result."] }
        } else if current.contains("Keep working on your active task") || current.contains("Resume where it stopped") { kind = "automatic task note"; output = "Scripted teammate: still waiting." }
        else if current.contains("BUILD TRIP"), let plan = BuildTrip.plan {
            kind = "user request"
            output = Self.marker("COMPUTER", ["action": "task", "state": "start", "title": "Package Staging"])
            steps = [Self.marker("WORK_PROJECT", ["action": "begin", "folderId": plan.folder, "paths": ["README.md"], "taskTitle": "Build Staging"]),
                     Self.marker("WORK_PROJECT", ["action": "run", "command": plan.command])]
        }
        else if current.contains("QUESTION TRIP") {
            // Something that always asks first. Nobody answers it, and there is no such repository anyway.
            kind = "user request"; output = Self.marker("COMPUTER", ["action": "shell", "command": BuildTrip.question])
        }
        BuildTrip.log(["agent": agent, "requestID": requestID, "kind": kind, "prompt": String(text.suffix(6000)), "reply": output])
        try? await Task.sleep(for: .milliseconds(10))
        eventHandler?(.delta(output)); eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws { steps = []; eventHandler?(.finished(status: "interrupted", message: "Scripted speaker stopped")) }
    func stopPrevious() async throws {}
    func close() { steps = [] }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Scripted teammate; no sign-ins") }
}
/// The durable tasks are real; there is no screen to control.
@MainActor private final class BuildTripScreen: ComputerDriving {
    var backendName = "none"; var lastSyntheticEvent = Date.distantPast
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget(appName: "None", bundleID: nil, windowTitle: nil) }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot { throw nativeFailure("No screen in this private test") }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] { throw nativeFailure("No screen in this private test") }
}

@MainActor enum BuildTrip {
    struct Plan: Codable { var folder: String; var command: String; var retries: Bool }
    nonisolated static var requested: Bool { Bundle.main.object(forInfoDictionaryKey: "SilkwireAgentTestScenario") as? String == "build-trip" && Bundle.main.bundleIdentifier?.hasPrefix("app.silkwire.agent-test.") == true }
    /// The only other place a private test copy may live: a marked folder inside this account's Projects.
    nonisolated static func allows(root: String) -> Bool {
        guard requested, let home = getpwuid(getuid()).map({ String(cString: $0.pointee.pw_dir) }) else { return false }
        return root.hasPrefix(home + "/Projects/") && (root as NSString).lastPathComponent.hasPrefix("Silkwire-AgentTest-")
    }
    private static var root: URL { WorkspaceEnvironment.current.library.deletingLastPathComponent() }
    private static var planFile: URL { root.appendingPathComponent("build-trip-plan.json") }
    static var plan: Plan? { (try? Data(contentsOf: planFile)).flatMap { try? JSONDecoder().decode(Plan.self, from: $0) } }
    private static var shared: BackgroundJobBootstrap?
    static let question = "git -C /tmp/silkwire-no-such-repository push origin main"
    static func wiring(_ environment: WorkspaceEnvironment) -> BackgroundJobDesk.Wiring {
        if let shared { return shared.wiring }
        let coordinator = HostExecutionCoordinator(directory: environment.library.appendingPathComponent("Host Ownership"))
        let value = BackgroundJobBootstrap(injection: BackgroundJobHostInjection(ownership: coordinator), verification: BackgroundJobExitVerification(coordinator: coordinator))
        shared = value; return value.wiring
    }
    static func center(_ environment: WorkspaceEnvironment) -> ComputerControlCenter? {
        guard environment.agentTest, requested else { return nil }
        return ComputerControlCenter(root: environment.library.appendingPathComponent("Computer Control"), driver: BuildTripScreen(), live: false, initialIdle: 3600)
    }
    static func log(_ value: [String: Any]) {
        var value = value; value["at"] = ISO8601DateFormatter().string(from: Date())
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return }
        let file = root.appendingPathComponent("turns.jsonl")
        if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: file) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd(); try? handle.write(contentsOf: data + Data("\n".utf8))
    }
    static func perform(_ request: [String: Any], store: ConversationStore) throws -> [String: Any] {
        guard store.environment.agentTest, requested else { throw nativeFailure("Use the private build-trip scenario") }
        switch request["step"] as? String {
        case "prepare":
            guard let path = request["source"] as? String, path.hasPrefix(store.environment.sources.path + "/"), let command = request["command"] as? String else { throw nativeFailure("The source must be this test's own clone") }
            let source = URL(fileURLWithPath: path, isDirectory: true)
            var project = Project(); project.name = "Build trip"; project.participants = ["codex"]; project.trustedStaging = true
            project.folders = [ProjectFolder(name: "Private clone", path: source.path, bookmark: try source.bookmarkData(), builderAllowed: true)]
            guard store.createProject(project, conversationTitle: "Build trip room") else { throw nativeFailure("Cannot create the Project: " + store.status) }
            store.setBackgroundRoom(true)
            try JSONEncoder().encode(Plan(folder: project.folders![0].id.uuidString.lowercased(), command: command, retries: request["retries"] as? Bool == true)).write(to: planFile, options: .atomic)
        case "ask":
            store.conversation.recipient = "codex"; store.conversation.draft = "BUILD TRIP: build the Staging app."
            guard store.canSend else { throw nativeFailure("Send unavailable: " + store.status) }
            store.send()
        case "question":
            store.conversation.recipient = "codex"; store.conversation.draft = "QUESTION TRIP: push it."
            guard store.canSend else { throw nativeFailure("Send unavailable: " + store.status) }
            store.send()
        case "stop":
            guard let job = store.conversation.backgroundJobs?.last else { throw nativeFailure("No job") }
            store.stopBackgroundJob(job.id)
        case "look": break
        default: throw nativeFailure("Unknown build-trip step")
        }
        let room = store.conversation
        let label = store.computer.map { center in center.tasks.filter { $0.conversationID == room.id.uuidString.lowercased() }.map { ["title": $0.title, "state": $0.state, "label": ComputerTaskRow.label($0, job: BackgroundJobRule.step(for: $0.agent, in: room), wheel: center.wheel, approval: false)] } } ?? []
        return ["room": (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(room))) ?? [:], "connected": store.seats["codex"]?.state == "connected" && !store.connecting,
                "busy": store.busy, "status": store.status, "tasks": label, "cardWords": (room.backgroundJobs ?? []).map(BackgroundJobWords.status)]
    }
}
