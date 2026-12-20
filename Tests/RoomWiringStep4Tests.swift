import Foundation
import Darwin
import CryptoKit

// Reviewer: Claude. Tests only; no Sources file is edited.
// Run normally: swift Scripts/test.swift RoomWiringStep4Tests
// Ordering proof: SILKWIRE_STEP4_REVERT_DISCONNECT=1 SILKWIRE_STEP4_ONLY=disconnect
//                 swift Scripts/test.swift --reuse-core RoomWiringStep4Tests
//
// The local Builder callback is private and has no injection seam. Bootstrap makes
// a generated copy of ConversationStore under output/, appends file-local accessors,
// and compiles that copy with the other unchanged app sources and these tests.
// Accessors only establish/call private state; they implement NO routing behavior.
// The optional mutant ONLY moves sessionRoomID=nil before transportFailed, in that
// generated copy. Baseline and mutation have separate fingerprinted executables.
// Normal Sources and the delivered Git history remain byte-for-byte unchanged.
// Synthetic libraries, fake transports, gated persistence; no real Builder/provider.

#if !STEP4_DIRECT
@main struct RoomWiringStep4Tests {
    static func main() throws {
        setbuf(stdout, nil)
        let files = FileManager.default
        let root = URL(fileURLWithPath: files.currentDirectoryPath)
        let source = root.appendingPathComponent("Sources/Silkwire")
        let test = root.appendingPathComponent("Tests/RoomWiringStep4Tests.swift")
        let mutant = ProcessInfo.processInfo.environment["SILKWIRE_STEP4_REVERT_DISCONNECT"] == "1"
        let mode = mutant ? "reverted-order" : "baseline"
        let output = root.appendingPathComponent("output/tests/room-step4-harness/" + mode)
        try files.createDirectory(at: output, withIntermediateDirectories: true)
        let originalURL = source.appendingPathComponent("ConversationStore.swift")
        let original = try String(contentsOf: originalURL, encoding: .utf8)
        var copied = original
        let correct = #"""
        transportFailed("Disconnected. Nothing was resent.", persist: persist)
        sessionRoomID = nil
"""#
        let reverted = #"""
        sessionRoomID = nil
        transportFailed("Disconnected. Nothing was resent.", persist: persist)
"""#
        if mutant {
            guard copied.components(separatedBy: correct).count == 2 else { throw failure("Disconnect ordering fragment was not unique; mutant NOT applied.") }
            copied = copied.replacingOccurrences(of: correct, with: reverted)
            try ("BEFORE (base):\n" + correct + "\nAFTER (generated mutant only):\n" + reverted + "\n").write(to: output.appendingPathComponent("ordering-revert.txt"), atomically: true, encoding: .utf8)
        }
        let shim = #"""

// TEST-ONLY accessors appended in a generated file; not application changes.
extension ConversationStore {
    func step4PrepareBuilder(token: UUID, request: String, output: String = "") {
        builderToken = token; builderRequest = request; builderOutput = output
        builderRunning = true
    }
    func step4BuilderEvent(_ value: [String: Any], token: UUID) { receiveBuilderEvent(value, token: token) }
    func step4BuilderEnded(token: UUID) { builderEnded(token: token) }
    var step4LiveRequests: Int { outgoing.count }
    func step4SaveReturned(_ request: String) -> Bool { outgoing[request]?.saving != true }
    func step4Quiesce() {
        scheduledSave?.cancel(); scheduledSave = nil
        deltaFlush?.cancel(); deltaFlush = nil
        readyTimer?.cancel(); connectionRefreshTask?.cancel()
        generation = UUID(); room?.close(); room = nil
    }
}
"""#
        func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        let generated = output.appendingPathComponent("ConversationStore+Step4.swift")
        let sources = try files.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" && !["SilkwireApp.swift", "ConversationStore.swift"].contains($0.lastPathComponent) }.sorted { $0.path < $1.path }
        let developer = URL(fileURLWithPath: "/var/db/xcode_select_link").resolvingSymlinksInPath()
        let compiler = developer.appendingPathComponent("Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc")
        let sdk = developer.appendingPathComponent("Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk")
        guard files.isExecutableFile(atPath: compiler.path), files.fileExists(atPath: sdk.path) else { throw failure("Selected Apple toolchain missing; nothing installed.") }
        let cache = output.appendingPathComponent("ModuleCache")
        try files.createDirectory(at: cache, withIntermediateDirectories: true)
        var arguments = ["-sdk", sdk.path, "-module-cache-path", cache.path, "-Onone", "-parse-as-library", "-swift-version", "5", "-D", "SILKWIRE_TEST_HARNESS", "-D", "STEP4_DIRECT", "-module-name", "SilkwireStep4"]
        if sandboxed { arguments += ["-disable-sandbox"] }
        let executable = output.appendingPathComponent("RoomWiringStep4DirectTests")
        let appended = copied + shim
        var input = Data((mode + arguments.joined(separator: "\n") + appended).utf8)
        for file in sources { input.append(Data(file.path.utf8)); input.append(try Data(contentsOf: file)) }
        input.append(try Data(contentsOf: test))
        let fingerprint = sha(input), fingerprintURL = output.appendingPathComponent("fingerprint.sha256")
        let manifest: [String: Any] = ["mode": mode, "originalStoreSHA256": sha(Data(original.utf8)), "copiedStoreBeforeShimSHA256": sha(Data(copied.utf8)), "baselineCopyUnchanged": !mutant && copied == original, "shimSHA256": sha(Data(shim.utf8)), "fingerprint": fingerprint, "sourceCount": sources.count + 1, "generatedStore": generated.path, "compiler": compiler.path, "optimization": "Onone", "mutant": mutant]
        try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("manifest.json"))
        print("STEP4_HARNESS_MODE=" + mode)
        if (try? String(contentsOf: fingerprintURL, encoding: .utf8)) != fingerprint || !files.isExecutableFile(atPath: executable.path) {
            try appended.write(to: generated, atomically: true, encoding: .utf8)
            let compile = Process(); compile.executableURL = compiler
            compile.arguments = arguments + sources.map(\.path) + [generated.path, test.path, "-o", executable.path]
            compile.currentDirectoryURL = root
            let logURL = output.appendingPathComponent("compile.log")
            files.createFile(atPath: logURL.path, contents: nil)
            let log = try FileHandle(forWritingTo: logURL); compile.standardOutput = log; compile.standardError = log
            try compile.run(); compile.waitUntilExit(); try log.close()
            let code = compile.terminationReason == .uncaughtSignal ? 128 + compile.terminationStatus : compile.terminationStatus
            print("STEP4_COMPILER_EXIT=\(code)")
            try String(code).write(to: output.appendingPathComponent("compile.exit"), atomically: true, encoding: .utf8)
            guard code == 0 else {
                print(try String(contentsOf: logURL, encoding: .utf8)); exit(code)
            }
            try fingerprint.write(to: fingerprintURL, atomically: true, encoding: .utf8)
        } else { print("STEP4_COMPILER_CACHE=verified") }
        guard try String(contentsOf: originalURL, encoding: .utf8) == original else { throw failure("Original source changed during harness build.") }
        let run = Process(); run.executableURL = executable; run.currentDirectoryURL = root
        run.environment = ProcessInfo.processInfo.environment
        try run.run(); run.waitUntilExit()
        let code = run.terminationReason == .uncaughtSignal ? 128 + run.terminationStatus : run.terminationStatus
        print("STEP4_EXECUTION_EXIT=\(code)"); exit(code)
    }
    private static func failure(_ message: String) -> NSError { NSError(domain: "Step4Harness", code: 2, userInfo: [NSLocalizedDescriptionKey: message]) }
    private static var sandboxed: Bool {
        guard let library = dlopen("/usr/lib/system/libsystem_sandbox.dylib", RTLD_LAZY) else { return false }
        defer { dlclose(library) }
        guard let symbol = dlsym(library, "sandbox_check") else { return false }
        let check = unsafeBitCast(symbol, to: (@convention(c) (pid_t, UnsafePointer<CChar>?, Int32) -> Int32).self)
        return check(getpid(), nil, 0) == 1
    }
}
#else

private enum Step4Phase: String, CaseIterable { case memory, savedJSON, reopened }
private struct Step4Expectation {
    let label: String
    let matches: (Conversation, Step4Phase) -> Bool
}
@MainActor private final class Step4Transport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var requests: [String] = []
    var closed = false
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        identity = saved ?? ProviderIdentity(id: "synthetic-step4-" + UUID().uuidString, started: false)
        return identity!
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { requests.append(requestID) }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() { closed = true }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic inspection only") }
}
private final class Step4SaveGate: WorkspacePersister, @unchecked Sendable {
    let target: URL, fail: Bool
    private let condition = NSCondition()
    private var consumed = false, waiting = false, released = false
    init(target: URL, fail: Bool) { self.target = target; self.fail = fail }
    var entered: Bool { condition.lock(); defer { condition.unlock() }; return waiting }
    func persist(_ workspace: ConversationWorkspace, revision: UInt64) throws {
        condition.lock()
        let gated = !consumed
        if gated {
            consumed = true; waiting = true
            let deadline = Date().addingTimeInterval(20)
            while !released {
                guard condition.wait(until: deadline) else { condition.unlock(); throw nativeFailure("Synthetic save gate timed out") }
            }
        }
        condition.unlock()
        if gated && fail { throw nativeFailure("Synthetic disk failure before dispatch") }
        try JSONEncoder().encode(workspace).write(to: target, options: .atomic)
    }
    func release() { condition.lock(); released = true; condition.broadcast(); condition.unlock() }
}
@MainActor private final class Step4Fixture {
    let root: URL, owner: UUID, other: UUID
    var store: ConversationStore!
    var made: [Step4Transport] = []
    var expectations: [Step4Expectation] = []
    init(ownerIsA: Bool) throws {
        let parent = ProcessInfo.processInfo.environment["TMPDIR"] ?? "/private/tmp"
        guard let canonical = realpath(parent, nil) else { throw nativeFailure("Fixture temporary parent missing") }
        let base = String(cString: canonical); free(canonical)
        root = URL(fileURLWithPath: base).appendingPathComponent("RoomWiringStep4-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var pa = Project(); pa.name = "Synthetic P1"; pa.participants = ["claude"]
        var pb = Project(); pb.name = "Synthetic P2"; pb.participants = ["claude"]
        var a = Conversation(); a.title = "Room A"; a.projectID = pa.id; a.recipient = "claude"
        var b = Conversation(); b.title = "Room B"; b.projectID = pb.id; b.recipient = "claude"
        a.draft = "A unsent draft"; b.draft = "B unsent draft"
        a.draftAttachments = [Attachment(name: "A.txt", mimeType: "text/plain", data: Data("A file".utf8))]
        b.draftAttachments = [Attachment(name: "B.txt", mimeType: "text/plain", data: Data("B file".utf8))]
        a.messages = [Message(author: "Jason", text: "A history", state: "sent")]
        b.messages = [Message(author: "Jason", text: "B history", state: "sent")]
        owner = ownerIsA ? a.id : b.id; other = ownerIsA ? b.id : a.id
        try JSONEncoder().encode(ConversationWorkspace(activeID: owner, conversations: [a,b], projects: [pa,pb])).write(to: root.appendingPathComponent("workspace.json"))
        store = makeStore()
        guard store.storageError == nil else { throw nativeFailure(store.storageError!) }
    }
    private func makeStore() -> ConversationStore {
        let environment = WorkspaceEnvironment(staging: false, library: root)
        let value = ConversationStore(directory: root, transportFactory: { [weak self] _, _ in
            let fake = Step4Transport(); self?.made.append(fake); return fake
        }, environment: environment, workspaceSandbox: environment, sqlite: false)
        value.completionHandler = { _ in }; value.builderCompletionHandler = {}
        return value
    }
    func connect() async throws {
        store.connect()
        try await wait("fake connection") { !self.store.connecting && !self.store.connectionsLoading && self.store.seats["claude"]?.state == "connected" }
        guard await store.saveDurably() else { throw nativeFailure("Initial fixture save failed") }
    }
    func room(_ id: UUID) -> Conversation { store.savedConversation(id)! }
    func expect(_ label: String, _ predicate: @escaping (Conversation, Step4Phase) -> Bool) { expectations.append(.init(label: label, matches: predicate)) }
    func showOther(snapshotAlreadyCaptured: Bool = false) throws {
        // Do NOT use selectConversation: the product's one-live-room lock stays intact.
        // During a held physical save its snapshot has already published the owner;
        // a synchronous save here would deadlock on that intentionally held worker.
        if !snapshotAlreadyCaptured, !store.save() { throw nativeFailure("Hidden-room snapshot failed") }
        guard let next = store.savedConversation(other) else { throw nativeFailure("Other room missing") }
        store.conversation = next
        print("SETUP: published conversation shows other room; owner session retained")
    }
    func saved() throws -> ConversationWorkspace { try JSONWorkspacePersister.load(from: root.appendingPathComponent("workspace.json")) }
    func reopen() async throws {
        store.step4Quiesce()
        weak var previous = store
        store = nil
        for _ in 0..<200 { if previous == nil { break }; try await Task.sleep(for: .milliseconds(10)) }
        guard previous == nil else { throw nativeFailure("Old store did not close before reopen") }
        store = makeStore()
        guard store.storageError == nil else { throw nativeFailure("Reopen failed: " + store.storageError!) }
    }
    func wait(_ label: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<1000 { if predicate() { return }; try await Task.sleep(for: .milliseconds(10)) }
        throw nativeFailure("Fixture timeout: " + label)
    }
    func close() async {
        store?.persisterOverride = nil; store?.storageError = nil; store?.step4Quiesce()
        store = nil; await Task.yield()
        try? FileManager.default.removeItem(at: root)
    }
}

@main struct RoomWiringStep4DirectTests {
    private struct Verdict: Codable { let scenario: String, check: String, passed: Bool }
    static func bytes<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; return try encoder.encode(value)
    }
    @MainActor static func main() async {
        setbuf(stdout, nil)
        var verdicts: [Verdict] = [], label = ""
        let onlyDisconnect = ProcessInfo.processInfo.environment["SILKWIRE_STEP4_ONLY"] == "disconnect"
        func check(_ value: Bool, _ name: String) {
            verdicts.append(.init(scenario: label, check: name, passed: value))
            print((value ? "PASS: " : "FAIL: ") + name)
        }
        func scenario(_ category: String, hidden: Bool, ownerIsA: Bool, _ body: (Step4Fixture, Bool) async throws -> Void) async {
            label = category + " / " + (hidden ? (ownerIsA ? "A behind B" : "B behind A") : "on-screen A control")
            print("SCENARIO: " + label)
            var fixture: Step4Fixture?
            do {
                let f = try Step4Fixture(ownerIsA: ownerIsA); fixture = f
                try await f.connect()
                // Other room uses terminal history, so normal reopen reconciliation
                // cannot masquerade as an unrelated-room write by the event handler.
                let otherBefore = try bytes(f.room(f.other))
                try await body(f, hidden)
                let visible = hidden ? f.other : f.owner
                check(f.store.conversation.id == visible, "on-screen selection is unchanged")
                for target in f.expectations { check(target.matches(f.room(f.owner), .memory), target.label + " [memory]") }
                check(try bytes(f.room(f.other)) == otherBefore, "other room unchanged [memory]")
                check(f.made.allSatisfy { $0.requests.isEmpty }, "no provider dispatch or replay")
                // The failed-save variant first asserts the real error fence. Then
                // explicitly heal ONLY the injected I/O failure to checkpoint/reopen
                // the observed state. Never repair messages, routing or the request.
                f.store.persisterOverride = nil; f.store.storageError = nil
                guard await f.store.saveDurably() else { throw nativeFailure("Evidence checkpoint failed") }
                let saved = try f.saved()
                guard let owner = saved.conversations.first(where: { $0.id == f.owner }), let other = saved.conversations.first(where: { $0.id == f.other }) else { throw nativeFailure("Saved fixture room missing") }
                for target in f.expectations { check(target.matches(owner, .savedJSON), target.label + " [saved JSON]") }
                check(try bytes(other) == otherBefore, "other room unchanged [saved JSON]")
                try await f.reopen() // A NEW ConversationStore, not just a JSON decode.
                check(f.store.conversation.id == visible, "reopened store retains the visible room")
                for target in f.expectations { check(target.matches(f.room(f.owner), .reopened), target.label + " [reopened store]") }
                check(try bytes(f.room(f.other)) == otherBefore, "other room unchanged [reopened store]")
                check(f.made.allSatisfy { $0.requests.isEmpty }, "reopen sends nothing")
            } catch { check(false, "fixture/scenario error: " + error.localizedDescription) }
            if let fixture { await fixture.close() }
        }
        for (hidden, ownerIsA) in [(false,true), (true,true), (true,false)] {
            if !onlyDisconnect {
                for kind in ["progress", "final", "rejected", "ended"] {
                    await scenario("local Builder " + kind, hidden: hidden, ownerIsA: ownerIsA) { f, hide in
                        let request = UUID().uuidString, token = UUID()
                        _ = f.store.updateConversation(f.owner) { $0.messages.append(Message(author: "Builder", text: "Synthetic Builder initial", state: "sending", requestId: request)) }
                        // The real startBuilder establishes these fields before starting
                        // external work. The shim stops at state setup: NO Builder starts.
                        f.store.step4PrepareBuilder(token: token, request: request, output: kind == "ended" ? "Synthetic buffered Builder output" : "")
                        if hide { try f.showOther() }
                        switch kind {
                        case "progress", "final":
                            var receipt: [String: Any] = ["id": request, "task": "Synthetic owner task", "status": kind == "final" ? "review" : "running", "branch": "synthetic/step4", "worktreePath": "/synthetic/owner/worktree", "steps": [["name": "test", "status": "passed", "exitCode": 0, "output": "Synthetic owner output"]]]
                            if kind == "final" { receipt["finishedAt"] = "2026-11-08T00:00:00Z" }
                            f.store.step4BuilderEvent(["receipt": receipt], token: token)
                        case "rejected": f.store.step4BuilderEvent(["type": "builderRejected", "message": "Synthetic owner rejection"], token: token)
                        default: f.store.step4BuilderEnded(token: token)
                        }
                        check(kind == "progress" ? f.store.builderRunning : !f.store.builderRunning, "actual local Builder callback executed")
                        f.expect("local Builder update stays in its owner") { room, phase in
                            guard let message = room.messages.first(where: { $0.author == "Builder" && $0.requestId == request }) else { return false }
                            switch kind {
                            case "progress":
                                return message.text.contains("Synthetic owner task") && message.text.contains("Synthetic owner output")
                                    && message.state == (phase == .reopened ? "unconfirmed" : "sending")
                            case "final": return message.state == "completed" && message.text.contains("Synthetic owner task") && message.detail?.contains("Review required") == true
                            case "rejected": return message.state == "failed" && message.detail?.contains("Synthetic owner rejection") == true
                            default: return message.state == "unconfirmed" && message.text == "Synthetic buffered Builder output" && message.detail?.contains("closed before a final receipt") == true
                            }
                        }
                    }
                }
                for failure in ["stopped", "not saved"] {
                    await scenario("pre-dispatch " + failure, hidden: hidden, ownerIsA: ownerIsA) { f, hide in
                        let originalDraft = f.store.conversation.draft, originalFiles = f.store.conversation.draftAttachments
                        let retained = try Data(contentsOf: f.root.appendingPathComponent("workspace.json"))
                        let gate = Step4SaveGate(target: f.root.appendingPathComponent("workspace.json"), fail: failure == "not saved")
                        defer { gate.release() }
                        f.store.persisterOverride = gate
                        f.store.send()
                        guard let request = f.store.conversation.messages.last(where: { $0.author == "Jason" })?.requestId else { throw nativeFailure("Send did not reserve its message") }
                        try await f.wait("physical save entered") { gate.entered }
                        check(f.store.step4LiveRequests == 1 && f.made.allSatisfy { $0.requests.isEmpty }, "one unsent request held at the real persistence seam")
                        if failure == "stopped" { f.store.stop() }
                        if hide { try f.showOther(snapshotAlreadyCaptured: true) }
                        gate.release()
                        try await f.wait("save continuation returned") { f.store.step4SaveReturned(request) }
                        await Task.yield()
                        if failure == "not saved" {
                            check(f.store.storageError?.contains("Synthetic disk failure") == true, "injected physical save failure is observed")
                            check(try Data(contentsOf: f.root.appendingPathComponent("workspace.json")) == retained, "failed physical save retains prior on-disk bytes")
                        }
                        check(!f.store.busy && f.store.step4LiveRequests == 0, "pre-dispatch failure retires its own request")
                        f.expect("unsent input is failed in its own room") { room, _ in
                            let input = room.messages.first { $0.author == "Jason" && $0.requestId == request }
                            return input?.state == "failed" && input?.detail?.contains(failure == "stopped" ? "stopped before dispatch" : "could not be saved") == true
                        }
                        f.expect("unsent reply is cancelled in its own room") { room, _ in
                            let reply = room.messages.first { $0.author == "Claude" && $0.requestId == request }
                            return reply?.state == "cancelled" && reply?.detail?.contains("Not sent") == true
                        }
                        f.expect("unsent draft and attachments return only to their owner") { room, _ in room.draft == originalDraft && room.draftAttachments == originalFiles }
                    }
                }
            }
            await scenario("disconnect without live request", hidden: hidden, ownerIsA: ownerIsA) { f, hide in
                let pending: [(String,String,String)] = [("queued","cancelled","Not dispatched."), ("sending","unconfirmed","Outcome unconfirmed — nothing resent."), ("streaming","unconfirmed","Outcome unconfirmed — nothing resent.")]
                for (state, _, _) in pending {
                    _ = f.store.updateConversation(f.owner) { $0.messages.append(Message(author: "Claude", text: "Synthetic retained " + state, state: state, requestId: "old-" + state)) }
                }
                check(f.store.step4LiveRequests == 0 && !f.store.busy && f.made.allSatisfy { $0.requests.isEmpty }, "unfinished session messages exist with NO live request to rescue ownership")
                if hide { try f.showOther() }
                f.store.disconnect()
                check(!f.store.busy && !f.store.connecting && f.store.step4LiveRequests == 0, "disconnect closes only transient session work")
                for (before, after, detail) in pending {
                    f.expect("disconnect marks session owner's " + before + " message") { room, _ in
                        let value = room.messages.first { $0.requestId == "old-" + before }
                        // Exact detail prevents reopen's generic pending-message cleanup
                        // from making the ordering mutant appear to have passed.
                        return value?.state == after && value?.detail == detail && value?.text == "Synthetic retained " + before
                    }
                }
            }
        }
        let failed = verdicts.filter { !$0.passed }.count
        print("RESULTS_JSON: " + String(decoding: try! JSONEncoder().encode(verdicts), as: UTF8.self))
        print("RoomWiringStep4Tests: \(verdicts.count) checks, \(failed) failures; scope=" + (onlyDisconnect ? "disconnect" : "all"))
        if failed > 0 { exit(1) }
    }
}
#endif
