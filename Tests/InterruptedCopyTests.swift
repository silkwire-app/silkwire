import Foundation
import Darwin

// An interrupted diagnostic copy, start to finish. One process plays Silkwire: its real room,
// private workspace, registry and claims, on a synthetic repository and library. It is killed
// partway through a copy, and this process is Silkwire opened again. Update stays blocked while
// anything from before still runs, opening the room again frees nothing, and once the room's own
// recovery confirms the old work ended an update goes through in this same boot. With no proof,
// it stays blocked. Runs outside any other sandbox: the Builder gives each command its own.

/// A teammate that follows a fixed list of requests and keeps the host's answers.
@MainActor private final class ScriptedTeammate: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var steps: [String] = [], results: [[String: Any]] = []
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = ProviderIdentity(id: "synthetic-" + UUID().uuidString); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        if text.hasPrefix("TRUSTED STAGING HOST RESULT") {
            for line in text.split(separator: "\n") where line.hasPrefix("{") {
                if let value = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any], value["ok"] != nil { results.append(value) }
            }
        }
        eventHandler?(.delta(steps.isEmpty ? "Done." : steps.removeFirst())); eventHandler?(.finished(status: "completed", message: nil))
        await Task.yield()
    }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("No provider in this fixture.") }
}

/// One room in one Silkwire process, over a shared throwaway library.
@MainActor final class Silkwire {
    let place: Place, coordinator: HostExecutionCoordinator
    private let teammate = ScriptedTeammate(), room: NativeRoom
    private var settled: Set<String> = []
    init(_ place: Place) {
        self.place = place; coordinator = HostExecutionCoordinator(directory: place.registry)
        let teammate = teammate, stage = place.stage
        var onEvent: (([String: Any]) -> Void)?
        room = NativeRoom(emit: { onEvent?($0) }, factory: { _, _ in teammate }, trustedStorage: stage.library.appendingPathComponent("Team Workspaces"), trustedSandbox: stage)
        onEvent = { [weak self] event in if event["type"] as? String == "settled", let id = event["requestId"] as? String { self?.settled.insert(id) } }
        room.hostOwnership = coordinator
        room.verifyForegroundExit = BackgroundJobExitVerification(coordinator: coordinator).verifyForegroundExit
    }
    func open() async {
        await room.dispatch(["action": "connect", "conversationID": place.room.uuidString, "projectID": place.project.uuidString, "roomName": "Synthetic room", "participants": ["claude"],
                             "projectFolders": [["id": "fixture", "name": "Synthetic source", "root": place.source.path]], "trustedFolderIDs": ["fixture"]])
    }
    /// One turn in which the teammate makes these requests, in order.
    func turn(_ requests: [[String: Any]]) async throws -> [[String: Any]] {
        let id = UUID().uuidString
        teammate.results = []; teammate.steps = try requests.map { "<<WORK_PROJECT " + (try nativeJSON($0)) + ">>" }
        await room.dispatch(["action": "send", "requestId": id, "text": "Synthetic request.", "targets": ["claude"]])
        let end = Date().addingTimeInterval(120)
        while !settled.contains(id), Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        return teammate.results
    }
    /// What the update window shows, after clearing whatever it can prove.
    func blockers() async throws -> [UpdateBlocker] { try await StagingUpdateGate.blockers(StagingInstallLane(coordinator: coordinator)) }
    /// An update takes its exclusive turn, or gives up after three seconds.
    func updateRuns() async -> Bool {
        let end = Date().addingTimeInterval(3)
        return (try? await StagingInstallLane(coordinator: coordinator).run(.install, requester: UUID(), resource: place.root, mayOperate: { Date() < end }) { true }) ?? false
    }
    func close() { room.close() }
}

/// A throwaway library, source and registry, inside the root the killed process owns.
struct Place: Codable {
    let root: URL, project: UUID, room: UUID
    var library: URL { root.appendingPathComponent("Shared Library") }
    var registry: URL { library.appendingPathComponent("Host Ownership") }
    var stage: WorkspaceEnvironment { WorkspaceEnvironment(staging: true, library: library) }
    var source: URL { stage.sources.appendingPathComponent("fixture") }
}

