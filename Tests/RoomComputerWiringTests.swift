import Foundation
import AppKit
import CoreGraphics

// Room-keyed Computer Control, wired (room-owner wiring, piece 3). Two real NativeRooms
// share one real ComputerControlCenter, with the same teammate (Claude) in both rooms.
// Synthetic teammates and a synthetic screen: no real pointer, keyboard or screen is
// touched, and the only shell commands are local echoes.
//
// It drives the rooms only through their command API (connect, send, stop) and reads
// only what the center already published on ef45221, so the same file compiles on
// ef45221. Every check marked [claim] fails there; [guard] checks hold on both.

@MainActor final class WiringTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [String] = []
    var replies: [String] = []
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text)
        let reply = replies.isEmpty ? "Nothing more to do." : replies.removeFirst()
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

/// A synthetic screen whose clicks at a held x coordinate stay on the desktop until the
/// test lets them go, ignoring cancellation the way a real desktop action can't be unsent.
@MainActor final class GatedScreen: ComputerDriving {
    var backendName = "synthetic"
    var lastSyntheticEvent = Date.distantPast
    var started: [String] = [], performed: [String] = []
    var active = 0, maxActive = 0
    var held: Set<Int> = []
    let png: Data
    init() {
        let context = CGContext(data: nil, width: 32, height: 16, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.4, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 32, height: 16))
        png = try! NativeComputerDriver.encode(context.makeImage()!, frame: CGRect(x: 0, y: 0, width: 32, height: 16), backend: "synthetic").png
    }
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget(appName: "TextEdit", bundleID: "com.apple.TextEdit", windowTitle: "Untitled") }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot {
        ComputerScreenshot(png: png, frame: CGRect(x: 0, y: 0, width: 32, height: 16), scale: 1, backend: "synthetic")
    }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] {
        active += 1; maxActive = max(maxActive, active); defer { active -= 1 }
        started.append(request.summary)
        while let x = request.x, held.contains(Int(x)) { try? await Task.sleep(for: .milliseconds(10)) }
        performed.append(request.summary)
        return ["performed": request.summary]
    }
}

/// One conversation: its NativeRoom, Claude's transport there, and what the room emitted.
@MainActor final class WiringRoom {
    let id = UUID()
    var conversationID: String { id.uuidString.lowercased() }
    var events: [[String: Any]] = []
    var transports: [String: WiringTransport] = [:]
    var room: NativeRoom!
    var claude: WiringTransport { transports["claude"]! }
    func settled(_ request: String) -> Bool { events.contains { $0["type"] as? String == "settled" && $0["requestId"] as? String == request } }
    func activity(_ request: String) -> [String] {
        events.filter { $0["type"] as? String == "activity" && $0["requestId"] as? String == request }.compactMap { $0["message"] as? String }
    }
    func send(_ text: String, replies: [String]) async -> String {
        claude.replies = replies
        let request = UUID().uuidString.lowercased()
        await room.dispatch(["action": "send", "requestId": request, "text": text, "targets": ["claude"]])
        return request
    }
    func stop() async { await room.dispatch(["action": "stop"]) }
}

