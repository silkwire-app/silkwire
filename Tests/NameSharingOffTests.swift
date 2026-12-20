import AppKit
import Foundation

// First-day tidy, fix 2 (Outside Codex, verify-onboarding-1). With name sharing off, Silkwire
// itself must never tell a teammate the user's preferred name: not in the request header, not
// as the speaker label on the user's history entries, not in the capability lines. The user's
// own words are never rewritten: a name they typed reaches the teammate exactly as typed.
// Name sharing on reads as before. Written only against APIs 75ee576 also has, so the same file
// runs on 75ee576 (fails) and on the fix (passes). Synthetic library, fake transport.

@MainActor private final class CapturingTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [String] = []
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-name-sharing"); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws {
        prompts.append(text)
        eventHandler?(.delta("Synthetic reply."))
        eventHandler?(.finished(status: "completed", message: nil))
    }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail {
        ConnectionDetail(agent: "claude", installed: true, signedIn: true, account: "synthetic", model: "synthetic", effort: "", speed: "",
                         permissions: "", usage: [], models: [], note: nil, checkedAt: Date(), accountStatus: .confirmed)
    }
}

@main struct NameSharingOffTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL " + label) }
        }
        func wait(_ condition: () -> Bool) async throws -> Bool {
            let deadline = Date().addingTimeInterval(10)
            while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            return condition()
        }
        func show(_ prompt: String, _ name: String) {
            for line in prompt.split(separator: "\n") where line.hasPrefix("CURRENT REQUEST FROM ") || line.range(of: name, options: .caseInsensitive) != nil {
                print("    prompt: " + line.prefix(220))
            }
        }
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("NameSharingOff-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true); try? BetaNameDisclosure.acknowledge(AgentBriefing.systemFolder) // already answered the Beta name notice
        SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
        AgentBriefing.usePreferencesBackstop = false
        defer { try? files.removeItem(at: root); AgentBriefing.folderOverride = nil; SetupModel.folderOverride = nil; UserIdentity.invalidate() }
        _ = NSApplication.shared.setActivationPolicy(.prohibited)

        // Outside Codex's fixture: an older library (messages, no saved Setup state) whose
        // preferred name is saved with sharing off.
        let preferred = "Private Fixture Name"
        var profile = UserProfile()
        profile.preferredName = preferred
        profile.shareIntroduction = false
        try AgentBriefing.save(profile)
        UserIdentity.invalidate()

        var project = Project(); project.name = "Synthetic project"; project.participants = ["claude"]; project.autoPlaceholder = false
        var room = Conversation(); room.projectID = project.id; room.focusedAgent = "claude"; room.recipient = "claude"; room.roomMembers = ["claude"]
        room.messages = [
            Message(author: ReplyScroll.userAuthor, text: "Earlier synthetic message.", state: "sent"),
            Message(author: "Claude", text: "Earlier synthetic answer.", state: "completed")
        ]
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: WorkspacePreferences())
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))

        let transport = CapturingTransport()
        let environment = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in transport }, environment: environment, workspaceSandbox: environment, sqlite: false)
        defer { store.shutdown() }
        check(store.storageError == nil && store.conversation.messages.count == 2, "fixture: the older synthetic library opens")
        await store.start()
        check(try await wait { !store.connecting && store.seats["claude"]?.state == "connected" }, "fixture: the fake teammate connects")

        func send(_ text: String) async throws -> String? {
            let before = transport.prompts.count
            store.conversation.draft = text
            store.send()
            guard try await wait({ transport.prompts.count > before && !store.busy }) else { return nil }
            return transport.prompts.last
        }

        // MARK: Outside Codex's failing check, as written
        let loaded = AgentBriefing.loadProfile()
        check(loaded.shareIntroduction == false && loaded.sharedName == nil && !files.fileExists(atPath: AgentBriefing.userURL.path), "sharing off: About You shares nothing (no shared name, no USER.md)")
        check(SetupModel().label(for: ReplyScroll.userAuthor) == preferred, "sharing off: on screen, the user's own messages still show their name")
        let first = try await send("This message contains no name.")
        check(first != nil, "sharing off: the regular room send reaches the teammate")
        let prompt = first ?? ""
        show(prompt, preferred)
        check(prompt.range(of: preferred, options: .caseInsensitive) == nil, "sharing off: the preferred name is not in the teammate's prompt (Outside Codex's check)")
        check(prompt.contains("CURRENT REQUEST FROM THE USER:"), "sharing off: the request header reads 'CURRENT REQUEST FROM THE USER:'")
        check(prompt.contains("\"author\":\"the user\",\"text\":\"Earlier synthetic message.\""), "sharing off: the user's history entry is labeled 'the user'")
        check(prompt.contains("This message contains no name."), "sharing off: the user's message arrives")
        check(store.conversation.messages.filter { $0.author == ReplyScroll.userAuthor }.count == 2, "sharing off: the user's messages keep their stored author")

        // Silkwire's own teammate-facing text, outside the room send.
        let statics: [(String, String)] = [("request header", NativeRoom.currentRequestHeader), ("Future", FutureBriefing.capability),
                                           ("note replacement", MemoryReplacement.capabilities), ("tools header", SlimBrief.toolsHeader),
                                           ("one-on-one rules", NativeRoom.focusedChatRules), ("team rules", NativeRoom.collaborationRules),
                                           ("possessive", UserIdentity.possessive()), ("sentence start", UserIdentity.promptCapitalized),
                                           ("history label", TeammateAuthors.promptLabel(ReplyScroll.userAuthor))]
        for (label, text) in statics {
            check(text.range(of: preferred, options: .caseInsensitive) == nil, "sharing off: \(label) does not name the user")
        }

        // MARK: A name the user typed is theirs to send
        let typed = "My name is Private Fixture Name. Please keep this sentence exactly as written."
        let second = try await send(typed) ?? ""
        show(second, preferred)
        check(second.contains(typed), "sharing off: a message in which the user typed their own name is delivered unchanged")
        check(!second.contains("CURRENT REQUEST FROM " + preferred.uppercased()), "sharing off: Silkwire still doesn't add the name itself")
        check(store.conversation.messages.contains { $0.author == ReplyScroll.userAuthor && $0.text == typed }, "sharing off: the stored message is not rewritten")

        // MARK: Sharing on reads as before
        var sharing = AgentBriefing.loadProfile(); sharing.shareIntroduction = true
        try AgentBriefing.save(sharing)
        check(AgentBriefing.loadProfile().sharedName == preferred, "sharing on: About You shares the name")
        let third = try await send("Now with sharing on.") ?? ""
        show(third, preferred)
        check(third.contains("CURRENT REQUEST FROM PRIVATE FIXTURE NAME:"), "sharing on: the request header names the user, as before")
        check(third.contains("\"author\":\"\(preferred)\""), "sharing on: the user's history entries carry the name, as before")
        check(third.contains(typed), "sharing on: the earlier typed message is in the history, unchanged")
        check(UserIdentity.prompt == preferred && UserIdentity.possessive() == preferred + "'s", "sharing on: teammate wording uses the name")

        // MARK: Turning it off again takes effect on the next message
        var off = AgentBriefing.loadProfile(); off.shareIntroduction = false
        try AgentBriefing.save(off)
        let fourth = try await send("Sharing is off again.") ?? ""
        show(fourth, preferred)
        check(fourth.contains("CURRENT REQUEST FROM THE USER:") && !fourth.contains("\"author\":\"\(preferred)\""), "sharing off again: Silkwire stops naming the user on the very next message")
        check(fourth.contains(typed), "sharing off again: the user's earlier typed words stay in the history verbatim (never redacted)")
        let leftover = fourth.replacingOccurrences(of: typed, with: "")
        check(leftover.range(of: preferred, options: .caseInsensitive) == nil, "sharing off again: the only place the name appears is the user's own message")
        check(SetupModel().label(for: ReplyScroll.userAuthor) == preferred, "sharing off again: on screen, the name still shows")

        print("NameSharingOffTests: \(checks) checks, \(failures) failed")
        store.shutdown()
        exit(failures == 0 ? 0 : 1)
    }
}
