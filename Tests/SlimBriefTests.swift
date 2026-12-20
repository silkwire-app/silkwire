import Foundation
import AppKit
import CoreGraphics

// focused-update-1, part 2: the slim briefing. Through the real store, NativeRoom and
// ComputerControlCenter, with a scripted teammate and a synthetic screen. Nothing reaches a
// provider or Jason's Mac. Only APIs that exist on ffecc9c are used, so the base run fails
// on behaviour.

@MainActor final class SlimTeammate: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var deliversCapabilities: Bool { true }
    var connects = 0
    /// Every dispatch: the prompt text and the capability snapshot it came with.
    var sent: [(text: String, capabilities: String)] = []
    /// Each reply may read the prompt it answers; `before` runs just before it is sent back.
    var script: [(String) -> String] = []
    var before: [Int: () -> Void] = [:]
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        connects += 1
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        sent.append((text, capabilities))
        let index = sent.count - 1
        let reply = script.isEmpty ? "Nothing more to add." : script.removeFirst()(text)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(5))
            self?.before.removeValue(forKey: index)?()
            self?.eventHandler?(.delta(reply)); self?.eventHandler?(.finished(status: "completed", message: nil))
        }
    }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic transport") }
}

@MainActor final class SlimScreen: ComputerDriving {
    var backendName = "synthetic"
    var lastSyntheticEvent = Date.distantPast
    var screenshots = 0
    let png: Data
    init() {
        let context = CGContext(data: nil, width: 32, height: 16, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.4, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 32, height: 16))
        png = try! NativeComputerDriver.encode(context.makeImage()!, frame: CGRect(x: 0, y: 0, width: 32, height: 16), backend: "synthetic").png
    }
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget(appName: "TextEdit", bundleID: "com.apple.TextEdit", windowTitle: "Untitled") }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot {
        screenshots += 1
        return ComputerScreenshot(png: png, frame: CGRect(x: 0, y: 0, width: 32, height: 16), scale: 1, backend: "synthetic")
    }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] { ["performed": request.summary] }
}

