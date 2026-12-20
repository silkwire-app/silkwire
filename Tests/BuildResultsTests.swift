import Foundation
import AppKit
import Darwin

// What happens to a teammate after a room starts a background job. A stand-in job host passes,
// fails, times out, is stopped or ends unknown within seconds. The store, the room, the private
// workspaces and the durable tasks are the real ones. No provider, command or network runs.
//
// Written before the change, with only names that also exist on 9fb59c3, so the same file runs on both.
@MainActor final class ResultsTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [String] = []
    /// While set, a reply starts but doesn't finish until released.
    var holding = false
    private var held: String?
    let agent: String
    let script: (String, String) -> String
    init(_ agent: String, script: @escaping (String, String) -> String) { self.agent = agent; self.script = script }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: "results-fixture-" + agent, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text)
        let reply = script(agent, text)
        try? await Task.sleep(for: .milliseconds(5))
        if holding { held = reply; eventHandler?(.delta("Still writing… ")); return }
        eventHandler?(.delta(reply)); eventHandler?(.finished(status: "completed", message: nil))
        await Task.yield()
    }
    func release() { holding = false; guard let text = held else { return }; held = nil; eventHandler?(.delta(text)); eventHandler?(.finished(status: "completed", message: nil)) }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: "Synthetic Stop")) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic transport only") }
}
/// A screen nobody uses: these tests only need the durable tasks.
@MainActor final class ResultsScreen: ComputerDriving {
    var backendName = "synthetic"; var lastSyntheticEvent = Date.distantPast
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget(appName: "None", bundleID: nil, windowTitle: nil) }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot { throw nativeFailure("No screen here") }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] { throw nativeFailure("No screen here") }
}
@MainActor func resultsMarker(_ args: [String: Any]) -> String { "<<WORK_PROJECT " + ((try? nativeJSON(args)) ?? "{}") + ">>" }
@MainActor func resultsTask(_ args: [String: Any]) -> String { "<<COMPUTER " + ((try? nativeJSON(args.merging(["action": "task"]) { a, _ in a })) ?? "{}") + ">>" }

/// One room, its library and its stand-in host. `reopen` is Silkwire closing and opening again.
@MainActor final class ResultsFixture {
    let root: URL, stage: WorkspaceEnvironment, source: URL, hostRoot: URL
    var library: URL
    var host: FakeBackgroundJobHost
    private(set) var store: ConversationStore!
    var center: ComputerControlCenter!
    var transports: [String: ResultsTransport] = [:]
    var revision = String(repeating: "b", count: 40)
    /// The replies each teammate gives next, one per prompt. Empty: a plain reply.
    var plan: [String: [String]] = [:]
    /// What a teammate does with an automatic "keep working" note (nil: a plain reply).
    var onTaskNote: ((String) -> [String])?
    var onResult: ((String) -> [String])?
    var taskNotes: [(agent: String, at: Date)] = []
    private var parents: [String: (HostExecutionCoordinator, HostExecutionAdmission)] = [:]
    private var opened = 0
    let project: Project