@main struct RoomComputerWiringTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        func wait(_ label: String, seconds: Double = 20, _ predicate: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !predicate() {
                guard Date() < deadline else { throw nativeFailure("Timed out: " + label) }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RoomComputerWiring-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let stage = WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("Staging"))
        let screen = GatedScreen()
        // Jason has been away an hour, so the idle wait is already satisfied.
        let center = ComputerControlCenter(root: root.appendingPathComponent("Computer Control"), driver: screen, live: false, initialIdle: 3600)
        center.update { $0.rules.append(AskFirstRule(id: "wiring-test", title: "Synthetic marker", phrases: ["silk-ask-marker"])) }
        func open(_ side: WiringRoom) async throws {
            side.room = NativeRoom(emit: { [weak side] in side?.events.append($0) }, factory: { [weak side] agent, _ in
                let transport = WiringTransport(); side?.transports[agent] = transport; return transport
            }, trustedStorage: stage.library.appendingPathComponent("Team Workspaces"), trustedSandbox: stage, computer: center)
            await side.room.dispatch(["action": "connect", "conversationID": side.conversationID, "participants": ["claude"]])
            try await wait("room connects") { side.events.contains { $0["type"] as? String == "connection" && $0["state"] as? String == "connected" } }
        }
        let a = WiringRoom(), b = WiringRoom()
        try await open(a); try await open(b)
        let clickA = "Click at (11, 11)", clickB = "Click at (22, 22)"

        // 1. Same teammate, two rooms: Claude in room B queues behind Claude in room A.
        screen.held = [11]
        let a1 = await a.send("Click in A.", replies: [#"<<COMPUTER {"action":"click","x":11,"y":11}>>"#, "A should not continue."])
        try await wait("A's click is on the desktop") { screen.started.contains(clickA) }
        let b1 = await b.send("Click in B.", replies: [#"<<COMPUTER {"action":"click","x":22,"y":22}>>"#, "B clicked."])
        try await wait("B asks for the wheel") { !b.activity(b1).isEmpty }
        try await Task.sleep(for: .milliseconds(600))
        check(!screen.started.contains(clickB) && screen.maxActive == 1, "[claim] Claude in room B queues behind Claude in room A: B's click waits while A's is on the desktop")
        check(b.activity(b1).contains { $0.contains("finish driving in another conversation") }, "[claim] room B is told Claude is driving in another conversation")
        check(center.wheel.agent == "claude" && center.queue == ["claude"], "[claim] the banner shows Claude driving with Claude (room B) next in line, queue \(center.queue)")

        // Stop A while its click is still on the desktop: A's reply ends at once, but A
        // keeps the wheel until the click itself returns (finishAction), then B drives.
        await a.stop()
        try await wait("A's reply stops") { a.settled(a1) }
        try await Task.sleep(for: .milliseconds(400))
        check(!screen.started.contains(clickB), "[claim] stopping A's reply mid-click keeps A's wheel while the click is in flight: B still waits")
        screen.held = []
        try await wait("B drives once A's click returns") { b.settled(b1) }
        let order = screen.performed.filter { [clickA, clickB].contains($0) }
        check(order == [clickA, clickB] && screen.maxActive == 1, "[claim] B's click runs only after A's click returned, never alongside it (order \(order), max \(screen.maxActive))")
        check(b.claude.prompts.count == 2 && b.claude.prompts[1].contains("COMPUTER RESULT") && b.claude.prompts[1].contains(clickB), "[guard] room B's result goes back to Claude in room B")
        check(a.claude.prompts.count == 1, "[guard] nothing continues in room A after its Stop")
        try await wait("wheel released") { center.wheel == .none }
        check(center.wheel == .none && center.queue.isEmpty, "[guard] the wheel is free once both replies ended")

        // 2. B's reply ending doesn't release the wheel or clear the mark Claude has in room A.
        screen.held = [33]
        let a2 = await a.send("Click again in A.", replies: [#"<<COMPUTER {"action":"click","x":33,"y":33}>>"#, "A done."])
        try await wait("A's second click is on the desktop") { screen.started.contains("Click at (33, 33)") }
        let b2 = await b.send("Just talk in B.", replies: ["B only talks."])
        try await wait("B's plain reply ends") { b.settled(b2) }
        check(center.wheel.agent == "claude", "[claim] B's reply ending doesn't release the wheel Claude holds in room A")
        check(center.current["claude"] == "Click at (33, 33)", "[claim] B's reply ending doesn't clear A's mid-action mark")
        screen.held = []
        try await wait("A's reply ends") { a.settled(a2) }
        try await wait("wheel released after A") { center.wheel == .none }

        // 3. Ending room A's reply denies only room A's question.
        let aBefore = a.claude.prompts.count, bBefore = b.claude.prompts.count
        let a3 = await a.send("Run the A marker.", replies: [#"<<COMPUTER {"action":"shell","command":"echo A-RAN silk-ask-marker"}>>"#, "A after."])
        let b3 = await b.send("Run the B marker.", replies: [#"<<COMPUTER {"action":"shell","command":"echo B-RAN silk-ask-marker"}>>"#, "B after."])
        try await wait("both rooms ask Jason") { center.pending.count == 2 }
        check(Set(center.pending.map(\.conversationID)) == [a.conversationID, b.conversationID], "[guard] each question names the conversation that asks")
        await a.stop()
        try await wait("A's reply stops") { a.settled(a3) }
        try await Task.sleep(for: .milliseconds(100))
        check(center.pending.map(\.conversationID) == [b.conversationID], "[claim] ending room A's reply denies only room A's question (\(center.pending.count) left)")
        if let question = center.pending.first(where: { $0.conversationID == b.conversationID }) { center.resolve(question.id, allow: true) }
        try await wait("B's turn ends") { b.settled(b3) }
        // The command's own output (JSON-escaped newline) shows it ran; the request text alone doesn't.
        let bResult = b.claude.prompts.dropFirst(bBefore).dropFirst().first ?? ""
        check(bResult.contains("B-RAN silk-ask-marker\\n") && bResult.contains("\"approvedByJason\":true"), "[claim] Jason's Allow in room B still runs B's command after A's reply ended")
        check(a.claude.prompts.count == aBefore + 1 && !a.claude.prompts.contains { $0.contains("A-RAN silk-ask-marker\\n") }, "[guard] A's command never ran")

        // 4. The banner's Stop ends tasks in every room, not only the on-screen one.
        let a4 = await a.send("Start task A.", replies: [#"<<COMPUTER {"action":"task","state":"start","title":"Task in A"}>>"#, "A task started."])
        let b4 = await b.send("Start task B.", replies: [#"<<COMPUTER {"action":"task","state":"start","title":"Task in B"}>>"#, "B task started."])
        try await wait("both tasks start") { a.settled(a4) && b.settled(b4) }
        check(center.activeTask("claude", a.conversationID)?.title == "Task in A" && center.activeTask("claude", b.conversationID)?.title == "Task in B", "[guard] a task runs in each room")
        let b5Before = b.claude.prompts.count
        let b5 = await b.send("Run another B marker.", replies: [#"<<COMPUTER {"action":"shell","command":"echo B2-RAN silk-ask-marker"}>>"#, "B after Stop."])
        try await wait("B asks again") { center.pending.count == 1 }
        // What the store's handler does with room A on screen: its tasks and its turn stop.
        center.stopHandler = { center.stopTasks(conversationID: a.conversationID); Task { @MainActor in await a.stop() } }
        center.stopDriving()
        let taskA = center.tasks.last { $0.title == "Task in A" }, taskB = center.tasks.last { $0.title == "Task in B" }
        check(taskA?.state == "stopped", "[guard] the banner's Stop ends the on-screen room's task")
        check(taskB?.state == "stopped", "[claim] the banner's Stop ends the task in the other room too (state \(taskB?.state ?? "none"))")
        check(center.pending.isEmpty, "[guard] the banner's Stop denies the question waiting in room B")
        try await wait("B's turn ends after the banner Stop") { b.settled(b5) }
        let b5Result = b.claude.prompts.dropFirst(b5Before).dropFirst().first ?? ""
        check(b5Result.contains("\"denied\":true") && !b5Result.contains("B2-RAN silk-ask-marker\\n"), "[guard] B's denied command never ran")
        check(center.wheel == .none && center.queue.isEmpty, "[guard] nobody holds the wheel after the banner's Stop")

        a.room.close(); b.room.close()
        print("RoomComputerWiringTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
