import AppKit
import Foundation

// First-day tidy (phase 2 of Jason's clean-VM walkthrough, Nov 26). Unit checks for each
// numbered item, on a fresh synthetic library ("John Doe", Claude renamed "Steve", Codex
// renamed "Producer") and on a synthetic library shaped like Jason's (no renames, profile
// "Jason"), which must read exactly as before. No provider is contacted.

@MainActor private final class QuietTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-first-day-" + UUID().uuidString); identity = value; return value
    }
    func send(text: String, requestID: String, attachments: [Attachment], capabilities: String) async throws { throw nativeFailure("unit fixture never sends") }
    func stop() async throws {}
    func stopPrevious() async throws {}
    func close() {}
    func connectionDetail() async throws -> ConnectionDetail { throw nativeFailure("no providers in this fixture") }
}

@main struct FirstDayTidyTests {
    @MainActor static func main() throws {
        setbuf(stdout, nil)
        var checks = 0, failures = 0
        func check(_ value: Bool, _ label: String) {
            checks += 1
            if value { print("PASS " + label) } else { failures += 1; print("FAIL " + label) }
        }
        let files = FileManager.default
        let base = SilkwireTemporary.directory.resolvingSymlinksInPath().appendingPathComponent("FirstDayTidy-" + UUID().uuidString)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base); AgentBriefing.folderOverride = nil; UserIdentity.invalidate() }

        /// A synthetic library: one Project with Claude and Codex, a team room whose older
        /// messages were written before any rename, and a one-on-one with Claude.
        /// `share`: the user chose "Let my teammates use this name" (fix 2: with it off, teammates read "the user").
        func library(_ name: String, user: String, share: Bool = true) throws -> (root: URL, team: UUID, solo: UUID) {
            let root = base.appendingPathComponent(name)
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            var project = Project(); project.name = "My first project"; project.participants = ["claude", "codex"]; project.autoPlaceholder = false
            var team = Conversation(); team.projectID = project.id; team.title = "Team room"
            team.messages = [
                Message(author: ReplyScroll.userAuthor, text: "@Claude and @Codex, what should we build first?", state: "sent", requestId: "r1", createdAt: Date(timeIntervalSinceNow: -7200)),
                Message(author: "Claude", text: "A reading list app.", state: "completed", requestId: "r1", createdAt: Date(timeIntervalSinceNow: -7100)),
                Message(author: "Codex", text: "Agreed; small and finishable.", state: "completed", requestId: "r1", createdAt: Date(timeIntervalSinceNow: -7000))
            ]
            var solo = Conversation(); solo.projectID = project.id; solo.title = "Claude · one on one"; solo.focusedAgent = "claude"; solo.recipient = "claude"; solo.roomMembers = ["claude"]
            var workspace = ConversationWorkspace(activeID: team.id, conversations: [team, solo], projects: [project], preferences: WorkspacePreferences())
            workspace.environment = "staging"
            try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))
            AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true); try? BetaNameDisclosure.acknowledge(AgentBriefing.systemFolder) // already answered the Beta name notice
            var profile = UserProfile(); profile.preferredName = user; profile.shareIntroduction = share
            try AgentBriefing.save(profile)
            return (root, team.id, solo.id)
        }
        func open(_ root: URL) -> ConversationStore {
            let env = WorkspaceEnvironment(staging: true, library: root)
            return ConversationStore(directory: root, transportFactory: { _, _ in QuietTransport() }, environment: env, workspaceSandbox: env, sqlite: false)
        }

        // MARK: Jason-shaped library: nothing renamed, profile "Jason"
        do {
            let fixture = try library("jason", user: "Jason")
            let store = open(fixture.root)
            check(store.storageError == nil, "jason-shaped: the library opens")
            check(names["claude"] == "Claude" && names["codex"] == "Codex", "jason-shaped: Claude and Codex keep their names when never renamed")
            check(TeammateAuthors.label(ReplyScroll.userAuthor) == "Jason" && UserIdentity.prompt == "Jason", "jason-shaped: the user reads as Jason, on screen and in briefings")
            check(UserIdentity.possessive() == "Jason's" && UserIdentity.possessive(curly: true) == "Jason’s", "jason-shaped: possessives read as before")
            check(MemoryNames.label("Claude") == "Claude" && MemoryNames.label("OpenClaw") == MemoryNames.unnamedTeammate, "jason-shaped: note authors read as before")
            let midnight = ThemePalette.midnight
            check(midnight.identity("Claude") == midnight.identity(seat: "claude") && midnight.identity("Jason") == midnight.identity(seat: "user"), "jason-shaped: colors resolve by seat, unchanged for the old names")
            check(midnight.identity("Silkwire") == midnight.ink && midnight.identity("Builder") == midnight.ink, "jason-shaped: Silkwire and Builder stay in ink")
            let encoded = String(data: try JSONEncoder().encode(store.preferences), encoding: .utf8) ?? ""
            check(!encoded.contains("seatNames"), "jason-shaped: a never-renamed library saves no seat-name entry (its file is unchanged)")
            check(NativeCodexTransport.notOthers.hasPrefix("Your teammate") == false, "jason-shaped: Codex's preamble never names an unchosen seat")
            check(FutureBriefing.capability.contains("When Jason requests planning changes"), "jason-shaped: Future's brief still names Jason")
            check(AlexandriaWriteTool.jasonEditingRefusal.hasPrefix("Nothing was saved. Jason has unsaved changes"), "jason-shaped: refusals still name Jason")
            check(NativeRoom.collaborationRules.contains("Jason's current request takes precedence"), "jason-shaped: the team-room rules still name Jason")
            check(AgentBriefing.briefProvenance(AgentBriefing.previousDefaultBrief) == AgentBriefing.briefProvenance(AgentBriefing.defaultBrief), "jason-shaped: an untouched older team brief still reads as Silkwire's default draft")
            check(AgentBriefing.briefProvenance("# My own brief") == "edited on this Mac", "jason-shaped: an edited brief still reads as edited")
            store.shutdown()
        }

        // MARK: Fix 2: name sharing off. On screen the name shows; teammates read "the user".
        do {
            let fixture = try library("private", user: "Jane Private", share: false)
            let store = open(fixture.root)
            check(UserIdentity.display == "Jane Private" && TeammateAuthors.label(ReplyScroll.userAuthor) == "Jane Private", "sharing off: on screen, the user's messages show their name")
            check(UserIdentity.prompt == "the user" && UserIdentity.promptCapitalized == "The user" && UserIdentity.possessive() == "the user's", "sharing off: teammate wording says 'the user'")
            check(NativeRoom.currentRequestHeader == "CURRENT REQUEST FROM THE USER:" && TeammateAuthors.promptLabel(ReplyScroll.userAuthor) == "the user", "sharing off: the request header and history label don't name the user")
            check(!FutureBriefing.capability.contains("Jane") && !NativeRoom.focusedChatRules.contains("Jane"), "sharing off: briefs don't name the user")
            store.shutdown()
        }

        // MARK: Fresh library: John Doe, Claude → Steve, Codex → Producer
        let fixture = try library("john", user: "John Doe")
        var store: ConversationStore! = open(fixture.root)
        check(store.storageError == nil, "john: the fresh synthetic library opens")
        check(UserIdentity.display == "John Doe" && UserIdentity.prompt == "John Doe", "item 1: the user's name comes from the profile")
        check(store.renameTeammate("claude", to: "Steve"), "item 1: Claude can be renamed Steve")
        check(store.renameTeammate("codex", to: "Producer"), "item 1: Codex can be renamed Producer")
        check(names["claude"] == "Steve" && names["codex"] == "Producer", "item 1: seats show the names the user chose")
        check(store.conversations.first { $0.id == fixture.solo }?.title == "Steve · one on one", "item 1: a one-on-one Silkwire titled 'Claude · one on one' follows the rename")
        check(store.conversations.first { $0.id == fixture.team }?.title == "Team room", "item 1: a title the person chose is left alone")
        check(!store.renameTeammate("codex", to: "steve"), "item 1: a name another seat uses is refused (case-insensitive)")
        check(!store.renameTeammate("codex", to: "Claude"), "item 1: a seat's earlier name stays reserved for it")
        check(!store.renameTeammate("claude", to: "John Doe") && !store.renameTeammate("claude", to: "Silkwire") && !store.renameTeammate("claude", to: ReplyScroll.userAuthor), "item 1: the user's own name and Silkwire's authors are refused")
        check(!store.renameTeammate("claude", to: "Eve") && !store.renameTeammate("claude", to: "OpenClaw"), "item 1: the local OpenClaw seat's names are refused")
        check(!store.renameTeammate("grok", to: "Ace"), "item 1: only Claude and Codex use this rename (Grok has its own)")

        // Older messages keep their authors: the seat, not the name, owns them.
        check(TeammateAuthors.agent(for: "Claude") == "claude" && TeammateAuthors.agent(for: "Steve") == "claude", "item 1: an older 'Claude' message and a new 'Steve' one belong to the same seat")
        check(TeammateAuthors.agent(for: "Codex") == "codex" && TeammateAuthors.agent(for: "Producer") == "codex", "item 1: the same for Codex and Producer")
        check(TeammateAuthors.label("Claude") == "Steve" && TeammateAuthors.label("Codex") == "Producer", "item 1: older messages show the seat's current name")
        check(TeammateAuthors.label(ReplyScroll.userAuthor) == "John Doe" && SetupModel.shared.label(for: ReplyScroll.userAuthor) != "Jason", "item 1: the user's messages show John Doe, never the internal author ID")
        check(TeammateAuthors.label("Builder") == "Builder" && TeammateAuthors.seat(for: "Silkwire") == nil, "item 1: Silkwire's own authors are left alone")
        check(MemoryNames.label("Claude") == "Steve" && MemoryNames.label(ReplyScroll.userAuthor) == "John Doe", "item 1: note authors read by current name")
        check(TeammateAuthors.actorLabel(ReplyScroll.userAuthor) == "John Doe" && TeammateAuthors.actorLabel("claude") == "Steve", "item 1: Workbench actors read by name")
        check(TeammateAuthors.all.isSuperset(of: ["Claude", "Steve", "Codex", "Producer"]), "item 1: every name a seat wrote under is still recognized as a teammate")

        // Colors by seat: a renamed seat keeps its color; two seats never share one.
        for palette in [ThemePalette.midnight, ThemePalette.parchment] {
            check(palette.identity("Steve") == palette.identity("Claude") && palette.identity("Steve") == palette.identity(seat: "claude"), "item 1 \(palette.name): Steve keeps Claude's color")
            check(palette.identity("Producer") == palette.identity(seat: "codex") && palette.identity("Producer") != palette.identity("Steve"), "item 1 \(palette.name): Producer keeps Codex's color, unlike Steve's")
            check(palette.identity(ReplyScroll.userAuthor) == palette.identity(seat: "user"), "item 1 \(palette.name): the user's color is keyed by seat, not by the name Jason")
            check(palette.chipFill("Steve") == palette.chipFill("Claude"), "item 1 \(palette.name): chips follow the seat too")
        }
        let earlier = RemoteOpenClawCatalog.records
        RemoteOpenClawCatalog.records = [RemoteOpenClawConnection(name: "Scout", host: "example.invalid", user: "u", localPort: 18801, privateKeyPath: "/nonexistent", knownHostsPath: "/nonexistent"),
                                         RemoteOpenClawConnection(name: "Ranger", host: "example.invalid", user: "u", localPort: 18802, privateKeyPath: "/nonexistent", knownHostsPath: "/nonexistent")]
        let scout = RemoteOpenClawCatalog.records[0].agent, ranger = RemoteOpenClawCatalog.records[1].agent
        check(ThemePalette.midnight.identity(seat: scout) != ThemePalette.midnight.identity(seat: ranger), "item 1: two seats from one provider get different colors")
        check(ThemePalette.midnight.identity(seat: scout) == ThemePalette.midnight.ink, "item 1: the first remote seat keeps the ink it always had")
        check(TeammateAuthors.agent(for: "Ranger") == ranger, "item 1: a remote seat's author resolves to its own seat")
        for palette in [ThemePalette.midnight, ThemePalette.parchment] {
            let hue = palette.identity(seat: ranger)
            check(ThemeRGB.contrast(hue, palette.surface) >= 4.5 && ThemeRGB.contrast(hue, palette.card) >= 4.5, "item 1 \(palette.name): an extra remote seat's color is readable")
        }
        RemoteOpenClawCatalog.records = earlier

        // Reopen: names and authorship survive a restart.
        store.shutdown()
        store = nil // releases the library lock, as quitting the app would
        for _ in 0..<20 { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        UserIdentity.invalidate()
        SeatNames.activate(nil) // prove the names come back from the saved library, not memory
        let reopened = open(fixture.root)
        check(reopened.storageError == nil, "item 1: the library reopens")
        check(names["claude"] == "Steve" && names["codex"] == "Producer", "item 1: renames survive reopening the library")
        let team = reopened.conversations.first { $0.id == fixture.team }
        print("    reopened team room authors: \(team?.messages.map(\.author) ?? []), rooms: \(reopened.conversations.map(\.title)), error: \(reopened.storageError ?? "none")")
        check(team?.messages.map(\.author) == [ReplyScroll.userAuthor, "Claude", "Codex"], "item 1: stored authors are never rewritten")
        check(team?.messages.compactMap { TeammateAuthors.seat(for: $0.author) } == ["user", "claude", "codex"], "item 1: after reopening, every older message still belongs to its author")
        let tags = TeammateTags.matches(in: "@Steve and @Producer, one more idea?", names: names).map(\.seat)
        check(tags == ["claude", "codex"], "item 1: @Steve and @Producer reach the right seats")
        // Update holds saved by older builds (no name in their note) name their seat folder by the seat's own name.
        check(UpdateBlockerCheck.seatName("claude") == "Steve" && UpdateBlockerCheck.seatName("codex") == "Producer", "item 1: an older update hold names the renamed seat")

        // MARK: Item 1, wording teammates read: no inherited names for John
        let briefs: [(String, String)] = [
            ("Future", FutureBriefing.capability), ("note replacement", MemoryReplacement.capabilities), ("room search", RoomHistorySearch.capabilities),
            ("tools header", SlimBrief.toolsHeader), ("one-on-one refusal", AlexandriaWriteTool.oneOnOneRefusal), ("forget refusal", AlexandriaWriteTool.forgetRefusal),
            ("editing refusal", AlexandriaWriteTool.jasonEditingRefusal), ("hand-offs", TeammateAsks.howTo), ("team rules", NativeRoom.collaborationRules),
            ("one-on-one rules", NativeRoom.focusedChatRules), ("default team brief", AgentBriefing.defaultBrief)
        ]
        for (label, text) in briefs {
            let inherited = ["Jason", "Eve", "Hedy"].filter { text.range(of: "\\b\($0)\\b", options: .regularExpression) != nil }
            check(inherited.isEmpty, "item 1: \(label) names no one from Jason's setup" + (inherited.isEmpty ? "" : " (found \(inherited))"))
        }
        check(FutureBriefing.capability.contains("When John Doe requests planning changes"), "item 1: briefs use the user's own name")
        check(NativeCodexTransport.notOthers == "Steve or a Builder", "item 1: Codex is told it isn't Steve (not 'Eve, Claude')")
        check(!TeammateAsks.howTo.contains("@Claude"), "item 1: the hand-off example no longer names a seat")

        // MARK: Item 2, briefing wording
        check(NativeRoom.focusedChatRules.contains(NativeRoom.addressedOnlyToYou), "item 2: a one-on-one says the message is addressed only to the teammate")
        let alone = NativeRoom.roster(user: "John Doe's", invited: [("claude", "Steve"), ("codex", "Producer")], othersConnected: false)
        let together = NativeRoom.roster(user: "John Doe's", invited: [("claude", "Steve"), ("codex", "Producer")], othersConnected: true)
        check(alone.hasSuffix(NativeRoom.nobodyElseConnected) && !together.contains(NativeRoom.nobodyElseConnected), "item 2: 'Nobody else is connected yet' appears only when it's true")
        check(together.contains("Steve (claude)") && together.contains("Producer (codex)") && !together.contains("Claude ("), "item 2: the roster uses the seats' names")
        check(AgentBriefing.defaultBrief.contains("in a one-on-one, it's just the two of you") && AgentBriefing.defaultBrief.contains("When other teammates are in the conversation"), "item 2: the default brief doesn't describe a team that isn't there")
        check(!AgentBriefing.defaultBrief.contains("It's how this team works"), "item 2: the default brief no longer opens by describing a team")

        // MARK: Item 3, Alexandria on day one
        check(Alexandria.homes(team: ["claude", "codex"], pages: []) == [.jason, .claude, .codex], "item 3: homes only for you and the seats in the team (no 'Your teammate')")
        check(LibrarySection.claude.title == "Steve" && LibrarySection.codex.title == "Producer", "item 3: homes carry the seats' names")
        check(LibrarySection.jason.blurb.hasPrefix("Your home shelf") && !LibrarySection.jason.blurb.contains("You's"), "item 3: your home reads 'Your home shelf' (not 'You's')")
        func page(_ section: LibrarySection, _ title: String, by author: String) -> LibraryPage {
            LibraryPage(section: section.rawValue, title: title, body: "Older page", createdBy: author, createdAt: Date(), updatedBy: author, updatedAt: Date(), revision: 1, history: [])
        }
        let guest = OpenRouterSeat(name: "Willow", job: "Read", model: "demo/reader")
        let shelf = LibrarySection(rawValue: guest.agent)!
        let guestPages = [page(shelf, "Kept", by: guest.name)]
        check(Alexandria.homes(team: ["grok", guest.agent, guest.agent], pages: guestPages) == [.jason, .grok, shelf], "each named teammate has exactly one Home")
        check(Alexandria.homes(team: [], pages: guestPages) == [.jason, shelf], "a removed guest's Home retains all pages")
        let encoded = try JSONEncoder().encode([LibrarySection.claude, shelf])
        let decoded = try JSONDecoder().decode([LibrarySection].self, from: encoded)
        check(decoded == [.claude, shelf] && String(decoding: encoded, as: UTF8.self) == "[\"claude\",\"\(guest.agent)\"]", "Home keys remain plain strings")
        let evePage = page(.eve, "Kept", by: "Eve")
        check(Alexandria.homes(team: ["claude"], pages: [evePage]).contains(.eve), "item 3: a home that holds pages stays visible")
        let now = Date()
        let notes = [MemoryNote(kind: "decision", text: "Build the reading list first.", author: "Claude")]
        let generated = try ProjectMemory.updatedPages([], notes: notes, roomID: fixture.team, requestID: "r1", now: now)
        let briefings = generated.filter(ProjectMemory.isBriefing)
        check(briefings.count == 2, "item 3: Silkwire writes two briefing pages (Recent briefing, Memory index)")
        check(Alexandria.savedNoteCount(generated) == 1, "item 3: shelf and filter counts include only real saved notes")
        let empty = try ProjectMemory.updatedPages([], notes: [], roomID: fixture.team, requestID: "r0", now: now)
        check(Alexandria.savedNoteCount(empty) == 0 && empty.contains(where: ProjectMemory.isBriefing), "item 3: a new user's count is 0, though the briefings exist")
        // Regeneration: a hand edit to a briefing is replaced on the next refresh.
        var edited = generated
        if let index = edited.firstIndex(where: { ProjectMemory.isBriefing($0) }) {
            let page = edited[index]
            _ = Alexandria.save(&edited, id: page.id, section: page.section, title: page.title, body: "My own words", author: ReplyScroll.userAuthor, baseRevision: page.revision, now: now)
            let refreshed = try ProjectMemory.updatedPages(edited, notes: [], roomID: fixture.team, requestID: "r2", now: now.addingTimeInterval(60))
            let after = refreshed.first { $0.id == page.id }
            check(after?.body.contains("My own words") == false, "item 3 finding: Silkwire regenerates briefing pages and replaces a hand edit (so they're read-only)")
        }
        let state = AlexandriaState(defaults: IsolatedDefaults(suiteName: "FirstDayTidy-" + UUID().uuidString)!)
        state.edit(briefings[0], projectID: nil)
        check(state.drafts[briefings[0].id] == nil && state.editing != briefings[0].id && state.notice == Alexandria.briefingReadOnly, "item 3: a briefing page can't be opened for editing, and says why")
        check(!Alexandria.hasOutsideReviews(generated) && Alexandria.hasOutsideReviews([page(.reviewCode, "Report", by: "Builder")]), "item 3: Outside Reviews appear only once a report exists")
        check(Alexandria.homesFooter == "Homes organize pages; they aren't private. Teammate access depends on the permissions you grant.", "item 3: the footer reads as written")
        check(!Alexandria.notPrivate.isEmpty, "item 3: the earlier explanation is kept (behind Details)")

        // MARK: Item 4, Grok's card
        check(SetupCopy.coming == "Setup isn't available in the app yet", "item 4: Grok's card says setup isn't available in the app yet")
        check(SetupCopy.shortName("grok") == names["grok"], "item 4: a connected Grok is named by its seat")

        // MARK: Item 5, saved-note markers
        let marker = "<<REMEMBER {\"kind\":\"decision\",\"text\":\"Ship the reading list first.\"}>>"
        let example = "<<REMEMBER {\"kind\":\"decision\",\"text\":\"An example, not a note.\"}>>"
        let longCode = (0..<400).map { "    let value\($0) = \"<<REMEMBER {\\\"kind\\\":\\\"x\\\"\" // { unbalanced" }.joined(separator: "\n")
        let afterCode = "Here's the code:\n\n```swift\n" + longCode + "\n```\n\n" + marker
        let saved = TeamMemory.extract(from: afterCode)
        check(saved.notes.count == 1 && saved.notes.first?.text == "Ship the reading list first.", "item 5: a real marker after a long code block is saved, exactly once")
        check(!saved.text.contains("<<REMEMBER {\"kind\":\"decision\",\"text\":\"Ship") && saved.text.contains("let value399"), "item 5: the real marker is hidden; the code stays")
        let fenced = "To save a note, write:\n\n```\n" + example + "\n```\n\nAnd for us:\n" + marker
        let both = TeamMemory.extract(from: fenced)
        check(both.notes.map(\.text) == ["Ship the reading list first."], "item 5: an example inside a fence is ignored; only the real marker saves")
        check(both.text.contains("An example, not a note.") && TeamMemory.visibleText(fenced, streaming: false).contains(example), "item 5: the example stays visible as text")
        let quoted = "> " + example + "\n\nAnd `" + example + "` inline.\n\n" + marker
        let fromQuote = TeamMemory.extract(from: quoted)
        check(fromQuote.notes.count == 1 && fromQuote.notes[0].text == "Ship the reading list first.", "item 5: quoted and inline-code examples are never saved")
        let twice = TeamMemory.extract(from: marker + "\n\n" + marker)
        check(twice.notes.count == 1, "item 5: the same marker twice saves one note")
        let malformed = "<<REMEMBER {\"kind\":\"decision\" { never closed\n\n" + marker
        check(TeamMemory.extract(from: malformed).notes.count == 1, "item 5: a broken marker no longer swallows a real one after it")
        check(TeamMemory.visibleText(afterCode + "\n<<REMEM", streaming: true).hasSuffix("<<REMEM") == false, "item 5: a marker still arriving never flashes while streaming")

        reopened.shutdown()
        print("FirstDayTidyTests: \(checks) checks, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