    init(_ name: String, in base: URL) async throws {
        let files = FileManager.default
        root = base.appendingPathComponent(name); stage = WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("Staging"))
        source = stage.sources.appendingPathComponent("fixture"); library = root.appendingPathComponent("library-0")
        try files.createDirectory(at: source, withIntermediateDirectories: true); try files.createDirectory(at: library, withIntermediateDirectories: true)
        for agent in agents { try Data("synthetic\n".utf8).write(to: source.appendingPathComponent(agent + ".txt")) }
        let environment = ["HOME": root.path, "PATH": "/usr/bin:/bin", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0"]
        for args in [["init", "-q"], ["add", "."], ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", "-c", "commit.gpgsign=false", "commit", "-qm", "Synthetic source"]] {
            guard try await NativeProcess.run(executable: "/usr/bin/git", arguments: args, directory: source, environment: environment).exitCode == 0 else { throw nativeFailure("Synthetic Git preparation") }
        }
        hostRoot = try NativeTemporaryDirectory.createWorkspace()
        let executor = hostRoot.appendingPathComponent("executor")
        try files.createDirectory(at: executor, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let folder = source
        for agent in agents {
            let coordinator = HostExecutionCoordinator(directory: hostRoot.appendingPathComponent("parent-" + agent))
            parents[agent] = (coordinator, try await coordinator.admit(operationID: UUID(), conversationID: UUID(), kind: .foregroundBuild,
                authorize: { HostAuthorizedWorkspace(executionRoot: folder, conflictRoot: folder) }, mayOperate: { true }))
        }
        host = FakeBackgroundJobHost(ownership: hostRoot.appendingPathComponent("registry"), workspace: executor)
        var project = Project(); project.name = "Synthetic results"; project.trustedStaging = true
        project.folders = [ProjectFolder(name: "Fixture source", path: source.path, bookmark: try source.bookmarkData(), builderAllowed: true)]
        self.project = project
        var room = Conversation(); room.projectID = project.id; room.recipient = "codex"; room.title = name
        try JSONEncoder().encode(ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project])).write(to: library.appendingPathComponent("workspace.json"))
        try await open()
    }
    private func open() async throws {
        let projectID = project.id
        center = ComputerControlCenter(root: root.appendingPathComponent("Computer Control"), driver: ResultsScreen(), live: false, initialIdle: 3600)
        transports = [:]
        store = ConversationStore(directory: library, transportFactory: { [unowned self] agent, _ in
            let value = ResultsTransport(agent) { [unowned self] in self.reply($0, $1) }; self.transports[agent] = value; return value
        }, workspaceSandbox: stage, computer: center, backgroundJobs: .init(host: { [unowned self] _ in self.host }, scope: { [unowned self] conversation, workspace, agent in
            BackgroundWorkScope(projectID: projectID, conversationID: conversation, workspaceID: workspace, agentID: agent, sourceRevision: self.revision)
        }))
        guard store.storageError == nil else { throw nativeFailure(store.storageError!) }
        await parented("codex") { await store.start() }
        guard await until({ !self.store.connecting && agents.allSatisfy { self.store.seats[$0]?.state == "connected" } }) else { throw nativeFailure("The synthetic team didn't connect") }
    }
    private func parented<T>(_ agent: String, _ body: () async throws -> T) async rethrows -> T { try await HostExecutionScope.$admission.withValue(parents[agent]!.1, operation: body) }
    private func reply(_ agent: String, _ prompt: String) -> String {
        let request = prompt.range(of: NativeRoom.currentRequestHeader, options: .backwards).map { String(prompt[$0.upperBound...]) } ?? ""
        if !prompt.hasPrefix("TRUSTED STAGING HOST RESULT") && !prompt.hasPrefix("COMPUTER RESULT") {
            if request.contains("Keep working on your active task") || request.contains("Resume where it stopped") { taskNotes.append((agent, Date())); plan[agent] = onTaskNote?(agent) ?? [] }
            else if request.contains("Host result (quoted data") { plan[agent] = onResult?(agent) ?? ["I read the result. " + agent] }
        }
        guard var queue = plan[agent], !queue.isEmpty else { return (names[agent] ?? agent) + " plain reply." }
        let next = queue.removeFirst(); plan[agent] = queue; return next
    }
    func until(_ predicate: () -> Bool) async -> Bool { await until(20, predicate) }
    func until(_ seconds: Double, _ predicate: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !predicate() { guard Date() < deadline else { return false }; try? await Task.sleep(for: .milliseconds(10)) }
        return true
    }
    func pause(_ milliseconds: Int) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }
    var room: Conversation { store.conversation }
    var cards: [BackgroundJobCard] { room.backgroundJobs ?? [] }
    /// Every line Silkwire wrote in the room about jobs, whatever its wording (not the hidden turns).
    var jobLines: [Message] {
        room.messages.filter { $0.author == BackgroundJobText.resultAuthor || $0.author == "Silkwire" && ($0.requestId?.hasPrefix("stopped-") == true || $0.requestId?.hasPrefix("ended-") == true) }
    }
    /// The turns given to read a job's result.
    var turns: [Message] { room.messages.filter { $0.author == "Silkwire" && $0.detail == BackgroundJobText.followUpDetail } }
    func begin(_ agent: String) -> String { resultsMarker(["action": "begin", "folderId": project.folders![0].id.uuidString.lowercased(), "paths": [agent + ".txt"], "taskTitle": "Synthetic build"]) }
    nonisolated static let command = "swift Scripts/build.swift --staging"
    static func run(_ command: String = ResultsFixture.command, again: Bool = false) -> String {
        resultsMarker(again ? ["action": "run", "command": command, "again": true] : ["action": "run", "command": command])
    }
    @discardableResult func send(_ text: String, to agent: String, _ replies: [String]) async -> Bool {
        guard await until(20, { !self.store.busy }) else { return false }
        plan[agent] = replies; store.conversation.recipient = agent; store.conversation.draft = text
        await parented(agent) { store.send() }
        return await until { !self.store.busy && self.room.messages.contains { $0.author == ReplyScroll.userAuthor && $0.text == text && $0.state == "sent" } }
    }
    /// A room turn that asks for the build and ends once the host has it.
    func startBuild(_ agent: String = "codex", task: Bool = false) async -> UUID? {
        let before = host.requests.count
        _ = await send("Please build it, \(agent).", to: agent, (task ? [resultsTask(["state": "start", "title": "Package the Staging build"])] : []) + [begin(agent), Self.run()])
        guard await until({ self.host.requests.count == before + 1 }) else { return nil }
        let id = host.requests.last!.operationID
        _ = await until { self.host.state(id) == .running }
        return id
    }
    func card(_ id: UUID?) -> BackgroundJobCard? { cards.first { $0.id == id } }
    /// The receipt NativeBuilder saved for the 9:20 build, as the host adapter reads it.
    static func timeoutNote() -> String {
        HostNativeBuilderJobs.failureNote(["status": "failed", "message": "Command did not pass (failed, exit 143).", "steps": [["kind": "command", "command": command, "status": "failed", "exitCode": 143, "timedOut": true, "timeoutSeconds": 900, "output": "Signing helper\n"]]])
    }
    static func failureNote() -> String {
        HostNativeBuilderJobs.failureNote(["status": "failed", "message": "Command did not pass (failed, exit 1).", "steps": [["kind": "command", "command": command, "status": "failed", "exitCode": 1, "timedOut": false, "output": "error: cannot find 'x' in scope\n"]]])
    }
    static let unknownNote = "Step outcome needs host review; nothing was automatically replayed."
    /// Silkwire closes; `while` is what the host records before it opens again.
    func reopen(while closed: (() async -> Void)? = nil) async throws {
        _ = await store.saveDurably(); store.shutdown()
        await closed?()
        opened += 1
        let next = root.appendingPathComponent("library-\(opened)")
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: library.appendingPathComponent("workspace.json"), to: next.appendingPathComponent("workspace.json"))
        library = next
        host = FakeBackgroundJobHost(ownership: hostRoot.appendingPathComponent("registry-\(opened)"), workspace: hostRoot.appendingPathComponent("executor"), restoring: host.saved)
        try await open()
    }
    func close() async {
        store.shutdown()
        for (coordinator, admission) in parents.values { try? await coordinator.finish(admission, exit: .verified(evidence: "fixture: no executor ran")) }
        try? FileManager.default.removeItem(at: hostRoot)
    }
}

