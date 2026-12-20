import Foundation

@MainActor private final class PassFourTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    static var sends = 0
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-pass-four-" + UUID().uuidString)
        identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { Self.sends += 1 }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("Synthetic account check, no providers") }
}

/// Offline synthetic libraries only. UI wiring assertions are not a rendered
/// visual test; the real MacBook first-run pass remains a separate check.
@main struct PassFourOnboardingTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let files = FileManager.default
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("PassFour-" + UUID().uuidString)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1; if value { print("PASS " + label) } else { failures += 1; print("FAIL " + label) }
        }
        let oldSetup = SetupModel.folderOverride, oldProfile = AgentBriefing.folderOverride
        SetupModel.folderOverride = base.appendingPathComponent("Setup")
        AgentBriefing.folderOverride = base.appendingPathComponent("About You")
        defer { SetupModel.folderOverride = oldSetup; AgentBriefing.folderOverride = oldProfile }
        let oldJSON = #"{"completed":false,"dismissed":true,"firstMessageSent":false,"folderChosen":false,"teammates":["codex"],"resumeStep":"accounts"}"#
        let old = try JSONDecoder().decode(SetupState.self, from: Data(oldJSON.utf8))
        check(old.projectPurpose == nil && SetupModel.resume(old, hasName: true) == .connect, "old setup progress (saved on Accounts) reopens on Connect and doesn't gain a required purpose")
        let setup = SetupModel()
        check(setup.update { $0.resumeStep = "purpose"; $0.projectPurpose = SetupCopy.cleanPurpose("  Make a small game.\n ") }, "purpose and resume step save together")
        let resumed = SetupModel()
        check(resumed.state.projectPurpose == "Make a small game." && SetupModel.resume(resumed.state, hasName: true) == .team, "purpose survives reopening; the old purpose step reopens at Add a teammate (onboarding-picker-1)")
        check(SetupCopy.cleanPurpose(" \n ") == nil, "blank or skipped purpose is absent")
        check((SetupCopy.cleanPurpose(String(repeating: "🕸", count: 2000))?.utf16.count ?? 0) <= 2000, "purpose respects Project Brief's UTF-16 limit")
        let remaining = resumed.remaining
        check(resumed.update { $0.projectPurpose = nil; $0.resumeStep = "team" }, "skipping purpose persists a blank brief and continues")
        check(resumed.remaining == remaining, "purpose never adds a required reminder item")
        check(SetupStep(key: "name") == .name && SetupStep(key: "team") == .team && SetupStep(key: "purpose") == .team, "saved step keys remain readable (old purpose → Add a teammate)")

        let chosen = ["codex", "claude"]
        check(SetupCopy.firstFocus(participants: chosen, confirmed: [], groupOptIn: false) == "codex", "choosing two teammates doesn't create a group")
        check(SetupCopy.firstFocus(participants: chosen, confirmed: Set(chosen), groupOptIn: false) == "codex", "confirming two accounts still doesn't create a group")
        check(SetupCopy.firstFocus(participants: chosen, confirmed: Set(chosen), groupOptIn: true) == nil, "only an explicit opt-in selects a group")
        check(SetupCopy.firstFocus(participants: chosen, confirmed: ["codex"], groupOptIn: true) == "codex", "stale opt-in cannot create a group after an account becomes unavailable")
        check(SetupCopy.groupAddition(focused: "codex", participants: chosen, confirmed: ["codex"]) == nil, "no group offer before a second confirmed account")
        check(SetupCopy.groupAddition(focused: "codex", participants: chosen, confirmed: Set(chosen)) == "claude", "second confirmed teammate produces the named optional offer")
        check(SetupCopy.groupAddition(focused: nil, participants: chosen, confirmed: Set(chosen)) == nil, "existing group rooms aren't converted or prompted")
        check(["codex", "claude"].allSatisfy { SetupAccountCopy.card(.notInstalled, install: .idle, provider: $0).range(of: #"\bapps?\b"#, options: .regularExpression) == nil }, "missing tools are named as the official tool, not desktop apps (the orange 'helper not installed' line is gone)")
        let unknown = NativeCodexRPC.diagnosticCategory(from: Data("unrecognized error with private material".utf8))
        let stopped = NativeCodexRPC.stoppedMessage(category: unknown)
        check(stopped.components(separatedBy: "Codex stopped").count == 2 && !stopped.contains("private material"), "unknown Codex error has one stopped prefix and no provider text")
        check(NativeCodexRPC.stoppedMessage(category: nil).contains("unconfirmed"), "empty diagnostics never invent a cause")

        for sql in [false, true] {
            let root = base.appendingPathComponent(sql ? "SQLite" : "JSON")
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            let environment = WorkspaceEnvironment(staging: true, library: root)
            var store: ConversationStore! = ConversationStore(directory: root, transportFactory: { _, _ in PassFourTransport() }, environment: environment, workspaceSandbox: environment, sqlite: sql)
            let backend = sql ? "SQLite" : "JSON"
            check(store.storageError == nil, "\(backend) fresh library has no storage error (found \(store.storageError ?? "none"))")
            check(store.conversations.count == 1 && store.conversations.first?.title == "" && store.conversation.title.isEmpty,
                  "\(backend) fresh library has one record with a blank title (saved titles \(store.conversations.map(\.title)), active \(store.conversation.title.debugDescription))")
            check(store.targets.isEmpty, "\(backend) fresh library has no preselected recipients (found \(store.targets))")
            var project = Project(); project.name = "Game"; project.participants = chosen; project.brief = "Make a small game."
            check(store.createProject(project, conversationTitle: "Codex · one on one", reconnect: false, focusedAgent: "codex"), "setup Project creates its focused room before any connection")
            check(store.conversation.focusedAgent == "codex" && store.targets == ["codex"] && store.activeProject?.brief == project.brief, "only the first teammate is a recipient and purpose feeds Project Brief")
            store.conversation.messages = [Message(author: "You", text: "Private synthetic history", state: "sent")]
            store.conversation.draft = "Keep this private draft"
            store.conversation.identities["codex"] = ProviderIdentity(id: "synthetic-private-history")
            check(store.save(), "one-on-one fixture is saved")
            let solo = store.conversation.id
            check(store.newConversation(title: "Group chat", reconnect: false), "manual or explicitly accepted group creation remains available")
            check(store.conversation.focusedAgent == nil && store.conversation.messages.isEmpty && store.conversation.draft.isEmpty && store.conversation.identities.isEmpty, "new group copies no private transcript, draft or session")
            let group = store.conversation.id
            check(store.selectConversation(solo, reconnect: false), "original one-on-one remains selectable")
            check(store.conversation.messages.first?.text == "Private synthetic history" && store.conversation.draft == "Keep this private draft" && store.conversation.focusedAgent == "codex", "one-on-one history, draft and focus are unchanged")
            check(store.save(), "focused room saved for restart")
            store.disconnect(); store = nil
            let reopened = ConversationStore(directory: root, transportFactory: { _, _ in PassFourTransport() }, environment: environment, workspaceSandbox: environment, sqlite: sql)
            check(reopened.storageError == nil, "reopened fixture has no storage error: \(reopened.storageError ?? "none")")
            check(reopened.savedConversation(solo)?.focusedAgent == "codex", "reopened one-on-one keeps its saved focus")
            check(reopened.savedConversation(group)?.messages.isEmpty == true, "reopened group keeps an empty separate history")
            check(reopened.projects.first { $0.id == project.id }?.brief == project.brief, "reopened Project keeps its Brief")
            check(reopened.conversation.id == solo, "reopened active room matches selected one-on-one; got \(reopened.conversation.title)")
        }
        let laterRoot = base.appendingPathComponent("SkippedSetup")
        try files.createDirectory(at: laterRoot, withIntermediateDirectories: true)
        let laterEnvironment = WorkspaceEnvironment(staging: true, library: laterRoot)
        let later = ConversationStore(directory: laterRoot, transportFactory: { _, _ in PassFourTransport() }, environment: laterEnvironment, workspaceSandbox: laterEnvironment, sqlite: false)
        check(later.addTeammateFromConnections("codex"), "after Set up later, adding the first teammate creates a one-on-one")
        for _ in 0..<200 { if !later.connecting { break }; try await Task.sleep(for: .milliseconds(10)) }
        check(later.conversation.focusedAgent == "codex" && later.targets == ["codex"], "skipped setup's first chosen teammate is the only recipient")
        let original = later.conversation.id
        check(later.addTeammateFromConnections("claude"), "a second teammate can be added to the Project")
        for _ in 0..<200 { if !later.connecting { break }; try await Task.sleep(for: .milliseconds(10)) }
        check(later.conversation.id == original && later.conversation.focusedAgent == "codex" && later.targets == ["codex"], "adding a second teammate neither creates a group nor changes the first one-on-one")
        later.disconnect()
        check(PassFourTransport.sends == 0, "setup, group creation and reopening never send a paid turn")
        let source = try String(contentsOfFile: "Sources/Silkwire/Onboarding.swift", encoding: .utf8)
        check(source.contains("minHeight: 28") && source.contains(".padding(.vertical, 10)") && !source.contains("frame(height: 46)"), "name placeholder gets intrinsic vertical space rather than a clipped fixed frame (wiring, not visual proof)")
        let firstChat = try String(contentsOfFile: "Sources/Silkwire/FirstChat.swift", encoding: .utf8)
        check(source.contains("startFirstProject(name: cleanProject, brief: SetupCopy.cleanPurpose(purpose)") && firstChat.contains("project.brief = brief"), "optional purpose is wired to Project Brief (onboarding-picker-1: on the optional project step, skipped by leaving it blank)")
        print("PassFourOnboardingTests: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