@main struct SlimBriefTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        var failures = 0
        func check(_ ok: Bool, _ label: String) { print((ok ? "PASS " : "FAIL ") + label); if !ok { failures += 1 } }
        func wait(_ label: String, seconds: Double = 30, _ predicate: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !predicate() {
                guard Date() < deadline else { throw nativeFailure("Timed out: " + label) }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("SlimBrief-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let stage = WorkspaceEnvironment(staging: true, library: root.appendingPathComponent("Staging"))
        let library = root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        AgentBriefing.folderOverride = root.appendingPathComponent("About You")
        var project = Project(); project.name = "Synthetic slim brief"; project.participants = ["claude"]
        project.brief = "Synthetic Project brief: keep replies short."
        var conversation = Conversation(); conversation.projectID = project.id; conversation.recipient = "claude"
        try JSONEncoder().encode(ConversationWorkspace(activeID: conversation.id, conversations: [conversation], projects: [project])).write(to: library.appendingPathComponent("workspace.json"))
        let screen = SlimScreen()
        let center = ComputerControlCenter(root: root.appendingPathComponent("Computer Control"), driver: screen, live: false, initialIdle: 3600)
        let claude = SlimTeammate()
        let store = ConversationStore(directory: library, transportFactory: { _, _ in claude }, workspaceSandbox: stage, computer: center)
        guard store.storageError == nil else { print("FAIL: library"); exit(1) }
        guard case .saved = store.saveLibraryPage(id: UUID(), section: LibrarySection.shared.rawValue, title: "Decisions", body: "Decision: the synthetic dock stays TEAL.", baseRevision: nil) else { print("FAIL: fixture page"); exit(1) }
        await store.start()
        try await wait("connection") { !store.connecting && store.seats["claude"]?.state == "connected" }
        func send(_ text: String) {
            store.conversation.recipient = "claude"; store.conversation.draft = text; store.send()
        }
        func jasonMessages() -> Int { store.conversation.messages.filter { $0.author == "Jason" }.count }
        let manualText = "Silkwire operates the user's Mac for you under the user’s account"

        // 1. A plain turn: what is always sent in full, and the tools as one line each.
        claude.script = [{ _ in "Hello." }]
        send("Quick hello.")
        try await wait("plain turn") { !store.busy }
        let first = claude.sent.first
        let caps = first?.capabilities ?? "", prompt = first?.text ?? ""
        check(caps.contains("PERMISSIONS NOW") && caps.contains("COMPUTER CONTROL (Silkwire Staging; the user authorized this for you): on."), "current permissions are sent in full")
        check(caps.contains("ASK FIRST") && caps.contains(UserIdentity.possessive() + " list"), "the user's ask-first list is sent in full")
        check(prompt.contains("Always ask the user first") && prompt.contains("How we talk"), "the house rules are sent in full")
        // First-day tidy: with one teammate in the room there is nobody else to ask, so the
        // teammate-asking rules stay out (rooms with two or more teammates still get them).
        check(prompt.contains("ASK_JASON") && !prompt.contains("ASK_TEAMMATE"), "reply order and room rules are sent in full (no teammate-asking rules with one teammate)")
        check(prompt.contains("the synthetic dock stays TEAL"), "the relevant decisions are sent in full")
        check(caps.contains("TOOLS (one line each)") && caps.contains("\n- computer: ") && caps.contains("\n- alexandria: "), "each tool gets a one-line description")
        check(!caps.contains(manualText) && !caps.contains("Silkwire operates the user's Mac for you"), "the computer manual is not sent until it is asked for")
        check(caps.contains("\"action\":\"manual\""), "the brief says how to fetch a manual")

        // 2. Fetch the computer manual, then use the tool, in the same task.
        let jasonBefore = jasonMessages(), shotsBefore = screen.screenshots, sentBefore = claude.sent.count
        claude.script = [
            { _ in #"<<READ_PROJECT {"action":"manual","tool":"computer"}>>"# },
            { _ in #"<<COMPUTER {"action":"screenshot","reason":"Look at the screen"}>>"# },
            { _ in "I looked at your screen." },
        ]
        send("Take a look at my screen, please.")
        try await wait("manual then use") { !store.busy }
        let task = Array(claude.sent.dropFirst(sentBefore))
        check(task.count == 3, "the manual fetch, the tool use and the answer are one turn of three dispatches (got \(task.count))")
        check(task.count > 1 && task[1].text.contains("\"manual\"") && task[1].text.contains("Silkwire operates the user's Mac") && task[1].text.contains("\"ok\":true"), "the manual comes back as the request's result")
        check(task.count > 1 && task[1].capabilities.contains(manualText), "after the fetch, the turn's snapshot carries that manual")
        check(screen.screenshots == shotsBefore + 1 && center.recent.first?.outcome == "done", "the tool is then used in the same task")
        check(task.count > 2 && task[2].text.contains("COMPUTER RESULT") && task[2].capabilities.contains(manualText), "the computer result comes back with the computer manual attached")
        check(jasonMessages() == jasonBefore + 1 && store.conversation.messages.last?.text == "I looked at your screen.", "no new message from Jason was needed")

        // 3. The same, with computer control revoked between the fetch and the use.
        let shotsAtRevoke = screen.screenshots, sentAtRevoke = claude.sent.count
        claude.script = [
            { _ in #"<<READ_PROJECT {"action":"manual","tool":"computer"}>>"# },
            { _ in #"<<COMPUTER {"action":"screenshot","reason":"Look again"}>>"# },
            { _ in "Computer control is off, so I didn't look." },
        ]
        // Jason switches it off while the manual is on its way back, before the teammate acts.
        claude.before[sentAtRevoke + 1] = { center.update { $0.enabledAgents["claude"] = false } }
        send("Look again, please.")
        try await wait("revoked use") { !store.busy }
        let revoked = Array(claude.sent.dropFirst(sentAtRevoke))
        check(revoked.count == 3, "the revoked task still runs as one turn (got \(revoked.count))")
        check(screen.screenshots == shotsAtRevoke, "the use after the revoke is refused: nothing was captured")
        check(center.recent.first?.outcome == "refused", "the audit log records the refusal")
        check(revoked.count > 2 && revoked[2].text.contains("turned off computer control"), "the teammate is told it was refused")
        check(revoked.count > 2 && revoked[2].capabilities.contains("Control of " + UserIdentity.possessive() + " Mac: off") && revoked[2].capabilities.contains("CHANGED SINCE YOUR LAST TURN"), "the next snapshot says computer control is off, and that it changed")

        // 4. A permission change reaches the already-open session on its very next turn.
        center.update { $0.enabledAgents["claude"] = true }
        let sentAtChange = claude.sent.count
        claude.script = [{ _ in "Okay." }]
        send("Thanks.")
        try await wait("next turn") { !store.busy }
        let next = claude.sent.dropFirst(sentAtChange).first?.capabilities ?? ""
        check(next.contains("CHANGED SINCE YOUR LAST TURN") && next.contains("COMPUTER CONTROL (Silkwire Staging; the user authorized this for you): on."), "the live session's next turn names the change (computer control back on)")
        check(claude.connects == 1, "the session was never reconnected to learn it (connects: \(claude.connects))")

        // 5. A read result comes back with its tool's manual.
        let sentAtRead = claude.sent.count
        claude.script = [{ _ in #"<<READ_PROJECT {"action":"alexandria_search","query":"dock"}>>"# }, { _ in "Found it." }]
        send("What did we decide about the dock?")
        try await wait("read turn") { !store.busy }
        let read = Array(claude.sent.dropFirst(sentAtRead))
        check(read.count == 2 && read[1].capabilities.contains(AlexandriaReader.capabilities), "an Alexandria read result comes back with the Alexandria manual")
        check(read.first.map { !$0.capabilities.contains(AlexandriaReader.capabilities) } == true, "before the read, that manual wasn't sent")

        store.shutdown()
        print(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
