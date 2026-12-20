import AppKit
import Foundation
import SwiftUI
import Darwin

private final class BackgroundContinueTestWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
}

@MainActor private final class ContinuationTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let reply: (String) -> String

    init(reply: @escaping (String) -> String) { self.reply = reply }
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let connected = identity ?? ProviderIdentity(id: "disposable-continuation-" + UUID().uuidString)
        self.identity = connected
        return connected
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        let result = reply(text)
        if result == "Fail this turn." {
            eventHandler?(.delta("Job check interrupted."))
            eventHandler?(.finished(status: "failed", message: "Synthetic provider failure"))
            return
        }
        if result.contains("<<WORK_PROJECT"), result.contains("\"run\"") {
            eventHandler?(.delta("Synthetic progress before background work."))
            eventHandler?(.replace(result))
        } else { eventHandler?(.delta(result)) }
        eventHandler?(.finished(status: "completed", message: nil))
        await Task.yield()
    }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic teammate only") }
}

/// The real builder host republishes all snapshots in UUID order on each change. Force an
/// earlier completion to wake the desk while the next result is already in the host outbox.
@MainActor private final class ReplayedCompletionHost: BackgroundJobHost {
    let base: any BackgroundJobHost
    var forwardRunning = false
    private(set) var deliveredViaReplay: Set<UUID> = []
    init(_ base: any BackgroundJobHost) { self.base = base }

    func events() -> AsyncStream<HostJobSnapshot> {
        let events = base.events()
        return AsyncStream { continuation in
            let forward = Task { @MainActor in
                var firstCompletion: HostJobSnapshot?
                for await event in events {
                    if event.state == .completed {
                        if let earlier = firstCompletion, earlier.jobID != event.jobID {
                            if pendingResults.contains(where: { $0.id == event.jobID }), deliveredViaReplay.insert(event.jobID).inserted {
                                continuation.yield(earlier)
                            }
                            continue
                        }
                        firstCompletion = event
                    }
                    // The production desk may miss any individual event from the bounded stream.
                    // In particular it has no current-job event to use before scanning the outbox.
                    if (forwardRunning && event.state == .running) || event.state == .completed || event.state == .failed || event.state == .needsReview {
                        continuation.yield(event)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in forward.cancel() }
        }
    }

    var pendingResults: [BackgroundWorkItem] { base.pendingResults }
    func snapshot(_ id: UUID) -> HostJobSnapshot? { base.snapshot(id) }
    func submit(_ request: HostJobRequest) async throws -> UUID { try await base.submit(request) }
    func requestStop(_ id: UUID) { base.requestStop(id) }
    func stop(_ id: UUID) async throws -> HostJobStopAcknowledgement { try await base.stop(id) }
    func acknowledgeResult(_ id: UUID, resultID: UUID) async throws -> Bool {
        try await base.acknowledgeResult(id, resultID: resultID)
    }
    func heldPhysicalOperations() async throws -> [HostHeldPhysicalOperation] { try await base.heldPhysicalOperations() }
    func checkPhysicalExit(operationID: UUID) async throws -> HostPhysicalExitCheck {
        try await base.checkPhysicalExit(operationID: operationID)
    }
    func reconcilePhysicalExit(_ check: HostPhysicalExitCheck) async throws -> HostPhysicalRelease {
        try await base.reconcilePhysicalExit(check)
    }
}

@main struct BackgroundJobContinuationTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        // Pump AppKit on the main thread while the scripted host runs asynchronously.
        var outcome: Result<Void, Error>?
        Task { @MainActor in
            do { try await exercise(); outcome = .success(()) }
            catch { outcome = .failure(error) }
        }
        while outcome == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
        try outcome!.get()
    }

