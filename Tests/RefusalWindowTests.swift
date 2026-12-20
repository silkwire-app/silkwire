import AppKit
import SwiftUI

@MainActor private final class RefusalTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var calls = 0, last = ""
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let id = saved ?? ProviderIdentity(id: UUID().uuidString, started: false)
        identity = id
        return id
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { calls += 1; last = text }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic") }
}

/// No device, system privacy change, external site or live provider is involved.
/// Only the one fixed local printf command below may reach the shell.
@MainActor private final class FixtureComputer: ComputerHost {
    let root: URL
    let command: String
    var enabled = true
    var log: String?
    var reads = 0
    init(_ root: URL, command: String) { self.root = root; self.command = command }
    func capabilities(for agent: String, conversationID: String) -> String { enabled ? "Computer Control enabled" : "" }
    func runEnded(agent: String, conversationID: String, requestID: String) {}
    func perform(_ request: ComputerRequest, agent: String, conversationID: String, requestID: String, projectRoots: [String], progress: @escaping (String) -> Void) async -> ComputerOutcome {
        guard enabled else { return ComputerOutcome(result: ["ok":false,"error":"Computer control is off"], image: nil) }
        if request.action == .read {
            reads += 1
            let error = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
            return ComputerOutcome(result: ["ok":false,"error":BlockReason.denied(error) ? BlockReason.mac.sentence : "unknown"], image: nil)
        }
        if request.action == .shell, request.command == command, request.cwd == root.path {
            var result = (try? await HostLane.shell(request, logDirectory: root.appendingPathComponent("Shell"))) ?? [:]
            log = result["fullOutput"] as? String
            result["ok"] = true
            return ComputerOutcome(result: result, image: nil)
        }
        return ComputerOutcome(result: ["ok":false,"denied":true,"error":"User declined ask-first item"], image: nil)
    }
}

