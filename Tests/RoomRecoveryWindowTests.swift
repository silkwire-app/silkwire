import AppKit
import SwiftUI

@MainActor private final class RecoveryTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var calls = 0
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let id = saved ?? ProviderIdentity(id: UUID().uuidString, started: false)
        identity = id
        return id
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { calls += 1 }
    func stop() async throws { eventHandler?(.finished(status: "interrupted", message: nil)) }
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic") }
}

@main @MainActor struct RoomRecoveryWindowTests {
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
        try Data("Fixture\n".utf8).write(to: repo.appendingPathComponent("README.md"))
        for arguments in [["init"], ["add", "."], ["-c", "user.name=Fixture", "-c", "user.email=test@example.org", "commit", "-m", "Fixture"]] {
            let result = try await NativeProcess.run(executable: "/usr/bin/git", arguments: arguments, directory: repo, environment: ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"])
            guard result.exitCode == 0 else { throw nativeFailure("Fixture repository") }
        }
        let grant = ProjectFolder(name: "Fixture", path: repo.path, bookmark: try repo.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess]), builderAllowed: true)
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
        let eve = RecoveryTransport()
        func open() -> ConversationStore {
            ConversationStore(directory: root, transportFactory: { agent, _ in agent == "eve" ? eve : RecoveryTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        }
        let progress = "I checked the file list. The source is unchanged."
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
            let begin = "<<WORK_PROJECT {\"action\":\"begin\",\"folderId\":\"\(grant.id.uuidString.lowercased())\"}>>"
            let bad = "<<WORK_PROJECT {oops}>>"
            func write(_ n: Int) -> String { "<<WORK_PROJECT {\"action\":\"write\",\"path\":\"step-\(n)\",\"content\":\"ok\",\"expectedSha256\":null}>>" }
            try await send("Explain the format.")
            let count = eve.calls
            try await step("A quoted example is \u{60}" + begin + "\u{60}. It must stand alone.")
            check(eve.calls == count && reply().text.contains("quoted example") && receipt() == nil, "quotation stays and costs no step")
            if store.busy { try await step("Example only.") }
            try await send("Explain the name.")
            let plainCount = eve.calls
            try await step("The name <<WORK_PROJECT is used for workspace requests.")
            check(eve.calls == plainCount && reply().text.hasSuffix("is used for workspace requests.") && receipt() == nil, "bare marker name keeps its explanation")
            try await send("Check the fixture in a private workspace.")
            eve.eventHandler?(.delta(progress))
            try await shot("01-progress")
            eve.eventHandler?(.delta("\n<<WOR"))
            try await shot("02-split")
            check(reply().text.contains(progress) && !reply().text.contains("<<"), "split prefix hidden")
            eve.eventHandler?(.delta(String(begin.dropFirst(5))))
            try await shot("03-marker")
            check(reply().text.contains(progress) && !reply().text.contains("folderId"), "no internal payload")
            try await step("")
            try await shot("04-refused")
            check(receipt() == nil && reply().text.contains(progress) && !(reply().workspaceNotice ?? "").contains("stand alone") && (reply().replyDetails?.notes ?? []).contains { $0.text.contains("stand alone") }, "mixed request refused, under the reply's Details (Beta 17)")
            if !store.busy { try await send("Begin separately.") }
            try await step(begin)
            check(store.trustedReceipts.count == 1 && receipt() != nil, "one standalone begin")
            try await step("<<WORK_PROJECT {\"action\":\"read\",\"path\":\"missing\"}>>")
            try await shot("05-read-failed")
            check(reply().text.contains(progress) && reply().workspaceNotice?.contains("step failed") == true, "failed read keeps progress and note")
            eve.eventHandler?(.replace("The check stopped here."))
            eve.eventHandler?(.providerFailure(.parse(["errorMessage": "Repetitive output stopped."], provider: "OpenClaw")))
            try await wait("failure") { !store.busy }
            try await shot("06-stopped")
            check(reply().text.contains(progress) && reply().text.contains("stopped here"), "replacement retains progress")
            check(reply().providerFailure?.category == "repetition" && reply().detail?.contains("repeating") == true, "repetition identified")
            check(receipt().map { BuilderReceiptLine.text($0).contains("workspace still open") } == true, "open idle workspace")
            if let idle = receipt(), let workspace = idle.requestId.flatMap(UUID.init(uuidString:)) {
                var job = BackgroundJobCard(id: UUID(), agent: "eve", title: "Fixture", originRequestID: "synthetic", work: "", workspaceID: workspace)
                job.phase = .running
                check(BuilderReceiptLine.text(idle.withJobActivity([job])).contains("Background job running"), "same workspace has running job")
                job.phase = .unknown
                check(BuilderReceiptLine.text(idle.withJobActivity([job])).contains("uncertain"), "unknown job never spins")
                job.phase = .completed
                check(idle.withJobActivity([job]).state == idle.state, "terminal job leaves idle receipt alone")
                check(!idle.receiptDisplayText.contains(" · active"), "expanded header has no stale active claim")
            }
            SilkwireDefaults.store.set(true, forKey: BuilderReceiptLine.cardsKey)
            try await shot("06b-activity")
            SilkwireDefaults.store.set(false, forKey: BuilderReceiptLine.cardsKey)
            window.orderOut(nil); window.contentView = nil
            try await send("Three mistakes separated by successful steps.")
            for n in 1...3 where store.busy {
                try await step(bad)
                if store.busy { try await step(write(-n)) }
            }
            if store.busy { try await step("", status: "interrupted") }
            func completed() -> [String] {
                let items = store.trustedReceipts[receipt()?.requestId ?? ""]?["fileOperations"] as? [[String: Any]] ?? []
                return items.filter { $0["status"] as? String == "completed" }.compactMap { $0["path"] as? String }
            }
            check(completed().count == 3, "success resets streak")
            try await send("Three consecutive mistakes.")
            for _ in 1...4 where store.busy { try await step(bad) }
            print("STREAK", reply().detail ?? "-")
            check(!store.busy && reply().detail == "\(reply().author) couldn't finish this." && (reply().replyDetails?.notes ?? []).contains { $0.text.contains("3 malformed requests in a row") }, "one plain line; the specific malformed stop is in Details (Beta 17)")
            if store.busy { try await step("", status: "interrupted") }
            try await send("Finish the small fixture.")
            try await step("<<WORK_PROJECT {\"action\":\"finish\",\"summary\":\"Saved three files\"}>>")
            if store.busy { try await step("Saved.") }
            try await send("Write 200 numbered files.")
            try await step(begin)
            var next = 1
            while store.busy && next <= 200 {
                try await step(write(next))
                if completed().contains("step-\(next)") { next += 1 }
                else if store.busy { break }
            }
            print("BUDGET", next, reply().detail ?? "-")
            check(!store.busy && reply().detail?.contains("128 of 128") == true, "bounded pause")
            if store.busy { try await step("", status: "interrupted") }
            let id = receipt()?.requestId
            window.contentView = host; window.orderFront(nil)
            try await shot("07-pause")
            window.close(); window.contentView = nil
            store.conversation.draft = "Kept while paused"
            check(store.selectConversation(other.id, reconnect: false) && store.conversation.draft == "Other draft", "leave paused owner")
            check(store.selectConversation(origin.id) && store.conversation.draft == "Kept while paused" && receipt()?.requestId == id, "return to paused owner")
            try await send("Continue")
            try await step(write(127))
            try await step(begin)
            check(receipt()?.requestId == id && completed().count == 127 && reply().workspaceNotice?.contains("No step was repeated") == true, "replayed last step and competing begin blocked")
            while store.busy && next <= 200 {
                try await step(write(next))
                if !completed().contains("step-\(next)") { break }
                next += 1
            }
            print("AFTER CONTINUE", completed().count)
            let expected = (1...200).map { "step-\($0)" }
            check(id != nil && id == receipt()?.requestId && completed() == expected, "all 200 writes exactly once, same workspace")
            if store.busy {
                try await step("<<WORK_PROJECT {\"action\":\"finish\",\"summary\":\"200 writes\"}>>")
                if store.busy { try await step("Finished.") }
            }
            check(receipt()?.state == "completed", "final receipt completed")
            try await send("Finish exactly at the budget boundary.")
            try await step(begin)
            for _ in 1...126 where store.busy { try await step(#"<<WORK_PROJECT {"action":"list","path":""}>>"#) }
            if store.busy { try await step(#"<<WORK_PROJECT {"action":"finish","summary":"Boundary"}>>"#) }
            check(!store.busy && receipt()?.state == "completed" && reply().state == "completed" && reply().text.contains("128 of 128"), "finish on the last step has no phantom pause")
            store.conversation.draft = "Origin draft"
            check(store.selectConversation(other.id, reconnect: false) && store.conversation.draft == "Other draft", "switch isolates drafts")
            check(store.selectConversation(origin.id) && store.conversation.draft == "Origin draft", "switch back")
            check(await store.saveDurably(), "saved")
            store.shutdown()
            return id
        }
        let id = try await exercise()
        try await Task.sleep(for: .seconds(2))
        let reopened = open()
        guard reopened.storageError == nil else { throw nativeFailure("Reopen refused") }
        defer { reopened.shutdown() }
        check(reopened.conversation.draft == "Origin draft" && reopened.conversation.messages.contains { $0.text.contains(progress) }, "reopened draft and progress")
        check(reopened.conversation.messages.contains { $0.author == "Builder" && $0.requestId == id && $0.state == "completed" }, "reopened receipt identity and settled status")
        print("RoomRecoveryWindowTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
