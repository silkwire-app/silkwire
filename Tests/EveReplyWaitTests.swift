import Foundation
import Darwin

// eve-reply-wait-1 acceptance. A fake Eve transport, a manual room clock and a synthetic Git
// source in this suite's synthetic root. No live provider, no real app library, no network.
// The room, the trusted workspaces and the Builder are the real ones.

/// Fake Eve. Replies only when the test says so. Each reply is tied to its request, as the
/// real OpenClaw transport ties chat events to its run. It counts every send, Stop and close.
@MainActor final class ReplyWaitEve: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var roomTimesReplies: Bool { true }
    var sends: [(text: String, requestID: String)] = []
    var stopCalls = 0, closeCalls = 0
    /// The request the provider is working on (nil once it ends).
    var live: String?
    func connect(_ previous: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = ProviderIdentity(id: "reply-wait-fixture-eve", started: false); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        sends.append((text, requestID)); live = requestID
    }
    func reply(_ text: String, for request: String) {
        eventHandler?(.attributed(requestID: request, .delta(text)))
        if live == request { live = nil }
        eventHandler?(.attributed(requestID: request, .finished(status: "completed", message: nil)))
    }
    /// Routine connection traffic: heartbeat-style status lines and an identity refresh.
    func connectionCheck() {
        eventHandler?(.activity("Eve runtime activity"))
        if let identity { eventHandler?(.identity(identity)) }
    }
    func stop() async throws {
        stopCalls += 1
        if let request = live { live = nil; eventHandler?(.attributed(requestID: request, .finished(status: "interrupted", message: "Stopped synthetic Eve"))) }
    }
    func stopPrevious() async throws {}
    func close() { closeCalls += 1 }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic fixture only") }
}