@main struct BuildResultsTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) { checks += 1; if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) } }
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("BuildResults-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }

        // 1. Every ending: one line, then one turn. Stop: the line, and no turn.
        for (name, isStop) in [("passed", false), ("failed", false), ("timed out", false), ("unknown", false), ("stopped", true), ("stopped, step unknown", true)] {
            let f = try await ResultsFixture("ends " + name, in: base)
            guard let job = await f.startBuild() else { check(false, "\(name): the build starts"); await f.close(); continue }
            if isStop { f.store.stopBackgroundJob(job); _ = await f.until { f.card(job)?.stopRecorded == true } }
            switch name {
            case "passed": await f.host.complete(job, summary: "Command passed.\n\nCommand exit 0.")
            case "failed": await f.host.end(job, note: ResultsFixture.failureNote(), uncertain: true)
            case "timed out": await f.host.end(job, note: ResultsFixture.timeoutNote(), uncertain: true)
            case "unknown": await f.host.end(job, note: ResultsFixture.unknownNote, uncertain: true)
            default: await f.host.end(job, note: "Stopped by the host.", uncertain: name != "stopped")
            }
            _ = await f.until(4) { f.card(job)?.isEnded == true && f.jobLines.count >= 1 && (isStop || f.turns.count >= 1) && !f.store.busy }
            await f.pause(400)
            for _ in 0..<3 { f.store.reattachBackgroundJobs(); await f.pause(60) }
            check(f.jobLines.count == 1, "\(name): exactly one line in the room (saw \(f.jobLines.count))")
            check(f.turns.count == (isStop ? 0 : 1), "\(name): the teammate gets \(isStop ? "no automatic turn" : "exactly one turn") (saw \(f.turns.count))")
            let line = f.jobLines.first?.text ?? ""
            switch name {
            case "failed": check(line.contains(ResultsFixture.command) && line.contains("exit 1") && line.contains("No app is ready"), "failed: the line names the step, its exit and that no app is ready")
            case "timed out": check(line.contains("Timed out") && line.contains("15 minutes") && line.contains(ResultsFixture.command) && line.contains("No app is ready"), "timed out: the line says so, names the step and that no app is ready")
            case "unknown": check(line.lowercased().contains("unknown") && line.contains("No app is"), "unknown: the line says the outcome isn't known")
            case "stopped": check(line.contains("Stopped"), "stopped: the line says it was stopped")
            default: break
            }
            try await f.reopen(); await f.pause(700)
            check(f.jobLines.count == 1 && f.turns.count == (isStop ? 0 : 1), "\(name): closing and reopening adds no second line or turn (saw \(f.jobLines.count), \(f.turns.count))")
            await f.close()
        }

        // 2. Dec 9, 9:20 to 9:35: a task is open, the build runs, times out while a reply is being written.
        do {
            let f = try await ResultsFixture("nine twenty", in: base)
            var worded = 0
            f.onTaskNote = { agent in worded += 1; return [f.begin(agent), ResultsFixture.run(worded % 2 == 0 ? ResultsFixture.command : "test \"$(git rev-parse HEAD)\" = \(f.revision) && " + ResultsFixture.command), "I asked for it again."] }
            let job = await f.startBuild(task: true)
            check(job != nil && f.center.tasks.last?.state == "running", "the sequence: a durable task is open and its build is running")
            await f.pause(2500)
            check(f.taskNotes.isEmpty, "the waiting teammate gets no automatic notes (saw \(f.taskNotes.count))")
            check(f.host.requests.count == 1, "no second build starts by itself (saw \(f.host.requests.count))")
            // Jason asks how it's going; the teammate reaches for the same build, worded differently.
            _ = await f.send("How is it going?", to: "codex", [f.begin("codex"), resultsMarker(["action": "run", "checks": [["name": "build", "command": "  swift   Scripts/build.swift --staging "], ["name": "test", "command": "swift Scripts/test.swift Every"]]]), "Still waiting."])
            check(f.host.requests.count == 1 && f.transports["codex"]?.prompts.last?.contains("already running") == true, "the same build at the same revision is refused, and the reason is given")
            // The result lands while a reply is still being written.
            let codex = f.transports["codex"]!
            codex.holding = true
            f.plan["codex"] = ["There is still no result."]
            f.store.conversation.recipient = "codex"; f.store.conversation.draft = "Any news?"; f.store.send()
            _ = await f.until { f.store.busy && codex.prompts.last?.contains("Any news?") == true }
            if let job { await f.host.end(job, note: ResultsFixture.timeoutNote(), uncertain: true) }
            _ = await f.until(4) { f.jobLines.count == 1 }
            check(f.jobLines.count == 1 && f.turns.isEmpty, "the result's line posts while the reply is still being written")
            f.onResult = { agent in [f.begin(agent), ResultsFixture.run(), "It timed out while packing."] }
            codex.release()
            _ = await f.until(6) { f.turns.count == 1 && !f.store.busy }
            await f.pause(1500)
            let last = f.room.messages.last { $0.author == "Codex" }
            check(f.turns.count == 1 && last?.requestId == f.turns.last?.requestId, "the turn with the result still follows, and is the last word")
            check(f.host.requests.count == 1, "nothing starts by itself after the timeout (saw \(f.host.requests.count))")
            check(f.taskNotes.isEmpty, "and no automatic notes follow it (saw \(f.taskNotes.count))")
            // Any later message, whatever the teammate makes of it, starts nothing.
            _ = await f.send("Thanks. What's for lunch?", to: "codex", [f.begin("codex"), ResultsFixture.run(again: true), "I tried."])
            await f.pause(400)
            check(f.host.requests.count == 1, "an unrelated reply after a timeout starts nothing (saw \(f.host.requests.count))")
            // Retry on that job does.
            if let job { f.store.retryBackgroundJob(job, in: f.room.id) }
            _ = await f.until(3) { f.host.requests.count == 2 }
            check(f.host.requests.count == 2, "Retry on the job runs it")
            await f.close()
        }

        // 3. Another teammate can't queue the same build either; a new revision can run, and neither a message nor a failure repeats one.
        do {
            let f = try await ResultsFixture("no blind repeats", in: base)
            let first = await f.startBuild()
            _ = await f.send("Nice weather today.", to: "codex", [f.begin("codex"), ResultsFixture.run(again: true), "Still waiting."])
            check(f.host.requests.count == 1, "an unrelated reply can't queue a second copy while the first runs (saw \(f.host.requests.count))")
            _ = await f.send("Claude, please look.", to: "claude", [f.begin("claude"), ResultsFixture.run(), "Waiting."])
            check(f.host.requests.count == 1, "a second teammate's identical build is not queued (saw \(f.host.requests.count))")
            _ = await f.send("Claude, run the tests.", to: "claude", [f.begin("claude"), ResultsFixture.run("swift Scripts/test.swift OneSuite")])
            _ = await f.until(3) { f.host.requests.count == 2 }
            check(f.host.requests.count == 2, "a different command still queues")
            if let first { await f.host.end(first, note: ResultsFixture.failureNote(), uncertain: true) }
            _ = await f.until(5) { !f.store.busy && f.turns.count >= 1 }
            _ = await f.send("Codex, carry on.", to: "codex", [f.begin("codex"), ResultsFixture.run()])
            await f.pause(400)
            check(f.host.requests.count == 2, "a build that failed isn't repeated at the same revision (saw \(f.host.requests.count))")
            f.revision = String(repeating: "c", count: 40)
            _ = await f.send("Codex, it's fixed. Build it.", to: "codex", [f.begin("codex"), ResultsFixture.run()])
            _ = await f.until(3) { f.host.requests.count == 3 }
            check(f.host.requests.count == 3 && f.host.requests.last?.scope.sourceRevision == f.revision, "a new revision starts normally, without Retry")
            if let first { f.store.retryBackgroundJob(first, in: f.room.id) }
            await f.pause(600)
            check(f.host.requests.count == 3, "Retry never runs a different revision than the job it is on")
            await f.close()
        }

        // 4. Silkwire closes while the job runs, and the job ends before it opens again.
        for (name, note) in [("a failure", ResultsFixture.failureNote()), ("a timeout", ResultsFixture.timeoutNote())] {
            let f = try await ResultsFixture("ended while closed " + name, in: base)
            let job = await f.startBuild(task: true), old = f.host
            try await f.reopen { if let job { await old.end(job, note: note, uncertain: true) } }
            _ = await f.until(5) { f.jobLines.count == 1 && f.turns.count == 1 && !f.store.busy }
            await f.pause(500)
            check(f.jobLines.count == 1 && f.turns.count == 1 && f.host.requests.count == 1, "\(name) saved while Silkwire was closed: one line, one turn, no new job (saw \(f.jobLines.count), \(f.turns.count), \(f.host.requests.count))")
            await f.close()
        }
        do {
            let f = try await ResultsFixture("passed while closed", in: base)
            let job = await f.startBuild(), old = f.host
            try await f.reopen { if let job { await old.complete(job, summary: "Command passed.\n\nCommand exit 0.") } }
            _ = await f.until(5) { f.jobLines.count == 1 && f.turns.count == 1 && !f.store.busy }
            await f.pause(500)
            check(f.jobLines.count == 1 && f.turns.count == 1 && f.host.requests.count == 1, "a pass saved while Silkwire was closed: one line, one turn, no new job (saw \(f.jobLines.count), \(f.turns.count))")
            await f.close()
        }
        do {
            // This stand-in host can't carry a job on, so its outcome is unknown after reopening.
            let f = try await ResultsFixture("cut off", in: base)
            _ = await f.startBuild(task: true)
            try await f.reopen()
            _ = await f.until(5) { f.jobLines.count == 1 && f.turns.count == 1 && !f.store.busy }
            await f.pause(500)
            check(f.jobLines.count == 1 && f.turns.count == 1 && f.host.requests.count == 1, "cut off by closing: one line, one turn, no new job (saw \(f.jobLines.count), \(f.turns.count))")
            check(f.taskNotes.isEmpty, "and no automatic note in its place (saw \(f.taskNotes.count))")
            await f.close()
        }

        // 5. Retry: one press, one job, through double presses and a restart; its result comes home once.
        for (name, end) in [("failed", "failed"), ("timed out", "timed out"), ("passed", "passed"), ("stopped", "stopped")] {
            let f = try await ResultsFixture("retry " + name, in: base)
            guard let job = await f.startBuild() else { check(false, "retry \(name): the build starts"); await f.close(); continue }
            f.store.retryBackgroundJob(job, in: f.room.id); await f.pause(300)
            check(f.host.requests.count == 1, "\(name): Retry does nothing while the job runs")
            switch end {
            case "passed": await f.host.complete(job, summary: "Command passed.\n\nCommand exit 0.")
            case "failed": await f.host.end(job, note: ResultsFixture.failureNote(), uncertain: true)
            case "timed out": await f.host.end(job, note: ResultsFixture.timeoutNote(), uncertain: true)
            default: f.store.stopBackgroundJob(job); _ = await f.until { f.card(job)?.stopRecorded == true }; await f.host.end(job, note: "Stopped by the host.", uncertain: true)
            }
            let lines = 1, turns = end == "stopped" ? 0 : 1
            _ = await f.until(5) { f.jobLines.count == lines && f.turns.count == turns && !f.store.busy && f.card(job)?.physicalChecked == true }
            for _ in 0..<3 { f.store.retryBackgroundJob(job, in: f.room.id) }
            _ = await f.until(3) { f.host.requests.count == 2 }
            f.store.retryBackgroundJob(job, in: f.room.id); await f.pause(400)
            check(f.host.requests.count == 2, "\(name): four presses start one job (saw \(f.host.requests.count - 1))")
            let again = f.host.requests.last!
            check(again.operationID != job && again.scope == f.host.requests[0].scope && again.workDescription == f.host.requests[0].workDescription, "\(name): the same work, teammate, workspace and revision")
            let old = f.host
            try await f.reopen { await old.complete(again.operationID, summary: "Command passed.\n\nCommand exit 0.") }
            f.store.retryBackgroundJob(job, in: f.room.id)
            _ = await f.until(5) { f.jobLines.count == lines + 1 && f.turns.count == turns + 1 && !f.store.busy }
            await f.pause(500)
            check(f.host.requests.count == 2 && f.cards.count == 2, "\(name): pressing again after a restart starts nothing (saw \(f.host.requests.count - 1) job(s), \(f.cards.count) cards)")
            check(f.jobLines.count == lines + 1 && f.turns.count == turns + 1, "\(name): the retried job's result lands here once, with one turn (saw \(f.jobLines.count), \(f.turns.count))")
            await f.close()
        }
        print("BuildResultsTests: \(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
