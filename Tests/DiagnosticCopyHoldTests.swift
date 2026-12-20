import Foundation
import Darwin

// Installer fix 2: a finished job that made a diagnostic copy leaves nothing holding up an update,
// and one whose copy was cut off still does. The real Builder, registry, exit checks and update
// check, on a synthetic repository and library. Uses only calls that build 7 has too.
// Runs outside any other sandbox: the Builder gives each command its own.

@main struct DiagnosticCopyHoldTests {
    static let files = FileManager.default
    static let childKey = "SILKWIRE_DIAGNOSTIC_COPY_CHILD"
    static func folder(_ url: URL) throws -> URL { try files.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]); return url }
    static func git(_ arguments: [String], at root: URL) throws {
        let job = Process(); job.executableURL = URL(fileURLWithPath: "/usr/bin/git"); job.currentDirectoryURL = root
        job.arguments = ["-c", "core.hooksPath=/dev/null", "-c", "user.name=Fixture", "-c", "user.email=fixture@local.invalid", "-c", "commit.gpgsign=false"] + arguments
        try job.run(); job.waitUntilExit(); guard job.terminationStatus == 0 else { throw nativeFailure("Fixture git failed") }
    }
    /// A library with one Project. `heavy` makes reading it take long enough to be cut off.
    static func library(_ root: URL, heavy: Bool) throws -> UUID {
        _ = try folder(root)
        var project = Project(); project.name = "Synthetic"; project.trustedStaging = true
        var room = Conversation(); room.projectID = project.id; room.title = "Synthetic room"
        room.messages = (0..<(heavy ? 600 : 1)).map { Message(author: "Jason", text: heavy ? "\($0) " + String(repeating: "synthetic words ", count: 12_000) : "hello", state: "completed") }
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project]); workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        return project.id
    }
    @MainActor final class Place {
        let root: URL, coordinator: HostExecutionCoordinator, builder: NativeBuilder, library: URL, project: UUID
        init(_ root: URL, heavy: Bool) async throws {
            self.root = root; library = root.appendingPathComponent("library")
            project = try DiagnosticCopyHoldTests.library(library, heavy: heavy)
            let source = try folder(root.appendingPathComponent("source"))
            try Data("synthetic\n".utf8).write(to: source.appendingPathComponent("README.md"))
            for step in [["init", "-q"], ["add", "."], ["commit", "-qm", "Fixture"]] { try git(step, at: source) }
            coordinator = HostExecutionCoordinator(directory: root.appendingPathComponent("registry"))
            builder = NativeBuilder(onReceipt: { _ in }, storageRoot: root.appendingPathComponent("runs"), ownership: coordinator)
        }
        func begin() async throws { _ = try await builder.beginTrusted(source: root.appendingPathComponent("source"), task: "Copy", owner: "claude") }
        /// What the update window would show, after clearing whatever it can prove.
        func blockers() async throws -> [UpdateBlocker] { try await UpdateBlockerCheck.clearProvenStopped(coordinator.storage) }
        func holds() async throws -> String { try await coordinator.storage.snapshot().filter(\.holdsResources).map { "\($0.phase): \($0.evidence ?? "no evidence")" }.joined(separator: "; ") }
        /// An install takes its exclusive turn at once, or gives up after two seconds.
        func installRuns() async throws -> Bool {
            let end = Date().addingTimeInterval(2)
            return (try? await StagingInstallLane(coordinator: coordinator).run(.install, requester: UUID(), resource: root, mayOperate: { Date() < end }) { true }) ?? false
        }
    }
    static func ownTestRoot(_ environment: inout [String: String], at root: URL) throws {
        guard environment["SILKWIRE_ISOLATED_ROOT"] != nil else { return }
        let token = UUID().uuidString
        for place in [root, root.appendingPathComponent("Home"), root.appendingPathComponent("tmp")] { try files.createDirectory(at: place, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        guard files.createFile(atPath: root.appendingPathComponent("SILKWIRE-SYNTHETIC-ROOT").path, contents: Data("Silkwire synthetic test storage v1\n\(token)\n".utf8), attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        environment["SILKWIRE_ISOLATED_ROOT"] = root.path; environment["SILKWIRE_ISOLATED_TOKEN"] = token
        environment["HOME"] = root.appendingPathComponent("Home").path; environment["CFFIXED_USER_HOME"] = environment["HOME"]
        environment["TMPDIR"] = root.appendingPathComponent("tmp").path + "/"; environment["SILKWIRE_DEV_DATA"] = root.appendingPathComponent("Library").path
    }
    /// Plays Silkwire for the crash check: begins a workspace, starts a copy, says so, and is killed.
    @MainActor static func child(_ root: URL) async throws -> Never {
        let builder = NativeBuilder(onReceipt: { _ in }, storageRoot: root.appendingPathComponent("runs"), ownership: HostExecutionCoordinator(directory: root.appendingPathComponent("registry")))
        _ = try await builder.beginTrusted(source: root.appendingPathComponent("source"), task: "Copy", owner: "claude")
        let project = UUID(uuidString: try String(contentsOf: root.appendingPathComponent("project"), encoding: .utf8))!
        let copy = Task { @MainActor in try await builder.diagnosticCopy(from: root.appendingPathComponent("library"), projectID: project) }
        try await Task.sleep(for: .milliseconds(150))
        try Data("copying".utf8).write(to: root.appendingPathComponent("copying"))
        _ = try await copy.value
        try Data("finished".utf8).write(to: root.appendingPathComponent("finished"))
        while true { try await Task.sleep(for: .seconds(1)) }
    }

    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        if let path = ProcessInfo.processInfo.environment[childKey] { try await child(URL(fileURLWithPath: path)) }
        guard !NativeSandboxState.isSandboxed else { print("SKIP: needs to run outside another sandbox, like Silkwire does"); exit(77) }
        var checks = 0, failures = 0
        func check(_ ok: Bool, _ label: String) { checks += 1; if ok { print("PASS " + label) } else { failures += 1; print("FAIL " + label) } }
        let base = try folder(SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("copy-hold-" + UUID().uuidString.prefix(8)))
        func wholeCopies(_ root: URL) -> Int { (files.enumerator(atPath: root.path)?.compactMap { ($0 as? String)?.hasSuffix("/diagnostic-copy.json") == true ? 1 : nil } ?? []).count }

        // First, the question itself: does the copy start any process? The kernel answers: it
        // reports every fork of this process from here on, and there is none.
        do {
            let root = try folder(base.appendingPathComponent("fork")), project = try library(root.appendingPathComponent("library"), heavy: false)
            let work = try folder(root.appendingPathComponent("work"))
            func forks(_ body: () throws -> Void) throws -> Bool {
                let watch = try HostProcessExitObservation(pid: getpid()); try body()
                if case .unconfirmed(let why) = watch.verdict() { return why.contains("forked") }; return false
            }
            check(try forks { let job = Process(); job.executableURL = URL(fileURLWithPath: "/usr/bin/true"); try job.run(); job.waitUntilExit() }, "the kernel reports a process that this one starts")
            check(try !forks { _ = try StagingDiagnosticCopy.create(library: root.appendingPathComponent("library"), destination: work.appendingPathComponent("output/diagnostics/json"), projectID: project, workspace: work) }, "and none for a diagnostic copy of a JSON library")
            let sqlite = root.appendingPathComponent("library/SQLite Library")
            try LibraryLayout.importLibrary(Data(contentsOf: root.appendingPathComponent("library/workspace.json")), into: sqlite, durableBase: root.appendingPathComponent("library"), shape: .single)
            var kind = ""
            check(try !forks { kind = try StagingDiagnosticCopy.create(library: root.appendingPathComponent("library"), destination: work.appendingPathComponent("output/diagnostics/sqlite"), projectID: project, workspace: work)["sourceKind"] ?? "" } && kind == "sqlite", "nor for a SQLite library")
        }

        // A job that makes a copy and finishes.
        do {
            let place = try await Place(base.appendingPathComponent("finished"), heavy: false); try await place.begin()
            let copy = try await place.builder.diagnosticCopy(from: place.library, projectID: place.project)
            check(copy["ok"] as? Bool == true && wholeCopies(base.appendingPathComponent("finished")) + wholeCopies(URL(fileURLWithPath: copy["path"] as! String).deletingLastPathComponent()) == 1, "the copy is made")
            let ran = try await place.builder.trustedOperation(["action": "run", "command": "true"])
            check(ran["ok"] as? Bool == true, "the job goes on working after it")
            let receipt = try await place.builder.finishTrusted(summary: "Done"), blockers = try await place.blockers()
            print("NOTE held after finishing: \(try await place.holds())")
            check(blockers.isEmpty && receipt["physicalExitConfirmed"] as? Bool == true, "once it finishes, nothing holds up an update" + blockers.map { " [" + $0.line + "]" }.joined())
            check(try await place.installRuns(), "and an install gets its turn at once")
            let saved = (receipt["hostOperations"] as? [[String: Any]])?.first
            check(saved?["status"] as? String == "finished" && saved?["endedAt"] != nil && (saved?["ranIn"] as? String)?.contains("no child process") == true, "the receipt records that the copy ran inside Silkwire and finished")
        }
        // A copy that is refused has also ended.
        do {
            let place = try await Place(base.appendingPathComponent("refused"), heavy: false); try await place.begin()
            let made = try? await place.builder.diagnosticCopy(from: place.library, projectID: UUID()); check(made == nil, "a copy for a Project that isn't in the library is refused")
            _ = try await place.builder.finishTrusted(summary: "Done")
            check(try await place.blockers().isEmpty, "and the finished job holds nothing up")
        }
        // Cut off partway, three ways. Each still holds up an update.
        do {
            let place = try await Place(base.appendingPathComponent("stopped"), heavy: true); try await place.begin()
            var ended = false
            let copy = Task { @MainActor in defer { ended = true }; return try await place.builder.diagnosticCopy(from: place.library, projectID: place.project) }
            try await Task.sleep(for: .milliseconds(150)); let early = !ended
            place.builder.stop()
            let made = try? await copy.value; check(early && made == nil, "a job is stopped during its copy")
            while place.builder.isRunning { try await Task.sleep(for: .milliseconds(20)) }
            let blockers = try await place.blockers()
            check(blockers.count == 1 && blockers.allSatisfy { if case .needsRecovery = $0.state { return true }; return false }, "it still blocks the update: \(try await place.holds())")
            check(try await !place.installRuns(), "and an install doesn't get a turn")
        }
        do {
            let place = try await Place(base.appendingPathComponent("cancelled"), heavy: true); try await place.begin()
            var ended = false
            let copy = Task { @MainActor in defer { ended = true }; return try await place.builder.diagnosticCopy(from: place.library, projectID: place.project) }
            try await Task.sleep(for: .milliseconds(150)); let early = !ended
            copy.cancel()
            let made = try? await copy.value; check(early && made == nil, "a copy is cancelled partway")
            _ = try await place.builder.finishTrusted(summary: "Done")
            check(try await place.blockers().count == 1, "it still blocks the update, though the job went on to finish: \(try await place.holds())")
        }
        do {
            let root = try folder(base.appendingPathComponent("killed")), place = try await Place(root, heavy: true)
            try place.project.uuidString.write(to: root.appendingPathComponent("project"), atomically: true, encoding: .utf8)
            let silkwire = Process(); silkwire.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
            var environment = ProcessInfo.processInfo.environment; environment[childKey] = root.path
            try ownTestRoot(&environment, at: root.appendingPathComponent("child")); silkwire.environment = environment
            try silkwire.run()
            let end = Date().addingTimeInterval(60)
            while !files.fileExists(atPath: root.appendingPathComponent("copying").path), silkwire.isRunning, Date() < end { usleep(5_000) }
            kill(silkwire.processIdentifier, SIGKILL); silkwire.waitUntilExit()
            check(silkwire.terminationReason == .uncaughtSignal && files.fileExists(atPath: root.appendingPathComponent("copying").path) && !files.fileExists(atPath: root.appendingPathComponent("finished").path) && wholeCopies(root) == 0, "Silkwire itself is killed partway through a copy")
            let blockers = try await place.blockers()
            check(blockers.count == 1 && blockers.allSatisfy { if case .needsRecovery = $0.state { return true }; return false }, "it still blocks the update: \(blockers.map(\.line).joined())")
            check(try await !place.installRuns(), "and an install doesn't get a turn")
            let record = try await place.coordinator.storage.snapshot().first(where: \.holdsResources)!
            print("NOTE what the job's own recovery says about it: \(await BackgroundJobExitVerification(coordinator: place.coordinator).verifyRecovery(record))")
        }
        print("\(checks - failures)/\(checks) diagnostic copy hold checks passed")
        if failures > 0 { exit(1) }
    }
}