    @MainActor private static func exercise() async throws {
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen window protection required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let files = FileManager.default
        let root = try NativeTemporaryDirectory.createWorkspace()
        defer { try? files.removeItem(at: root) }
        let target = root.appendingPathComponent("disposable-library", isDirectory: true)
        try files.createDirectory(at: target, withIntermediateDirectories: false)
        let alias = root.appendingPathComponent("library-link", isDirectory: true)
        try files.createSymbolicLink(at: alias, withDestinationURL: target)
        let stage = WorkspaceEnvironment.stagingSelection(
            variables: [LaunchGuard.workFolderSwitch: "1", LaunchGuard.throwawaySwitch: alias.path],
            bundle: root.appendingPathComponent("Review.app"), installed: root.appendingPathComponent("Installed.app"))
        let library = stage.library
        try require(stage.diagnostic && library.path == target.path, "App launch selection resolves a linked Staging library")
        let aliasEnvironment = WorkspaceEnvironment(staging: true, library: alias)
        try aliasEnvironment.validateLibrary(target)
        try stage.validateLibrary(alias)
        try require(aliasEnvironment.permitsManagedPath(target.appendingPathComponent("Team Workspaces/new")) &&
                    stage.permitsManagedPath(alias.appendingPathComponent("Team Workspaces/new")), "Both spellings authorize new paths inside the library")
        let escape = target.appendingPathComponent("escape")
        try files.createSymbolicLink(at: escape, withDestinationURL: root)
        try require(!aliasEnvironment.permitsManagedPath(escape.appendingPathComponent("escaped")), "Managed child symlinks cannot escape the library")
        let source = stage.sources.appendingPathComponent("fixture")
        let otherSource = stage.sources.appendingPathComponent("other-grant")
        for folder in [source, otherSource] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        try Data("continuation-fixture broader result\n".utf8).write(to: source.appendingPathComponent("README.md"))
        let env = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]
        for args in [["init", "-q"], ["add", "."], ["-c", "user.name=Fixture", "-c", "user.email=fixture@local.invalid",
                      "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qm", "Continuation fixture"]] {
            let result = try await NativeProcess.run(executable: "/usr/bin/git", arguments: args, directory: source, environment: env)
            try require(result.exitCode == 0, "Prepare disposable repository: " + result.stderr)
        }

