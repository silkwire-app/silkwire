import Foundation
import AppKit
import Darwin

/// Test-only scripted speaker. It requests real WORK_PROJECT operations; it is
/// never a provider client. The actual Builder, job host and physical cleanup run.
@MainActor final class SameProjectTransport: NativeAgentTransport {
    struct Request { let label: String; let path: String; let folder: String; let hold: Bool }
    static var requests: [String: Request] = [:]
    static var calls: [[String: String]] = []
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String, room: String
    var steps: [[String: Any]] = []
    var holding = false
    init(agent: String, room: String) { self.agent = agent; self.room = room }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-same-project-" + room + "-" + agent, started: false)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        Self.calls.append(["room": room, "agent": agent, "requestID": requestID, "prompt": text])
        var output = "Synthetic teammate: result is recorded in this room."
        if text.hasPrefix("TRUSTED STAGING HOST RESULT") {
            if text.contains("\"ok\":false") || text.contains("\"ok\": false") { steps = []; output = "Synthetic request refused: " + String(text.suffix(1200)) }
            else if holding { eventHandler?(.delta("Synthetic speaker holds this assignment open.")); return }
            else if !steps.isEmpty { output = Self.marker(steps.removeFirst()) }
        } else {
            if let label = Self.requestLabel(in: text), let request = Self.requests[label] {
                holding = request.hold
                steps = request.hold ? [] : [
                    ["action": "write", "path": request.path, "content": "prepared " + request.label + "\n", "expectedSha256": StagingInstaller.sha(Data("synthetic baseline\n".utf8))],
                    ["action": "checkpoint", "summary": "Synthetic " + request.label],
                    ["action": "run", "command": Self.command(request.label, path: request.path)]
                ]
                output = Self.marker(["action": "begin", "folderId": request.folder, "paths": [request.path], "taskTitle": "Synthetic " + request.label])
            }
        }
        try? await Task.sleep(for: .milliseconds(10))
        eventHandler?(.delta(output)); eventHandler?(.finished(status: "completed", message: nil))
    }
    static func requestLabel(in text: String) -> String? {
        let current = text.range(of: NativeRoom.currentRequestHeader, options: .backwards).map { String(text[$0.upperBound...]) } ?? text
        guard let line = current.split(separator: "\n").first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })?.trimmingCharacters(in: .whitespaces), line.hasPrefix("SPV:") else { return nil }
        return String(line.dropFirst(4))
    }
    static func marker(_ value: [String: Any]) -> String { "<<WORK_PROJECT " + ((try? nativeJSON(value)) ?? "{}") + ">>" }
    static func command(_ label: String, path: String) -> String {
        // All labels/paths below are hard-coded fixture values, never user input.
        "/usr/bin/printf 'RUNNING:" + label + "\\n' > .started; while [ ! -f .release ]; do /bin/sleep 0.1; done; /usr/bin/printf 'RESULT:" + label + "\\n' >> " + path + "; /usr/bin/printf 'RESULT:" + label + "\\n'"
    }
    func stop() async throws { holding = false; steps = []; eventHandler?(.finished(status: "interrupted", message: "Synthetic speaker stopped")) }
    func stopPrevious() async throws {}
    func close() { holding = false; steps = [] }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic provider; no sign-ins") }
}