@main struct InterruptedCopyTests {
    static let files = FileManager.default
    static let childKey = "SILKWIRE_INTERRUPTED_COPY_CHILD", leftoverKey = "SILKWIRE_INTERRUPTED_COPY_LEFTOVER"
    static func prepare(_ place: Place) throws {
        var project = Project(); project.id = place.project; project.name = "Synthetic"; project.trustedStaging = true
        var room = Conversation(); room.id = place.room; room.projectID = project.id; room.title = "Synthetic room"
        room.messages = (0..<600).map { Message(author: "Jason", text: "\($0) " + String(repeating: "synthetic words ", count: 12_000), state: "completed") }
        try files.createDirectory(at: place.source, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project]); workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: place.library.appendingPathComponent("workspace.json"))
        try Data("synthetic\n".utf8).write(to: place.source.appendingPathComponent("README.md"))
        for step in [["init", "-q"], ["add", "."], ["-c", "user.name=Fixture", "-c", "user.email=fixture@local.invalid", "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qm", "Fixture"]] {
            let job = Process(); job.executableURL = URL(fileURLWithPath: "/usr/bin/git"); job.currentDirectoryURL = place.source; job.arguments = step
            try job.run(); job.waitUntilExit(); guard job.terminationStatus == 0 else { throw nativeFailure("Fixture git failed") }
        }
    }
    /// Plays Silkwire until it is killed: opens the room, whose teammate runs a command and then
    /// asks for a diagnostic copy.
    @MainActor static func child(_ path: String) async throws -> Never {
        let place = try JSONDecoder().decode(Place.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        try prepare(place) // Here, because a process's own root has to start out empty.
        let silkwire = Silkwire(place); await silkwire.open()
        let results = try await silkwire.turn([["action": "begin", "folderId": "fixture", "paths": ["README.md"], "taskTitle": "Copy"],
            ["action": "run", "command": "true"], ["action": "diagnostic"]])
        print("CHILD was not killed in time: \(results.map { $0["ok"] as? Bool == true ? "ok" : String(describing: $0["error"] ?? $0) })"); exit(3)
    }
    /// A process of the interrupted job that outlived it, marked exactly as the Builder marks every
    /// process it starts. (The Builder ends a command's own leftovers with the command, and a copy
    /// starts none, so one has to be made.)
    static func leftover(_ place: Place, at root: URL) throws -> Process {
        let name = try files.contentsOfDirectory(atPath: place.registry.path).first { $0.hasPrefix("private-cleanup-") } ?? ""
        guard let record = try JSONSerialization.jsonObject(with: Data(contentsOf: place.registry.appendingPathComponent(name))) as? [String: Any], let tag = record["tag"] as? String else { throw nativeFailure("No saved process record") }
        var environment = ProcessInfo.processInfo.environment
        try DiagnosticChildRoot.make(&environment, at: root)
        environment[leftoverKey] = "1"; environment[HostPrivateProcessInspector.tagKey] = tag
        let job = Process(); job.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]); job.environment = environment
        try job.run(); usleep(500_000); return job
    }
    /// The copy has started and has not ended, from the workspace's saved receipt.
    static func copying(_ place: Place) -> Bool {
        let root = place.library.appendingPathComponent("Team Workspaces")
        for case let path as String in files.enumerator(atPath: root.path)?.allObjects ?? [] where path.hasSuffix("receipt.json") {
            guard let data = files.contents(atPath: root.appendingPathComponent(path).path), let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let copy = (value["hostOperations"] as? [[String: Any]])?.last else { continue }
            return copy["status"] as? String == "running"
        }
        return false
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        if let path = ProcessInfo.processInfo.environment[childKey] { try await child(path) }
        if ProcessInfo.processInfo.environment[leftoverKey] != nil { while true { try await Task.sleep(for: .seconds(1)) } }
        guard !NativeSandboxState.isSandboxed else { print("SKIP: needs to run outside another sandbox, like Silkwire does"); exit(77) }
        var checks = 0, failures = 0
        func check(_ ok: Bool, _ label: String) { checks += 1; if ok { print("PASS " + label) } else { failures += 1; print("FAIL " + label) } }
        let base = (try NativeTemporaryDirectory.canonical(SilkwireTemporary.directory)).appendingPathComponent("interrupted-" + UUID().uuidString.prefix(8))
        try files.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        /// Opens a Silkwire, waits until it is partway through a copy, and freezes it there.
        func midCopy(_ number: Int) async throws -> (Place, Process) {
            let root = base.appendingPathComponent("silkwire-\(number)"); var environment = ProcessInfo.processInfo.environment
            try DiagnosticChildRoot.make(&environment, at: root)
            let place = Place(root: root, project: UUID(), room: UUID()), file = base.appendingPathComponent("place-\(number).json")
            try JSONEncoder().encode(place).write(to: file); environment[childKey] = file.path
            let old = Process(); old.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]); old.environment = environment
            try old.run()
            let end = Date().addingTimeInterval(120)
            while !copying(place), old.isRunning, Date() < end { usleep(5_000) }
            usleep(150_000) // Still going a moment later: reading this library takes far longer.
            kill(old.processIdentifier, SIGSTOP)
            let copies = (files.enumerator(atPath: root.path)?.compactMap { ($0 as? String)?.hasSuffix("/diagnostic-copy.json") == true ? 1 : nil } ?? []).count
            check(old.isRunning && copying(place) && copies == 0, "Silkwire \(number) is partway through a diagnostic copy")
            return (place, old)
        }
        func release(_ silkwire: Silkwire) async throws -> (ok: Bool, text: String) {
            let board = try await silkwire.turn([["action": "board"]]).last?["tasks"] as? [[String: Any]] ?? []
            guard let task = board.first(where: { $0["title"] as? String == "Copy" }), let id = task["id"] as? String else { return (false, "no task on the board: \(board)") }
            let result = try await silkwire.turn([["action": "release", "taskId": id, "reason": "Silkwire closed during it."]]).last ?? [:]
            return (result["ok"] as? Bool == true, (result["error"] as? String ?? result["status"] as? String ?? "\(result)") + " (task was \(task["status"] ?? "?"))")
        }
        func blocked(_ silkwire: Silkwire, _ when: String) async throws {
            let list = try await silkwire.blockers()
            let runs = await silkwire.updateRuns()
            check(list.count == 1 && !runs, "\(when), Update is blocked: \(list.map(\.line).joined(separator: " | "))")
        }

        do {
            let (place, old) = try await midCopy(1)
            // The old Silkwire hangs, and Silkwire is opened again beside it.
            let reopened = Silkwire(place); await reopened.open()
            try await blocked(reopened, "with the old Silkwire hung, not gone")
            var answer = try await release(reopened); check(!answer.ok, "its teammate's Release is refused: " + answer.text)
            try await blocked(reopened, "after that Release")
            kill(old.processIdentifier, SIGKILL); old.waitUntilExit()
            check(old.terminationReason == .uncaughtSignal && copying(place), "the old Silkwire is killed partway")
            let left = try leftover(place, at: base.appendingPathComponent("leftover"))
            answer = try await release(reopened); check(!answer.ok && left.isRunning, "with one of its processes still running, Release is refused and the process is left alone: " + answer.text)
            try await blocked(reopened, "with one old process left")
            kill(left.processIdentifier, SIGKILL); left.waitUntilExit()
            reopened.close()
            let again = Silkwire(place); await again.open(); try await Task.sleep(for: .seconds(2))
            try await blocked(again, "with everything gone but only reopened")
            check(try await again.blockers().first?.reason.contains("Ask Claude to release this task") == true, "and the update window says what to do besides restarting")
            answer = try await release(again); check(answer.ok, "the room's own recovery confirms the old work ended: " + answer.text)
            let record = try await again.coordinator.storage.snapshot().last; print("NOTE its saved evidence: \(record?.evidence ?? "none")")
            let after = try await again.blockers(), runs = await again.updateRuns()
            check(after.isEmpty && runs, "and Update goes through, with no restart" + after.map { " [" + $0.line + "]" }.joined())
            again.close()
        }
        // The same kill, but what recovery needs is missing or says no.
        for (number, what) in [(2, "missing"), (3, "unreadable")] {
            let (place, old) = try await midCopy(number)
            kill(old.processIdentifier, SIGKILL); old.waitUntilExit()
            let proof = try files.contentsOfDirectory(atPath: place.registry.path).filter { $0.hasPrefix("private-cleanup-") }
            for name in proof { let file = place.registry.appendingPathComponent(name); if number == 2 { try files.removeItem(at: file) } else { try Data("{".utf8).write(to: file) } }
            let reopened = Silkwire(place); await reopened.open()
            let answer = try await release(reopened)
            check(proof.count == 1 && !answer.ok, "when the saved process record is \(what), Release is refused: " + answer.text)
            try await blocked(reopened, "with nothing to prove it ended")
            reopened.close()
        }
        print("\(checks - failures)/\(checks) interrupted copy checks passed")
        if failures > 0 { exit(1) }
    }
}

/// A root of its own for the process that is killed, inside this test's root.
private enum DiagnosticChildRoot {
    static func make(_ environment: inout [String: String], at root: URL) throws {
        let token = UUID().uuidString, files = FileManager.default
        for place in [root, root.appendingPathComponent("Home"), root.appendingPathComponent("tmp")] { try files.createDirectory(at: place, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        guard environment["SILKWIRE_ISOLATED_ROOT"] != nil else { return }
        guard files.createFile(atPath: root.appendingPathComponent("SILKWIRE-SYNTHETIC-ROOT").path, contents: Data("Silkwire synthetic test storage v1\n\(token)\n".utf8), attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        environment["SILKWIRE_ISOLATED_ROOT"] = root.path; environment["SILKWIRE_ISOLATED_TOKEN"] = token
        environment["HOME"] = root.appendingPathComponent("Home").path; environment["CFFIXED_USER_HOME"] = environment["HOME"]
        environment["TMPDIR"] = root.appendingPathComponent("tmp").path + "/"; environment["SILKWIRE_DEV_DATA"] = root.appendingPathComponent("Library").path
    }
}
