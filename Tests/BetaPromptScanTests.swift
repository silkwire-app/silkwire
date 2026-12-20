import Foundation
import AppKit

// Silkwire Beta job 1, test 5: what each teammate kind is sent in Silkwire Beta names no
// "Staging". Through the real store and NativeRoom with scripted teammates (SlimTeammate,
// SlimScreen from SlimBriefTests are not shared, so this suite has its own), with every tool's
// full manual fetched once. Nothing reaches a provider.

@MainActor final class ScanTeammate: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var deliversCapabilities: Bool { true }
    var sent: [(text: String, capabilities: String)] = []
    var connectCapabilities: [String] = []
    var script: [String] = []
    func connect(_ identity: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        connectCapabilities.append(capabilities)
        let value = identity ?? ProviderIdentity(id: UUID().uuidString, started: false); self.identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        sent.append((text, capabilities))
        let reply = script.isEmpty ? "Noted." : script.removeFirst()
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

@MainActor final class ScanScreen: ComputerDriving {
    var backendName = "synthetic"
    var lastSyntheticEvent = Date.distantPast
    func target(for request: ComputerRequest) -> ComputerTarget { ComputerTarget(appName: "TextEdit", bundleID: "com.apple.TextEdit", windowTitle: "Untitled") }
    func screenshot(app: String?, window: String?) async throws -> ComputerScreenshot { throw nativeFailure("no screen in this test") }
    func perform(_ request: ComputerRequest, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [String: Any] { ["performed": request.summary] }
}

@main struct BetaPromptScanTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        TestEdition.selected = .beta
        var failures = 0
        func check(_ ok: Bool, _ label: String) { print((ok ? "PASS " : "FAIL ") + label); if !ok { failures += 1 } }
        func wait(_ label: String, seconds: Double = 30, _ predicate: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !predicate() {
                guard Date() < deadline else { throw nativeFailure("Timed out: " + label) }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        func staging(_ text: String) -> [String] {
            var hits: [String] = []
            var search = text.startIndex..<text.endIndex
            while let found = text.range(of: "staging", options: .caseInsensitive, range: search) {
                let lower = text.index(found.lowerBound, offsetBy: -50, limitedBy: text.startIndex) ?? text.startIndex
                let upper = text.index(found.upperBound, offsetBy: 50, limitedBy: text.endIndex) ?? text.endIndex
                hits.append(String(text[lower..<upper]).replacingOccurrences(of: "\n", with: " "))
                search = found.upperBound..<text.endIndex
            }
            return hits
        }
        check(AppEdition.isBeta && AppEdition.displayName == "Silkwire Beta", "the harness runs as Silkwire Beta")
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("BetaPromptScan-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("library")
        let stage = WorkspaceEnvironment(staging: true, library: library)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        AgentBriefing.folderOverride = root.appendingPathComponent("About You")
        let kinds = ["claude", "codex", "eve", "grok"]
        var project = Project(); project.name = "Synthetic Beta scan"; project.participants = kinds
        project.brief = "Synthetic Project brief."
        var conversation = Conversation(); conversation.projectID = project.id; conversation.recipient = "team"
        var workspace = ConversationWorkspace(activeID: conversation.id, conversations: [conversation], projects: [project], preferences: WorkspacePreferences())
        workspace.environment = "staging" // the internal "current app" switch Beta keeps (plan: don't rename it)
        workspace.preferences.grok.created = true // Grok is a teammate in this Project
        try JSONEncoder().encode(workspace).write(to: library.appendingPathComponent("workspace.json"))
        let center = ComputerControlCenter(root: root.appendingPathComponent("Computer Control"), driver: ScanScreen(), live: false, initialIdle: 3600)
        var teammates: [String: ScanTeammate] = [:]
        let store = ConversationStore(directory: library, transportFactory: { agent, _ in
            if let existing = teammates[agent] { return existing }
            let made = ScanTeammate(); teammates[agent] = made; return made
        }, environment: stage, workspaceSandbox: stage, computer: center)
        guard store.storageError == nil else { print("FAIL: library " + (store.storageError ?? "")); exit(1) }
        // Every permission on, so every tool and its full text is in the briefs.
        center.update { settings in for kind in kinds { settings.enabledAgents[kind] = true } }
        await store.start()
        try await wait("connections", seconds: 60) { !store.connecting && kinds.allSatisfy { store.seats[$0]?.state == "connected" || teammates[$0] == nil } }
        var everything: [String: String] = [:]
        for kind in kinds where teammates[kind] != nil {
            let mate = teammates[kind]!
            // One plain turn, then every tool's full manual.
            mate.script = ["Hello."]
            store.conversation.recipient = kind; store.conversation.draft = "Hello (\(kind))."; store.send()
            try await wait("turn \(kind)", seconds: 60) { !store.busy }
            for tool in TeammateTool.allCases {
                mate.script = [#"<<READ_PROJECT {"action":"manual","tool":"\#(tool.rawValue)"}>>"#, "Read it."]
                store.conversation.recipient = kind; store.conversation.draft = "Read the \(tool.rawValue) manual."; store.send()
                try await wait("manual \(kind) \(tool.rawValue)", seconds: 60) { !store.busy }
            }
            everything[kind] = (mate.connectCapabilities + mate.sent.flatMap { [$0.text, $0.capabilities] }).joined(separator: "\n----\n")
        }
        // The kinds that never get a native transport here: their whole brief is these texts.
        everything["openrouter"] = OpenRouterCitizen.permissions
        everything["remote"] = RemoteTeammatePolicy.capabilities
        everything["environment"] = WorkspaceEnvironment.stagingContext
        for (kind, text) in everything.sorted(by: { $0.key < $1.key }) {
            let hits = staging(text)
            check(!text.isEmpty, "\(kind): something was captured (\(text.count) characters)")
            check(hits.isEmpty, "\(kind): no \"Staging\" in what it is sent" + (hits.isEmpty ? "" : " — " + hits.prefix(5).joined(separator: " | ")))
        }
        if let folder = ProcessInfo.processInfo.environment["SILKWIRE_PROMPT_SCAN_OUT"] {
            for (kind, text) in everything { try? text.write(toFile: folder + "/prompt-\(kind).txt", atomically: true, encoding: .utf8) }
        }
        // Settings: no Development page in Beta (its switches are development tools and its
        // "no automatic updates" line is false for Beta); the behind-the-scenes choice is on General.
        check(!AppSettingsSection.available.contains(.development), "Beta Settings has no Development page")
        check(AppSettingsGroup.advanced.sections == [.blocks, .preflight], "Beta Advanced lists only Block list and Pre-build check")
        check(AppSettingsSection.matching("builder").isEmpty && AppSettingsSection.matching("Development").isEmpty, "searching Settings can't reach the Development page")
        check(AppSettingsSection.matching("").count == AppSettingsSection.allCases.count - 1, "every other page is listed")
        TestEdition.selected = .staging
        check(AppSettingsSection.available.contains(.development), "Staging still has the Development page")
        TestEdition.selected = .beta
        print(failures == 0 ? "ALL PASS" : "FAILURES: \(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}
