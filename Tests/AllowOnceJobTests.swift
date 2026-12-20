import Foundation
import AppKit

// Allow once: the approved step runs exactly once, and the same job keeps going without
// another Let them drive click (allow-once-1, on Candidate 4 10913c8).
//
// Before: Allow once re-invited the driver only when the approved step itself was a screen
// step. Approving anything else (a file write, a shell command) left Jason's press counted
// as taking the wheel, so the job's next screen step sat paused until he also pressed
// Let them drive. And the invitation Allow made passed to whoever was next in line, so a
// job in another room could drive on a go-ahead Jason gave someone else.
//
// Part A drives one ComputerControlCenter with a fake clock, a fake OS idle count and a
// synthetic screen. Part B uses a real ConversationStore with two real rooms working at
// once (background rooms on), the same teammate in both, waiting on identical steps,
// and switches rooms. Every file is written under this test's own temporary folder; the
// only "approved" effect is that write. No real pointer, keyboard, screen or provider.

@MainActor final class AllowOnceScreen: ComputerDriving {
    var backendName = "synthetic"
    var lastSyntheticEvent = Date.distantPast
    var clock: () -> Date = Date.init
    var target = ComputerTarget(appName: "TextEdit", bundleID: "com.apple.TextEdit", windowTitle: "Untitled")
    var performed: [String] = []
    func target(for request: ComputerRequest) -> ComputerTarget { target }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot {
        ComputerScreenshot(png: Data([0x89, 0x50, 0x4e, 0x47]), frame: CGRect(x: 0, y: 0, width: 4, height: 4), scale: 1, backend: "synthetic")
    }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] {
        guard shouldContinue() else { return ["interrupted": true, "performed": "nothing"] }
        lastSyntheticEvent = clock()
        try await Task.sleep(for: .milliseconds(5))
        performed.append(request.summary)
        return ["performed": request.summary]
    }
}

/// Part B's teammate: replies from a per-room script, one per send (the first message and
/// each host result), and records every prompt it was sent.
@MainActor final class AllowOnceTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    let agent: String, roomID: String
    var replies: [String] = []
    var prompts: [String] = []
    var closed = false
    init(agent: String, roomID: String) { self.agent = agent; self.roomID = roomID }
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        identity = saved ?? ProviderIdentity(id: "synthetic-allow-once-" + UUID().uuidString.prefix(8), started: false); return identity!
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text)
        let reply = replies.isEmpty ? "Nothing more to do." : replies.removeFirst()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(5))
            self?.eventHandler?(.delta(reply)); self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: "Synthetic Stop")) }
    func stopPrevious() async throws {}
    func close() { closed = true }
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic transport") }
}

