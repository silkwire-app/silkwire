import AppKit
import Foundation

// First-day tidy, fix 3 (Jason, Nov 27). With "Let my teammates use this name" off, the author
// label Silkwire adds to a note the user saved reads "the user" in what teammates receive:
// the memory block of every prompt, and the note's page when a teammate reads it (directly, in
// search, in recall, or inside the Recent briefing). Stored authorship, the note's own words,
// the pages on disk and what the user sees on screen are unchanged. Sharing on reads as before.
// Written only against APIs 8394494 also has, so the same file runs there (fails) and on the fix.
// SILKWIRE_NOTE_LABEL_DUMP=<folder> keeps the sharing-on prompt for a cross-revision diff.

@MainActor private final class CapturingTransport: NativeAgentTransport {
    var eventHandler: ((NativeAgentEvent) -> Void)?
    var identity: ProviderIdentity?
    var prompts: [String] = []
    func connect(_ saved: ProviderIdentity?, capabilities: String) async throws -> ProviderIdentity {
        let value = saved ?? ProviderIdentity(id: "synthetic-note-labels"); identity = value; return value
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

@main struct NoteLabelSharingTests {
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
        let preferred = "Private Fixture Name"
        // The note text the user wrote, which happens to contain their name. It must arrive as written.
        let typedNote = "Private Fixture Name prefers short replies."
        func show(_ text: String, _ tag: String) {
            for line in text.split(separator: "\n") where line.range(of: preferred, options: .caseInsensitive) != nil {
                print("    \(tag): " + line.prefix(200))
            }
        }
        /// The name anywhere except inside the user's own note text.
        func generatedName(_ text: String) -> Bool {
            text.replacingOccurrences(of: typedNote, with: "").range(of: preferred, options: .caseInsensitive) != nil
        }
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("NoteLabelSharing-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        AgentBriefing.folderOverride = root.appendingPathComponent("About You", isDirectory: true); try? BetaNameDisclosure.acknowledge(AgentBriefing.systemFolder) // already answered the Beta name notice
        SetupModel.folderOverride = root.appendingPathComponent("Setup", isDirectory: true)
        AgentBriefing.usePreferencesBackstop = false
        defer { try? files.removeItem(at: root); AgentBriefing.folderOverride = nil; SetupModel.folderOverride = nil; UserIdentity.invalidate() }
        _ = NSApplication.shared.setActivationPolicy(.prohibited)

        var profile = UserProfile(); profile.preferredName = preferred; profile.shareIntroduction = false
        try AgentBriefing.save(profile)
        UserIdentity.invalidate()

        // Notes the user saved (one whose own words include their name), one from Claude, and an
        // older user note that survives only as its Alexandria page (it travels inside Recent).
        let day = Date().addingTimeInterval(-86_400)
        let shipNote = MemoryNote(id: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!, kind: "decision", text: "Ship the reading list first.", author: ReplyScroll.userAuthor, createdAt: day)
        let typed = MemoryNote(id: UUID(uuidString: "22222222-2222-4222-8222-222222222222")!, kind: "preference", text: typedNote, author: ReplyScroll.userAuthor, createdAt: day.addingTimeInterval(60))
        let claudeNote = MemoryNote(id: UUID(uuidString: "33333333-3333-4333-8333-333333333333")!, kind: "handoff", text: "Claude drafts the reading list screens.", author: "Claude", createdAt: day.addingTimeInterval(120))
        let older = MemoryNote(id: UUID(uuidString: "44444444-4444-4444-8444-444444444444")!, kind: "decision", text: "Keep the app offline-first.", author: ReplyScroll.userAuthor, createdAt: day.addingTimeInterval(180))
        // Written as earlier builds wrote it: with the preferred name in its Author line.
        let olderPages = try ProjectMemory.updatedPages([], notes: [older], roomID: nil, requestID: nil, now: day)

        var project = Project(); project.name = "Synthetic project"; project.participants = ["claude"]; project.autoPlaceholder = false
        project.memory = [shipNote, typed, claudeNote]
        project.library = olderPages.filter(ProjectMemory.isRecord)
        var room = Conversation(); room.projectID = project.id; room.title = "Team room"; room.recipient = "claude"; room.roomMembers = ["claude"]
        room.messages = [Message(author: ReplyScroll.userAuthor, text: "Earlier synthetic message.", state: "sent"), Message(author: "Claude", text: "Earlier synthetic answer.", state: "completed")]
        var workspace = ConversationWorkspace(activeID: room.id, conversations: [room], projects: [project], preferences: WorkspacePreferences())
        workspace.environment = "staging"
        try JSONEncoder().encode(workspace).write(to: root.appendingPathComponent("workspace.json"))

        let transport = CapturingTransport()
        let environment = WorkspaceEnvironment(staging: true, library: root)
        let store = ConversationStore(directory: root, transportFactory: { _, _ in transport }, environment: environment, workspaceSandbox: environment, sqlite: false)
        defer { store.shutdown() }
        check(store.storageError == nil, "fixture: the synthetic library opens")
        await store.start()
        check(try await wait { !store.connecting && store.seats["claude"]?.state == "connected" }, "fixture: the fake teammate connects")
        func send(_ text: String) async throws -> String {
            let before = transport.prompts.count
            store.conversation.draft = text
            store.send()
            guard try await wait({ transport.prompts.count > before && !store.busy }) else { return "" }
            return transport.prompts.last ?? ""
        }
        func read(_ id: UUID) -> String {
            let request = NativeProjectReadRequest(action: AlexandriaReader.readAction, pageID: id.uuidString)
            return ((try? AlexandriaReader.perform(request, pages: store.libraryPages))?["text"] as? String) ?? ""
        }
        func search(_ query: String) -> String {
            let request = NativeProjectReadRequest(action: AlexandriaReader.searchAction, query: query)
            return (try? AlexandriaReader.perform(request, pages: store.libraryPages)).flatMap { try? nativeJSON($0) } ?? ""
        }
        func recentID() -> UUID? { store.libraryPages.first { $0.title == ProjectMemory.recentTitle }?.id }

        // MARK: Sharing off
        let off = try await send("What did we decide?")
        show(off, "prompt (off)")
        check(!off.isEmpty, "sharing off: the room send reaches the teammate")
        check(off.contains("Ship the reading list first. (the user, "), "sharing off: the memory block labels the user's note 'the user'")
        check(off.contains(typedNote + " (the user, "), "sharing off: a note whose own words include the name arrives exactly as written, labeled 'the user'")
        check(off.contains("Claude drafts the reading list screens. (Claude, "), "sharing off: a teammate's note keeps its teammate label")
        check(off.contains("Keep the app offline-first.") && off.contains("Author: the user"), "sharing off: the older note's page travels inside Recent with 'Author: the user'")
        check(!generatedName(off), "sharing off: the prompt names the user nowhere except inside their own note text")

        let olderRead = read(older.id), typedRead = read(typed.id), shipRead = read(shipNote.id)
        show(olderRead + "\n" + typedRead, "page read (off)")
        check(olderRead.contains("Author: the user") && !generatedName(olderRead), "sharing off: reading the older note's page says 'Author: the user'")
        check(typedRead.contains("# [preference] " + typedNote) && typedRead.contains("Author: the user") && !generatedName(typedRead), "sharing off: reading the typed note's page keeps its words and says 'Author: the user'")
        check(shipRead.contains("Author: the user") && !generatedName(shipRead), "sharing off: reading a note page written this session says 'Author: the user'")
        let recentRead = recentID().map(read) ?? ""
        check(!recentRead.isEmpty && !generatedName(recentRead), "sharing off: reading the Recent briefing doesn't name the user")
        let found = search("offline reading list")
        check(!found.isEmpty && !generatedName(found), "sharing off: search results don't name the user")
        let claudePage = read(claudeNote.id)
        check(claudePage.contains("Author: Claude"), "sharing off: a teammate's note page keeps 'Author: Claude'")

        // Nothing stored or on screen changes.
        let stored = store.libraryPages
        check(stored.first { $0.id == older.id }?.body.contains("Author: " + preferred) == true, "sharing off: the older page on disk is untouched (still 'Author: \(preferred)')")
        check(stored.first { $0.id == shipNote.id }?.body.contains("Author: " + preferred) == true, "sharing off: a page written this session is stored as before")
        check(store.activeProject?.memory?.filter { $0.author == ReplyScroll.userAuthor }.count == 2 && store.activeProject?.memory?.contains { $0.text == typedNote } == true, "sharing off: stored note authors and note text are unchanged")
        check(MemoryNames.label(ReplyScroll.userAuthor) == preferred && TeammateAuthors.label(ReplyScroll.userAuthor) == preferred, "sharing off: on screen, the user's notes and messages still show their name")

        // Forget removes a note's exact entry from live sessions, whichever label it travelled with.
        let olderPage = stored.first { $0.id == older.id }
        let entries = MemoryCapsule.entries(for: shipNote, page: olderPage)
        check(entries.contains { $0.contains("Ship the reading list first. (the user, ") } && entries.contains { $0.contains("Ship the reading list first. (\(preferred), ") }, "Forget: a note's entry is listed with both labels")

        // MARK: Sharing on reads as before
        var on = AgentBriefing.loadProfile(); on.shareIntroduction = true
        try AgentBriefing.save(on)
        let shared = try await send("Sharing is on now.")
        check(shared.contains("Ship the reading list first. (\(preferred), ") && shared.contains(typedNote + " (\(preferred), "), "sharing on: the memory block labels the user's notes by name, as before")
        check(shared.contains("Author: " + preferred) && !shared.contains("Author: the user"), "sharing on: Recent carries the older note's page with its name, as before")
        check(read(older.id).contains("Author: " + preferred), "sharing on: reading a note page shows the name, as before")
        let olderBody = store.libraryPages.first { $0.id == older.id }?.body ?? "-"
        check(read(older.id) == olderBody, "sharing on: a page read is the stored page, line for line")
        if let dump = ProcessInfo.processInfo.environment["SILKWIRE_NOTE_LABEL_DUMP"] {
            try files.createDirectory(at: URL(fileURLWithPath: dump), withIntermediateDirectories: true)
            try (shared + "\n=== page read: older note\n" + read(older.id) + "\n=== page read: Recent\n" + (recentID().map(read) ?? "") + "\n")
                .write(to: URL(fileURLWithPath: dump).appendingPathComponent("sharing-on-prompt.txt"), atomically: true, encoding: .utf8)
        }

        // MARK: On, then off again mid-session: the next prompt is neutral
        var offAgain = AgentBriefing.loadProfile(); offAgain.shareIntroduction = false
        try AgentBriefing.save(offAgain)
        let after = try await send("Sharing is off again.")
        show(after, "prompt (off again)")
        check(after.contains("Ship the reading list first. (the user, ") && after.contains("Author: the user"), "sharing off again: the very next prompt uses 'the user'")
        check(!generatedName(after) && after.contains(typedNote), "sharing off again: no generated name; the user's own note text is intact")
        check(!generatedName(read(older.id)), "sharing off again: page reads are neutral again")

        print("NoteLabelSharingTests: \(checks) checks, \(failures) failed")
        store.shutdown()
        exit(failures == 0 ? 0 : 1)
    }
}