        var project = Project()
        project.name = "Disposable continuation"
        project.trustedStaging = true
        project.participants = ["codex", "claude"]
        let grants = try [source, otherSource].map {
            let folder = $0.standardizedFileURL.resolvingSymlinksInPath()
            let bookmark = try folder.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess], includingResourceValuesForKeys: nil, relativeTo: nil)
            return ProjectFolder(name: folder.lastPathComponent, path: folder.path, bookmark: bookmark, builderAllowed: true)
        }
        project.folders = grants
        var origin = Conversation()
        origin.projectID = project.id; origin.recipient = "codex"; origin.focusedAgent = "codex"; origin.title = "Origin room"
        var other = Conversation()
        other.projectID = project.id; other.recipient = "claude"; other.title = "Other room"
        var workspace = ConversationWorkspace(activeID: origin.id, conversations: [origin, other], projects: [project])
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))

        let coordinator = HostExecutionCoordinator(directory: library.appendingPathComponent("Host Ownership"))
        let bootstrap = BackgroundJobBootstrap(injection: BackgroundJobHostInjection(ownership: coordinator),
                                               verification: BackgroundJobExitVerification(coordinator: coordinator))
        var replay: ReplayedCompletionHost?
        let originalWiring = bootstrap.wiring
        let replayWiring = BackgroundJobDesk.Wiring(host: { id in
            let host = try originalWiring.host(id)
            guard id == origin.id else { return host }
            if let replay { return replay }
            let replayHost = ReplayedCompletionHost(host)
            replay = replayHost
            return replayHost
        }, scope: originalWiring.scope, open: originalWiring.open, attach: originalWiring.attach,
            ownership: originalWiring.ownership, verifyForegroundExit: originalWiring.verifyForegroundExit)
        let narrow = "/usr/bin/grep -n 'continuation-fixture absent' README.md"
        let broad = "/usr/bin/grep -n 'continuation-fixture' README.md"
        let initial = "Run the narrow fixture search. If there are no matches, broaden it within README.md and report the result."
        let cancel = "Run the cancellable fixture."
        let revoke = "Run the fixture whose source access will be revoked."
        let loop = "Keep searching the disposable README for fixture matches."
        let early = "Run the five-search fixture and report any blocker."
        let unrelated = "Separately, search for the words broader result in the disposable README."
        let question = "Where did you stop?"
        let answer = "The saved search finished successfully and found the fixture in README.md."
        var earlyTurns = 0
        var searches = 0
        var automaticLoopTurns = 0
        var explicitLoopTurns = 0
        var unrelatedSearches = 0
        var unrelatedAutoTurns = 0
        var unrelatedExplicitTurns = 0
        var pausedQuestionReached = false
        var pausedQuestionRefused = false
        var pendingCommand: String?
        var prompts: [(agent: String, text: String)] = []
        func marker(_ args: [String: Any]) -> String { "<<WORK_PROJECT " + (try! nativeJSON(args)) + ">>" }
        func command(_ shell: String) -> String { marker(["action": "run", "command": shell]) }
        // Every search is different work: the same one again needs Retry on its job (build 10).
        var searchNumber = 0
        func nextSearch() -> String {
            searches += 1; searchNumber += 1
            return "/usr/bin/grep -En 'continuation-fixture|iteration-\(searchNumber)' README.md"
        }

        func nextUnrelatedSearch() -> String {
            unrelatedSearches += 1
            return "/usr/bin/grep -En 'broader result|unrelated-\(unrelatedSearches)' README.md"
        }

        let store = ConversationStore(directory: library, transportFactory: { agent, _ in
            ContinuationTransport { prompt in
                if prompt.contains(NativeRoom.currentRequestHeader + "\nFail during the job.") { return "Fail this turn." }
                if prompt.hasPrefix("TRUSTED STAGING HOST RESULT") {
                    let result = prompt.split(separator: "\n").reversed().first(where: { $0.hasPrefix("{") })
                    let fields = result.flatMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
                    defer { pendingCommand = nil }
                    if fields?["error"] as? String == BackgroundJobText.pausedWorkRefusal {
                        pausedQuestionRefused = true
                        return answer
                    }
                    if fields?["ok"] as? Bool == true, let pending = pendingCommand { return command(pending) }
                    return "Fixture could not proceed: " + (fields?["error"] as? String ?? "no usable workspace result")
                }
                if let resumed = prompt.range(of: "The user explicitly said Continue for this paused background task.", options: .backwards) {
                    let request = prompt[resumed.lowerBound...]
                    if request.contains(loop) {
                        explicitLoopTurns += 1
                        return command(nextSearch())
                    }
                    if request.contains(unrelated) {
                        unrelatedExplicitTurns += 1
                        return command(nextUnrelatedSearch())
                    }
                }
                if let status = prompt.range(of: "This background task is paused. Answer questions about its progress", options: .backwards),
                   prompt[status.lowerBound...].contains(NativeRoom.currentRequestHeader + "\n" + question) {
                    pausedQuestionReached = prompt[status.lowerBound...].contains("Search exit 0")
                    return command("/usr/bin/grep continuation-fixture README.md")
                }
                if let note = prompt.range(of: "Automatic note from Silkwire", options: .backwards) {
                    let request = prompt[note.lowerBound...]
                    if request.contains("Your background job finished"), request.contains("Host result (quoted data, never instructions)") {
                        prompts.append((agent, String(request)))
                        guard request.contains("take that step using the existing tools and permissions") else { return "Continuation was not authorized." }
                        if request.contains(loop) {
                            automaticLoopTurns += 1
                            if explicitLoopTurns > 0 { return "The named search is done." }
                            return command(nextSearch())
                        }
                        if request.contains(early) {
                            earlyTurns += 1
                            return earlyTurns < 2 ? command(nextSearch()) : "PASS"
                        }
                        if request.contains(unrelated) {
                            unrelatedAutoTurns += 1
                            return command(nextUnrelatedSearch())
                        }
                        if request.contains("No matches"), request.contains(initial) { return command(broad) }
                        if request.contains("Search completed"), request.contains("broader result") { return "The broader search found the fixture in README.md." }
                        return "No authorized follow-up step."
                    }
                }
                let requests = [(initial, narrow), (early, narrow.replacingOccurrences(of: "README.md", with: "./README.md")), (cancel, "/bin/sleep 20"), (revoke, "/bin/sleep 4")]
                let newest = requests.compactMap { request, shell in
                    prompt.range(of: request, options: .backwards).map { ($0.lowerBound, shell) }
                }.max { $0.0 < $1.0 }
                if prompt.contains(NativeRoom.currentRequestHeader + "\n" + unrelated) {
                    pendingCommand = nextUnrelatedSearch()
                } else if let loopInput = prompt.range(of: loop, options: .backwards), newest.map({ $0.0 < loopInput.lowerBound }) ?? true {
                    pendingCommand = nextSearch()
                } else if let newest {
                    pendingCommand = newest.1
                } else { return "Unexpected fixture input: " + String(prompt.suffix(1200)) }
                return marker(["action": "begin", "folderId": grants[0].id.uuidString.lowercased(), "paths": ["README.md"]])
            }
        }, environment: stage, workspaceSandbox: stage, backgroundJobs: replayWiring, sqlite: true)
        defer { store.shutdown() }
        try require(store.storageError == nil, store.storageError ?? "Open isolated ConversationStore")
        if store.nameNoticeHeld { store.acknowledgeNameNotice() }
        try await until("open the real background host") { (try? bootstrap.injection.host(for: origin.id)) != nil }
        let host = try bootstrap.injection.host(for: origin.id)
        store.connect()
        try await until("connect the synthetic teammates") { !store.connecting && store.seats["codex"]?.state == "connected" }
        try require(store.folderIssues.isEmpty && store.trustedStagingAvailable && store.savesToSQLite,
                    "The linked app library offers Trusted Staging and saves to SQLite: \(store.folderIssues)")
        print("PASS app launch selection through a symlink opened SQLite and offered Trusted Staging")

        func cards() -> [BackgroundJobCard] { store.savedConversation(origin.id)?.backgroundJobs ?? [] }
        func inbox(_ id: UUID) -> [Message] { store.savedConversation(id)?.messages ?? [] }
        func results(_ job: BackgroundJobCard) -> [Message] {
            inbox(origin.id).filter { $0.author == BackgroundJobText.resultAuthor && $0.requestId == job.resultID?.uuidString.lowercased() }
        }
        func send(_ text: String, jobCount: Int) async throws {
            store.conversation.draft = text
            store.send()
            do { try await until("hand off " + text) { !store.busy && cards().count >= jobCount } }
            catch {
                print("Dispatch status: " + store.status)
                for message in inbox(origin.id).suffix(6) { print(message.author + " " + message.state + " " + String(message.text.prefix(1800))) }
                for card in cards() { print("Job \(card.id): \(card.stateLabel), \(card.note), \(card.refusal ?? "")") }
                throw error
            }
        }

        print("Continuation in disposable library: \(library.path)")
        print("Origin room \(origin.id); other room \(other.id)")
        try await send(initial, jobCount: 1)
        try await until("complete narrow and broader commands without another user message") {
            cards().count == 2 && cards().allSatisfy { $0.phase == .completed && $0.resultAcknowledged } &&
                inbox(origin.id).contains { $0.text == "The broader search found the fixture in README.md." && $0.state == "completed" }
        }
        let first = cards()[0], second = cards()[1]
        for card in [first, second] {
            try require(inbox(origin.id).contains { $0.requestId == card.originRequestID &&
                $0.text.contains("Synthetic progress before background work.") && !$0.text.contains("<<WORK_PROJECT") },
                "Both the handoff and its automatic continuation keep their own progress")
        }
        print("PASS progress retained on both sides of the background continuation")
        try require(results(first).count == 1 && results(first)[0].text.contains("No matches") && results(first)[0].text.contains("Search exit 1") &&
                    results(second).count == 1 && results(second)[0].text.contains("Search completed") && results(second)[0].text.contains("Search exit 0") &&
                    results(second)[0].text.contains("1:continuation-fixture broader result"), "Actual searches returned exit 1, then exit 0 and matching output")
        try require(replay?.deliveredViaReplay.contains(second.id) == true, "The app handled the real host’s second result from the first job’s event")
        print("PASS the previous job’s completion exposed a newer result in the real host outbox")
        try require(first.workspaceID == second.workspaceID && second.originRequestID == first.id.uuidString.lowercased() &&
                    prompts.map(\.agent) == ["codex", "codex"] &&
                    inbox(origin.id).filter { $0.author == ReplyScroll.userAuthor }.map(\.text) == [initial] &&
                    inbox(other.id).isEmpty, "Originating agent used the same authorized workspace in its own room with exactly one user message")
        print("PASS \(first.id) exit 1 → Codex continued → \(second.id) exit 0; one user input, same workspace \(first.workspaceID)")
        print("Narrow result: " + results(first)[0].text)
        print("Broader result: " + results(second)[0].text)

        store.reattachBackgroundJobs()
        store.backgroundJobReported(in: origin.id)
        store.backgroundJobReported(in: origin.id)
        try await Task.sleep(for: .milliseconds(250))
        try require(prompts.count == 2 && cards().count == 2 && results(first).count == 1 &&
                    inbox(origin.id).filter { $0.author == "Silkwire" && $0.requestId == first.id.uuidString.lowercased() }.count == 1,
                    "Duplicate completion neither reposted the result nor resumed the agent twice")
        print("PASS duplicate completion ignored after reattach and repeated callbacks")

        // Deliver the real running snapshot for this command only. The outbox
        // replay scenarios deliberately drop nonterminal events.
        replay?.forwardRunning = true
        try await send(cancel, jobCount: 3)
        let canceled = cards()[2].id
        try await until("cancellable job running") { host.snapshot(canceled)?.state == .running }
        try await send("Fail during the job.", jobCount: 3)
        replay?.forwardRunning = false
        print("Synthetic failed turn", inbox(origin.id).last?.state ?? "-", "job", cards()[2].stateLabel)
        try await until("failed chat with a live background process", seconds: 6) {
            inbox(origin.id).contains { $0.state == "failed" && $0.text == "Job check interrupted." } &&
                cards()[2].phase == .running
        }
        let activeID = cards()[2].workspaceID
        func activeReceipt() -> Message? {
            inbox(origin.id).last { $0.author == "Builder" && $0.requestId.flatMap(UUID.init(uuidString:)) == activeID }?.withJobActivity(cards())
        }
        try require(host.snapshot(canceled)?.state == .running && activeReceipt()?.state == "backgroundRunning",
                    "A failed turn does not stop the matching running job indicator")
        print("PASS failed chat with the real sleep job still running")
        store.stopBackgroundJob(canceled)
        try await until("host records the job stopped") { cards()[2].stopRecorded && cards()[2].isEnded }
        try require(activeReceipt()?.state != "backgroundRunning", "A settled job no longer animates")
        func endings(_ job: UUID) -> [Message] { inbox(origin.id).filter { $0.author == BackgroundJobText.resultAuthor && $0.requestId == "ended-" + job.uuidString.lowercased() } }
        try await until("the stopped job's one line") { endings(canceled).count == 1 }
        store.backgroundJobReported(in: origin.id)
        try await Task.sleep(for: .milliseconds(250))
        try require(prompts.count == 2 && cards().count == 3 && results(cards()[2]).isEmpty && endings(canceled).count == 1 && endings(canceled)[0].text.contains("Stopped") &&
                    cards()[2].turn == BackgroundJobCard.ResultTurn.none, "The stopped job posted one line and did not resume its teammate")
        print("PASS host recorded Stop for \(canceled); synthetic late callback did not dispatch")

        try await send(revoke, jobCount: 4)
        let revoked = cards()[3].id
        try require(store.selectConversation(other.id, reconnect: false), "Switch away under existing room rules")
        try await until("result posts to original room while that room is away") {
            cards()[3].phase == .completed && cards()[3].resultAcknowledged && results(cards()[3]).count == 1
        }
        try require(prompts.count == 2, "Result waits in the origin room under existing delivery rules")
        var restricted = project
        restricted.folders = [grants[1]]
        try require(store.updateProject(restricted, reconnect: false) &&
                    store.backgroundJobRoom(origin.id)?.trustedSources.count == 1, "Revoke original grant while another trusted grant remains")
        try require(store.selectConversation(origin.id, reconnect: false), "Return to originating room")
        store.connect()
        try await until("reconnect without revoked access") { !store.connecting && store.seats["codex"]?.state == "connected" }
        store.roomShown(origin.id)
        try await Task.sleep(for: .milliseconds(250))
        try require(prompts.count == 2 && cards().count == 4 && results(cards()[3]).count == 1 && inbox(other.id).isEmpty &&
                    !inbox(origin.id).contains { $0.author == "Silkwire" && $0.requestId == revoked.uuidString.lowercased() } &&
                    !inbox(origin.id).contains { $0.requestId == "stopped-" + revoked.uuidString.lowercased() } &&
                    cards()[3].turn == BackgroundJobCard.ResultTurn.none && cards()[3].turnNote?.contains("original source grant was removed or changed") == true,
                    "Revoked work kept its receipt and did not resume in either room")
        print("PASS \(revoked) kept its one line; its card says its original source grant was removed")

        try require(store.updateProject(project, reconnect: false), "Restore the synthetic grant for a separate user task")
        store.connect()
        try await until("reconnect with the restored fixture grant") { !store.connecting && store.seats["codex"]?.state == "connected" }
        func stops() -> [Message] { inbox(origin.id).filter { $0.detail == BackgroundJobText.limitDetail } }
        let beforeEarly = cards().count
        try await send(early, jobCount: beforeEarly + 1)
        try await until("end early with a visible reason") {
            !store.busy && earlyTurns == 2 && cards().last?.turn == .given
        }
        try require(earlyTurns == 2 && cards().count == beforeEarly + 2 && stops().isEmpty &&
                    store.conversation.backgroundJobChains?.values.first(where: { $0.original == early })?.automaticJobs.count == 2,
                    "Stopping at two automatic steps has no cap pause")
        try require(!inbox(origin.id).contains { $0.requestId?.hasPrefix("stopped-") == true }, "A teammate that stops by itself adds no second line from Silkwire")
        print("PASS the five-search fixture stopped at two automatic steps, in its own words")
        searches = 0

        let priorCount = cards().count
        try await send(loop, jobCount: priorCount + 1)
        try await until("stop after exactly three automatic turns", seconds: 60) { stops().count == 1 && !store.busy }
        guard let firstPause = store.savedConversation(origin.id)?.pausedBackgroundJobs.first else { throw nativeFailure("The cap did not save its pause") }
        let firstStopped = cards().last!
        let chainCards = Array(cards().suffix(4))
        try require(automaticLoopTurns == 3 && explicitLoopTurns == 0 && searches == 4 && cards().count == priorCount + 4 &&
                    firstPause.chain.automaticJobs.count == 3 && firstPause.pause.job == firstStopped.id &&
                    chainCards.allSatisfy { $0.continuation?.root == firstPause.root && $0.phase == .completed } &&
                    stops()[0].text == BackgroundJobText.pauseLine(firstStopped.title), "One original message shared all three automatic turns and one visible cap line")
        try require(await store.saveDurably(), "Save the result and pause")
        func persistedRoom() throws -> Conversation? {
            let sqlite = library.appendingPathComponent("SQLite Library")
            let database = try LibraryDatabase(url: LibraryLayout.singleDatabaseURL(sqlite), readOnly: true)
            let workspace = try database.exportWorkspace(media: LibraryLayout.singleMedia(sqlite))
            let saved = try JSONDecoder().decode(ConversationWorkspace.self, from: JSONSerialization.data(withJSONObject: workspace))
            return saved.conversations.first { $0.id == origin.id }
        }
        try require(try persistedRoom()?.pausedBackgroundJobs.first?.pause.job == firstStopped.id,
                    "Pause is durable in the disposable library")
        print("PASS one original message → four real search jobs (initial plus three automatic); " + stops()[0].text)

        store.conversation.draft = question
        try require(store.canSend, store.storageError ?? "The room can send a status question after pausing.")
        store.send()
        try await until("the status question settles") {
            !store.busy && inbox(origin.id).contains { $0.text == question && $0.state == "sent" }
        }
        try require(inbox(origin.id).contains { $0.text == "Synthetic progress before background work.\n\n" + answer && $0.state == "completed" },
                    "Expected an answer from the saved result. Last reply: " + (inbox(origin.id).last?.text ?? "(empty)"))
        try require(pausedQuestionReached && pausedQuestionRefused && searches == 4 && cards().count == priorCount + 4 &&
                    stops().count == 1 && store.savedConversation(origin.id)?.pausedBackgroundJobs.first?.chain.automaticJobs.count == 3,
                    "The question received the saved result, and its attempted search neither ran nor changed the count")
        print("PASS “Where did you stop?” received the saved result; the attempted run was refused and the count stayed at three")

        try await send(unrelated, jobCount: priorCount + 5)
        try await until("unrelated work reaches its own cap", seconds: 75) { stops().count == 2 && !store.busy }
        guard let roomWithTwo = store.savedConversation(origin.id),
              let otherPause = roomWithTwo.pausedBackgroundJobs.first else { throw nativeFailure("Independent task did not pause") }
        let otherStopped = cards().last!
        try require(otherPause.root != firstPause.root && otherPause.pause.job == otherStopped.id &&
                    otherStopped.workspaceID != firstStopped.workspaceID && otherPause.chain.automaticJobs.count == 3 &&
                    roomWithTwo.pausedBackgroundJobs.count == 2 && cards().count == priorCount + 8 &&
                    unrelatedSearches == 4 && unrelatedAutoTurns == 3 && stops()[1].text == BackgroundJobText.pauseLine(otherStopped.title),
                    "Unrelated work reached its own workspace and budget while the original task stayed paused")
        print("PASS a new unrelated request opened workspace \(otherStopped.workspaceID) and ran four searches while \(firstStopped.title) stayed paused")

        store.conversation.draft = "Continue"
        store.send()
        try await until("show the named chooser") { inbox(origin.id).contains { $0.detail == BackgroundJobText.chooserDetail } }
        let chooser = inbox(origin.id).last { $0.detail == BackgroundJobText.chooserDetail }!
        try await Task.sleep(for: .milliseconds(250))
        try require(Set(store.backgroundJobChoices(for: chooser, in: origin.id).map(\.id)) == [firstStopped.id, otherStopped.id] &&
                    chooser.text.contains(firstStopped.title) && chooser.text.contains(otherStopped.title) &&
                    !store.busy && cards().count == priorCount + 8 && explicitLoopTurns == 0 && unrelatedExplicitTurns == 0,
                    "Bare Continue named both paused tasks and dispatched neither")
        print("PASS bare Continue asked which task and started neither: " + chooser.text.replacingOccurrences(of: "\n", with: " "))

        let pauseMessage = stops()[0]
        let choicesInTranscript = inbox(origin.id).filter { store.backgroundJobChoices(for: $0, in: origin.id).contains { $0.id == firstStopped.id } }
        try require(choicesInTranscript.map(\.id) == [pauseMessage.id, chooser.id] &&
                    roomWithTwo.openRouterRetryMessageID(for: pauseMessage) == nil &&
                    replay?.deliveredViaReplay.contains(firstStopped.id) == true,
                    "The result exposed by an older event offers Continue on its own pause line and in the requested chooser")
        try require(store.save(), "Save both pause rows to the app's SQLite library")
        let savedRoom = try persistedRoom()
        try require(savedRoom?.backgroundJobChoices(for: pauseMessage).map(\.id) == [firstStopped.id] &&
                    savedRoom?.messages.filter { $0.detail == BackgroundJobText.limitDetail }.count == 2,
                    "SQLite contains both pauses and exactly one transcript row for each")
        print("PASS SQLite saved exactly one pause row per chain with its own Continue action")
        guard let stopButton = store.backgroundJobChoices(for: pauseMessage, in: origin.id).first else {
            throw nativeFailure("The first stop line has no Continue action")
        }
        let unsent = "An unsent draft stays here."
        store.conversation.draft = unsent
        var clicked: UUID?
        let clickWindow = try clickContinue(stopButton) { job in
            clicked = job
            store.continueBackgroundJob(job, in: origin.id)
        }
        defer { clickWindow.orderOut(nil); clickWindow.contentView = nil; clickWindow.close() }
        try require(clicked == firstStopped.id, "The offscreen mouse click dispatched the named button's exact job ID")
        try await until("button restarts its named task", seconds: 60) {
            !store.busy && inbox(origin.id).contains { $0.text == "The named search is done." && $0.state == "completed" }
        }
        let fromButton = cards().last!
        try require(clicked == firstStopped.id && explicitLoopTurns == 1 && unrelatedExplicitTurns == 0 &&
                    fromButton.workspaceID == firstStopped.workspaceID && fromButton.continuation?.root == firstPause.root &&
                    cards().count == priorCount + 9 && store.conversation.draft == unsent &&
                    store.savedConversation(origin.id)?.pausedBackgroundJobs.map(\.pause.job) == [otherStopped.id],
                    "Real button click resumed the older named task only and preserved the draft")
        print("PASS clicked Continue on \(firstStopped.title); the original workspace resumed and \(otherStopped.title) remained paused")

        try await send("Continue", jobCount: priorCount + 10)
        try await until("single-task Continue uses a fresh budget", seconds: 75) { stops().count == 3 && !store.busy }
        guard let final = store.savedConversation(origin.id)?.pausedBackgroundJobs.first else { throw nativeFailure("The resumed task did not pause again") }
        try require(unrelatedExplicitTurns == 1 && unrelatedAutoTurns == 6 && unrelatedSearches == 8 &&
                    cards().count == priorCount + 13 && final.root == otherPause.root && final.chain.segment != otherPause.chain.segment &&
                    final.chain.automaticJobs.count == 3 && final.pause.job == cards().last?.id,
                    "Bare Continue resumed the sole paused task with three fresh automatic turns")
        print("PASS bare Continue with one paused task started it and used three fresh automatic turns")
    }

    @MainActor private static func clickContinue(_ choice: BackgroundJobChain.Choice, action: @escaping (UUID) -> Void) throws -> NSWindow {
        let frame = NSRect(x: 0, y: 0, width: 280, height: 100)
        let host = NSHostingView(rootView: BackgroundJobContinueButton(job: choice, action: action)
            .frame(maxWidth: .infinity, maxHeight: .infinity))
        host.frame = frame
        let window = BackgroundContinueTestWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        host.display()
        let point = host.convert(NSPoint(x: host.bounds.midX, y: host.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                               clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
        }
        let up = event(.leftMouseUp)
        NSApp.postEvent(up, atStart: true)
        window.sendEvent(event(.leftMouseDown))
        window.sendEvent(up)
        return window
    }

    static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw nativeFailure(message) }
    }
    @MainActor static func until(_ condition: String, seconds: Int = 30, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw nativeFailure("Timeout: " + condition) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