@main struct AllowOnceJobTests {
    @MainActor static func main() async {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        var failures = 0, checks = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL: " + label) }
        }
        func wait(_ seconds: Double, _ predicate: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while !predicate() {
                if Date() > deadline { return false }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return true
        }
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("AllowOnceJob-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let probeRule = AskFirstRule(id: "allow-once-probe", title: "Allow-once probe", phrases: ["allow-once-probe"])
        func request(_ json: String) -> ComputerRequest { try! ComputerRequest.parse("<<COMPUTER " + json + ">>")! }
        let takeover = "You took the wheel"
        let messages = ComputerTarget(appName: "Messages", bundleID: "com.apple.MobileSMS", windowTitle: "Messages", bundlePath: "/System/Applications/Messages.app")
        let textEdit = ComputerTarget(appName: "TextEdit", bundleID: "com.apple.TextEdit", windowTitle: "Untitled")

        // MARK: Part A: one center, a fake clock

        @MainActor final class World {
            var now = Date()
            var lastHardware = Date().addingTimeInterval(-3600)
            let screen = AllowOnceScreen()
            var center: ComputerControlCenter!
        }
        func world(_ name: String) -> World {
            let w = World()
            w.center = ComputerControlCenter(root: base.appendingPathComponent(name), driver: w.screen, live: false, initialIdle: 3600,
                                             systemIdle: { [unowned w] in max(0, w.now.timeIntervalSince(max(w.lastHardware, w.screen.lastSyntheticEvent))) })
            w.center.clock = { [unowned w] in w.now }
            w.screen.clock = { [unowned w] in w.now }
            w.center.update { $0.rules.append(probeRule) }
            return w
        }
        func jason(_ w: World, after seconds: Double, pointer: Double? = nil, monitored: Bool = true) {
            w.now = w.now.addingTimeInterval(seconds); w.lastHardware = w.now
            if monitored { w.center.humanInput(pointerDelta: pointer) }
        }
        /// Reaching for the button, mouse-down (seen), mouse-up 0.4 s later (not seen): the press.
        func press(_ w: World, allow: Bool, id: String? = nil) {
            jason(w, after: 1, pointer: 40); jason(w, after: 0.3); jason(w, after: 0.4, monitored: false)
            if let id = id ?? w.center.pending.first?.id { w.center.resolve(id, allow: allow) }
        }
        /// One step of one job: `room` and `job` name the reply, as NativeRoom passes them.
        func step(_ w: World, _ json: String, agent: String = "claude", room: String, job: String) -> Task<ComputerOutcome, Never> {
            let r = request(json)
            return Task { @MainActor in await w.center.perform(r, agent: agent, conversationID: room, requestID: job, projectRoots: [], progress: { _ in }) }
        }
        func approvedWrites(_ w: World, room: String) -> Int { w.center.recent.filter { $0.conversationID == room && $0.action == "write" && $0.outcome == "approved" }.count }
        /// No Allow-once go-ahead is open. Read by reflection so this file also compiles on
        /// Candidate 4 as delivered (no `granted` there: nothing to be open).
        func noGoAhead(_ w: World) -> Bool {
            guard let value = Mirror(reflecting: w.center.desk.arbiter).children.first(where: { $0.label == "granted" })?.value else { return true }
            return String(describing: value) == "nil"
        }
        func driving(_ w: World, _ agent: String) -> Bool { if case .driving(agent) = w.center.wheel { return true }; return false }

        // A1. Allow once on a step that needs no screen (a write) mid-job: it runs once, and
        //     the same job's next screen step goes ahead without Let them drive.
        do {
            let w = world("a1"), room = UUID().uuidString.lowercased(), job = "job-a1"
            let file = base.appendingPathComponent("a1/allow-once-probe.txt").path
            let first = await step(w, #"{"action":"screenshot"}"#, room: room, job: job).value.result
            check(first["ok"] as? Bool == true && driving(w, "claude"), "A1: the job drives while Jason is away")
            let write = step(w, #"{"action":"write","path":"\#(file)","content":"approved once"}"#, room: room, job: job)
            check(await wait(5) { !w.center.pending.isEmpty }, "A1: the write asks first (the ask-first list is unchanged)")
            press(w, allow: true)
            let written = await write.value.result
            check(written["approvedByJason"] as? Bool == true && (try? String(contentsOfFile: file, encoding: .utf8)) == "approved once", "A1: the approved write runs")
            check(approvedWrites(w, room: room) == 1, "A1: exactly once")
            w.now = w.now.addingTimeInterval(0.2)
            let click = step(w, #"{"action":"click","x":40,"y":40}"#, room: room, job: job)
            let clicked = await wait(2) { w.screen.performed.contains("Click at (40, 40)") }
            check(clicked, "A1: the same job's next screen step runs with no Let them drive click")
            check(w.center.notice?.contains(takeover) != true, "A1: Allow once is not read as Jason taking the wheel")
            if !clicked { w.center.runEnded(agent: "claude", conversationID: room, requestID: job) }
            _ = await click.value
            w.center.runEnded(agent: "claude", conversationID: room, requestID: job)
            check(noGoAhead(w) && w.center.wheel == .none, "A1: the go-ahead ends with the job")
        }

        // A2. A real takeover after Allow once is respected: the next screen step waits.
        do {
            let w = world("a2"), room = UUID().uuidString.lowercased(), job = "job-a2"
            let file = base.appendingPathComponent("a2/allow-once-probe.txt").path
            _ = await step(w, #"{"action":"screenshot"}"#, room: room, job: job).value
            let write = step(w, #"{"action":"write","path":"\#(file)","content":"x"}"#, room: room, job: job)
            _ = await wait(5) { !w.center.pending.isEmpty }
            press(w, allow: true)
            _ = await write.value
            jason(w, after: 2)                       // a key, 2 s after Allow: Jason takes over
            let click = step(w, #"{"action":"click","x":41,"y":41}"#, room: room, job: job)
            let ranEarly = await wait(1) { w.screen.performed.contains("Click at (41, 41)") }
            check(!ranEarly, "A2: after Jason takes over, the job's next screen step waits for him")
            if case .paused = w.center.wheel { check(true, "A2: the job shows as paused, not driving") } else { check(false, "A2: the job shows as paused, not driving") }
            w.center.letThemDrive()
            check(await wait(2) { w.screen.performed.contains("Click at (41, 41)") }, "A2: Let them drive still resumes it")
            _ = await click.value
            w.center.runEnded(agent: "claude", conversationID: room, requestID: job)
        }

        // A3. A job Jason had already taken the wheel from asks; Allow once runs that step
        //     only and does not hand the wheel back.
        do {
            let w = world("a3"), room = UUID().uuidString.lowercased(), job = "job-a3"
            let file = base.appendingPathComponent("a3/allow-once-probe.txt").path
            _ = await step(w, #"{"action":"screenshot"}"#, room: room, job: job).value
            jason(w, after: 1)                       // Jason takes over
            let write = step(w, #"{"action":"write","path":"\#(file)","content":"x"}"#, room: room, job: job)
            _ = await wait(5) { !w.center.pending.isEmpty }
            press(w, allow: true)
            let written = await write.value.result
            check(written["approvedByJason"] as? Bool == true && approvedWrites(w, room: room) == 1, "A3: the approved step runs once")
            check(noGoAhead(w), "A3: no go-ahead after an explicit takeover")
            let click = step(w, #"{"action":"click","x":42,"y":42}"#, room: room, job: job)
            check(!(await wait(1) { w.screen.performed.contains("Click at (42, 42)") }), "A3: its next screen step still waits for Jason")
            w.center.runEnded(agent: "claude", conversationID: room, requestID: job)
            let stopped = await click.value.result
            check(stopped["ok"] as? Bool == false && !w.screen.performed.contains("Click at (42, 42)"), "A3: and never runs once the job ends")
        }

        // A4. Once means once: the same step again asks again; Deny runs nothing and the
        //     denied job gets no go-ahead to drive.
        do {
            let w = world("a4"), room = UUID().uuidString.lowercased(), job = "job-a4"
            let file = base.appendingPathComponent("a4/allow-once-probe.txt").path
            let json = #"{"action":"write","path":"\#(file)","content":"same step"}"#
            let one = step(w, json, room: room, job: job)
            _ = await wait(5) { !w.center.pending.isEmpty }
            press(w, allow: true)
            _ = await one.value
            try? FileManager.default.removeItem(atPath: file)
            let again = step(w, json, room: room, job: job)
            check(await wait(5) { !w.center.pending.isEmpty }, "A4: the identical step asks again (Allow once is not Allow always)")
            press(w, allow: false)
            let denied = await again.value.result
            check(denied["denied"] as? Bool == true && !FileManager.default.fileExists(atPath: file) && approvedWrites(w, room: room) == 1, "A4: Deny runs nothing; the approved write ran exactly once")
            check(noGoAhead(w) && !w.center.desk.arbiter.invited, "A4: Deny leaves no go-ahead")
            let click = step(w, #"{"action":"click","x":43,"y":43}"#, room: room, job: job)
            check(!(await wait(1) { w.screen.performed.contains("Click at (43, 43)") }), "A4: the denied job does not drive on afterwards without Jason")
            w.center.runEnded(agent: "claude", conversationID: room, requestID: job)
            _ = await click.value
        }

        // A5. Stop while asking: nothing runs, the job never starts again, no go-ahead remains.
        do {
            let w = world("a5"), room = UUID().uuidString.lowercased(), job = "job-a5"
            let file = base.appendingPathComponent("a5/allow-once-probe.txt").path
            let write = step(w, #"{"action":"write","path":"\#(file)","content":"x"}"#, room: room, job: job)
            _ = await wait(5) { !w.center.pending.isEmpty }
            let id = w.center.pending.first!.id
            w.center.stopDriving()
            let stopped = await write.value.result
            w.center.resolve(id, allow: true)        // a late Allow on the stopped question
            check(stopped["ok"] as? Bool == false && !FileManager.default.fileExists(atPath: file), "A5: Stop runs nothing")
            let late = await step(w, #"{"action":"screenshot"}"#, room: room, job: job).value.result
            check(late["ok"] as? Bool == false && (late["error"] as? String)?.contains("already ended") == true, "A5: the stopped job never starts again")
            check(noGoAhead(w) && w.center.wheel == .none && w.center.pending.isEmpty, "A5: a late Allow on a stopped question grants nothing")
        }

        // A6. Two rooms waiting on identical screen steps (the same teammate). Allow once for
        //     room A: only A's step runs, once. When A's job ends and room B's job gets the
        //     wheel, B does not drive on A's go-ahead; its identical step still asks.
        do {
            let w = world("a6"), roomA = UUID().uuidString.lowercased(), roomB = UUID().uuidString.lowercased()
            w.screen.target = messages
            let a = step(w, #"{"action":"click","x":50,"y":50}"#, room: roomA, job: "job-a6-a")
            _ = await wait(5) { !w.center.pending.isEmpty }
            let b = step(w, #"{"action":"click","x":50,"y":50}"#, room: roomB, job: "job-a6-b")
            _ = await wait(5) { w.center.line.contains { $0.room.uuidString.lowercased() == roomB } }
            check(w.center.pending.count == 1 && w.center.pending[0].conversationID == roomA, "A6: room A asks; room B's identical step waits its turn for the wheel")
            press(w, allow: true, id: w.center.pending[0].id)
            let ranA = await a.value.result
            check(ranA["approvedByJason"] as? Bool == true && w.screen.performed == ["Click at (50, 50)"], "A6: only room A's approved step runs, once")
            w.center.runEnded(agent: "claude", conversationID: roomA, requestID: "job-a6-a")
            w.now = w.now.addingTimeInterval(0.3)
            _ = await wait(0.5) { false }
            let bDriving: Bool = { if case .driving(let d) = w.center.roomWheel { return d.room.uuidString.lowercased() == roomB }; return false }()
            check(!bDriving && w.center.pending.isEmpty, "A6: room B's job does not drive on room A's go-ahead")
            check(w.screen.performed.count == 1, "A6: room B ran nothing")
            w.now = w.now.addingTimeInterval(25)    // Jason goes idle
            check(await wait(3) { w.center.pending.contains { $0.conversationID == roomB } }, "A6: once Jason is idle, room B's identical step still asks")
            press(w, allow: false, id: w.center.pending.first { $0.conversationID == roomB }?.id)
            let deniedB = await b.value.result
            check(deniedB["denied"] as? Bool == true && w.screen.performed.count == 1, "A6: denied, room B's step never runs")
            w.center.runEnded(agent: "claude", conversationID: roomB, requestID: "job-a6-b")
        }

        // A7. Allow once on a screen step still works exactly as before.
        do {
            let w = world("a7"), room = UUID().uuidString.lowercased(), job = "job-a7"
            w.screen.target = messages
            let a = step(w, #"{"action":"click","x":60,"y":60}"#, room: room, job: job)
            _ = await wait(5) { !w.center.pending.isEmpty }
            press(w, allow: true)
            let r = await a.value.result
            check(r["approvedByJason"] as? Bool == true && r["interrupted"] == nil && w.center.notice?.contains(takeover) != true, "A7: an approved screen step runs without Let them drive")
            w.screen.target = textEdit
            let next = step(w, #"{"action":"click","x":61,"y":61}"#, room: room, job: job)
            check(await wait(2) { w.screen.performed.contains("Click at (61, 61)") }, "A7: and the job keeps driving after it")
            _ = await next.value
            w.center.runEnded(agent: "claude", conversationID: room, requestID: job)
        }

        // MARK: Part B: a real store, two rooms working at once, switching rooms

        do {
            let root = base.appendingPathComponent("store")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let file = base.appendingPathComponent("store-files/allow-once-probe.txt").path
            let marker = #"<<COMPUTER {"action":"write","path":"\#(file)","content":"identical step"}>>"#
            var project = Project(); project.name = "Synthetic Allow once"; project.participants = ["claude"]
            func room(_ title: String) -> Conversation {
                var value = Conversation(); value.title = title; value.projectID = project.id; value.recipient = "claude"; value.focusedAgent = "claude"
                value.messages = [Message(author: "Jason", text: title + " earlier line.", state: "sent")]
                return value
            }
            let rooms = [room("Room A"), room("Room B")]
            let a = rooms[0].id, b = rooms[1].id
            var workspace = ConversationWorkspace(activeID: a, conversations: rooms, projects: [project]); workspace.environment = "staging"
            try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
            let environment = WorkspaceEnvironment(staging: true, library: root)
            let w = World()
            w.center = ComputerControlCenter(root: root.appendingPathComponent("Computer Control"), driver: w.screen, live: false, initialIdle: 3600,
                                             systemIdle: { [unowned w] in max(0, w.now.timeIntervalSince(max(w.lastHardware, w.screen.lastSyntheticEvent))) })
            w.center.clock = { [unowned w] in w.now }
            w.screen.clock = { [unowned w] in w.now }
            w.center.update { $0.rules.append(probeRule) }
            final class Box { var made: [AllowOnceTransport] = [] }
            let box = Box()
            let store = ConversationStore(directory: root, transportFactory: { agent, roomID in
                let t = AllowOnceTransport(agent: agent, roomID: roomID); box.made.append(t); return t
            }, environment: environment, workspaceSandbox: environment, computer: w.center)
            store.completionHandler = { _ in }; store.builderCompletionHandler = {}
            guard store.storageError == nil else { throw nativeFailure(store.storageError!) }
            store.setBackgroundRoom(true)
            func key(_ id: UUID) -> String { id.uuidString.lowercased() }
            func transport(_ id: UUID) -> AllowOnceTransport? { box.made.last { $0.roomID == key(id) && $0.agent == "claude" && !$0.closed } }
            func open(_ id: UUID) async throws {
                if store.conversation.id != id { guard store.selectConversation(id) else { throw nativeFailure("could not open room: " + store.status) } }
                if store.openRoomState.needsConnection { store.connect() }
                guard await wait(10, { !store.connecting && !store.openRoomState.needsConnection && transport(id) != nil }) else { throw nativeFailure("room never connected") }
                _ = await wait(0.3) { false }
            }
            func send(_ text: String, in id: UUID, replies: [String]) async throws {
                transport(id)?.replies = replies
                if id == store.conversation.id { store.conversation.draft = text } else { store.setDraft(text, for: id) }
                guard await wait(10, { store.columnState(id)?.canSend == true }) else { throw nativeFailure("cannot send") }
                store.send(in: id)
            }
            func pending(_ id: UUID) -> [ComputerApproval] { w.center.pending.filter { $0.conversationID == key(id) } }
            func writes(_ id: UUID, _ outcome: String) -> Int { w.center.recent.filter { $0.conversationID == key(id) && $0.action == "write" && $0.outcome == outcome }.count }
            func results(_ id: UUID) -> Int { transport(id)?.prompts.filter { $0.contains("COMPUTER RESULT") }.count ?? 0 }
            /// Replying: the room's own state when shown, or a reply still streaming in its saved transcript when out of sight.
            func busy(_ id: UUID) -> Bool {
                store.columnState(id)?.busy == true || (store.savedConversation(id)?.messages.contains { $0.author != "Jason" && ($0.state == "streaming" || $0.state == "queued") } ?? false)
            }

            // Both rooms' Claude ask for the identical write at once.
            try await open(a)
            try await send("Write the probe.", in: a, replies: [marker, marker, "Done in A."])
            check(await wait(10) { pending(a).count == 1 }, "B: room A's Claude asks first")
            try await open(b)
            check(busy(a), "B: room A keeps working out of sight")
            try await send("Write the probe.", in: b, replies: [marker, "Done in B."])
            check(await wait(10) { pending(b).count == 1 }, "B: room B's Claude asks for the identical step")
            check(w.center.pending.count == 2 && pending(a)[0].summary == pending(b)[0].summary, "B: two rooms wait on identical steps")

            // Jason, in room B, approves room A's question and switches to room A.
            press(w, allow: true, id: pending(a)[0].id)
            jason(w, after: 1.5, pointer: 30)
            try await open(a)
            check(await wait(10) { writes(a, "approved") == 1 && results(a) == 1 }, "B: only the approved job resumes: room A's write runs and its result goes back to room A")
            check(await wait(10) { pending(a).count == 1 }, "B: room A's later identical step still asks")
            check(writes(b, "approved") == 0 && writes(b, "done") == 0 && results(b) == 0 && pending(b).count == 1, "B: room B's identical step did not run; its question still waits")
            jason(w, after: 1.5, pointer: 30)
            try await open(b)
            try await open(a)
            _ = await wait(0.5) { false }
            check(writes(a, "approved") == 1 && results(a) == 1, "B: switching rooms back and forth resumes nothing again: still exactly once")

            // Deny room A's second ask: the step never runs and the job does not restart.
            press(w, allow: false, id: pending(a).first?.id)
            check(await wait(10) { !busy(a) }, "B: room A's reply finishes after Deny")
            let promptsA = transport(a)?.prompts.count ?? 0
            check(writes(a, "approved") == 1 && writes(a, "denied") == 1, "B: the denied step never ran")
            jason(w, after: 1.5, pointer: 30)
            try await open(b); try await open(a)
            _ = await wait(0.5) { false }
            check((transport(a)?.prompts.count ?? 0) == promptsA && pending(a).isEmpty && !busy(a), "B: the denied job does not restart when Jason comes back to its room")

            // Stop room B while it asks: nothing runs, and nothing restarts on return.
            try await open(b)
            store.stop(in: b)
            check(await wait(10) { pending(b).isEmpty && !busy(b) }, "B: Stop ends room B's question and reply")
            let promptsB = transport(b)?.prompts.count ?? 0
            w.center.resolve(UUID().uuidString, allow: true)
            jason(w, after: 1.5, pointer: 30)
            try await open(a); try await open(b)
            _ = await wait(0.5) { false }
            check(writes(b, "approved") == 0 && writes(b, "done") == 0 && results(b) == 0, "B: room B's stopped step never ran")
            check((transport(b)?.prompts.count ?? 0) == promptsB && pending(b).isEmpty && !busy(b), "B: the stopped job does not restart when Jason comes back to its room")
            check(noGoAhead(w), "B: no go-ahead outlives the jobs")
            store.completionHandler = nil; store.shutdown(); _ = await store.saveDurably()
        } catch {
            failures += 1; print("FAIL: Part B fixture: \(error.localizedDescription)")
        }

        print("AllowOnceJobTests: \(checks) checks, \(failures) failures; synthetic clock, screen and teammates only")
        exit(failures == 0 ? 0 : 1)
    }
}
