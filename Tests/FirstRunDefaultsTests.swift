import Foundation

// Real store/setup initialization in an empty, isolated library; no providers or app launch.
// Visible first-launch Text literals in onboarding are checked as well as runtime defaults.
// The user explicitly authorized their creator credit. Participant defaults stay neutral.
// Stored routing keys and user-entered text are data.
@main struct FirstRunDefaultsTests {
    static var checks = 0
    static var failures = 0
    static func check(_ condition: Bool, _ label: String) {
        checks += 1
        if condition { print("PASS: " + label) }
        else { failures += 1; print("FAIL: " + label) }
    }
    static func personalNames(in text: String) -> [String] {
        ["Jason", "Eve", "Hedy", "Glyph", "Trace"].filter {
            text.range(of: "\\b" + $0 + "\\b", options: [.regularExpression, .caseInsensitive]) != nil
        }
    }
    @MainActor static func main() throws {
        let files = FileManager.default
        let root = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("NeutralFirstRun-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        AgentBriefing.folderOverride = root.appendingPathComponent("About You")
        AgentBriefing.usePreferencesBackstop = false
        SetupModel.folderOverride = root.appendingPathComponent("Setup")
        let previousRemotes = RemoteOpenClawCatalog.records
        RemoteOpenClawCatalog.records = []
        defer {
            AgentBriefing.folderOverride = nil
            AgentBriefing.usePreferencesBackstop = true
            SetupModel.folderOverride = nil
            RemoteOpenClawCatalog.records = previousRemotes
            try? files.removeItem(at: root)
        }
        let library = root.appendingPathComponent("Library")
        let environment = WorkspaceEnvironment(staging: false, library: library)
        do {
            let store = ConversationStore(directory: library, environment: environment, workspaceSandbox: environment, sqlite: false)
            let setup = SetupModel()
            check(store.storageError == nil, "fresh library opens")
            check(store.addedTeammates.isEmpty && store.sidebarTeam(store.activeProject!).isEmpty && store.newProjectDraft().participants.isEmpty, "no roster or project defaults before adding a teammate")
            check(store.conversation.title.isEmpty && store.conversations.allSatisfy(store.isBootstrapRoom), "only an untitled v5 storage record")
            check(Alexandria.homes(team: ConversationStore.liveTeam(store.activeProject!), pages: []) == [.jason], "only your Home before setup")
            check(LibrarySection.allCases.filter(\.isPersonHome) == [.jason], "no unadded seats offered in the section list")
            check(setup.shouldAutoPresent(store), "first launch presents onboarding")
            check(store.conversations.allSatisfy { $0.messages.isEmpty && $0.draft.isEmpty }, "no seeded conversations or drafts")
            check(store.projects.allSatisfy { ($0.library ?? []).isEmpty && ($0.memory ?? []).isEmpty && $0.connectedFolders.isEmpty }, "no seeded pages, memory or personal paths")
            try AgentBriefing.ensureBrief()
            var surfaces = store.projects.map(\.name) + store.conversations.map(\.title)
            surfaces += Array(names.values) + [setup.displayName, setup.label(for: ReplyScroll.userAuthor)]
            surfaces += LibrarySection.allCases.flatMap { [$0.title, $0.fullTitle, $0.blurb] }
            surfaces += [Alexandria.notPrivate, AgentBriefing.currentContext(project: store.activeProject?.id),
                         FutureMarkdown.suggestedNorthStars, ContextBudget.trimNote, ContextBudget.condensedHeader,
                         TeamMemory.howTo, AlexandriaAgentWrite.howTo, JasonAsks.howTo, OpenFloor.rules, OpenFloor.readFirstRules,
                         ComposerFiles.note(name: "message.md", text: "A long message")]
            let text = surfaces.joined(separator: "\n")
            check(personalNames(in: text).isEmpty, "fresh library display labels, prompts, samples and brief contain no personal names")
            check(!text.contains("/Users/") && !text.lowercased().contains("jason@"), "defaults contain no personal absolute paths or email")
            // Pass 5: "OpenClaw" names the app a teammate runs on, never the teammate.
            check(Set(names.values).isSuperset(of: ["Claude", "Codex", "Your teammate"]) && !names.values.contains("OpenClaw"),
                  "Claude and Codex keep their names; the unnamed local teammate is “Your teammate”, never “OpenClaw”")
            let savedBrief = try String(contentsOf: AgentBriefing.briefURL, encoding: .utf8)
            check(savedBrief == AgentBriefing.defaultBrief && personalNames(in: savedBrief).isEmpty, "first generated brief is neutral")
            check(store.save(), "fresh library persists")
        }
        do {
            let reopened = ConversationStore(directory: library, environment: environment, workspaceSandbox: environment, sqlite: false)
            check(reopened.storageError == nil && reopened.conversations.allSatisfy { $0.messages.isEmpty }, "fresh library reopens without seeded messages")
        }
        // A person can really have a room named Get started. Include an archived
        // conversation, a draft, and a named Grok in an existing disposable library.
        for sqlite in [false, true] {
            let old = root.appendingPathComponent(sqlite ? "ExistingSQLite" : "ExistingJSON")
            try files.createDirectory(at: old, withIntermediateDirectories: true)
            var project = Project()
            project.name = "Silkwire"
            project.participants = ["claude", "codex", "grok"]
            var prefs = WorkspacePreferences()
            prefs.grok.created = true
            prefs.grok.name = "Robin"
            var active = Conversation()
            active.projectID = project.id
            active.title = "Get started"
            active.draft = " "
            var archive = Conversation()
            archive.projectID = project.id
            archive.archived = true
            archive.messages = [Message(author: "Robin", text: "Saved reply", state: "completed")]
            let rooms = [active, archive]
            let workspace = ConversationWorkspace(activeID: active.id, conversations: rooms, projects: [project], preferences: prefs)
            try JSONEncoder().encode(workspace).write(to: old.appendingPathComponent("workspace.json"))
            let env = WorkspaceEnvironment(staging: false, library: old)
            func verify() {
                let store = ConversationStore(directory: old, environment: env, workspaceSandbox: env, sqlite: sqlite)
                defer { store.shutdown() }
                check(store.storageError == nil && store.sidebarTeam(project) == project.participants && store.preferences.grok.name == "Robin", "existing roster intact (SQLite \(sqlite))")
                check(store.conversations.count == 2 && !store.isBootstrapRoom(store.conversation) && store.conversation.id == active.id && store.conversation.draft == " " && store.conversation.title == active.title, "real Get started retained (SQLite \(sqlite))")
                let kept = store.conversations.first { $0.id == archive.id }
                check(kept?.archived == true && kept?.messages.first?.id == archive.messages.first?.id && kept?.messages.first?.text == "Saved reply", "archived message retained (SQLite \(sqlite))")
            }
            verify()
            verify()
        }
        // The user may choose any of these names. Never scrub user-entered names or briefs.
        for name in ["Jason", "Eve", "Hedy", "Glyph", "Trace"] {
            let setup = SetupModel()
            try setup.setName(name, share: true)
            let reloaded = SetupModel()
            check(reloaded.displayName == name && reloaded.label(for: ReplyScroll.userAuthor) == name
                && AgentBriefing.loadProfile().markdown().contains("**Preferred name:** " + name), "user-entered name survives: " + name)
        }
        let custom = "# My team\nJason, Eve, Hedy, Glyph and Trace\n"
        try custom.write(to: AgentBriefing.briefURL, atomically: true, encoding: .utf8)
        try AgentBriefing.ensureBrief()
        let kept = try String(contentsOf: AgentBriefing.briefURL, encoding: .utf8)
        check(kept == custom, "existing user-written brief stays unchanged")
        for author in ["Eve", "OpenClaw"] {
            let message = Message(author: author, text: "Answer\n<<ASK_JASON {\"question\":\"Choose?\",\"choices\":[]}>>", state: "completed")
            check(!message.forDisplay.text.contains("<<ASK_JASON"), "saved and neutral OpenClaw replies still hide protocol markers: " + author)
        }
        let legacyNote = "Jason's message was too long to send directly\nFile: saved.md\n"
        check(ComposerFiles.fileName(inNote: legacyNote) == "saved.md", "old saved message files remain reachable")
        // SetupModel is the real first-launch path. Static Text literals also matter:
        // the user explicitly asked to keep their creator attribution on that screen.
        let source = URL(fileURLWithPath: files.currentDirectoryPath).appendingPathComponent("Sources/Silkwire/Onboarding.swift")
        let onboarding = try String(contentsOf: source, encoding: .utf8)
        let expression = try NSRegularExpression(pattern: #"Text\("([^"]*)""#)
        let ns = onboarding as NSString
        let literals = expression.matches(in: onboarding, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range(at: 1)) }
        check(!literals.isEmpty, "first-launch visible Text audit reads the onboarding source")
        let creatorCredit = "Created by Jason Armstrong · Open source"
        let leaked = literals.filter { $0 != creatorCredit && !personalNames(in: $0).isEmpty }
        check(leaked.isEmpty, "first-launch onboarding Text has no personal defaults outside the authorized creator credit" + (leaked.isEmpty ? "" : ": " + leaked.joined(separator: " | ")))
        print("First-run defaults: \(checks - failures)/\(checks) passed; \(failures) failure(s)")
        if failures > 0 { exit(1) }
    }
}