@main struct EveReplyWaitTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let files = FileManager.default
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            if value { checks += 1; print("PASS: " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        func wait(_ label: String, seconds: Double = 30, _ predicate: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !predicate() {
                guard Date() < deadline else { throw nativeFailure("Timed out: " + label) }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        /// Lets queued main-actor work (dispatch tasks, the room's own Tasks) run.
        func settle() async { for _ in 0..<40 { await Task.yield() }; try? await Task.sleep(for: .milliseconds(30)) }
        func marker(_ args: [String: Any]) throws -> String { "<<WORK_PROJECT " + (try nativeJSON(args)) + ">>" }

        let root = try NativeTemporaryDirectory.canonical(SilkwireTemporary.directory).appendingPathComponent("EveReplyWait-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        /// One room with one Eve, a fresh synthetic source and a manual clock.
        @MainActor final class Stage {
            let room: NativeRoom
            let eve = ReplyWaitEve()
            let clock = ManualRoomClock()
            var events: [[String: Any]] = []
            var receipts: [String: [String: Any]] = [:]
            var receiptOrder: [String] = []
            var hold: ((String, String) async -> Void)?
            /// Room-clock time of the last prompt or host result sent to Eve (the wait's start).
            var clockMark: TimeInterval = 0
            /// Moves the room clock to `seconds` after the mark.
            func at(_ seconds: TimeInterval) { clock.advance(by: seconds - (clock.now - clockMark)) }
            init(room: NativeRoom) { self.room = room }
        }
        var stageNumber = 0
        func makeStage() async throws -> Stage {
            stageNumber += 1
            let base = root.appendingPathComponent("stage-\(stageNumber)")
            let source = base.appendingPathComponent("Sources/fixture"), home = base.appendingPathComponent("fixture-home")
            try files.createDirectory(at: source, withIntermediateDirectories: true)
            try files.createDirectory(at: home, withIntermediateDirectories: true)
            try Data("# Synthetic reply-wait fixture\n".utf8).write(to: source.appendingPathComponent("README.md"))
            try Data("output/\n".utf8).write(to: source.appendingPathComponent(".gitignore"))
            // The Builder's own command environment names the developer tools (DEVELOPER_DIR), so
            // /usr/bin/git never asks xcode-select, which the sealed sandbox doesn't allow.
            var environment = NativeBuilder.commandEnvironment(temporary: home)
            environment.merge(["HOME": home.path, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0",
                               "xcrun_db": home.appendingPathComponent("xcrun_db").path]) { _, new in new }
            for args in [["init", "-q"], ["add", "."], ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "Synthetic source"]] {
                let result = try await NativeProcess.run(executable: "/usr/bin/git", arguments: args, directory: source, environment: environment)
                guard result.exitCode == 0 else { throw nativeFailure("Synthetic Git preparation failed: git \(args.first ?? "") exit \(result.exitCode): " + result.stderr + result.stdout) }
            }
            var holder: Stage!
            let room = NativeRoom(emit: { event in
                holder.events.append(event)
                if event["type"] as? String == "workspaceReceipt", let receipt = event["receipt"] as? [String: Any], let id = receipt["id"] as? String {
                    if holder.receipts[id] == nil { holder.receiptOrder.append(id) }
                    holder.receipts[id] = receipt
                }
            }, factory: { agent, _ in
                guard agent == "eve" else { fatalError("only Eve is in this room") }
                return holder.eve
            }, trustedStorage: base.appendingPathComponent("Team Workspaces"), trustedSandbox: WorkspaceEnvironment(staging: true, library: base), webPolicy: .init(hosts: []))
            let stage = Stage(room: room); holder = stage
            room.clock = stage.clock
            room.beforeWorkExecution = { agent, action in await stage.hold?(agent, action) }
            await room.dispatch(["action": "connect", "conversationID": UUID().uuidString, "participants": ["eve"], "projectFolders": [["id": "fixture", "name": "Synthetic source", "root": source.path]], "trustedFolderIDs": ["fixture"]])
            try await wait("connected") { stage.events.contains { $0["type"] as? String == "ready" } }
            return stage
        }
        func send(_ stage: Stage, _ request: String, _ text: String) async {
            await stage.room.dispatch(["action": "send", "requestId": request, "text": text, "targets": ["eve"], "openFloor": false])
        }
        func sends(_ stage: Stage, _ request: String) -> [(text: String, requestID: String)] { stage.eve.sends.filter { $0.requestID == request } }
        func finished(_ stage: Stage, _ request: String) -> [[String: Any]] {
            stage.events.filter { $0["type"] as? String == "finished" && $0["requestId"] as? String == request }
        }
        func notices(_ stage: Stage, _ request: String) -> [[String: Any]] {
            stage.events.filter { $0["type"] as? String == "activity" && $0["requestId"] as? String == request && $0["message"] as? String == ReplyWait.notice("Eve") }
        }
        func waitEvents(_ stage: Stage, _ request: String, _ state: String) -> Int {
            stage.events.filter { $0["type"] as? String == "replyWait" && $0["requestId"] as? String == request && $0["state"] as? String == state }.count
        }
        func disconnects(_ stage: Stage) -> Int {
            stage.events.filter { $0["type"] as? String == "connection" && $0["state"] as? String == "disconnected" }.count
        }
        /// Eve begins a workspace for `request`; returns its ID once the host result went back.
        func begin(_ stage: Stage, _ request: String) async throws -> String {
            let before = sends(stage, request).count
            stage.eve.reply(try marker(["action": "begin", "folderId": "fixture", "taskTitle": "Synthetic reply-wait task"]), for: request)
            try await wait("begin result for " + request) { sends(stage, request).count == before + 1 }
            guard let id = stage.receiptOrder.last(where: { stage.receipts[$0]?["attempt"] as? String == request }), stage.receipts[id]?["status"] as? String == "active" else {
                throw nativeFailure("No active workspace for " + request + ": " + (sends(stage, request).last?.text.suffix(1500).description ?? ""))
            }
            return id
        }
        /// Eve sends one workspace request and the host result comes back.
        func step(_ stage: Stage, _ request: String, _ args: [String: Any]) async throws -> String {
            let before = sends(stage, request).count
            stage.eve.reply(try marker(args), for: request)
            try await wait("host result for " + (args["action"] as? String ?? "?")) { sends(stage, request).count == before + 1 }
            return sends(stage, request).last!.text
        }
        func worktree(_ stage: Stage, _ id: String) -> URL? { (stage.receipts[id]?["worktreePath"] as? String).map { URL(fileURLWithPath: $0) } }
        func operations(_ stage: Stage, _ id: String) -> [[String: Any]] { stage.receipts[id]?["fileOperations"] as? [[String: Any]] ?? [] }
        func lineText(_ receipt: [String: Any]) -> String {
            BuilderReceiptLine.text(BuilderSummary.parse(NativeWorkspaceReceipt.text(receipt)), state: ConversationStore.builderMessageState(receipt["status"] as? String))
        }
        let brief = "Synthetic brief: add docs/new/notes.md (its parent folders don't exist yet)."
        let notes = "docs/new/notes.md"

        // MARK: 1. Missing parents, rejected write, listing, 7m50s of silence, the folder request
        do {
            print("== 1. 7m50s of silence, then the folder request")
            let stage = try await makeStage(); defer { stage.room.close() }
            let request = UUID().uuidString
            await send(stage, request, brief)
            try await wait("first prompt") { sends(stage, request).count == 1 }
            let workspace = try await begin(stage, request)
            guard let tree = worktree(stage, workspace) else { throw nativeFailure("no worktree") }
            check(!files.fileExists(atPath: tree.appendingPathComponent("docs").path), "1: the parent folders are missing in the workspace")
            let refused = try await step(stage, request, ["action": "write", "path": notes, "content": "notes\n", "expectedSha256": NSNull()])
            check(refused.contains("\"ok\":false") && !files.fileExists(atPath: tree.appendingPathComponent(notes).path), "1: the first write is rejected (missing parents) and nothing was written")
            let listing = try await step(stage, request, ["action": "list", "path": ""])
            check(listing.contains("README.md") && listing.contains("\"ok\":true"), "1: a directory listing goes back to Eve")
            let afterListing = stage.eve.sends.count
            stage.clockMark = stage.clock.now
            // Silence. Routine connection checks at 1, 2 and 2m50s must not move the notice.
            for second in [60.0, 120.0, 170.0] { stage.at(second); stage.eve.connectionCheck() }
            stage.at(179.9)
            await settle()
            check(notices(stage, request).isEmpty, "1: no notice before 3 minutes, despite connection checks at 60, 120 and 170 s")
            stage.clock.advance(by: 0.1)
            await settle()
            check(notices(stage, request).count == 1 && waitEvents(stage, request, "waiting") == 1, "1: at 3 minutes \"Still waiting for Eve\" appears, once")
            check(stage.receipts[workspace]?["status"] as? String == "active" && stage.receipts[workspace]?["stopRequested"] == nil, "1: at 3 minutes the workspace is still open")
            check(stage.eve.stopCalls == 0 && stage.eve.closeCalls == 0 && disconnects(stage) == 0, "1: at 3 minutes nothing was stopped, closed or disconnected")
            check(finished(stage, request).isEmpty, "1: at 3 minutes the attempt is still running (Stop stays available)")
            // On to 7m50s, with more connection checks on the way.
            for second in [240.0, 300.0, 360.0, 420.0] { stage.at(second); stage.eve.connectionCheck() }
            stage.at(470)
            await settle()
            check(stage.clock.now - stage.clockMark == 470, "1: 7m50s of silence passed on the room clock")
            check(stage.eve.sends.count == afterListing, "1: nothing was resent during the silence")
            check(waitEvents(stage, request, "expired") == 0 && finished(stage, request).isEmpty, "1: the attempt did not expire before 15 minutes")
            // The folder request arrives once, at 7m50s.
            let opsBefore = operations(stage, workspace).count
            let folder = try await step(stage, request, ["action": "run", "command": "mkdir -p docs/new"])
            let ops = operations(stage, workspace)
            let runs = ops.dropFirst(opsBefore).filter { $0["action"] as? String == "run" }
            check(runs.count == 1 && runs.first?["command"] as? String == "mkdir -p docs/new", "1: the folder request ran exactly once, in the original workspace (\(workspace.prefix(8)))")
            check(stage.receiptOrder.filter { stage.receipts[$0]?["attempt"] as? String == request }.count == 1, "1: no second workspace was made for this attempt")
            let made = files.fileExists(atPath: tree.appendingPathComponent("docs/new").path)
            let status = runs.first?["status"] as? String ?? "none"
            print("MEASURE folder_request status=\(status) folder_exists=\(made) ok=\(folder.contains("\"ok\":true"))")
            check(status == "passed" ? made : !made, "1: the result is recorded as it happened (\(status == "passed" ? "folder made" : "refused under existing permissions"))")
            let prompts = stage.eve.sends.filter { !$0.text.hasPrefix("TRUSTED STAGING HOST RESULT") }
            check(prompts.count == 1 && prompts[0].requestID == request && prompts[0].text.contains(brief), "1: the original prompt was sent exactly once")
            check(sends(stage, request).count == 5, "1: Eve got one prompt and four host results, no more")
        }

        // MARK: 2 and 3. Explicit Stop, then 15-minute expiry; each followed by a retry and the old request
        for mode in ["stop", "expiry"] {
            print("== \(mode == "stop" ? "2. Explicit Stop" : "3. 15-minute expiry"), a retry, then the old request")
            let stage = try await makeStage(); defer { stage.room.close() }
            let old = UUID().uuidString
            await send(stage, old, brief)
            try await wait("first prompt") { sends(stage, old).count == 1 }
            let first = try await begin(stage, old)
            _ = try await step(stage, old, ["action": "list", "path": ""])
            let sentBefore = stage.eve.sends.count
            stage.clockMark = stage.clock.now
            if mode == "stop" {
                for _ in 0..<4 { stage.clock.advance(by: 50); stage.eve.connectionCheck() }
                await settle()
                check(notices(stage, old).count == 1, "2: the notice showed at 3 minutes")
                await stage.room.dispatch(["action": "stop", "agent": "eve"])
            } else {
                // Connection checks right up to the end must not push the expiry back.
                for second in [60.0, 240.0, 600.0, 899.0] { stage.at(second); stage.eve.connectionCheck() }
                stage.at(899.9)
                await settle()
                check(waitEvents(stage, old, "expired") == 0 && finished(stage, old).isEmpty, "3: not expired at 899.9 s, after connection checks at 60, 240, 600 and 899 s")
                check(stage.receipts[first]?["status"] as? String == "active", "3: the workspace stays open until the attempt expires")
                stage.at(900)
            }
            try await wait("attempt ended") { !finished(stage, old).isEmpty }
            try await wait("workspace stopped") { stage.receipts[first]?["status"] as? String == "stopped" }
            let end = finished(stage, old)
            let label = mode == "stop" ? "2" : "3"
            check(end.count == 1 && end[0]["status"] as? String == "interrupted", label + ": the attempt ended once, as interrupted")
            if mode == "expiry" {
                check(waitEvents(stage, old, "expired") == 1 && end[0]["message"] as? String == ReplyWait.expired("Eve"), "3: it expired at exactly 15 minutes and says so")
            }
            check(stage.eve.stopCalls == 1 && stage.eve.closeCalls == 0 && disconnects(stage) == 0, label + ": Eve's run was asked to stop once; the connection was not closed")
            check(stage.eve.sends.count == sentBefore, label + ": nothing was resent")
            // What the receipt supports.
            let receipt = stage.receipts[first]!
            check(lineText(receipt) == "eve · " + BuilderSummary.interruptedNoChecks || lineText(receipt) == "Eve · " + BuilderSummary.interruptedNoChecks, label + ": the receipt line says \"Interrupted · no build or tests ran\" (" + lineText(receipt) + ")")
            check(!lineText(receipt).contains("finished a build"), label + ": it never says \"finished a build\"")
            let receiptMessage = Message(author: "Builder", text: NativeWorkspaceReceipt.text(receipt), state: ConversationStore.builderMessageState("stopped"), requestId: first)
            let original = Message(author: ReplyScroll.userAuthor, text: brief, state: "sent", requestId: old)
            check(NativeWorkspaceReceipt.text(receipt).contains("Task: " + brief) && NativeWorkspaceReceipt.text(receipt).contains("Attempt: " + old), label + ": the receipt keeps the brief and names its attempt")
            check(ConversationStore.attemptBrief(receiptMessage, in: [original, receiptMessage]) == brief, label + ": Retry finds the original brief from the receipt")
            // Never automatic: some time later, still nothing was sent and no new workspace exists.
            stage.clock.advance(by: 1800); await settle()
            check(stage.eve.sends.count == sentBefore && stage.receiptOrder.count == 1, label + ": no automatic retry, even 30 minutes later")
            // An explicit retry on the same card: a new request, a new attempt and its own workspace.
            let retry = UUID().uuidString
            await send(stage, retry, brief)
            try await wait("retry prompt") { sends(stage, retry).count == 1 }
            let second = try await begin(stage, retry)
            check(second != first, label + ": the retry has its own workspace")
            guard let retryTree = worktree(stage, second) else { throw nativeFailure("no retry worktree") }
            let retryOps = operations(stage, second).count, retrySends = sends(stage, retry).count, retryFinished = finished(stage, retry).count
            let oldSends = sends(stage, old).count, oldFinished = finished(stage, old).count
            // The old attempt's request arrives late.
            stage.eve.reply(try marker(["action": "write", "path": "old-attempt.txt", "content": "from the old attempt\n", "expectedSha256": NSNull()]), for: old)
            await settle(); stage.clock.advance(by: 10); await settle()
            check(stage.events.contains { $0["type"] as? String == "lateOutputIgnored" && $0["requestId"] as? String == old }, label + ": the old request was ignored")
            check(!files.fileExists(atPath: retryTree.appendingPathComponent("old-attempt.txt").path), label + ": the retry's files are unchanged")
            check(operations(stage, second).count == retryOps && stage.receipts[second]?["status"] as? String == "active", label + ": the retry's receipt and status are unchanged")
            check(sends(stage, retry).count == retrySends && finished(stage, retry).count == retryFinished, label + ": the retry got no message and no status change because of it")
            check(sends(stage, old).count == oldSends && finished(stage, old).count == oldFinished, label + ": the ended attempt got no message and was not reopened (\(oldSends) sends, \(oldFinished) end)")
        }

        // MARK: 4. A request queued before Stop, released after the retry starts
        do {
            print("== 4. A queued request held across Stop and a retry")
            let stage = try await makeStage(); defer { stage.room.close() }
            let old = UUID().uuidString
            await send(stage, old, brief)
            try await wait("first prompt") { sends(stage, old).count == 1 }
            let first = try await begin(stage, old)
            var held: CheckedContinuation<Void, Never>?
            var holding = true
            stage.hold = { _, action in
                guard action == "write", holding else { return }
                holding = false
                await withCheckedContinuation { held = $0 }
            }
            stage.eve.reply(try marker(["action": "write", "path": "queued.txt", "content": "queued before Stop\n", "expectedSha256": NSNull()]), for: old)
            try await wait("request queued") { held != nil }
            check(true, "4: the write request was received and is queued")
            await stage.room.dispatch(["action": "stop", "agent": "eve"])
            try await wait("old attempt ended") { !finished(stage, old).isEmpty }
            try await wait("old workspace stopped") { stage.receipts[first]?["status"] as? String == "stopped" }
            let retry = UUID().uuidString
            await send(stage, retry, brief)
            try await wait("retry prompt") { sends(stage, retry).count == 1 }
            let second = try await begin(stage, retry)
            let retryOps = operations(stage, second).count, retrySends = sends(stage, retry).count
            held?.resume(); held = nil
            await settle(); try await Task.sleep(for: .milliseconds(200)); await settle()
            let trees = [first, second].compactMap { worktree(stage, $0) }
            check(trees.count == 2 && trees.allSatisfy { !files.fileExists(atPath: $0.appendingPathComponent("queued.txt").path) }, "4: the queued write never executed, in either workspace")
            check(operations(stage, second).count == retryOps && !operations(stage, first).contains { $0["action"] as? String == "write" }, "4: neither receipt records it")
            check(sends(stage, retry).count == retrySends && stage.receipts[second]?["status"] as? String == "active" && finished(stage, retry).isEmpty, "4: the retry's status is unchanged")
            check(sends(stage, old).count == 2, "4: the old attempt got nothing more")
        }

        // MARK: 5. A long-running command does not count as waiting for Eve
        do {
            print("== 5. A long-running command")
            let stage = try await makeStage(); defer { stage.room.close() }
            let request = UUID().uuidString
            await send(stage, request, brief)
            try await wait("first prompt") { sends(stage, request).count == 1 }
            let workspace = try await begin(stage, request)
            var held: CheckedContinuation<Void, Never>?
            stage.hold = { _, action in
                guard action == "run" else { return }
                await withCheckedContinuation { held = $0 }
            }
            let before = sends(stage, request).count
            stage.eve.reply(try marker(["action": "run", "command": "true"]), for: request)
            try await wait("command running") { held != nil }
            // 20 minutes of command time, with connection checks.
            for _ in 0..<20 { stage.clock.advance(by: 60); stage.eve.connectionCheck() }
            await settle()
            check(notices(stage, request).isEmpty && waitEvents(stage, request, "expired") == 0, "5: 20 minutes of command time raised no notice and no expiry")
            check(finished(stage, request).isEmpty && stage.eve.stopCalls == 0 && stage.receipts[workspace]?["status"] as? String == "active", "5: the command and its attempt were not interrupted")
            held?.resume(); held = nil
            try await wait("command result went back") { sends(stage, request).count == before + 1 }
            let steps = stage.receipts[workspace]?["steps"] as? [[String: Any]] ?? []
            print("MEASURE long_command status=\(steps.last?["status"] as? String ?? "none")")
            check(steps.count == 1 && steps[0]["command"] as? String == "true" && steps[0]["timeoutSeconds"] as? Int == 900, "5: the command ran once and kept its own 900 s limit")
            // The wait starts again only now, from the result.
            stage.clock.advance(by: 179); await settle()
            check(notices(stage, request).isEmpty, "5: 179 s after the result, no notice")
            stage.clock.advance(by: 1); await settle()
            check(notices(stage, request).count == 1, "5: the notice comes 3 minutes after the result, not counting the command")
        }

        // MARK: 6. Receipt wording, offline
        do {
            print("== 6. Receipt wording")
            var receipt: [String: Any] = ["id": "w", "owner": "eve", "status": "stopped", "task": brief, "attempt": "r", "steps": [[String: Any]]()]
            check(lineText(receipt).hasSuffix(BuilderSummary.interruptedNoChecks), "6: stopped with no commands: Interrupted · no build or tests ran")
            receipt["steps"] = [["command": "swift build", "status": "failed", "exitCode": 1, "output": ""]]
            check(lineText(receipt).contains("interrupted") && !lineText(receipt).contains("no build or tests ran") && !lineText(receipt).contains("finished a build"), "6: stopped after a command: interrupted, with what ran (" + lineText(receipt) + ")")
            receipt["status"] = "review"; receipt["steps"] = [["command": "swift build", "status": "passed", "exitCode": 0, "output": "", "evidence": "bash"]]
            check(lineText(receipt).contains("finished a build"), "6: a finished build still reads as one")
        }

        print("RESULT \(checks) passed, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}