@main @MainActor struct RefusalWindowTests {
    static var checks = 0, failures = 0
    static func check(_ value: Bool, _ label: String) {
        checks += 1
        if !value { failures += 1 }
        print((value ? "PASS " : "FAIL ") + label)
    }
    static func wait(_ label: String, _ ready: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(20)
        while !ready() {
            guard Date() < deadline else { throw nativeFailure("Timeout " + label) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    static func main() async throws {
        setbuf(stdout, nil)
        guard AgentTestOffscreen.install() else { throw nativeFailure("Offscreen rules required") }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let root = TestIsolation.place(.temporary).appendingPathComponent("recovery")
        let repo = root.appendingPathComponent("Sources/Fixture")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let copies = repo.appendingPathComponent("handoffs/review")
        try FileManager.default.createDirectory(at: copies, withIntermediateDirectories: true)
        try Data("shared".utf8).write(to: copies.appendingPathComponent("RECEIPT.md"))
        try Data("Fixture\n".utf8).write(to: repo.appendingPathComponent("README.md"))
        for arguments in [["init"], ["add", "."], ["-c", "user.name=Fixture", "-c", "user.email=test@example.org", "commit", "-m", "Fixture"]] {
            let result = try await NativeProcess.run(executable: "/usr/bin/git", arguments: arguments, directory: repo, environment: ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"])
            guard result.exitCode == 0 else { throw nativeFailure("Fixture repository") }
        }
        let grant = ProjectFolder(name: "Design Assets", path: repo.path, bookmark: try repo.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess]), builderAllowed: true)
        var project = Project()
        project.trustedStaging = true; project.name = "Synthetic build"; project.participants = ["eve"]; project.folders = [grant]
        var origin = Conversation()
        origin.projectID = project.id; origin.roomMembers = ["eve"]; origin.recipient = "eve"; origin.focusedAgent = "eve"; origin.title = "Room recovery"
        var other = Conversation()
        other.projectID = project.id; other.title = "Other room"; other.draft = "Other draft"
        var prefs = WorkspacePreferences(); prefs.completionChime = false; prefs.reduceMotion = true
        var workspace = ConversationWorkspace(activeID: origin.id, conversations: [origin, other], projects: [project], preferences: prefs)
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
        AgentBriefing.folderOverride = root.appendingPathComponent("About You"); SetupModel.folderOverride = root.appendingPathComponent("Setup")
        try SetupModel.persist(SetupState(completed: true)); SetupModel.shared.reload()
        let env = WorkspaceEnvironment(staging: true, library: root)
        let eve = RefusalTransport()
        func open() -> ConversationStore {
            ConversationStore(directory: root, transportFactory: { agent, _ in agent == "eve" ? eve : RefusalTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        }
        func exercise() async throws -> String? {
            let store = open()
            await store.start()
            try await wait("connection") { !store.connecting && store.seats["eve"]?.state == "connected" }
            let host = NSHostingView(rootView: ConversationView(store: store, notifications: CompletionNotifications()).environment(\.colorScheme, .light))
            host.frame = CGRect(x: 0, y: 0, width: 1260, height: 850)
            let window = NSWindow(contentRect: host.bounds, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host; window.orderFront(nil)
            func reply() -> Message { store.conversation.messages.last { $0.author == names["eve"] }! }
            func receipt() -> Message? { store.conversation.messages.last { $0.author == "Builder" } }
            func shot(_ name: String) async throws {
                try await Task.sleep(for: .milliseconds(450))
                host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                guard window.frame.maxX < 0, !NSApp.isActive, let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw nativeFailure("Window not isolated") }
                host.cacheDisplay(in: host.bounds, to: image)
                try image.representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent(name + ".png"))
                print("FRAME", name, "visible characters", reply().text.count, "state", reply().state, "detail", reply().detail ?? "-", "receipt", receipt().map { BuilderReceiptLine.text($0) } ?? "-")
            }
            func send(_ task: String) async throws {
                let calls = eve.calls
                store.conversation.recipient = "eve"; store.conversation.draft = task; store.send()
                try await wait("send " + task) { eve.calls > calls }
            }
            func step(_ text: String, status: String = "completed") async throws {
                let calls = eve.calls
                if !text.isEmpty { eve.eventHandler?(.delta(text)) }
                eve.eventHandler?(.finished(status: status, message: nil))
                try await wait("step") { !store.busy || eve.calls > calls }
            }
            func settings(_ section: AppSettingsSection, _ title: String) async throws {
                SettingsNavigation.shared.section = section
                let view = NSHostingView(rootView: UnifiedSettingsView(store: store, notifications: CompletionNotifications(), liveChecks: false, size: CGSize(width: 1184, height: 794)).environment(\.colorScheme, .light))
                view.frame = CGRect(x: 0, y: 0, width: 1184, height: 794)
                let panel = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false; panel.contentView = view; panel.orderFront(nil)
                try await Task.sleep(for: .milliseconds(500))
                view.layoutSubtreeIfNeeded(); panel.displayIfNeeded()
                guard panel.frame.maxX < 0, !NSApp.isActive, let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw nativeFailure("Not isolated") }
                view.cacheDisplay(in: view.bounds, to: image)
                try image.representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent(title + ".png"))
                panel.orderOut(nil); panel.contentView = nil
            }
            let id = grant.id.uuidString.lowercased()
            func read(_ file: String) -> String { "<<READ_PROJECT {\"action\":\"read\",\"folderId\":\"\(id)\",\"path\":\"~/Documents/X/\(file)\"}>>" }
            try await send("Please check the receipt at ~/Documents/X/RECEIPT.md.")
            try await step(read("RECEIPT.md"))
            check(eve.last.contains("A possible copy is at") && eve.last.contains("Verify its checksum or revision"), "shared copy hint and verification")
            check(reply().workspaceNotice?.contains("handoffs/review/RECEIPT.md") == true, "visible reason")
            try await shot("messages")
            try await step(read("absent.md"))
            check(eve.last.contains("Jason can share this folder in Project settings"), "no match guidance")
            try await step("<<READ_PROJECT {oops}>>")
            check(eve.last.contains("valid JSON") && reply().workspaceNotice?.contains("valid JSON") != true && (reply().replyDetails?.notes ?? []).contains { $0.text.contains("READ_PROJECT") }, "malformed read repair; its notice is in Details (Beta 17)")
            try await step("<<WORK_PROJECT {\"action\":\"begin\",\"folderId\":\"\(id)\",\"revision\":\"deadbeef\"}>>")
            check(store.trustedReceipts.isEmpty && eve.last.contains("starting revision"), "missing revision stops before build and explains why")
            if store.busy { try await step("I could not open that receipt.") }
            let blocks = store.blocks
            check(blocks.history.entries.map(\.cause) == [.route,.rule,.format,.rule], "four refused steps recorded once in order")
            check(blocks.history.entries.first?.target == "~/Documents/X/RECEIPT.md", "history names the refused path")
            check(AppSettingsSection.available.contains { $0.title == "Block list" }, "Settings block list")
            check(AppSettingsSection.available.contains { $0.title == "Pre-build check" }, "on-demand pre-build check")
            try await send("Please check the fixture.")
            let sandbox = ProviderTurnFailure.parse(["errorMessage":"Provider sandbox denied access"], provider:"OpenClaw")
            eve.eventHandler?(.providerFailure(sandbox))
            try await wait("sandbox") { !store.busy }
            check(sandbox.category == "sandbox" && blocks.entries(.sandbox).count == 1, "explicit provider sandbox")
            try await send("Inspect the shared fixture.")
            try await step("<<READ_PROJECT {\"action\":\"list\",\"folderId\":\"\(id)\",\"path\":\"\"}>>")
            eve.eventHandler?(.providerFailure(.parse(["code":"unmapped"], provider: "OpenClaw")))
            try await wait("unknown") { !store.busy }
            let stop = blocks.entries(.unknown)
            check(stop.count == 1 && stop.first?.reason.contains("OpenClaw reported a failed reply after Project list") == true, "unknown stop records provider, event and last step")
            blocks.mark(.rule, build: "42")
            let before = blocks.history.entries.count
            try await send("Check an unavailable folder.")
            try await step(read("absent.md"))
            if store.busy { try await step("I could not read the file.") }
            let restored = BlockList(directory: root)
            check(restored.history.entries.count == before + 1 && restored.entries(.rule).count - (restored.history.fixes[BlockCause.rule.rawValue]?.count ?? -1) == 1, "restart preserves repeated refusal and one recurrence")
            try await settings(.blocks, "list")
            await store.checkBuild(folder: grant, path: "", revision: "", optionalTool: "")
            let report = store.lastBuildCheck?.4
            for item in report?.items ?? [] { print("CHECK", item.outcome.rawValue, item.title, item.detail) }
            check(report?.items.count == 6 && report?.failure == nil, "on-demand check passes in the approved Project")
            check(store.trustedReceipts.isEmpty && !store.busy, "on-demand check started no build")
            try await settings(.preflight, "check")
            window.orderOut(nil); window.contentView = nil
            return nil
        }
        _ = try await exercise()
        let simulated = RefusalTransport()
        let secret = "sk-" + String(repeating: "q", count: 22)
        let command = "/usr/bin/printf '%s' '" + secret + "' >&2; exit 17"
        let computer = FixtureComputer(root, command: command)
        var settled = false
        let room = NativeRoom(emit: { event in
            if event["type"] as? String == "settled" { settled = true }
        }, factory: { _,_ in simulated }, trustedStorage: root.appendingPathComponent("Team Workspaces"), trustedSandbox: env, computer: computer)
        defer { room.close() }
        let list = BlockList(directory: root)
        list.clear()
        room.blocks = list
        await room.dispatch(["action":"connect","conversationID":UUID().uuidString,"participants":["eve"],
                             "projectFolders":[["id":"fixture","name":"Design Assets","root":repo.path]]])
        await room.dispatch(["action":"send","requestId":UUID().uuidString,"text":"Check the test routes.","targets":["eve"]])
        try await wait("route start") { simulated.calls > 0 }
        func attempt(_ kind: String, _ args: [String:Any], _ cause: BlockCause) async throws {
            let count = list.history.entries.count, calls = simulated.calls
            simulated.eventHandler?(.delta("<<" + kind + " " + (try nativeJSON(args)) + ">>"))
            simulated.eventHandler?(.finished(status: "completed", message: nil))
            try await wait("route continuation") { simulated.calls > calls || settled }
            check(list.history.entries.count == count + 1 && list.history.entries.last?.cause == cause, "broker records one \(cause.rawValue) event")
        }
        try await attempt("READ_PROJECT", ["action":"read","folderId":"fixture","path":"~/Documents/X/absent.md"], .route)
        check(computer.reads == 0 && simulated.last.contains("Computer Control is on"), "suggesting another route never opens the unshared file")
        try await attempt("COMPUTER", ["action":"read","path":repo.appendingPathComponent("README.md").path], .mac)
        try await attempt("COMPUTER", ["action":"open","app":"Fixture"], .rule)
        check(list.history.entries.last?.reason.contains("ask-first") == true, "approval denial names ask-first")
        try await attempt("COMPUTER", ["action":"shell","command":command,"cwd":root.path], .unknown)
        let saved = (try? String(contentsOfFile: computer.log ?? "", encoding: .utf8)) ?? ""
        let entries = try String(contentsOf: root.appendingPathComponent("Block list.json"), encoding: .utf8)
        check(saved.contains("# exit: 17") && saved.contains("[redacted]") && !saved.contains(secret) && !entries.contains(secret) &&
              !entries.contains("exit 17") && list.history.entries.last?.target == "printf", "real nonzero command leaves no fake token in log or list")
        computer.enabled = false
        try await attempt("COMPUTER", ["action":"screenshot"], .rule)
        check(list.history.entries.last?.reason.contains("switched off") == true, "disabled route named")
        simulated.eventHandler?(.delta("The check ended.")); simulated.eventHandler?(.finished(status:"completed", message:nil))
        try await wait("settled") { settled }
        print(checks, "checks", failures, "failed")
        exit(failures == 0 ? 0 : 1)
    }
}