@MainActor final class SameProjectVerification {
    static var requested: Bool { WorkspaceEnvironment.current.agentTest && Bundle.main.object(forInfoDictionaryKey: "SilkwireAgentTestScenario") as? String == "same-project" }
    private static var appInstance: SameProjectVerification?
    static func app(_ environment: WorkspaceEnvironment) -> SameProjectVerification {
        if let appInstance { return appInstance }
        let value = SameProjectVerification(environment: environment); appInstance = value; return value
    }
    let environment: WorkspaceEnvironment
    let coordinator: HostExecutionCoordinator
    let sandbox: WorkspaceEnvironment
    lazy var bootstrap = BackgroundJobBootstrap(injection: BackgroundJobHostInjection(ownership: coordinator), verification: BackgroundJobExitVerification(coordinator: coordinator))
    var evidence: URL { environment.library.deletingLastPathComponent().appendingPathComponent("same-project-evidence") }
    private(set) var checks: [[String: Any]] = []
    private var roomIDs: [String: UUID] = [:]
    private var labels: [String: UUID] = [:]
    private var source: URL { sandbox.sources.appendingPathComponent("SyntheticSharedSource").standardizedFileURL.resolvingSymlinksInPath() }
    private var projectID: UUID?
    private var running = false
    init(environment: WorkspaceEnvironment) {
        self.environment = environment
        if environment.agentTest {
            guard let path = Bundle.main.object(forInfoDictionaryKey: "SilkwireAgentTestWorkspace") as? String,
                  path.hasPrefix("/private/var/folders/"), URL(fileURLWithPath:path).lastPathComponent.hasPrefix("Silkwire-SameProject-"),
                  let attributes = try? FileManager.default.attributesOfItem(atPath:path),
                  (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700,
                  (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                  (try? NativeTemporaryDirectory.canonical(URL(fileURLWithPath:path)).path) == path else { fatalError("Invalid private same-Project workspace") }
            sandbox = WorkspaceEnvironment(staging:true,library:URL(fileURLWithPath:path).appendingPathComponent("Library"))
        } else { sandbox = environment }
        coordinator = HostExecutionCoordinator(directory: sandbox.library.appendingPathComponent("Same Project Ownership"))
    }
    func makeStore() -> ConversationStore {
        let value = ConversationStore(directory: environment.library, transportFactory: { SameProjectTransport(agent: $0, room: $1) }, environment: environment, workspaceSandbox: sandbox, backgroundJobs: bootstrap.wiring)
        value.completionHandler = { _ in }; value.builderCompletionHandler = {}; return value
    }
    private func write(_ name: String, _ value: Any) throws {
        try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]).write(to: evidence.appendingPathComponent(name + ".json"), options: .atomic)
    }
    private func check(_ condition: Bool, _ label: String) {
        checks.append(["passed": condition, "check": label]); print((condition ? "PASS " : "FAIL ") + label)
        try? write("checks", checks)
    }
    private func wait(_ label: String, seconds: Double = 60, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { throw nativeFailure("Fixture timeout: " + label) }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
    private func room(_ store: ConversationStore, _ id: UUID) -> Conversation { store.savedConversation(id)! }
    private func open(_ store: ConversationStore, _ id: UUID) async throws {
        try await wait("room switch checkpoint") { store.conversation.id == id || store.selectConversation(id) }
        try await wait("room connection") { !store.connecting && !store.openRoomState.needsConnection }
    }
    private func capture(_ name: String, _ store: ConversationStore) async throws {
        _ = await store.saveDurably()
        let rooms: [[String: Any]] = store.conversations.map { value in
            let saved = room(store, value.id)
            return ["id": saved.id.uuidString, "projectID": saved.projectID?.uuidString ?? "", "title": saved.title,
                    "conversation": (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(saved))) ?? [:]]
        }
        let boards = Dictionary(uniqueKeysWithValues: roomIDs.map { key,id in
            (key, (try? store.taskBoard(id).json()) ?? [])
        })
        try write(name, ["taskBoards":boards, "activeRoom": store.conversation.id.uuidString, "projectID": projectID?.uuidString ?? "", "rooms": rooms, "providerCalls": SameProjectTransport.calls])
        if environment.agentTest, let content = NSApp.windows.first(where: { $0.isVisible && $0.title.contains("Silkwire") })?.contentView {
            try? await Task.sleep(for: .milliseconds(250)); content.layoutSubtreeIfNeeded()
            if let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                content.cacheDisplay(in: content.bounds, to: rep)
                if let data = rep.representation(using: .png, properties: [:]) { try data.write(to: evidence.appendingPathComponent(name + ".png")) }
            }
        }
    }
    private func jobReceipt(_ store: ConversationStore, room: UUID, label: String) -> [String: Any]? {
        guard let base = try? store.backgroundJobStorage(room), let files = FileManager.default.enumerator(at: base.appendingPathComponent("builder-runs"), includingPropertiesForKeys: nil) else { return nil }
        for case let file as URL in files where file.lastPathComponent == "receipt.json" {
            guard let value = try? JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any], let path = value["worktreePath"] as? String,
                  (try? String(contentsOfFile: path + "/.started", encoding: .utf8))?.contains("RUNNING:" + label) == true else { continue }
            return value
        }
        return nil
    }
    private func job(_ store: ConversationStore, _ label: String) -> BackgroundJobCard? {
        guard let roomID = labels[label] else { return nil }
        return (room(store, roomID).backgroundJobs ?? []).first { $0.title.contains("RUNNING:" + label + "\\n") }
    }
    private func start(_ store: ConversationStore, label: String, roomID: UUID, agent: String, path: String, folder: String, hold: Bool = false) async throws {
        try await open(store, roomID)
        SameProjectTransport.requests[label] = .init(label: label, path: path, folder: folder, hold: hold)
        labels[label] = roomID
        store.conversation.recipient = agent; store.conversation.draft = "SPV:" + label
        guard store.canSend else { throw nativeFailure("Send unavailable: " + store.status) }
        store.send()
        if hold {
            try await wait("assignment " + label) { !store.busy || store.trustedReceipts.values.contains { $0["status"] as? String == "active" && $0["finishedAt"] == nil } }
        } else {
            try await wait("job accepted " + label) { self.job(store, label) != nil || (!store.busy && !self.room(store, roomID).messages.filter { $0.author == agentName(agent) }.isEmpty) }
            guard job(store,label) != nil else { throw nativeFailure("Scripted WORK_PROJECT request refused: " + (room(store,roomID).messages.last?.text ?? store.status)) }
        }
    }
    private func agentName(_ agent: String) -> String { names[agent] ?? agent }
    private func release(_ store: ConversationStore, _ label: String) throws {
        guard let id = labels[label], let receipt = jobReceipt(store, room: id, label: label), let path = receipt["worktreePath"] as? String else { throw nativeFailure("No actual job workspace for " + label) }
        try Data("finish synthetic job\n".utf8).write(to: URL(fileURLWithPath: path).appendingPathComponent(".release"), options: .atomic)
    }
    func run(_ store: ConversationStore) async -> Bool {
        guard !running else { return false }; running = true
        do {
            guard store.storageError == nil else { throw nativeFailure(store.storageError!) }
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            for file in ["a.txt", "b.txt", "c.txt", "queue.txt", "overlap.txt"] { try Data("synthetic baseline\n".utf8).write(to: source.appendingPathComponent(file)) }
            try Data(".started\n.release\n".utf8).write(to: source.appendingPathComponent(".gitignore"))
            let gitEnvironment = ["PATH": "/usr/bin:/bin", "HOME": environment.library.deletingLastPathComponent().path, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0"]
            for arguments in [["init", "-q"], ["add", "."], ["-c", "user.name=Synthetic", "-c", "user.email=fixture@example.com", "-c", "commit.gpgsign=false", "commit", "-qm", "Synthetic shared source"]] {
                let result = try await NativeProcess.run(executable: "/usr/bin/git", arguments: arguments, directory: source, environment: gitEnvironment)
                guard result.exitCode == 0 else { throw nativeFailure(result.stderr) }
            }
            var project = Project(); project.name = "ONE synthetic shared Project"; project.participants = ["codex", "claude"]; project.trustedStaging = true
            project.folders = [ProjectFolder(name: "One synthetic source", path: source.path, bookmark: try source.bookmarkData(), builderAllowed: true)]
            guard store.createProject(project, conversationTitle: "Fixture setup") else { throw nativeFailure("Cannot create Project") }
            projectID = project.id; store.setBackgroundRoom(true)
            try await wait("Project connected") { !store.connecting }
            for key in ["A", "B", "C", "D", "E"] {
                guard store.createRoom(in: project.id, name: "Shared Project room " + key, members: ["codex", "claude"]) else { throw nativeFailure("Cannot create room " + key) }
                roomIDs[key] = store.conversation.id; try await wait("new room") { !store.connecting }
            }
            let A = roomIDs["A"]!, B = roomIDs["B"]!, C = roomIDs["C"]!, D = roomIDs["D"]!, E = roomIDs["E"]!
            let folder = project.folders![0].id.uuidString.lowercased()
            try write("configuration", ["projectID": project.id.uuidString, "roomIDs": roomIDs.mapValues(\.uuidString), "globalPrivateCapacity": HostOwnershipStorage.capacity, "perRoomJobConcurrency": 1, "providers": "scripted fake only", "executors": "real NativeBuilder shell commands with gates in synthetic private worktrees"])
            try await start(store, label: "A", roomID: A, agent: "codex", path: "a.txt", folder: folder)
            try await wait("A actual command running", seconds: 100) { self.jobReceipt(store, room: A, label: "A") != nil && self.job(store, "A")?.phase == .running }
            try await start(store, label: "B", roomID: B, agent: "claude", path: "b.txt", folder: folder)
            try await wait("B actual command running", seconds: 100) { self.jobReceipt(store, room: B, label: "B") != nil && self.job(store, "B")?.phase == .running }
            let ar = jobReceipt(store, room: A, label: "A")!, br = jobReceipt(store, room: B, label: "B")!
            check(room(store,A).projectID == project.id && room(store,B).projectID == project.id && ar["worktreePath"] as? String != br["worktreePath"] as? String && ar["branch"] as? String != br["branch"] as? String, "1: two running real jobs share ONE Project and use different branches/workspaces with a.txt vs b.txt")
            let preparationsValid = [(ar,"A","a.txt"),(br,"B","b.txt")].allSatisfy { value,label,path in
                guard let root = value["sourcePath"] as? String else { return false }
                return (try? String(contentsOfFile:root + "/" + path,encoding:.utf8)) == "prepared " + label + "\n"
            }
            check(preparationsValid,"WORK_PROJECT writes/checkpoints succeeded in each trusted source workspace before jobs cloned it")
            try write("two-running-receipts", ["A": ar, "B": br]); try await capture("01-two-running", store)
            for (label,id) in [("A",A),("B",B)] { try await open(store,id); try await capture("01-" + label + "-working",store) }
            try await start(store, label: "C", roomID: C, agent: "codex", path: "c.txt", folder: folder)
            try await wait("third actual command", seconds: 100) { self.jobReceipt(store, room: C, label: "C") != nil && self.job(store,"C")?.phase == .running }
            check(job(store,"A")?.phase == .running && job(store,"B")?.phase == .running && job(store,"C")?.phase == .running, "2: third room starts while A/B run; matches capacity four and one job per room")
            try await capture("02-third-started", store)
            try await start(store, label: "Q", roomID: B, agent: "codex", path: "queue.txt", folder: folder)
            try await wait("queued card") { self.job(store,"Q")?.phase == .queued }
            check(job(store,"Q")?.stateLabel == "Queued" && jobReceipt(store, room:B, label:"Q") == nil, "6: second job in B is accurately Queued and not executed while B's first job runs")
            try await capture("03-queued", store)
            for index in 0..<12 { try await open(store, index % 2 == 0 ? A : B) }
            check(["A","B","C"].allSatisfy { job(store,$0)?.phase == .running } && job(store,"Q")?.phase == .queued, "3: twelve room switches leave all three commands running and B's fourth request queued")
            try await open(store,A)
            guard let stopped = job(store,"A") else { throw nativeFailure("Missing A job") }
            store.stopBackgroundJob(stopped.id)
            try await wait("A stop acknowledged and process joined", seconds: 100) { self.job(store,"A")?.isEnded == true && self.job(store,"A")?.physicalChecked == true }
            check(job(store,"A")?.stopRequested == true && job(store,"A")?.stateLabel.hasPrefix("Stopped") == true && job(store,"B")?.phase == .running && jobReceipt(store,room:B,label:"B") != nil && job(store,"C")?.phase == .running, "4: room A job Stop yields an honest stopped label while B/C commands continue")
            try await capture("04-A-stopped-B-running", store)
            try release(store,"B"); try release(store,"C")
            try await wait("B/C complete and acknowledged", seconds:100) { ["B","C"].allSatisfy { self.job(store,$0)?.phase == .completed && self.job(store,$0)?.resultAcknowledged == true } }
            try await wait("queued Q actually starts",seconds:100) { self.job(store,"Q")?.phase == .running && self.jobReceipt(store,room:B,label:"Q") != nil }
            try release(store,"Q")
            try await wait("Q completes",seconds:100) { self.job(store,"Q")?.phase == .completed && self.job(store,"Q")?.resultAcknowledged == true }
            for _ in 0..<3 { store.reattachBackgroundJobs(); try? await Task.sleep(for: .milliseconds(150)) }
            let resultsCorrect = ["B","C","Q"].allSatisfy { label in
                guard let card = job(store,label), let result = card.resultID else { return false }
                let owner = labels[label]!
                return store.conversations.allSatisfy { saved in
                    let count = room(store,saved.id).messages.filter { $0.author == BackgroundJobText.resultAuthor && $0.requestId == result.uuidString.lowercased() }.count
                    return count == (saved.id == owner ? 1 : 0)
                }
            }
            let resultFilesValid = ["B","C","Q"].allSatisfy { label in
                guard let id = labels[label], let receipt = jobReceipt(store,room:id,label:label), let root = receipt["worktreePath"] as? String else { return false }
                let path = label == "Q" ? "queue.txt" : label.lowercased() + ".txt"
                return (try? String(contentsOfFile:root + "/" + path,encoding:.utf8)) == "prepared " + label + "\nRESULT:" + label + "\n" && ["a.txt","b.txt","c.txt","queue.txt","overlap.txt"].filter { $0 != path }.allSatisfy { (try? String(contentsOfFile:root + "/" + $0,encoding:.utf8)) == "synthetic baseline\n" }
            }
            check(resultFilesValid,"real job commands changed only their assigned result files, with one completion append each")
            check(resultsCorrect, "3: each completed result lands exactly once in its originating room, including after repeated reattachment")
            check(["B","C","Q"].allSatisfy { job(store,$0)?.stateLabel == "Completed" } && job(store,"A")?.resultID == nil, "6: completed and stopped labels match host outcomes; stopped job has no success result")
            var finalReceipts: [String: Any] = [:]
            for label in ["A","B","C","Q"] { if let id = labels[label], let value = jobReceipt(store,room:id,label:label) { finalReceipts[label] = value } }
            try write("final-builder-receipts", finalReceipts); try await capture("05-results-exactly-once", store)
            for (label,id) in [("B",B),("C",C)] { try await open(store,id); try await capture("05-" + label + "-completed",store) }
            // Capacity is now free: test logical assignment coordination without a slot refusal masking it.
            try await start(store,label:"CLAIM-D",roomID:D,agent:"codex",path:"overlap.txt",folder:folder,hold:true)
            let boardD = store.taskBoard(D)
            let boardE = store.taskBoard(E)
            let matchesD: (WorkspaceTask) -> Bool = { $0.title == "Synthetic CLAIM-D" && $0.folderID == folder && $0.paths == ["overlap.txt"] && $0.owner == "codex" && $0.status == "active" }
            guard try boardD.tasks().contains(where:matchesD) else { throw nativeFailure("Invalid overlap fixture: D did not hold the exact overlap.txt assignment") }
            try await start(store,label:"CLAIM-E",roomID:E,agent:"claude",path:"overlap.txt",folder:folder,hold:true)
            let dActive = try boardD.tasks().contains(where:matchesD)
            guard dActive else { throw nativeFailure("Invalid overlap fixture: D was no longer holding overlap.txt when E was admitted") }
            let eActive = try boardE.tasks().contains { $0.title == "Synthetic CLAIM-E" && $0.folderID == folder && $0.paths == ["overlap.txt"] && $0.owner == "claude" && $0.status == "active" }
            let refusal = room(store,E).messages.contains { $0.text.contains("overlapping task") }
            try write("overlap-decision",["firstRoomActive":dActive,"secondRoomActive":eActive,"explicitConflictRefusal":refusal,"expected":"first claim active; second refused for overlap, with capacity free", "firstBoard":try boardD.json(), "secondBoard":try boardE.json()])
            check(dActive && !eActive && refusal, "5: an overlapping assignment in a different room of the same Project is explicitly refused")
            try await capture("06-overlap-observation", store)
            for id in [D,E] { try await open(store,id); if store.busy { store.stop() }; try await wait("held assignment stopped",seconds:100) { !store.busy } }
            let sourceUnchanged = try ["a.txt","b.txt","c.txt","queue.txt","overlap.txt"].allSatisfy { try String(contentsOf: source.appendingPathComponent($0),encoding:.utf8) == "synthetic baseline\n" }
            check(sourceUnchanged, "synthetic granted source remains unchanged; all edits stay in private copies")
            let passed = checks.allSatisfy { $0["passed"] as? Bool == true }
            try write("result", ["verificationComplete": true, "allChecksPassed": passed, "checks": checks, "projectID":project.id.uuidString, "roomIDs":roomIDs.mapValues(\.uuidString), "realProviders":false, "realProviderLimit":"No real provider authorized or connected. This proves scripted-provider/real-host behavior only."])
            return passed
        } catch {
            try? await capture("ERROR-state",store)
            try? write("result", ["verificationComplete":false,"allChecksPassed":false,"error":error.localizedDescription,"checks":checks,"realProviders":false]); print("ERROR " + error.localizedDescription); return false
        }
    }
}
