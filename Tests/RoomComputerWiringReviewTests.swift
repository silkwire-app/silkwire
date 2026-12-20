import Foundation
import AppKit

// Independent host-boundary probes call the real ComputerControlCenter directly;
// the final scenario also uses the real ConversationStore and NativeRoom Stop path.
// Direct probes deliberately omit caller cancellation. All file effects are harmless
// markers under this private checkout's ignored output/, with synthetic providers only.
@MainActor final class ComputerWiringReviewScreen: ComputerDriving {
    var backendName = "synthetic-review"
    var lastSyntheticEvent = Date.distantPast
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget(appName: "TextEdit", bundleID: "com.apple.TextEdit", windowTitle: "Synthetic") }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot { throw nativeFailure("No screen in this probe") }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] { ["performed": "synthetic"] }
}

@MainActor final class ComputerWiringReviewTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var replies: [String] = []
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        let reply = replies.isEmpty ? "Done with synthetic probe." : replies.removeFirst()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(5))
            self?.eventHandler?(.delta(reply)); self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic transport") }
}

@main struct RoomComputerWiringReviewTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS: " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("output/computer-wiring-probes/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        func center(_ label: String) -> ComputerControlCenter {
            let c = ComputerControlCenter(root: root.appendingPathComponent(label), driver: ComputerWiringReviewScreen(), live: false, initialIdle: 3600)
            c.update { $0.rules.append(AskFirstRule(id: "review-approval", title: "Synthetic marker approval", phrases: ["review-ask-marker"])) }
            return c
        }
        func write(_ path: URL) -> ComputerRequest { try! ComputerRequest.validate(["action": "write", "path": path.path, "content": "synthetic marker"]) }
        func waitForApproval(_ c: ComputerControlCenter) async throws -> String {
            for _ in 0..<500 {
                if let id = c.pending.first?.id { return id }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw nativeFailure("Fixture never reached approval")
        }
        func action(_ c: ComputerControlCenter, _ path: URL, _ room: UUID, _ request: String) -> Task<ComputerOutcome, Never> {
            Task { @MainActor in await c.perform(write(path), agent: "claude", conversationID: room.uuidString.lowercased(), requestID: request, projectRoots: [root.path], progress: { _ in }) }
        }
        // Positive control: the exact same guarded write succeeds while its reply is live.
        do {
            let c = center("allow-control"), room = UUID(), request = UUID().uuidString
            let file = root.appendingPathComponent("review-ask-marker-control.txt")
            let task = action(c, file, room, request)
            let id = try await waitForApproval(c)
            check(c.pending.first?.requestID == request, "approval retains request identity")
            c.resolve(id, allow: true)
            let outcome = await task.value
            check(outcome.result["ok"] as? Bool == true && FileManager.default.fileExists(atPath: file.path), "live approved control writes its marker")
            c.runEnded(agent: "claude", conversationID: room.uuidString.lowercased(), requestID: request)
            check(c.runs.current.isEmpty, "completed action cleared its mark")
        }
        // An end while the question is still pending is already handled correctly.
        do {
            let c = center("pending-end"), room = UUID(), request = UUID().uuidString
            let file = root.appendingPathComponent("review-ask-marker-pending.txt")
            let task = action(c, file, room, request)
            let id = try await waitForApproval(c)
            c.runEnded(agent: "claude", conversationID: room.uuidString.lowercased(), requestID: request)
            c.resolve(id, allow: true)
            let outcome = await task.value
            check(outcome.result["ok"] as? Bool == false && !FileManager.default.fileExists(atPath: file.path), "end before Allow refuses the pending write")
            check(c.pending.isEmpty && c.runs.current.isEmpty, "pending end clears question and eventual mark")
        }
        // Allow resumes an async continuation, but the MainActor hasn't run it yet.
        // End the reply synchronously in that gap: no OS action was in flight at Stop.
        for banner in [false, true] {
            let c = center(banner ? "allow-banner" : "allow-end"), room = UUID(), request = UUID().uuidString
            let file = root.appendingPathComponent("review-ask-marker-" + (banner ? "banner" : "end") + ".txt")
            let task = action(c, file, room, request)
            let id = try await waitForApproval(c)
            c.resolve(id, allow: true)
            if banner { c.stopDriving() }
            else { c.runEnded(agent: "claude", conversationID: room.uuidString.lowercased(), requestID: request) }
            check(c.runs.runs.isEmpty && !FileManager.default.fileExists(atPath: file.path), "reply ended before approved continuation resumed (banner=\(banner))")
            let outcome = await task.value
            print("OBSERVED: banner=\(banner), file exists=\(FileManager.default.fileExists(atPath: file.path)), result=\(outcome.result)")
            check(!FileManager.default.fileExists(atPath: file.path), "Allow followed by reply end must not start the write (banner=\(banner))")
            check(outcome.result["ok"] as? Bool == false, "ended approved action reports refused/stopped (banner=\(banner))")
        }
        // NativeRoom sends keyed ends even for replies with no computer action yet.
        // This tests the center's claimed late-action fence, not reachability through NativeRoom.
        do {
            let c = center("end-before-first-action"), room = UUID(), request = UUID().uuidString
            let file = root.appendingPathComponent("late-first-action.txt")
            c.runEnded(agent: "claude", conversationID: room.uuidString.lowercased(), requestID: request)
            let outcome = await c.perform(write(file), agent: "claude", conversationID: room.uuidString.lowercased(), requestID: request, projectRoots: [root.path], progress: { _ in })
            check(!FileManager.default.fileExists(atPath: file.path), "ending a reply before its first computer action prevents late first write")
            check(outcome.result["ok"] as? Bool == false, "late first action cannot revive ended reply")
        }
        // The real room-title hook denies an archived/deleted room without relying on the lock.
        do {
            let c = center("missing-room"), room = UUID(), request = UUID().uuidString
            c.roomTitle = { _ in nil }
            let file = root.appendingPathComponent("review-ask-marker-missing-room.txt")
            let task = action(c, file, room, request)
            let id = try await waitForApproval(c)
            c.resolve(id, allow: true)
            let outcome = await task.value
            check(outcome.result["ok"] as? Bool == false && !FileManager.default.fileExists(atPath: file.path), "wired room-existence hook refuses Allow for missing room")
        }
        // Real store + real NativeRoom, one live room. No replacement Stop hook:
        // this uses ConversationStore's installed handler and its normal send API.
        do {
            let c = center("real-store-stop")
            let library = root.appendingPathComponent("real-store-library")
            try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
            var project = Project(); project.name = "Synthetic review"
            var conversation = Conversation(); conversation.projectID = project.id; conversation.recipient = "claude"
            try JSONEncoder().encode(ConversationWorkspace(activeID: conversation.id, conversations: [conversation], projects: [project])).write(to: library.appendingPathComponent("workspace.json"))
            let stage = WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("Synthetic Staging"))
            var transports: [String: ComputerWiringReviewTransport] = [:]
            let store = ConversationStore(directory: library, transportFactory: { agent, _ in
                let t = ComputerWiringReviewTransport(); transports[agent] = t; return t
            }, workspaceSandbox: stage, computer: c)
            await store.start()
            for _ in 0..<1000 {
                if !store.connecting && agents.allSatisfy({ store.seats[$0]?.state == "connected" }) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard !store.connecting && agents.allSatisfy({ store.seats[$0]?.state == "connected" }) else { throw nativeFailure("Real-store fixture did not connect") }
            let file = root.appendingPathComponent("review-ask-marker-real-store.txt")
            let args: [String: String] = ["action": "write", "path": file.path, "content": "synthetic store marker"]
            let marker = "<<COMPUTER " + String(data: try JSONEncoder().encode(args), encoding: .utf8)! + ">>"
            transports["claude"]?.replies = [marker, "Synthetic result received."]
            store.conversation.draft = "Write the synthetic marker."
            store.send()
            let approval = try await waitForApproval(c)
            c.resolve(approval, allow: true)
            c.stopDriving()
            check(!FileManager.default.fileExists(atPath: file.path), "real-store Stop happens before the marker write")
            for _ in 0..<1000 {
                if !store.busy && c.runs.current.isEmpty { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard !store.busy && c.runs.current.isEmpty else { throw nativeFailure("Real-store Stop did not settle") }
            print("OBSERVED real-store Allow then banner Stop: marker exists=\(FileManager.default.fileExists(atPath: file.path))")
            check(!FileManager.default.fileExists(atPath: file.path), "real-store Allow then banner Stop never starts the approved write")
        }
        print("RoomComputerWiringReviewTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
